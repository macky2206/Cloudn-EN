// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Aliyun Drive "My Drive": browse resource / backup drives, download, create folders, rename, move, delete (to trash), create shares, quota, upload (instant upload) and save shares.
// Personal drive APIs require a device session: device id = sha256(user id), used as a secp256k1 private key to sign "appId:device id:user id:0" into X-Signature;
// when the server says the device session is invalid, create_session with the public key and retry. Protocol details based on OpenList's (AGPL-3.0) aliyundrive driver.
import Foundation

extension AliyunResolver {
    static let signAppId = "5dde4e1bdf9e4966b387ba58f4b3fdc3"
    static let driveCanary = "client=Android,app=adrive,version=v4.1.0"
    /// Upload chunk size; scaled up by file size beyond 10000 chunks
    static let partSize: Int64 = 10 << 20

    /// Current account's personal drive info and device signature
    struct DriveAccount: Equatable, Sendable {
        let userId: String
        /// Backup drive (default_drive_id)
        let backupDrive: String
        /// Resource drive; older accounts don't have one
        let resourceDrive: String
        let deviceId: String
        let signature: String
        let publicKey: String
        /// Album; empty if unavailable
        var albumDrive = ""

        /// System folders at the top of the root (matching the Files tab of the Aliyun Drive app): with a resource drive, the backup drive appears as "Backups", plus "Album"
        var systemFolders: [(id: String, name: String)] {
            var out: [(String, String)] = []
            if !resourceDrive.isEmpty, !backupDrive.isEmpty, backupDrive != resourceDrive { out.append((backupDrive, "Backups")) }
            if !albumDrive.isEmpty, albumDrive != defaultDrive { out.append((albumDrive, "Album")) }
            return out
        }

        /// Which drive saves and uploads to the "root" go to
        var defaultDrive: String { resourceDrive.nilIfBlank ?? backupDrive }
    }

    /// Device signature: same as OpenList, the device id and signature are determined by the user id, so nothing extra needs saving
    static func deviceSignature(userId: String) -> (deviceId: String, signature: String, publicKey: String)? {
        let deviceId = Crypto.hex(Crypto.sha256(Data(userId.utf8)))
        guard let priv = Crypto.bytes(hex: deviceId), let pub = Secp256k1.publicKey(priv) else { return nil }
        let message = "\(signAppId):\(deviceId):\(userId):0"
        guard let sig = Secp256k1.sign(hash: Crypto.sha256(Data(message.utf8)), priv: priv) else { return nil }
        return (deviceId, Crypto.hex(sig), Crypto.hex(pub))
    }

    // MARK: Composite id: <drive id>:<file id>

    /// Ids in "My Drive" include their drive; the root is an empty string
    static func compose(drive: String, file: String) -> String { "\(drive):\(file)" }

    static func split(_ id: String) -> (drive: String, file: String)? {
        guard let i = id.firstIndex(of: ":") else { return nil }
        let drive = String(id[..<i]), file = String(id[id.index(after: i)...])
        return drive.isEmpty || file.isEmpty ? nil : (drive, file)
    }

    /// Destination folder: the root (no specific drive chosen) goes to the resource drive's root
    func target(_ folderId: String, account: DriveAccount) -> (drive: String, file: String) {
        Self.split(folderId) ?? (account.defaultDrive, "root")
    }

    static func parseDriveFile(_ j: JSON, drive: String, parent: String) -> ShareFile {
        let driveId = j["drive_id"].string.nilIfBlank ?? drive
        return ShareFile(fid: compose(drive: driveId, file: j["file_id"].string), name: j["name"].string, size: j["size"].int64,
                         isDirectory: j["type"].string == "folder", parentId: parent, token: driveId,
                         modified: ISO8601DateFormatter.listText(j["updated_at"].string))
    }

    // MARK: Account and requests

    func driveAccount() async throws -> DriveAccount {
        guard let access = try await accessToken() else { throw SharePlatform.aliyun.loginRequired }
        if let cached = await driveCache.get(access) { return cached }
        let json = try await userInfo(access: access)
        let userId = json["user_id"].string
        guard !userId.isEmpty, let sig = await driveCache.signature(userId) else { throw CloudnError("Failed to get Aliyun Drive account info") }
        var account = DriveAccount(userId: userId, backupDrive: json.string("backup_drive_id", "default_drive_id"),
                                   resourceDrive: json["resource_drive_id"].string, deviceId: sig.deviceId,
                                   signature: sig.signature, publicKey: sig.publicKey)
        if let album = try? await rawDriveCall("/adrive/v1/user/albums_info", [String: Any](), access: access, account: account) {
            account.albumDrive = album["data"].string("driveId", "drive_id")
        }
        Log.info("Aliyun Drive: resource drive \(account.resourceDrive.isEmpty ? "none" : account.resourceDrive), backup drive \(account.backupDrive), album \(account.albumDrive.isEmpty ? "none" : account.albumDrive)")
        await driveCache.set(access, account)
        return account
    }

    /// User info: resource / backup drive ids only appear in the user service's (user.alipan.com) response; the old API on the api domain only gives default_drive_id
    private func userInfo(access: String) async throws -> JSON {
        var fallback: JSON?
        for host in ["https://user.alipan.com", "https://user.aliyundrive.com", Self.api] {
            guard let json = try? await rawDriveCall("/v2/user/get", [String: Any](), access: access, account: nil, host: host),
                  !json["user_id"].string.isEmpty else { continue }
            if !json["resource_drive_id"].string.isEmpty { return json }
            if fallback == nil { fallback = json }
        }
        guard let fallback else { throw CloudnError("Failed to get Aliyun Drive account info; sign in again on the \"Me\" tab") }
        return fallback
    }

    /// Personal drive API: when the device session is invalid, create a session and retry once; when the access token is invalid, renew and retry once
    func driveCall(_ path: String, _ body: [String: Any], host: String = AliyunResolver.api, shareToken: String? = nil) async throws -> JSON {
        let account = try await driveAccount()
        guard let access = try await accessToken() else { throw SharePlatform.aliyun.loginRequired }
        do {
            return try await rawDriveCall(path, body, access: access, account: account, host: host, shareToken: shareToken)
        } catch let e as CloudnError where e.code == Self.deviceSessionInvalid {
            try await createSession(account, access: access)
            return try await rawDriveCall(path, body, access: access, account: account, host: host, shareToken: shareToken)
        } catch let e as CloudnError where e.code == Self.accessExpired {
            guard let fresh = try await accessToken(rejecting: access) else { throw SharePlatform.aliyun.loginRequired }
            return try await rawDriveCall(path, body, access: fresh, account: account, host: host, shareToken: shareToken)
        }
    }

    static let deviceSessionInvalid = 4013

    private func createSession(_ account: DriveAccount, access: String) async throws {
        guard let raw = await credentials.cookie(for: .aliyun), let cred = AliyunCredential.parse(raw) else { throw SharePlatform.aliyun.loginRequired }
        let body: [String: Any] = ["deviceName": "Cloudn", "modelName": "iPhone", "nonce": 0, "pubKey": account.publicKey,
                                   "refreshToken": cred.refreshToken]
        let json = try await rawDriveCall("/users/v1/users/device/create_session", body, access: access, account: account)
        if json.has("success"), !json["success"].bool {
            throw CloudnError("Failed to create the Aliyun Drive device session: \(json["errorMessage"].string.nilIfBlank ?? json["message"].string)")
        }
    }

    private func rawDriveCall(_ path: String, _ body: [String: Any], access: String, account: DriveAccount?,
                              host: String = AliyunResolver.api, shareToken: String? = nil) async throws -> JSON {
        var headers: [(String, String)] = [("User-Agent", Self.ua), ("Authorization", "Bearer " + access), ("Origin", Self.webSite),
                                           ("Referer", Self.webSite + "/"), ("X-Canary", Self.driveCanary),
                                           ("x-request-id", UUID().uuidString.lowercased())]
        if let account { headers += [("X-Device-Id", account.deviceId), ("X-Signature", account.signature)] }
        if let shareToken { headers.append(("x-share-token", shareToken)) }
        let r = try await client.send(.postJSON(host + path, body, headers: headers))
        // Delete / rename etc. may return a 204 empty response on success
        if r.isSuccess && r.body.isEmpty { return JSON([String: Any]()) }
        guard let json = r.json else { throw CloudnError("Failed to parse the Aliyun Drive response (HTTP \(r.status))") }
        let code = json["code"].string
        if r.isSuccess && code.isEmpty { return json }
        if ["DeviceSessionSignatureInvalid", "UserDeviceOffline", "UserDeviceIllegality"].contains(code) {
            throw CloudnError("The Aliyun Drive device session expired", code: Self.deviceSessionInvalid)
        }
        if code == "PreHashMatched" { return json }
        throw Self.error(json, status: r.status, fallback: "Request failed")
    }
}

// MARK: - Save to My Drive

extension AliyunResolver: ShareSaver {
    public var rootFolderId: String { "" }

    public func listFolders(_ parentId: String) async throws -> [ShareFile] {
        try await listDrive(parentId).filter(\.isDirectory)
    }

    /// Files in the share are /file/copy'd one by one to the destination folder (the batch API takes at most 100 at a time)
    public func save(_ session: ShareSession, files: [ShareFile], to folderId: String) async throws {
        guard !files.isEmpty else { return }
        let account = try await driveAccount()
        let (drive, parent) = target(folderId, account: account)
        let shareToken = await tokens.share(session.shareId) ?? session.stoken
        for chunk in stride(from: 0, to: files.count, by: 100).map({ Array(files[$0..<min($0 + 100, files.count)]) }) {
            let requests: [[String: Any]] = chunk.enumerated().map { i, f in
                ["body": ["file_id": f.fid, "share_id": session.shareId, "auto_rename": true, "to_parent_file_id": parent, "to_drive_id": drive],
                 "headers": ["Content-Type": "application/json"], "id": "\(i)", "method": "POST", "url": "/file/copy"]
            }
            let json = try await driveCall("/adrive/v4/batch", ["requests": requests, "resource": "file"], shareToken: shareToken)
            try Self.checkBatch(json, action: "Save")
        }
    }

    /// Batch API: each item has its own status; any item ≥ 400 counts as failure
    static func checkBatch(_ json: JSON, action: String) throws {
        let failed = json["responses"].array.filter { $0["status"].int >= 400 || $0["status"].int == 0 }
        guard let first = failed.first else { return }
        let message = first["body"]["message"].string.nilIfBlank ?? first["body"]["code"].string
        throw CloudnError("Aliyun Drive \(action.lowercased()) failed\(failed.count > 1 ? " (\(failed.count) items)" : "")\(message.isEmpty ? "" : ": \(message)")")
    }
}

// MARK: - My Drive

extension AliyunResolver: DriveManager {
    public var driveRootId: String { "" }
    public var driveCapabilities: DriveCapabilities { .all }
    public var shareExpiryOptions: [ShareExpiry] { ShareExpiry.standard }

    public func listDrive(_ folderId: String) async throws -> [ShareFile] {
        let account = try await driveAccount()
        guard let (drive, file) = Self.split(folderId) else {
            // Root: contents of the resource drive (the backup drive for older accounts), with the "Backups" and "Album" system folders on top
            let system = account.systemFolders.map {
                ShareFile(fid: Self.compose(drive: $0.id, file: "root"), name: $0.name, size: 0, isDirectory: true, token: $0.id)
            }
            return system + (try await list(drive: account.defaultDrive, file: "root", parent: ""))
        }
        return try await list(drive: drive, file: file, parent: folderId)
    }

    private func list(drive: String, file: String, parent folderId: String) async throws -> [ShareFile] {
        var all: [ShareFile] = []
        var marker = ""
        for _ in 0..<500 {
            let body: [String: Any] = ["drive_id": drive, "parent_file_id": file, "limit": 200, "marker": marker, "fields": "*",
                                       "order_by": "name", "order_direction": "ASC"]
            let json = try await driveCall("/adrive/v3/file/list", body)
            all += json["items"].array.map { Self.parseDriveFile($0, drive: drive, parent: folderId) }
            marker = json["next_marker"].string
            if marker.isEmpty { break }
        }
        return all
    }

    public func driveDownloadLink(_ file: ShareFile) async throws -> DownloadLink {
        guard !file.isDirectory, let (drive, id) = Self.split(file.fid) else { throw CloudnError("Folders can't be downloaded directly") }
        let json = try await driveCall("/v2/file/get_download_url", ["drive_id": drive, "file_id": id, "expire_sec": 14400])
        let url = json.string("url", "download_url")
        guard !url.isEmpty else { throw CloudnError("Aliyun Drive returned no download URL") }
        let size = json["size"].int64 > 0 ? json["size"].int64 : file.size
        return DownloadLink(fileName: file.name, url: url, size: size, headers: ["User-Agent": Self.ua, "Referer": Self.webSite + "/"])
    }

    public func createFolder(_ name: String, in parentId: String) async throws {
        let account = try await driveAccount()
        let (drive, parent) = target(parentId, account: account)
        _ = try await driveCall("/adrive/v2/file/createWithFolders",
                                ["check_name_mode": "refuse", "drive_id": drive, "name": name, "parent_file_id": parent, "type": "folder"])
    }

    public func rename(_ file: ShareFile, to name: String) async throws {
        guard let (drive, id) = Self.split(file.fid), id != "root" else { throw CloudnError("The resource and backup drives can't be renamed") }
        _ = try await driveCall("/v3/file/update", ["check_name_mode": "refuse", "drive_id": drive, "file_id": id, "name": name])
    }

    public func move(_ files: [ShareFile], to folderId: String) async throws {
        let account = try await driveAccount()
        let (drive, parent) = target(folderId, account: account)
        try await batch(files, url: "/file/move", action: "Move") { id, fromDrive in
            ["drive_id": fromDrive, "file_id": id, "to_drive_id": drive, "to_parent_file_id": parent]
        }
    }

    /// Move to the trash (same as the web version; can be restored in Aliyun Drive)
    public func delete(_ files: [ShareFile]) async throws {
        try await batch(files, url: "/recyclebin/trash", action: "Delete") { id, drive in ["drive_id": drive, "file_id": id] }
    }

    private func batch(_ files: [ShareFile], url: String, action: String, body: (String, String) -> [String: Any]) async throws {
        let items = files.compactMap { Self.split($0.fid) }
        guard !items.contains(where: { $0.file == "root" }) else { throw CloudnError("The resource and backup drives themselves can't be \(action == "Move" ? "moved" : "deleted")") }
        guard !items.isEmpty else { return }
        for start in stride(from: 0, to: items.count, by: 100) {
            let chunk = items[start..<min(start + 100, items.count)]
            let requests: [[String: Any]] = chunk.enumerated().map { i, item in
                ["body": body(item.file, item.drive), "headers": ["Content-Type": "application/json"], "id": "\(i)", "method": "POST", "url": url]
            }
            let json = try await driveCall("/v3/batch", ["requests": requests, "resource": "file"])
            try Self.checkBatch(json, action: action)
        }
    }

    /// Share without an access code; expiry is a UTC time, empty string means never expires. One share can only contain files from the same drive
    public func createShare(_ files: [ShareFile], expiry: ShareExpiry) async throws -> DriveShareLink {
        let items = files.compactMap { Self.split($0.fid) }
        guard let drive = items.first?.drive else { throw CloudnError("Select files to share") }
        guard items.allSatisfy({ $0.drive == drive }) else { throw CloudnError("Files from the resource drive and the backup drive can't be in the same share") }
        try expiry.require(in: shareExpiryOptions)
        let body: [String: Any] = ["drive_id": drive, "file_id_list": items.map(\.file), "share_pwd": "",
                                   "expiration": Self.expiration(expiry, now: Date()), "sync_to_homepage": false]
        let json = try await driveCall("/adrive/v2/share_link/create", body)
        let url = json.string("share_url", "full_share_url")
        guard !url.isEmpty else { throw CloudnError("Aliyun Drive failed to create the share") }
        return DriveShareLink(url: url, pwd: json["share_pwd"].string)
    }

    static func expiration(_ expiry: ShareExpiry, now: Date) -> String {
        guard !expiry.isForever else { return "" }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: now.addingTimeInterval(TimeInterval(expiry.days) * 86400))
    }

    public func quota() async -> DriveQuota? {
        guard let json = try? await driveCall("/adrive/v1/user/driveCapacityDetails", [String: Any]()) else { return nil }
        let total = json["drive_total_size"].int64
        guard total > 0 else { return nil }
        return DriveQuota(used: json["drive_used_size"].int64, total: total)
    }
}

// MARK: - Upload

extension AliyunResolver: DriveUploader {
    /// Probe with the SHA1 of the first 1KB first; on a hit (PreHashMatched) compute the whole-file SHA1 and proof_code for instant upload; otherwise PUT chunks to upload_url one by one, then complete
    public func upload(_ file: URL, name: String, to folderId: String, progress: UploadProgress) async throws {
        let account = try await driveAccount()
        let (drive, parent) = target(folderId, account: account)
        let size = FileChunks.size(of: file)
        let partSize = Self.uploadPartSize(size)
        let parts = Self.partNumbers(size: size, partSize: partSize)
        var body: [String: Any] = ["check_name_mode": "auto_rename", "drive_id": drive, "name": name, "parent_file_id": parent,
                                   "part_info_list": parts.map { ["part_number": $0] }, "size": size, "type": "file"]
        let head = try FileChunks.read(file, offset: 0, length: Int(min(1024, size)))
        body["pre_hash"] = Crypto.hex(SHA1Hasher.digest(head))
        var created = try await driveCall("/adrive/v2/file/createWithFolders", body)

        if created["code"].string == "PreHashMatched" {
            var sha1 = SHA1Hasher()
            try FileChunks.scan(file, progress: progress.hashing(total: size)) { _, d in sha1.update(d) }
            guard let access = try await accessToken() else { throw SharePlatform.aliyun.loginRequired }
            body["pre_hash"] = nil
            body["content_hash"] = Crypto.hex(sha1.finalize())
            body["content_hash_name"] = "sha1"
            body["proof_version"] = "v1"
            body["proof_code"] = try Self.proofCode(file, size: size, accessToken: access)
            created = try await driveCall("/adrive/v2/file/createWithFolders", body)
            if created["rapid_upload"].bool {
                progress(.finishing, 1)
                return
            }
        }
        let fileId = created["file_id"].string, uploadId = created["upload_id"].string
        guard !fileId.isEmpty else { throw CloudnError("Aliyun Drive failed to create the upload task") }
        if created["rapid_upload"].bool || created["exist"].bool { progress(.finishing, 1); return }
        var urls: [Int: String] = [:]
        for p in created["part_info_list"].array { urls[p["part_number"].int] = p["upload_url"].string }

        var sent: Int64 = 0
        for number in parts {
            let offset = Int64(number - 1) * partSize
            let length = min(partSize, size - offset)
            var attempt = 0
            while true {
                if urls[number]?.isEmpty ?? true {
                    urls[number] = try await refreshUploadURL(drive: drive, fileId: fileId, uploadId: uploadId, part: number)
                }
                let base = sent
                // Content-Type is empty in the signature: pass an explicit empty value so the system doesn't add a default type
                let r = try await client.upload(HTTPRequest(url: urls[number] ?? "", method: "PUT", headers: [("Content-Type", "")]),
                                                body: .file(file, offset: offset, length: length)) { done in
                    progress(.uploading, size > 0 ? Double(base + done) / Double(size) : 1)
                }
                if r.isSuccess || r.text.contains("PartAlreadyExist") { break }
                attempt += 1
                // Upload URLs expire in about 1 hour: get a new URL and upload this chunk again
                guard attempt < 3, r.status == 403 || r.status == 400 else {
                    throw CloudnError("Aliyun Drive chunk upload failed (HTTP \(r.status))\(Self.ossError(r.text))")
                }
                urls[number] = ""
            }
            sent += length
        }
        progress(.finishing, 0)
        _ = try await driveCall("/v2/file/complete", ["drive_id": drive, "file_id": fileId, "upload_id": uploadId])
        progress(.finishing, 1)
    }

    private func refreshUploadURL(drive: String, fileId: String, uploadId: String, part: Int) async throws -> String {
        let json = try await driveCall("/v2/file/get_upload_url",
                                       ["drive_id": drive, "file_id": fileId, "upload_id": uploadId, "part_info_list": [["part_number": part]]])
        let url = json["part_info_list"][0]["upload_url"].string
        guard !url.isEmpty else { throw CloudnError("Failed to get the Aliyun Drive upload URL") }
        return url
    }

    static func uploadPartSize(_ size: Int64) -> Int64 {
        guard size > partSize * 10000 else { return partSize }
        let mb: Int64 = 1 << 20
        return (size / 10000 / mb + 1) * mb
    }

    static func partNumbers(size: Int64, partSize: Int64) -> [Int] {
        Array(1...max(1, Int((size + partSize - 1) / partSize)))
    }

    /// Instant upload proof: the first 16 hex characters of md5(access_token) as a number, modulo file size for an offset, base64 of the 8 bytes there
    static func proofCode(_ file: URL, size: Int64, accessToken: String) throws -> String {
        guard size > 0 else { return "" }
        let offset = proofOffset(accessToken: accessToken, size: size)
        let data = try FileChunks.read(file, offset: offset, length: Int(min(8, size - offset)))
        return data.base64EncodedString()
    }

    static func proofOffset(accessToken: String, size: Int64) -> Int64 {
        let md5 = Crypto.hex(MD5Hasher.digest(Data(accessToken.utf8)))
        guard size > 0, let r = UInt64(md5.prefix(16), radix: 16) else { return 0 }
        return Int64(r % UInt64(size))
    }

    static func ossError(_ xml: String) -> String {
        guard let code = Rx(#"<Code>([^<]+)</Code>"#).first(in: xml) else { return "" }
        return ": \(code)"
    }
}
