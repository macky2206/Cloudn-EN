// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// 123Pan share parsing: /b/api/share/get lists anonymously → login state + signature headers on /b/api/share/download/info for direct links.
// Protocol details (including the auth-key / auth-value signature) based on YunX's (AGPL-3.0) Pan123Api / Pan123ResolveRepository.
// My Drive management based on YunX's (AGPL-3.0) Pan123Api / Pan123CloudViewModel: /b/api/file/* + /api/file/download_info.
import Foundation

public final class Pan123Resolver: ShareResolver, @unchecked Sendable {
    public var platform: SharePlatform { .pan123 }
    public var supportsGuestDownload: Bool { false }

    public static let webUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/127.0.0.0 Safari/537.36"
    static let dartUA = "Dart/3.12 (dart:io)"
    public static let loginURL = "https://yun.123pan.cn/"
    /// After web login, the SPA writes the Bearer JWT under this localStorage key
    public static let tokenStorageKey = "authorToken"
    static let referer = "https://yun.123pan.cn/"
    static let signTable = Array("adefghlmyijnopkqrstubcvwsz")

    private let credentials: CredentialStore
    private let client: HTTPClient
    let apiBase: String
    private let downloadBase: String
    private let state = State()

    /// Share key → numeric id of the mshare subdomain (the S3KeyFlag prefix, needed by the save API; folder entries have no S3KeyFlag, so it's recorded while listing)
    private actor State {
        var mshare: [String: String] = [:]
        func set(_ key: String, _ id: String) { if mshare[key] == nil { mshare[key] = id } }
    }

    /// Device identifier: not part of the signature, fixed per process
    private let loginUUID: String = (0..<32).map { _ in String("0123456789abcdef".randomElement()!) }.joined()

    public init(credentials: CredentialStore, client: HTTPClient = .shared,
                apiBase: String = "https://yun.123pan.cn", downloadBase: String = "https://www.123865.com") {
        self.credentials = credentials
        self.client = client
        self.apiBase = apiBase
        self.downloadBase = downloadBase
    }

    // MARK: ShareResolver

    public func openSession(_ share: ParsedShare, pwd: String?) async throws -> ShareSession {
        let sharePwd = pwd?.nilIfBlank ?? share.pwd ?? ""
        // Validate the access code with the root's first page; the title is the single root entry's name, otherwise the share key
        let (files, _) = try await sharePage(share.shareId, pwd: sharePwd, parent: "0", page: 1)
        let title = files.count == 1 ? files[0].name : "123Pan share"
        return ShareSession(platform: .pan123, shareId: share.shareId, stoken: sharePwd, title: title, rootId: "0")
    }

    public func list(_ session: ShareSession, dirId: String) async throws -> [ShareFile] {
        var all: [ShareFile] = []
        var page = 1
        while page < 50 {
            let (files, hasMore) = try await sharePage(session.shareId, pwd: session.stoken, parent: dirId.nilIfBlank ?? "0", page: page)
            all += files
            if files.isEmpty || !hasMore { break }
            page += 1
        }
        return all
    }

    public func downloadLink(_ session: ShareSession, file: ShareFile) async throws -> DownloadLink {
        guard let token = await credentials.cookie(for: .pan123)?.nilIfBlank else {
            throw CloudnError("123Pan requires signing in to download; sign in to 123Pan on the \"Me\" tab")
        }
        let parts = file.token.components(separatedBy: "|")
        let body: [String: Any] = [
            "ShareKey": session.shareId, "FileID": file.fid,
            "S3KeyFlag": parts.first ?? "", "Size": file.size, "Etag": parts.count > 1 ? parts[1] : ""
        ]
        let path = "/b/api/share/download/info"
        let json = try await callJSON(.postJSON(downloadBase + path, body,
                                                headers: authHeaders(path: path, token: token, platform: "android", appVersion: "39")))
        try Self.check(json, fallback: "Failed to get the download link")
        let raw = json["data"]["DownloadURL"].string
        guard !raw.isEmpty else { throw CloudnError("123Pan returned no download link") }
        let real = await followRedirectURL(Self.decodeDownloadURL(raw) ?? raw)
        return DownloadLink(fileName: file.name, url: real, size: file.size, headers: ["User-Agent": Self.dartUA, "Referer": Self.referer])
    }

    // MARK: Account

    /// Validate the token and return the nickname; nil if invalid
    public func fetchNickname(token: String) async -> String? {
        let path = "/b/api/user/info"
        guard let json = try? await callJSON(.get(apiBase + path, headers: authHeaders(path: path, token: token))),
              json["code"].int == 0 else { return nil }
        return json["data"]["Nickname"].string.nilIfBlank ?? "123Pan user"
    }

    /// The web localStorage value may have quotes or a "Bearer " prefix; normalize to a bare JWT
    public static func normalizeToken(_ raw: String) -> String {
        var t = raw.trimmed
        if t.hasPrefix("\""), t.hasSuffix("\""), t.count >= 2 { t = String(t.dropFirst().dropLast()) }
        if t.lowercased().hasPrefix("bearer ") { t = String(t.dropFirst(7)).trimmed }
        return t
    }

    // MARK: Listing

    /// One page of a share list; returns (files, whether there's another page). Next == "-1" means the last page
    private func sharePage(_ key: String, pwd: String, parent: String, page: Int) async throws -> ([ShareFile], Bool) {
        // Without an access code, an empty SharePwd mustn't be sent (the server returns 400)
        var url = apiBase + "/b/api/share/get?limit=100&next=0&orderBy=file_name&orderDirection=asc" +
            "&shareKey=\(key.urlQueryEncoded)&ParentFileId=\(parent.urlQueryEncoded)&Page=\(page)"
        if !pwd.isEmpty { url += "&SharePwd=\(pwd.urlQueryEncoded)" }
        let json = try await callJSON(.get(url, headers: [("User-Agent", Self.dartUA)]))
        try Self.check(json, fallback: "Failed to get the file list")
        let data = json["data"]
        if data["Expired"].bool { throw CloudnError("The share has expired") }
        let files = data["InfoList"].array.map { Self.parseItem($0) }
        if let id = files.lazy.compactMap({ Self.mshareId(fromToken: $0.token) }).first { await state.set(key, id) }
        return (files, data["Next"].string != "-1")
    }

    static func parseItem(_ item: JSON) -> ShareFile {
        ShareFile(
            fid: item["FileId"].string,
            name: item["FileName"].string,
            size: item["Size"].int64,
            isDirectory: item["Type"].int == 1,
            parentId: item["ParentFileId"].string,
            // Fetching links needs S3KeyFlag + Etag; saving also needs StorageNode
            token: "\(item["S3KeyFlag"].string)|\(item["Etag"].string)|\(item["StorageNode"].string)",
            modified: item["UpdateAt"].string
        )
    }

    /// S3KeyFlag looks like "1816216065-0"; the prefix is the mshare subdomain
    static func mshareId(fromToken token: String) -> String? {
        let flag = token.components(separatedBy: "|").first ?? ""
        let id = flag.components(separatedBy: "-").first ?? ""
        return id.isEmpty || !id.allSatisfy(\.isNumber) ? nil : id
    }

    /// fileList entries for copy/save (both field casings are sent; server versions differ in which they read)
    static func copySaveEntry(_ file: ShareFile, parent: Int64) -> [String: Any] {
        let parts = file.token.components(separatedBy: "|")
        let flag = parts.first ?? ""
        let fileId = Int64(file.fid) ?? 0
        return [
            "fileID": fileId, "fileId": fileId, "size": file.size, "etag": parts.count > 1 ? parts[1] : "",
            "type": file.isDirectory ? 1 : 0, "parentFileID": parent, "parentFileId": parent, "fileName": file.name,
            "driveID": 0, "driveId": 0, "s3keyFlag": flag, "S3KeyFlag": flag, "StorageNode": parts.count > 2 ? parts[2] : ""
        ]
    }

    // MARK: Direct link decoding

    /// Two forms: a whole Base64 string, or download-v2?params=<URL-safe Base64>
    static func decodeDownloadURL(_ url: String) -> String? {
        let trimmed = url.trimmed
        if !trimmed.contains("://") {
            guard let data = Crypto.base64Decode(trimmed) else { return nil }
            let s = String(decoding: data, as: UTF8.self)
            return s.lowercased().hasPrefix("http") ? s : nil
        }
        guard let range = trimmed.range(of: "params=") else { return nil }
        let param = String(trimmed[range.upperBound...]).substringBefore("&")
        guard let data = Crypto.base64Decode(param.removingPercentEncoding ?? param) else { return nil }
        let s = String(decoding: data, as: UTF8.self)
        return s.lowercased().hasPrefix("http") ? s : nil
    }

    /// URLs with auto_redirect=0 return a small `{"data":{"redirect_url":...}}` JSON instead of the file, possibly over several hops
    private func followRedirectURL(_ initial: String) async -> String {
        var url = initial
        for _ in 0..<5 {
            guard url.contains("auto_redirect=0") else { return url }
            // Range takes only 1 byte: if it's already a file stream, the whole file isn't read into memory
            guard let r = try? await client.send(.get(url, headers: [("User-Agent", Self.dartUA), ("Referer", Self.referer), ("Range", "bytes=0-0")])),
                  r.body.count <= 8192, let next = r.json?["data"]["redirect_url"].string, !next.isEmpty else { return url }
            url = next
        }
        return url
    }

    // MARK: Signature

    /// auth-key = crc32(UTC "ts+16h" yyyyMMddHHmm mapped through the substitution table);
    /// auth-value = "<ts>-<random>-<crc32(ts|random|path|web|3|auth-key)>" (web / 3 fixed in the signature)
    static func sign(path: String, ts: Int64 = Int64(Date().timeIntervalSince1970), random: Int = Int.random(in: 0..<10_000_000)) -> (key: String, value: String) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: Date(timeIntervalSince1970: TimeInterval(ts + 57600)))
        func pad(_ v: Int?, _ width: Int) -> String {
            let s = String(v ?? 0)
            return String(repeating: "0", count: max(0, width - s.count)) + s
        }
        let stamp = pad(c.year, 4) + pad(c.month, 2) + pad(c.day, 2) + pad(c.hour, 2) + pad(c.minute, 2)
        let substituted = String(stamp.compactMap { $0.wholeNumberValue.map { signTable[$0] } })
        let authKey = Crypto.crc32Hex(substituted)
        let value = "\(ts)-\(random)-\(Crypto.crc32Hex("\(ts)|\(random)|\(path)|web|3|\(authKey)"))"
        return (authKey, value)
    }

    private func authHeaders(path: String, token: String, platform: String = "web", appVersion: String = "3") -> [(String, String)] {
        let s = Self.sign(path: path)
        return [("platform", platform), ("app-version", appVersion), ("authorization", "Bearer \(token)"),
                ("loginuuid", loginUUID), ("auth-key", s.key), ("auth-value", s.value),
                ("User-Agent", Self.webUA), ("Accept", "application/json, text/plain, */*")]
    }

    func callJSON(_ req: HTTPRequest) async throws -> JSON {
        let r = try await client.send(req)
        guard let json = r.json, json.isObject else { throw CloudnError("Failed to parse the response (HTTP \(r.status))") }
        return json
    }

    static func check(_ json: JSON, fallback: String) throws {
        let code = json.has("code") ? json["code"].int : -1
        guard code != 0 else { return }
        if code == 401 { throw CloudnError("123Pan login expired; sign in again on the \"Me\" tab", code: code) }
        let msg = json["message"].string
        throw CloudnError(msg.isEmpty ? "\(fallback) (\(code))" : msg, code: code)
    }
}

// MARK: - Save to My Drive

extension Pan123Resolver: ShareSaver {
    public var rootFolderId: String { "0" }

    public func listFolders(_ parentId: String) async throws -> [ShareFile] {
        guard let token = await credentials.cookie(for: .pan123)?.nilIfBlank else { throw SharePlatform.pan123.loginRequired }
        var all: [ShareFile] = []
        var next = "0"
        for page in 1...50 {
            let path = "/b/api/file/list/new"
            let url = apiBase + path + "?driveId=0&limit=100&next=\(next.urlQueryEncoded)&orderBy=file_name&orderDirection=asc" +
                "&parentFileId=\(parentId.urlQueryEncoded)&trashed=false&SearchData=&Page=\(page)&OnlyLookAbnormalFile=0" +
                "&event=homeListFile&operateType=1&inDirectSpace=false"
            let json = try await callJSON(.get(url, headers: authHeaders(path: path, token: token)))
            try Self.check(json, fallback: "Failed to get folders")
            let data = json["data"]
            all += data["InfoList"].array.map { Self.parseItem($0) }.filter(\.isDirectory)
            let cursor = data["Next"].string
            if cursor == "-1" || data["InfoList"].array.isEmpty { break }
            next = cursor.isEmpty ? "0" : cursor
        }
        return all
    }

    /// copy/save goes through the mshare subdomain: no signature, only Bearer + LoginUuid; the async task is polled via copy/save/get
    public func save(_ session: ShareSession, files: [ShareFile], to folderId: String) async throws {
        guard let token = await credentials.cookie(for: .pan123)?.nilIfBlank else { throw SharePlatform.pan123.loginRequired }
        let cached = await state.mshare[session.shareId]
        guard let mshare = cached ?? files.lazy.compactMap({ Self.mshareId(fromToken: $0.token) }).first else {
            throw CloudnError("Couldn't recognize the save identifier of the 123 share; resolve again and retry")
        }
        let base = "https://\(mshare).mshare.123pan.cn/b/api/restful/goapi/v1/file/copy/save"
        let headers: [(String, String)] = [("Authorization", "Bearer \(token)"), ("LoginUuid", loginUUID), ("platform", "web"),
                                           ("User-Agent", Self.dartUA)]
        let parent = Int64(folderId) ?? 0
        for start in stride(from: 0, to: files.count, by: 100) {
            let batch = files[start..<min(start + 100, files.count)]
            let body: [String: Any] = ["fileList": batch.map { Self.copySaveEntry($0, parent: parent) }, "shareKey": session.shareId,
                                       "sharePwd": session.stoken, "currentLevel": 1, "superAdmin": NSNull()]
            let json = try await callJSON(.postJSON(base, body, headers: headers))
            try Self.check(json, fallback: "Save failed")
            let taskId = json["data"]["taskID"].string
            guard !taskId.isEmpty else { throw CloudnError("123Pan returned no save task") }
            try await waitCopySave(base + "/get?taskID=\(taskId.urlQueryEncoded)", headers: headers)
        }
    }

    private func waitCopySave(_ url: String, headers: [(String, String)]) async throws {
        for _ in 0..<30 {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            guard let json = try? await callJSON(.get(url, headers: headers)) else { continue }
            if json["code"].int != 0 {
                let msg = json["message"].string
                if !msg.isEmpty { throw CloudnError("Save failed: \(msg)") }
                continue
            }
            let data = json["data"]
            let state = data["state"].string.lowercased()
            let status = data["status"].int
            if data["finished"].bool || status == 2 || status == 3 || state == "success" || state == "done" || state == "2" ||
                data.has("fileId") || data.has("FileId") || data.has("newFileId") {
                return
            }
        }
        throw CloudnError("The save is still in progress; check 123Pan later")
    }
}

// MARK: - My Drive management

extension Pan123Resolver: DriveManager {
    public var driveRootId: String { "0" }

    /// Personal drive list: GET /b/api/file/list/new, paged by the Next cursor ("-1" is the last page)
    public func listDrive(_ folderId: String) async throws -> [ShareFile] {
        let token = try await driveToken()
        let parent = folderId.nilIfBlank ?? "0"
        var all: [ShareFile] = []
        var seen = Set<String>()
        var next = "0"
        for _ in 0..<200 {
            let path = "/b/api/file/list/new"
            let url = apiBase + path + "?driveId=0&limit=100&next=\(next.urlQueryEncoded)&orderBy=update_time&orderDirection=desc" +
                "&parentFileId=\(parent.urlQueryEncoded)&trashed=false&SearchData=&Page=1&OnlyLookAbnormalFile=0" +
                "&event=homeListFile&operateType=1&inDirectSpace=false"
            let json = try await callJSON(.get(url, headers: authHeaders(path: path, token: token)))
            try Self.check(json, fallback: "Failed to get the file list")
            let data = json["data"]
            // When a broken cursor returns the same page again, dedupe by fid and stop when there are no new entries
            let page = data["InfoList"].array.map { Self.parseItem($0) }.filter { seen.insert($0.fid).inserted }
            all += page
            let cursor = data["Next"].string
            if cursor == "-1" || page.isEmpty { break }
            next = cursor
        }
        return all
    }

    /// Personal drive direct link: POST /api/file/download_info (note: no /b/), unwrap download-v2 and follow redirect_url
    public func driveDownloadLink(_ file: ShareFile) async throws -> DownloadLink {
        let token = try await driveToken()
        let path = "/api/file/download_info"
        let json = try await callJSON(.postJSON(apiBase + path, Self.driveDownloadBody(file), headers: jsonAuthHeaders(path: path, token: token)))
        try Self.check(json, fallback: "Failed to get the download link")
        let raw = json["data"].string("DownloadUrl", "DownloadURL")
        guard !raw.isEmpty else { throw CloudnError("123Pan returned no download link") }
        let real = await followRedirectURL(Self.decodeDownloadURL(raw) ?? raw)
        return DownloadLink(fileName: file.name, url: real, size: file.size, headers: ["User-Agent": Self.webUA, "Referer": Self.referer])
    }

    /// 123 has no separate create-folder endpoint: the upload pre-create /b/api/file/upload_request with type=1
    public func createFolder(_ name: String, in parentId: String) async throws {
        try await drivePost("/b/api/file/upload_request", Self.createFolderBody(name: name, parentId: parentId), fallback: "Failed to create the folder")
    }

    public func rename(_ file: ShareFile, to name: String) async throws {
        try await drivePost("/b/api/file/rename", Self.renameBody(fileId: file.fid, name: name), fallback: "Rename failed")
    }

    public func move(_ files: [ShareFile], to folderId: String) async throws {
        guard !files.isEmpty else { return }
        try await drivePost("/b/api/file/mod_pid", Self.moveBody(fileIds: files.map(\.fid), to: folderId), fallback: "Move failed")
    }

    /// Delete = move to the recycle bin
    public func delete(_ files: [ShareFile]) async throws {
        guard !files.isEmpty else { return }
        try await drivePost("/b/api/file/trash", Self.trashBody(files), fallback: "Delete failed")
    }

    /// Random 4-character access code; expiry is the absolute end time
    public func createShare(_ files: [ShareFile], expiry: ShareExpiry) async throws -> DriveShareLink {
        guard !files.isEmpty else { throw CloudnError("Select files to share") }
        try expiry.require(in: shareExpiryOptions)
        let token = try await driveToken()
        let pwd = String((0..<4).map { _ in "abcdefghijkmnpqrstuvwxyz23456789".randomElement()! })
        let name = files.count == 1 ? files[0].name : "Share of \(files.count) files"
        let path = "/b/api/share/create"
        let body = Self.shareCreateBody(fileIds: files.map(\.fid), name: name, pwd: pwd, expiration: Self.shareExpiration(expiry))
        let json = try await callJSON(.postJSON(apiBase + path, body, headers: jsonAuthHeaders(path: path, token: token)))
        try Self.check(json, fallback: "Failed to create the share")
        guard let url = Self.shareURL(from: json["data"]) else { throw CloudnError("Failed to create the share: no ShareKey returned") }
        return DriveShareLink(url: url, pwd: pwd)
    }

    /// GET /b/api/user/info: SpaceUsed / SpacePermanent + SpaceTemp
    public func quota() async -> DriveQuota? {
        guard let token = await credentials.cookie(for: .pan123)?.nilIfBlank else { return nil }
        let path = "/b/api/user/info"
        guard let json = try? await callJSON(.get(apiBase + path, headers: authHeaders(path: path, token: token))),
              json["code"].int == 0 else { return nil }
        return Self.parseQuota(json["data"])
    }

    // MARK: Internal

    func driveToken() async throws -> String {
        guard let token = await credentials.cookie(for: .pan123)?.nilIfBlank else { throw SharePlatform.pan123.loginRequired }
        return token
    }

    func jsonAuthHeaders(path: String, token: String) -> [(String, String)] {
        authHeaders(path: path, token: token) + [("Content-Type", "application/json;charset=UTF-8")]
    }

    /// The signature path must match the request path exactly
    private func drivePost(_ path: String, _ body: [String: Any], fallback: String) async throws {
        let token = try await driveToken()
        let json = try await callJSON(.postJSON(apiBase + path, body, headers: jsonAuthHeaders(path: path, token: token)))
        try Self.check(json, fallback: fallback)
    }

    static func driveDownloadBody(_ file: ShareFile) -> [String: Any] {
        let parts = file.token.components(separatedBy: "|")
        return ["driveId": 0, "etag": parts.count > 1 ? parts[1] : "", "fileId": Int64(file.fid) ?? 0,
                "s3keyFlag": parts.first ?? "", "type": 0, "fileName": file.name, "size": file.size]
    }

    static func createFolderBody(name: String, parentId: String) -> [String: Any] {
        ["driveId": 0, "parentFileId": Int64(parentId) ?? 0, "fileName": name, "size": 0, "type": 1, "etag": "",
         "duplicate": 1, "NotReuse": true, "RequestSource": NSNull()]
    }

    static func renameBody(fileId: String, name: String) -> [String: Any] {
        ["driveId": 0, "fileId": Int64(fileId) ?? 0, "fileName": name, "duplicate": 1, "event": "fileRename",
         "operatePlace": "right", "RequestSource": NSNull()]
    }

    static func moveBody(fileIds: [String], to folderId: String) -> [String: Any] {
        ["fileIdList": fileIds.map { ["FileId": Int64($0) ?? 0] as [String: Any] }, "parentFileId": Int64(folderId) ?? 0,
         "event": "fileMove", "operatePlace": 1, "RequestSource": NSNull()]
    }

    static func trashBody(_ files: [ShareFile]) -> [String: Any] {
        let list: [[String: Any]] = files.map { f in
            let parts = f.token.components(separatedBy: "|")
            return ["FileId": Int64(f.fid) ?? 0, "FileName": f.name, "Type": f.isDirectory ? 1 : 0, "Size": f.size,
                    "S3KeyFlag": parts.first ?? "", "Etag": parts.count > 1 ? parts[1] : ""]
        }
        return ["driveId": 0, "fileTrashInfoList": list, "operation": true, "event": "intoRecycle", "operatePlace": 1, "safeBox": false]
    }

    static let foreverExpiration = "2099-12-12T08:00:00+08:00"

    /// Never-expiring uses the 2099 sentinel; otherwise now + days, with the local time zone offset (yyyy-MM-dd'T'HH:mm:ss+08:00)
    static func shareExpiration(_ expiry: ShareExpiry, now: Date = Date(), timeZone: TimeZone = .current) -> String {
        guard !expiry.isForever else { return foreverExpiration }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ssxxx"
        return f.string(from: now.addingTimeInterval(TimeInterval(expiry.days) * 86_400))
    }

    /// Never-expiring shares have a fixed expiry of 2099-12-12T08:00:00+08:00; fileIdList is a scalar for one file and an array for several
    static func shareCreateBody(fileIds: [String], name: String, pwd: String,
                                expiration: String = foreverExpiration) -> [String: Any] {
        let ids = fileIds.map { Int64($0) ?? 0 }
        var body: [String: Any] = [
            "driveId": 0, "expiration": expiration, "shareName": name, "event": "shareCreate", "fileNum": ids.count,
            "shareModality": 4, "trafficLimitSwitch": 1, "trafficLimit": 0, "trafficSwitch": 1, "fillPwdSwitch": 0
        ]
        if ids.count == 1 { body["fileIdList"] = ids[0] } else { body["fileIdList"] = ids }
        if !pwd.isEmpty { body["sharePwd"] = pwd }
        return body
    }

    /// shareLinkList.list[0] → shareLinkList.standBy → https://www.123pan.com/s/<ShareKey>
    static func shareURL(from data: JSON) -> String? {
        let key = data["ShareKey"].string
        guard !key.isEmpty else { return nil }
        let links = data["shareLinkList"]
        return links["list"][0].string.nilIfBlank ?? links["standBy"].string.nilIfBlank ?? "https://www.123pan.com/s/\(key)"
    }

    static func parseQuota(_ data: JSON) -> DriveQuota? {
        guard data.isObject else { return nil }
        return DriveQuota(used: data["SpaceUsed"].int64, total: data["SpacePermanent"].int64 + data["SpaceTemp"].int64)
    }
}

// MARK: - Upload to My Drive (based on OpenList drivers/123, AGPL-3.0)

extension Pan123Resolver: DriveUploader {
    static let uploadPartSize: Int64 = 16 << 20

    /// upload_request (instant upload check) → request presigned URLs → PUT per chunk → upload_complete
    public func upload(_ file: URL, name: String, to folderId: String, progress: UploadProgress) async throws {
        let token = try await driveToken()
        let size = FileChunks.size(of: file)
        var md5 = MD5Hasher()
        try FileChunks.scan(file, progress: progress.hashing(total: size)) { _, d in md5.update(d) }
        let etag = Crypto.hex(md5.finalize())

        let request = try await uploadCall("/b/api/file/upload_request",
                                           Self.uploadRequestBody(name: name, size: size, etag: etag, parentId: folderId), token: token)
        let data = request["data"]
        // Instant upload: the server already has the same file
        if data["Reuse"].bool || data["Key"].string.isEmpty { progress(.finishing, 1); return }
        let session = Self.UploadTicket(storageNode: data["StorageNode"].string, bucket: data["Bucket"].string, key: data["Key"].string,
                                         uploadId: data["UploadId"].string, fileId: data["FileId"].int64)
        let parts = UploadUtil.parts(size: size, partSize: Self.uploadPartSize)
        let count = max(1, parts.count)
        var urls: [Int: String] = [:]
        var sent: Int64 = 0
        for n in 1...count {
            let part = parts.isEmpty ? (offset: Int64(0), length: Int64(0)) : parts[n - 1]
            var attempt = 0
            while true {
                // Presigned URLs are requested in batches of 10; on failure (mostly expired URLs, 403), request the batch containing this chunk again
                if urls[n] == nil {
                    urls.merge(try await presignedURLs(session, from: n, to: min(n + 10, count + 1), single: count == 1, token: token)) { $1 }
                }
                guard let url = urls[n] else { throw CloudnError("123Pan returned no upload URL for chunk \(n)") }
                let base = sent
                let r = try await client.upload(HTTPRequest(url: url, method: "PUT", headers: [("Content-Type", "application/octet-stream")]),
                                                body: .file(file, offset: part.offset, length: part.length)) { done in
                    progress(.uploading, size > 0 ? Double(base + done) / Double(size) : 1)
                }
                if r.isSuccess { break }
                attempt += 1
                guard attempt < 3 else { throw CloudnError("123Pan chunk upload failed (HTTP \(r.status))") }
                urls[n] = nil
            }
            sent += part.length
        }
        try await completeUpload(session, size: size, multipart: count > 1, token: token, progress: progress)
    }

    struct UploadTicket {
        let storageNode: String
        let bucket: String
        let key: String
        let uploadId: String
        let fileId: Int64
    }

    private func uploadCall(_ path: String, _ body: [String: Any], token: String) async throws -> JSON {
        let json = try await callJSON(.postJSON(apiBase + path, body, headers: jsonAuthHeaders(path: path, token: token)))
        try Self.check(json, fallback: "Upload failed")
        return json
    }

    /// Presigned URLs for chunks [from, to) (chunk numbers start at 1); a single chunk uses the single-object API
    private func presignedURLs(_ s: UploadTicket, from: Int, to: Int, single: Bool, token: String) async throws -> [Int: String] {
        let path = single ? "/b/api/file/s3_upload_object/auth" : "/b/api/file/s3_repare_upload_parts_batch"
        let body: [String: Any] = ["StorageNode": s.storageNode, "bucket": s.bucket, "key": s.key, "uploadId": s.uploadId,
                                   "partNumberStart": from, "partNumberEnd": single ? 2 : to]
        let json = try await uploadCall(path, body, token: token)
        return Self.parsePresigned(json["data"]["presignedUrls"])
    }

    private func completeUpload(_ s: UploadTicket, size: Int64, multipart: Bool, token: String, progress: UploadProgress) async throws {
        progress(.finishing, 0)
        let body: [String: Any] = ["StorageNode": s.storageNode, "bucket": s.bucket, "fileId": s.fileId, "fileSize": size,
                                   "isMultipart": multipart, "key": s.key, "uploadId": s.uploadId]
        _ = try await uploadCall("/b/api/file/upload_complete/v2", body, token: token)
        progress(.finishing, 1)
    }

    /// duplicate 1 = keep both when the name exists (auto-rename)
    static func uploadRequestBody(name: String, size: Int64, etag: String, parentId: String) -> [String: Any] {
        ["driveId": 0, "duplicate": 1, "etag": etag, "fileName": name, "parentFileId": Int64(parentId) ?? 0, "size": size, "type": 0,
         "NotReuse": false, "RequestSource": NSNull()]
    }

    /// presignedUrls: {"1": "https://…", "2": …}
    static func parsePresigned(_ json: JSON) -> [Int: String] {
        var out: [Int: String] = [:]
        for k in json.keys { if let n = Int(k), !json[k].string.isEmpty { out[n] = json[k].string } }
        return out
    }
}
