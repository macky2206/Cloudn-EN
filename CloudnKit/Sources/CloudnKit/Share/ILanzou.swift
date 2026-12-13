// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Lanzou Cloud Plus (ilanzou.com) anonymous share parsing: device uuid → /unproved/share/list for listing → /unproved/file/redirect for direct links.
// When signed in: the downloadId for links includes userId; saving uses /proved/file/transfer.
// Protocol details based on YunX's (AGPL-3.0) ILanzouApi / ILanzouResolveRepository; My Drive management based on YunX's (AGPL-3.0) ILanzouCloudViewModel.
import Foundation

public final class ILanzouResolver: ShareResolver, @unchecked Sendable {
    public var platform: SharePlatform { .ilanzou }
    public var supportsGuestDownload: Bool { true }

    static let apiBase = "https://apis.ilanzou.com"
    static let shareAPIBase = "https://apix.ilanzou.com"
    static let webSite = "https://www.ilanzou.com"
    static let ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
    static let aesKey = Array("lanZouY-disk-app".utf8)
    static let devType = "6"
    static let devVersion = "125"
    static let pageSize = 60
    static let folderPrefix = "d:"
    static let filePrefix = "f:"

    private let credentials: CredentialStore
    private let client: HTTPClient
    private let state = State()
    private let base: String
    private let shareBase: String

    private actor State {
        var uuid: String?
        func set(_ v: String) { uuid = v }
    }

    /// `apiBase` / `shareBase` are only replaced with a local server in tests
    public init(credentials: CredentialStore = NoCredentials(), client: HTTPClient = .shared,
                apiBase: String = "https://apis.ilanzou.com", shareBase: String = "https://apix.ilanzou.com") {
        self.credentials = credentials
        self.client = client
        self.base = apiBase
        self.shareBase = shareBase
    }

    // MARK: ShareResolver

    public func openSession(_ share: ParsedShare, pwd: String?) async throws -> ShareSession {
        // Plus shares have no access code step: list the root once, which both validates the share and surfaces risk control problems early
        let session = ShareSession(platform: .ilanzou, shareId: share.shareId, stoken: share.shareId, title: "Lanzou Cloud Plus share", rootId: "")
        let root = try await list(session, dirId: "")
        if root.count == 1, let only = root.first, !only.isDirectory {
            return ShareSession(platform: .ilanzou, shareId: share.shareId, stoken: share.shareId, title: only.name, rootId: "")
        }
        return session
    }

    public func list(_ session: ShareSession, dirId: String) async throws -> [ShareFile] {
        let uuid = try await deviceId()
        let folderId = dirId.hasPrefix(Self.folderPrefix) ? String(dirId.dropFirst(Self.folderPrefix.count)) : dirId
        var all: [ShareFile] = []
        var seen = Set<String>()
        var page = 1
        while page <= 1000 {
            var params: [(String, String)] = []
            if !folderId.isEmpty && folderId != "0" { params.append(("folderId", folderId)) }
            params += [("offset", String(page)), ("limit", String(Self.pageSize))]
            let url = shareBase + "/unproved/share/list?" + Self.query(Self.commonParams(uuid: uuid, devModel: "Chrome") + [("extra", "2"), ("shareId", session.shareId)] + params)
            let r = try await client.send(.get(url, headers: Self.headers))
            guard let json = r.json, json.isObject else { throw CloudnError("Lanzou Plus share request failed (HTTP \(r.status))") }
            guard json["code"].int == 200 else {
                let msg = json["msg"].string
                throw CloudnError(msg.isEmpty ? "Lanzou Plus share request failed (\(json["code"].int))" : msg, code: json["code"].int)
            }
            let items = json["list"].array
            if items.isEmpty { break }
            var added = 0
            for item in items {
                guard let f = Self.parseItem(item, parent: dirId), seen.insert(f.fid).inserted else { continue }
                all.append(f)
                added += 1
            }
            if added == 0 { break }
            let totalPage = json["totalPage"].int
            if totalPage > 0 && page >= totalPage { break }
            if totalPage <= 0 && items.count < Self.pageSize { break }
            page += 1
        }
        return all
    }

    public func downloadLink(_ session: ShareSession, file: ShareFile) async throws -> DownloadLink {
        guard !file.isDirectory else { throw CloudnError("Folders can't be downloaded directly") }
        let uuid = try await deviceId()
        let fileId = file.fid.hasPrefix(Self.filePrefix) ? String(file.fid.dropFirst(Self.filePrefix.count)) : file.fid
        let ts = String(Int64(Date().timeIntervalSince1970 * 1000))
        // downloadId = AES('<fileId>|<userId>') (empty userId for guests); auth = AES('<fileId>|<millisecond timestamp>')
        let userId = await account()?.userId ?? ""
        let params: [(String, String)] = [
            ("downloadId", Self.aesHex("\(fileId)|\(userId)")), ("enable", "1"), ("devType", Self.devType), ("uuid", uuid),
            ("timestamp", Self.aesHex(ts)), ("auth", Self.aesHex("\(fileId)|\(ts)")), ("shareId", session.shareId)
        ]
        let url = shareBase + "/unproved/file/redirect?" + Self.query(params)
        let r = try await client.send(.get(url, headers: Self.headers, followRedirects: false))
        let dlHeaders = ["User-Agent": Self.ua, "Referer": Self.webSite + "/"]
        if (300..<400).contains(r.status), let location = r.header("Location"), !location.isEmpty {
            let resolved = URL(string: location, relativeTo: URL(string: shareBase))?.absoluteString ?? location
            return DownloadLink(fileName: file.name, url: resolved, size: -1, headers: dlHeaders)
        }
        guard let json = r.json, json.isObject else { throw CloudnError("Lanzou Plus returned no download URL") }
        let link = json["url"].string.nilIfBlank ?? json["data"]["url"].string
        guard !link.isEmpty else {
            throw CloudnError(json["msg"].string.nilIfBlank ?? "Lanzou Plus returned no download URL; check the file permissions")
        }
        return DownloadLink(fileName: file.name, url: link, size: -1, headers: dlHeaders)
    }

    // MARK: Account

    private func account() async -> ILanzouCredential? {
        guard let raw = await credentials.cookie(for: .ilanzou) else { return nil }
        return ILanzouCredential.parse(raw)
    }

    private func requireAccount() async throws -> ILanzouCredential {
        guard let cred = await account() else { throw SharePlatform.ilanzou.loginRequired }
        return cred
    }

    /// Logged-in API: common parameters + appToken + extra=2 + business parameters; code -1 / -2 means login expired
    private func proved(_ path: String, _ cred: ILanzouCredential, params: [(String, String)] = [], body: OrderedJSON? = nil) async throws -> JSON {
        let url = base + path + "?" + Self.query(Self.commonParams(uuid: cred.uuid, devModel: "chrome") + [("appToken", cred.appToken), ("extra", "2")] + params)
        let request: HTTPRequest
        if let body {
            request = HTTPRequest(url: url, method: "POST", headers: Self.headers + [("Content-Type", "application/json; charset=utf-8")],
                                  body: Data(body.text.utf8))
        } else {
            request = .get(url, headers: Self.headers)
        }
        let r = try await client.send(request)
        if r.status == 401 || r.status == 403 { throw CloudnError("Lanzou Plus login expired; sign in again on the \"Me\" tab") }
        guard let json = r.json, json.isObject else {
            throw CloudnError(r.status == 409 ? "Lanzou Plus triggered access verification; try again later" : "Lanzou Plus request failed (HTTP \(r.status))")
        }
        let code = json["code"].int
        if code == -1 || code == -2 { throw CloudnError("Lanzou Plus login expired; sign in again on the \"Me\" tab") }
        guard code == 200 else { throw CloudnError(json["msg"].string.nilIfBlank ?? "Lanzou Plus request failed (\(code))") }
        return json
    }

    /// Account info (userId / nickname), shared by login and validation
    static func accountInfo(appToken: String, uuid: String, client: HTTPClient, apiBase: String = "https://apis.ilanzou.com") async -> (userId: String, nickname: String)? {
        let url = apiBase + "/proved/user/account/map?" + query(commonParams(uuid: uuid, devModel: "chrome") + [("appToken", appToken), ("extra", "2")])
        guard let r = try? await client.send(.get(url, headers: headers)), let json = r.json, json["code"].int == 200 else { return nil }
        let map = json["map"]
        let userId = map["userId"].string
        guard !userId.isEmpty, userId != "0" else { return nil }
        return (userId, map.string("nickName", "nickname", "account").nilIfBlank ?? "Lanzou Plus user")
    }

    /// Entries in a personal drive folder (folder ids have a d: prefix)
    func personalList(_ folderId: String, cred: ILanzouCredential) async throws -> [ShareFile] {
        let raw = folderId.hasPrefix(Self.folderPrefix) ? String(folderId.dropFirst(Self.folderPrefix.count)) : folderId
        var all: [ShareFile] = []
        var seen = Set<String>()
        for page in 1...1000 {
            let json = try await proved("/proved/record/file/list", cred, params: [("offset", String(page)), ("limit", String(Self.pageSize)),
                                                                                  ("folderId", raw.nilIfBlank ?? "0"), ("type", "0")])
            let items = json["list"].array
            var added = 0
            for item in items {
                guard let f = Self.parseItem(item, parent: folderId), seen.insert(f.fid).inserted else { continue }
                all.append(f)
                added += 1
            }
            let totalPage = json["totalPage"].int
            if items.isEmpty || added == 0 || (totalPage > 0 && page >= totalPage) || (totalPage <= 0 && items.count < Self.pageSize) { break }
        }
        return all
    }

    /// Save request body: file and folder ids each comma-joined (f: / d: prefixes removed)
    static func transferBody(shareId: String, files: [ShareFile], to folderId: String) -> OrderedJSON {
        let fileIds = files.filter { !$0.isDirectory }.map { $0.fid.hasPrefix(filePrefix) ? String($0.fid.dropFirst(filePrefix.count)) : $0.fid }
        let folderIds = files.filter(\.isDirectory).map { $0.fid.hasPrefix(folderPrefix) ? String($0.fid.dropFirst(folderPrefix.count)) : $0.fid }
        let target = folderId.hasPrefix(folderPrefix) ? String(folderId.dropFirst(folderPrefix.count)) : folderId
        return .object([("targetFileId", .string(fileIds.joined(separator: ","))), ("targetFolderId", .string(folderIds.joined(separator: ","))),
                        ("folderId", .string(target.nilIfBlank ?? "0")), ("shareId", .string(shareId))])
    }

    // MARK: Device ID

    private func deviceId() async throws -> String {
        if let cached = await state.uuid { return cached }
        let url = base + "/unproved/getUuid?" + Self.query(Self.commonParams(uuid: "", devModel: "chrome") + [("extra", "2")])
        let r = try await client.send(.get(url, headers: Self.headers))
        let uuid = r.json?["uuid"].string ?? ""
        guard Self.uuidRx.matches(uuid) else {
            if r.status == 409 { throw CloudnError("Lanzou Plus triggered access verification; try again later") }
            throw CloudnError("Lanzou Plus returned no valid device ID")
        }
        await state.set(uuid)
        return uuid
    }

    static let uuidRx = Rx(#"^[A-Za-z0-9_-]{8,128}$"#)

    // MARK: Request construction

    /// The site's CDN / WAF returns empty lists to "bare" HTTP clients; browser client hint headers must be added
    static let headers: [(String, String)] = [
        ("User-Agent", ua), ("Origin", webSite), ("Referer", webSite + "/"),
        ("Accept", "application/json, text/plain, */*"), ("Accept-Language", "zh-CN,zh;q=0.9"),
        ("sec-ch-ua", "\"Google Chrome\";v=\"131\", \"Chromium\";v=\"131\", \"Not_A Brand\";v=\"24\""),
        ("sec-ch-ua-mobile", "?0"), ("sec-ch-ua-platform", "\"Windows\""),
        ("sec-fetch-dest", "empty"), ("sec-fetch-mode", "cors"), ("sec-fetch-site", "same-site")
    ]

    static func commonParams(uuid: String, devModel: String) -> [(String, String)] {
        [("uuid", uuid), ("devType", devType), ("devCode", uuid), ("devModel", devModel), ("devVersion", devVersion),
         ("appVersion", ""), ("timestamp", aesHex(String(Int64(Date().timeIntervalSince1970 * 1000))))]
    }

    /// Query string encoding: form-encode, then restore %3A to colons (same as the web)
    static func query(_ params: [(String, String)]) -> String {
        params.map { "\($0.0)=\($0.1.formEncoded.replacingOccurrences(of: "%3A", with: ":"))" }.joined(separator: "&")
    }

    static func aesHex(_ plain: String) -> String {
        Crypto.hex(AES(key: aesKey)!.encrypt(Array(plain.utf8)))
    }

    /// List items: fileType == 2 is a folder; file size is in KiB
    static func parseItem(_ item: JSON, parent: String) -> ShareFile? {
        let modified = item.string("updTime", "addTime")
        if item["fileType"].int == 2 {
            let id = item["folderId"].string
            guard !id.isEmpty, id != "0" else { return nil }
            return ShareFile(fid: folderPrefix + id, name: item["folderName"].string, size: 0, isDirectory: true, parentId: parent, modified: modified)
        }
        let id = item["fileId"].string
        guard !id.isEmpty, id != "0" else { return nil }
        return ShareFile(fid: filePrefix + id, name: item["fileName"].string, size: item["fileSize"].int64 * 1024,
                         isDirectory: false, parentId: parent, modified: modified)
    }
}

extension ILanzouResolver: ShareSaver {
    public var rootFolderId: String { "" }

    public func listFolders(_ parentId: String) async throws -> [ShareFile] {
        try await personalList(parentId, cred: requireAccount()).filter(\.isDirectory)
    }

    public func save(_ session: ShareSession, files: [ShareFile], to folderId: String) async throws {
        let cred = try await requireAccount()
        let json = try await proved("/proved/file/transfer", cred, body: Self.transferBody(shareId: session.shareId, files: files, to: folderId))
        let key = json["data"]["transferKey"].string.nilIfBlank ?? json["map"]["transferKey"].string.nilIfBlank ?? json["transferKey"].string.nilIfBlank
            ?? (json["data"].raw as? String ?? "")
        guard !key.isEmpty else { return }
        // Asynchronous save: map.num == 1 means done
        for _ in 0..<30 {
            try await Task.sleep(nanoseconds: 500_000_000)
            if let r = try? await proved("/proved/file/transfer/num", cred, params: [("transferKey", key)]), r["map"]["num"].int == 1 { return }
        }
        throw CloudnError("Lanzou Plus is still processing the save; check the drive later")
    }
}

// MARK: My Drive management (Plus has no create-share API)

extension ILanzouResolver: DriveManager {
    public var driveRootId: String { "" }
    public var driveCapabilities: DriveCapabilities { [.createFolder, .rename, .move, .delete] }

    public func listDrive(_ folderId: String) async throws -> [ShareFile] {
        try await personalList(folderId, cred: requireAccount())
    }

    /// Personal drive links: /unproved/file/redirect on the apis host, with appToken and without extra; timestamp and auth share the same millisecond timestamp
    public func driveDownloadLink(_ file: ShareFile) async throws -> DownloadLink {
        guard !file.isDirectory else { throw CloudnError("Folders can't be downloaded directly") }
        let cred = try await requireAccount()
        let ts = String(Int64(Date().timeIntervalSince1970 * 1000))
        let params = Self.personalRedirectParams(fileId: Self.rawId(file.fid), userId: cred.userId, uuid: cred.uuid, appToken: cred.appToken, ts: ts)
        let r = try await client.send(.get(base + "/unproved/file/redirect?" + Self.query(params), headers: Self.headers, followRedirects: false))
        let dlHeaders = ["User-Agent": Self.ua, "Referer": Self.webSite + "/", "Origin": Self.webSite]
        if (300..<400).contains(r.status), let location = r.header("Location"), !location.isEmpty {
            let resolved = URL(string: location, relativeTo: URL(string: base))?.absoluteString ?? location
            return DownloadLink(fileName: file.name, url: resolved, size: file.size > 0 ? file.size : -1, headers: dlHeaders)
        }
        if r.status == 401 || r.status == 403 { throw CloudnError("Lanzou Plus login expired; sign in again on the \"Me\" tab") }
        guard let json = r.json, json.isObject else { throw CloudnError("Lanzou Plus returned no download URL") }
        let code = json["code"].int
        if code == -1 || code == -2 { throw CloudnError("Lanzou Plus login expired; sign in again on the \"Me\" tab") }
        let link = json["url"].string.nilIfBlank ?? json["data"]["url"].string
        guard !link.isEmpty else {
            throw CloudnError(json["msg"].string.nilIfBlank ?? "Lanzou Plus returned no download URL; check the file permissions")
        }
        return DownloadLink(fileName: file.name, url: link, size: file.size > 0 ? file.size : -1, headers: dlHeaders)
    }

    public func createFolder(_ name: String, in parentId: String) async throws {
        _ = try await proved("/proved/file/folder/save", requireAccount(), body: Self.folderBody(id: parentId, name: name, root: true))
    }

    public func rename(_ file: ShareFile, to name: String) async throws {
        let cred = try await requireAccount()
        if file.isDirectory {
            _ = try await proved("/proved/file/folder/edit", cred, body: Self.folderBody(id: file.fid, name: name, root: false))
        } else {
            _ = try await proved("/proved/file/edit", cred, body: .object([("fileDesc", .string("")), ("fileId", .string(Self.rawId(file.fid))),
                                                                            ("fileName", .string(name))]))
        }
    }

    public func move(_ files: [ShareFile], to folderId: String) async throws {
        guard !files.isEmpty else { return }
        let target = Self.rawId(folderId)
        let ids = Self.splitIds(files)
        _ = try await proved("/proved/file/folder/move", requireAccount(), body: .object([
            ("folderIds", .string(ids.folders)), ("fileIds", .string(ids.files)), ("targetId", .string(target.nilIfBlank ?? "0"))
        ]))
    }

    public func delete(_ files: [ShareFile]) async throws {
        guard !files.isEmpty else { return }
        let ids = Self.splitIds(files)
        _ = try await proved("/proved/file/delete", requireAccount(), body: .object([
            ("folderIds", .string(ids.folders)), ("fileIds", .string(ids.files)), ("status", .int(0))
        ]))
    }

    public func quota() async -> DriveQuota? {
        guard let cred = await account(), let json = try? await proved("/proved/user/account/map", cred) else { return nil }
        return Self.parseQuota(json["map"])
    }

    // MARK: Pure functions (for unit tests)

    /// Remove the d: / f: prefix
    static func rawId(_ id: String) -> String {
        if id.hasPrefix(folderPrefix) { return String(id.dropFirst(folderPrefix.count)) }
        if id.hasPrefix(filePrefix) { return String(id.dropFirst(filePrefix.count)) }
        return id
    }

    /// Folder / file ids each comma-joined
    static func splitIds(_ files: [ShareFile]) -> (folders: String, files: String) {
        (files.filter(\.isDirectory).map { rawId($0.fid) }.joined(separator: ","),
         files.filter { !$0.isDirectory }.map { rawId($0.fid) }.joined(separator: ","))
    }

    /// Request body for creating (root: "0" when the parent is empty) / renaming a folder
    static func folderBody(id: String, name: String, root: Bool) -> OrderedJSON {
        let raw = rawId(id)
        return .object([("folderDesc", .string("")), ("folderId", .string(root ? (raw.nilIfBlank ?? "0") : raw)), ("folderName", .string(name))])
    }

    static func personalRedirectParams(fileId: String, userId: String, uuid: String, appToken: String, ts: String) -> [(String, String)] {
        let encTs = aesHex(ts)
        return [("uuid", uuid), ("devType", devType), ("devCode", uuid), ("devModel", "chrome"), ("devVersion", devVersion),
                ("appVersion", ""), ("timestamp", encTs), ("appToken", appToken),
                ("enable", "1"), ("downloadId", aesHex("\(fileId)|\(userId)")), ("auth", aesHex("\(fileId)|\(ts)")), ("timestamp", encTs)]
    }

    /// account/map: sizes in KiB; total = totalSize + vipSize + rewardSize
    static func parseQuota(_ map: JSON) -> DriveQuota? {
        guard map.isObject else { return nil }
        let total = (map["totalSize"].int64 + map["vipSize"].int64 + map["rewardSize"].int64) * 1024
        guard total > 0 else { return nil }
        return DriveQuota(used: map["usedSize"].int64 * 1024, total: total)
    }
}

// MARK: - Upload to My Drive (Qiniu, based on OpenList drivers/ilanzou, AGPL-3.0)

extension ILanzouResolver: DriveUploader {
    static let qiniuHost = "https://upload.qiniup.com"
    static let qiniuBucket = "wpanstore-lanzou"
    static let qiniuPartSize: Int64 = 8 << 20

    /// getUpToken ("-1" means instant upload) → Qiniu form upload / multipart upload → wait for 7n/results to be stored
    public func upload(_ file: URL, name: String, to folderId: String, progress: UploadProgress) async throws {
        let cred = try await requireAccount()
        let size = FileChunks.size(of: file)
        var md5 = MD5Hasher()
        try FileChunks.scan(file, progress: progress.hashing(total: size)) { _, d in md5.update(d) }
        let account = try await proved("/proved/user/account/map", cred)["map"]["account"].string
        let folder = folderId.hasPrefix(Self.folderPrefix) ? String(folderId.dropFirst(Self.folderPrefix.count)) : folderId
        let tokenJSON = try await proved("/proved/7n/getUpToken", cred, body: .object([
            ("fileId", .string("")), ("fileName", .string(name)), ("fileSize", .int(max(1, (size + 1023) / 1024))),
            ("folderId", .int(Int64(folder) ?? 0)), ("md5", .string(Crypto.hex(md5.finalize()))), ("type", .int(1))
        ]))
        let upToken = tokenJSON["upToken"].string
        if upToken == "-1" { progress(.finishing, 1); return }
        guard !upToken.isEmpty else { throw CloudnError("Lanzou Plus returned no upload credentials") }
        let key = Self.objectKey(account: account, date: Date())

        let token: String
        if size <= Self.qiniuPartSize {
            let form = MultipartForm(fields: [("token", upToken), ("key", key), ("fname", name)])
            let body = form.body(fileField: "file", fileName: name, content: try FileChunks.read(file, offset: 0, length: Int(size)))
            let r = try await client.upload(HTTPRequest(url: Self.qiniuHost + "/", method: "POST", headers: [("Content-Type", form.contentType)]),
                                            body: .data(body)) { done in progress(.uploading, Double(done) / Double(max(1, body.count))) }
            token = try Self.qiniuToken(r)
        } else {
            let qiniu = "\(Self.qiniuHost)/buckets/\(Self.qiniuBucket)/objects/\(Self.base64URL(key))/uploads"
            let auth = [("Authorization", "UpToken \(upToken)")]
            let start = try await client.send(HTTPRequest(url: qiniu, method: "POST", headers: auth))
            guard let uploadId = start.json?["uploadId"].string.nilIfBlank else { throw CloudnError("Qiniu multipart upload initialization failed (HTTP \(start.status))") }
            var etags: [OrderedJSON] = []
            var sent: Int64 = 0
            for (i, part) in UploadUtil.parts(size: size, partSize: Self.qiniuPartSize).enumerated() {
                let b = sent
                let r = try await client.upload(HTTPRequest(url: "\(qiniu)/\(uploadId)/\(i + 1)", method: "PUT",
                                                            headers: auth + [("Content-Type", "application/octet-stream")]),
                                                body: .file(file, offset: part.offset, length: part.length)) { done in
                    progress(.uploading, Double(b + done) / Double(size))
                }
                guard r.isSuccess, let etag = r.json?["etag"].string.nilIfBlank else { throw CloudnError("Qiniu multipart upload failed (HTTP \(r.status))") }
                etags.append(.object([("partNumber", .int(Int64(i + 1))), ("etag", .string(etag))]))
                sent += part.length
            }
            let done = try await client.send(HTTPRequest(url: "\(qiniu)/\(uploadId)", method: "POST",
                                                         headers: auth + [("Content-Type", "application/json")],
                                                         body: Data(OrderedJSON.object([("fname", .string(name)), ("parts", .array(etags))]).text.utf8)))
            token = try Self.qiniuToken(done)
        }

        // Qiniu's callback storage is asynchronous: poll for the result
        progress(.finishing, 0)
        for _ in 0..<10 {
            let url = base + "/unproved/7n/results?" + Self.query(Self.commonParams(uuid: cred.uuid, devModel: "chrome") +
                [("extra", "2"), ("tokenList", token), ("tokenTime", Self.jsDate(Date()))])
            if let r = try? await client.send(.get(url, headers: Self.headers)), r.json?["list"][0]["status"].int == 1 {
                progress(.finishing, 1)
                return
            }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        throw CloudnError("The file was uploaded to Qiniu, but Lanzou Plus hasn't confirmed it yet; refresh later to check")
    }

    /// disk/year/month/day/account/milliseconds.rar (the web generates it this way, unrelated to the real type)
    static func objectKey(account: String, date: Date) -> String {
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: date)
        func pad(_ v: Int?) -> String { let n = v ?? 1; return n < 10 ? "0\(n)" : "\(n)" }
        return "disk/\(c.year ?? 1970)/\(pad(c.month))/\(pad(c.day))/\(account)/\(Int64(date.timeIntervalSince1970 * 1000)).rar"
    }

    static func base64URL(_ s: String) -> String {
        Data(s.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
    }

    static func qiniuToken(_ r: HTTPResponse) throws -> String {
        guard r.isSuccess, let token = r.json?["token"].string.nilIfBlank else {
            throw CloudnError(r.json?["error"].string.nilIfBlank.map { "Qiniu upload failed: \($0)" } ?? "Qiniu upload failed (HTTP \(r.status))")
        }
        return token
    }

    /// What JS Date.toString() looks like: Mon Jan 02 2006 15:04:05 GMT+0800 (CST)
    static func jsDate(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "EEE MMM dd yyyy HH:mm:ss 'GMT'Z '(CST)'"
        return f.string(from: d)
    }
}
