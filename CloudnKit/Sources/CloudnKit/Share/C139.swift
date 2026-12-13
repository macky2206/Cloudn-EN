// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// 139 Cloud (China Mobile Cloud) share parsing: getOutLinkInfoV6 lists anonymously → login state + dlFromOutLinkV3 for direct links.
// Share API requests / responses are base64(IV ‖ AES-CBC(plaintext)); fetching links also needs mcloud-sign computed over the plaintext body.
// Protocol details based on YunX's (AGPL-3.0) C139Api / C139Constants.
// My Drive management based on YunX's (AGPL-3.0) C139Api / C139CloudViewModel: personal-kd-njs's plaintext /hcy/* APIs + mcloud-sign.
import Foundation

public final class C139Resolver: ShareResolver, @unchecked Sendable {
    public var platform: SharePlatform { .c139 }
    public var supportsGuestDownload: Bool { false }

    public static let loginURL = "https://yun.139.com/m/#/login"
    public static let loginUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"
    /// Login cookies are spread over these two domains: fast login's Os_SSo_Sid / RMKEY on mail.10086.cn, authorization on yun.139.com
    public static let cookieDomains = ["mail.10086.cn", "yun.139.com", "139.com"]
    static let shareUA = "Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/150.0.0.0 Mobile Safari/537.36"
    static let aesKey = Array("PVGDwmcvfs1uV3d1".utf8)

    private let credentials: CredentialStore
    private let client: HTTPClient
    private let shareBase: String
    private let personalBase: String

    public init(credentials: CredentialStore, client: HTTPClient = .shared, shareBase: String = "https://share-kd-njs.yun.139.com",
                personalBase: String = "https://personal-kd-njs.yun.139.com") {
        self.credentials = credentials
        self.client = client
        self.shareBase = shareBase
        self.personalBase = personalBase
    }

    private func url(_ name: String) -> String { "\(shareBase)/yun-share/richlifeApp/devapp/IOutLink/\(name)" }

    // MARK: ShareResolver

    public func openSession(_ share: ParsedShare, pwd: String?) async throws -> ShareSession {
        // getOutLinkGeneral returns the access code in plaintext (the official web fills it in automatically too), and the title along with it
        let general = try? await post(url("getOutLinkGeneral"), .object([("getOutLinkGeneralReq", .object([
            ("linkID", .string(share.shareId)), ("isPasswd", .int(1)), ("account", .string(""))
        ]))]))
        let info = general.flatMap { Self.ok($0) ? $0["data"]["getOutLinkGeneralResp"]["outLinkGeneral"][0] : nil }
        let passwd = pwd?.nilIfBlank ?? share.pwd ?? info?["passwd"].string ?? ""
        let session = ShareSession(platform: .c139, shareId: share.shareId, stoken: passwd,
                                   title: info?["lkName"].string.nilIfBlank ?? "139 Cloud share", rootId: "root")
        // List one page of the root first: a wrong access code (9188) surfaces here
        _ = try await listPage(session, dirId: "root", begin: 1, end: 50)
        return session
    }

    public func list(_ session: ShareSession, dirId: String) async throws -> [ShareFile] {
        let dir = dirId.isEmpty || dirId == "0" ? "root" : dirId
        var all: [ShareFile] = []
        var begin = 1
        while begin <= 20_000 {
            let batch = try await listPage(session, dirId: dir, begin: begin, end: begin + 199)
            all += batch
            if batch.count < 200 { break }
            begin += 200
        }
        return all
    }

    public func downloadLink(_ session: ShareSession, file: ShareFile) async throws -> DownloadLink {
        guard let cookie = await credentials.cookie(for: .c139), Self.isValidCookie(cookie),
              let account = Self.account(in: cookie) else {
            throw CloudnError("139 Cloud requires signing in to download; sign in to 139 Cloud on the \"Me\" tab")
        }
        let body = OrderedJSON.object([("dlFromOutLinkReqV3", .object([
            ("account", .string(account)), ("linkID", .string(session.shareId)),
            ("coIDLst", .object([("item", .array([.string(file.fid)]))])),
            ("commonAccountInfo", .object([("account", .string(account)), ("accountType", .int(1))]))
        ]))])
        let json = try await post(url("dlFromOutLinkV3"), body, authorization: Self.authorization(in: cookie), signed: true)
        guard Self.ok(json) else { throw CloudnError(Self.message(json, fallback: "Failed to get the download link")) }
        let link = json["data"]["redrUrl"].string
        guard !link.isEmpty else { throw CloudnError("139 Cloud returned no download link") }
        return DownloadLink(fileName: file.name, url: link, size: file.size, headers: ["User-Agent": Self.shareUA])
    }

    // MARK: Listing

    private func listPage(_ session: ShareSession, dirId: String, begin: Int, end: Int) async throws -> [ShareFile] {
        // The list endpoint must be anonymous: empty account, no auth header; missing any field gives 9530
        let body = OrderedJSON.object([("getOutLinkInfoReq", .object([
            ("account", .string("")), ("linkID", .string(session.shareId)), ("passwd", .string(session.stoken)),
            ("caSrt", .int(1)), ("coSrt", .int(1)), ("srtDr", .int(0)), ("bNum", .int(Int64(begin))),
            ("pCaID", .string(dirId)), ("eNum", .int(Int64(end)))
        ]))])
        let json = try await post(url("getOutLinkInfoV6"), body)
        guard Self.ok(json) else {
            if json["resultCode"].string == "9188" { throw CloudnError("Wrong access code; check it and resolve again", code: 9188) }
            throw CloudnError(Self.message(json, fallback: "Failed to get the file list"))
        }
        return Self.parseList(json["data"], parent: dirId)
    }

    /// Subfolders are in caLst, files in coLst (co with coType == 2 are also folders)
    static func parseList(_ data: JSON, parent: String) -> [ShareFile] {
        let folders = data["caLst"].array.map { item in
            ShareFile(fid: item["caID"].string, name: item["caName"].string, size: 0, isDirectory: true, parentId: parent,
                      modified: item.string("udTime", "ctTime"))
        }
        let files = data["coLst"].array.map { item in
            ShareFile(fid: item["coID"].string, name: item["coName"].string, size: item["coSize"].int64,
                      isDirectory: item.has("isdir") ? item["isdir"].bool : item["coType"].int == 2, parentId: parent,
                      modified: item.string("udTime", "ctTime"))
        }
        return folders + files
    }

    static func ok(_ json: JSON) -> Bool {
        let code = json["resultCode"].string
        if !code.isEmpty && code != "0" { return false }
        return !json.has("success") || json["success"].bool
    }

    static func message(_ json: JSON, fallback: String) -> String {
        json["desc"].string.nilIfBlank ?? "\(fallback) (\(json["resultCode"].string))"
    }

    // MARK: Requests (AES-CBC wrapping + mcloud-sign)

    private func post(_ url: String, _ body: OrderedJSON, authorization: String? = nil, signed: Bool = false) async throws -> JSON {
        let plain = body.text
        var headers: [(String, String)] = [
            // The gateway's decryption switch; without it the business layer gets no plaintext (9530)
            ("hcy-cool-flag", "1"),
            ("x-deviceinfo", "||3|12.27.0|||||chrome 150.0.0.0|360X444|zh-cn|||"),
            ("x-huawei-channelsrc", "10245500"), ("x-mm-source", "0002"),
            ("Content-Type", "application/json;charset=UTF-8"), ("User-Agent", Self.shareUA),
            ("Origin", "https://yun.139.com"), ("Referer", "https://yun.139.com/"), ("Accept", "application/json, text/plain, */*")
        ]
        if let authorization, !authorization.isEmpty { headers.append(("Authorization", authorization)) }
        if signed { headers.append(("mcloud-sign", Self.signHeader(plain))) }
        let r = try await client.send(HTTPRequest(url: url, method: "POST", headers: headers, body: Data(Self.encrypt(plain).utf8)))
        // Responses should be encrypted base64; fallback when the gateway passes plaintext through
        if let decrypted = Self.decrypt(r.text), let json = JSON(text: decrypted), json.isObject { return json }
        guard let json = r.json, json.isObject else { throw CloudnError("Failed to parse the 139 Cloud response (HTTP \(r.status))") }
        return json
    }

    static func encrypt(_ plain: String, iv: [UInt8] = (0..<16).map { _ in UInt8.random(in: 0...255) }) -> String {
        let cipher = AES(key: aesKey)!.encrypt(Array(plain.utf8), mode: .cbc(iv: iv))
        return Data(iv + cipher).base64EncodedString()
    }

    static func decrypt(_ text: String) -> String? {
        guard let raw = Crypto.base64Decode(text.trimmed), raw.count > 16 else { return nil }
        let bytes = [UInt8](raw)
        guard var plain = AES(key: aesKey)!.decrypt(Array(bytes[16...]), mode: .cbc(iv: Array(bytes[0..<16]))) else { return nil }
        if plain.count > 2, plain[0] == 0x1f, plain[1] == 0x8b {
            guard let unzipped = Gzip.decompress(plain) else { return nil }
            plain = unzipped
        }
        return String(decoding: plain, as: UTF8.self)
    }

    /// mcloud-sign = "<yyyy-MM-dd HH:mm:ss>,<16 random characters>,<sign>"
    static func signHeader(_ body: String, date: Date = Date(),
                           rand: String = String((0..<16).map { _ in "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789".randomElement()! })) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let ts = formatter.string(from: date)
        return "\(ts),\(rand),\(sign(body, ts: ts, rand: rand))"
    }

    /// encodeURIComponent(body) sorted by character ascending → base64 → md5, joined with md5("ts:rand") and md5'd again, uppercased
    static func sign(_ body: String, ts: String, rand: String) -> String {
        var allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        // Matching Java URLEncoder, restore ! ' ( ) *: keep these characters, percent-encode the rest (including "~" and spaces)
        allowed.insert(charactersIn: "-_.!*'()")
        let encoded = body.addingPercentEncoding(withAllowedCharacters: allowed) ?? body
        let sorted = String(decoding: Array(encoded.utf8).sorted(), as: UTF8.self)
        let b64 = Data(sorted.utf8).base64EncodedString()
        return Crypto.md5Hex(Crypto.md5Hex(b64) + Crypto.md5Hex("\(ts):\(rand)")).uppercased()
    }

    // MARK: Login state

    /// Valid login state: the authorization the web gives directly, or fast login's Os_SSo_Sid + RMKEY
    public static func isValidCookie(_ cookie: String) -> Bool {
        if CookieUtil.value(of: "authorization", in: cookie)?.isEmpty == false { return true }
        return CookieUtil.value(of: "Os_SSo_Sid", in: cookie)?.isEmpty == false && CookieUtil.value(of: "RMKEY", in: cookie)?.isEmpty == false
    }

    static func authorization(in cookie: String) -> String? {
        CookieUtil.value(of: "authorization", in: cookie)?.removingPercentEncoding?.nilIfBlank
    }

    /// Full phone number: ORCHES-I-ACCOUNT-ENCRYPT (base64) → authorization (Basic base64(pc:account:token)) → Login_UserNumber
    static func account(in cookie: String) -> String? {
        if let v = CookieUtil.value(of: "ORCHES-I-ACCOUNT-ENCRYPT", in: cookie), let d = Crypto.base64Decode(v.removingPercentEncoding ?? v) {
            let s = String(decoding: d, as: UTF8.self).trimmed
            if !s.isEmpty { return s }
        }
        if let auth = authorization(in: cookie) {
            let b64 = auth.hasPrefix("Basic") ? String(auth.dropFirst(5)).trimmed : auth
            if let d = Crypto.base64Decode(b64) {
                let parts = String(decoding: d, as: UTF8.self).components(separatedBy: ":")
                if parts.count > 1, !parts[1].isEmpty { return parts[1] }
            }
        }
        return CookieUtil.value(of: "Login_UserNumber", in: cookie)?.nilIfBlank
    }

    /// For display on the account page (masked phone number preferred)
    public static func displayAccount(in cookie: String) -> String? {
        CookieUtil.value(of: "ORCHES-I-ACCOUNT-SIMPLIFY", in: cookie)?.removingPercentEncoding?.nilIfBlank ?? account(in: cookie)
    }
}

// MARK: - Save to My Drive

extension C139Resolver: ShareSaver {
    public var rootFolderId: String { "/" }

    /// Personal drive API (plaintext JSON): needs the authorization given by web login
    public func listFolders(_ parentId: String) async throws -> [ShareFile] {
        guard let cookie = await credentials.cookie(for: .c139), let authorization = Self.authorization(in: cookie) else {
            throw CloudnError("Sign in to 139 Cloud with web sign-in on the \"Me\" tab first (authorization required)")
        }
        var all: [ShareFile] = []
        var cursor: OrderedJSON = .null
        for _ in 0..<50 {
            let body = Self.folderListBody(parentId: parentId, cursor: cursor)
            let headers = Self.personalHeaders(authorization: authorization) + [("mcloud-sign", Self.signHeader(body.text))]
            let r = try await client.send(HTTPRequest(url: personalBase + "/hcy/file/list", method: "POST", headers: headers,
                                                      body: Data(body.text.utf8)))
            guard let json = r.json, json.isObject else { throw CloudnError("Failed to parse the 139 Cloud response (HTTP \(r.status))") }
            let code = json["code"].string
            guard (!json.has("success") || json["success"].bool) && (code == "0000" || code == "0") else {
                throw CloudnError(json["message"].string.nilIfBlank ?? "Failed to get folders (\(code))")
            }
            all += json["data"]["items"].array.map {
                ShareFile(fid: $0["fileId"].string, name: $0["name"].string, size: 0, isDirectory: true, parentId: parentId,
                          modified: $0["updatedAt"].string)
            }
            let next = json["data"]["nextPageCursor"].string
            if next.isEmpty || next == "null" { break }
            cursor = .string(next)
        }
        return all
    }

    /// Save: create a batch task (with the share API's encryption wrapping) → poll task progress
    public func save(_ session: ShareSession, files: [ShareFile], to folderId: String) async throws {
        guard let cookie = await credentials.cookie(for: .c139), Self.isValidCookie(cookie), let account = Self.account(in: cookie) else {
            throw SharePlatform.c139.loginRequired
        }
        let authorization = Self.authorization(in: cookie)
        let task = Self.transferTaskBody(account: account, linkID: session.shareId, files: files, target: folderId)
        let created = try await post("\(shareBase)/yun-share/richlifeApp/devapp/IBatchOprTask/createOuterLinkBatchOprTask", task,
                                     authorization: authorization, signed: true)
        guard Self.ok(created) else { throw CloudnError(Self.message(created, fallback: "Failed to create the save task")) }
        let taskID = created["data"]["taskID"].string
        guard !taskID.isEmpty else { throw CloudnError("139 Cloud returned no save task") }
        let query = OrderedJSON.object([("queryBatchOprTaskDetailReq", .object([
            ("taskID", .string(taskID)), ("msisdn", .string(account)),
            ("commonAccountInfo", .object([("account", .string(account)), ("accountType", .int(1))]))
        ]))])
        for _ in 0..<40 {
            try await Task.sleep(nanoseconds: 800_000_000)
            guard let json = try? await post("\(shareBase)/yun-share/richlifeApp/devapp/IBatchOprTask/queryBatchOprTaskDetail", query,
                                             authorization: authorization, signed: true) else { continue }
            guard Self.ok(json) else { throw CloudnError(Self.message(json, fallback: "Failed to query the save result")) }
            let progress = json["data"]["batchOprTask"]
            if progress["progress"].int >= 100 && progress["taskStatus"].int == 2 { return }
        }
        throw CloudnError("The save is still in progress; check 139 Cloud later")
    }

    /// Files go in contentInfoList ("/<coID>"), folders in catalogInfoList; field order is part of the signature, so keep it as the official client has it
    static func transferTaskBody(account: String, linkID: String, files: [ShareFile], target: String) -> OrderedJSON {
        let contents = files.filter { !$0.isDirectory }.map { OrderedJSON.string("/" + $0.fid) }
        let catalogs = files.filter(\.isDirectory).map { OrderedJSON.string($0.fid) }
        return .object([
            ("createOuterLinkBatchOprTaskReq", .object([
                ("msisdn", .string(account)), ("ownerAccount", .string("")), ("taskType", .int(1)),
                ("taskInfo", .object([
                    ("contentInfoList", .array(contents)), ("catalogInfoList", .array(catalogs)), ("newCatalogID", .string(target)),
                    ("linkID", .string(linkID)), ("newCatalogName", .string("手机图片")), ("needPassword", .bool(true))
                ])),
                ("linkID", .string(linkID)), ("needPassword", .bool(true))
            ])),
            ("commonAccountInfo", .object([("account", .string(account)), ("accountType", .int(1))]))
        ])
    }

    static func folderListBody(parentId: String, cursor: OrderedJSON) -> OrderedJSON {
        .object([
            ("pageInfo", .object([("pageSize", .int(100)), ("pageCursor", cursor)])),
            ("orderBy", .string("updated_at")), ("orderDirection", .string("DESC")), ("parentFileId", .string(parentId)),
            ("imageThumbnailStyleList", .array([.string("Small"), .string("Large")])), ("type", .string("folder"))
        ])
    }

    /// Channel / context headers required by the personal drive gateway (missing any gives 04000005 auth failure; values captured from the official web)
    static func personalHeaders(authorization: String) -> [(String, String)] {
        let clientInfo = "||9|7.17.9|chrome|116.0.0.0|2cdaf7ada9e353c70eba99092e177991||windows 10||zh-CN|||"
        return [
            ("Authorization", authorization),
            ("x-yun-channel-source", "10000034"), ("x-yun-app-channel", "10000034"), ("x-huawei-channelSrc", "10000034"),
            ("mcloud-version", "7.17.9"), ("mcloud-client", "10701"), ("mcloud-channel", "1000101"), ("mcloud-route", "001"),
            ("x-yun-module-type", "100"), ("x-yun-api-version", "v1"), ("x-yun-svc-type", "1"), ("x-SvcType", "1"),
            ("caller", "web"), ("x-inner-ntwk", "2"), ("CMS-DEVICE", "default"), ("x-m4c-src", "10002"), ("x-m4c-caller", "PC"),
            ("X-Deviceinfo", clientInfo), ("x-yun-client-info", clientInfo + "dW5kZWZpbmVk||"), ("INNER-HCY-ROUTER-HTTPS", "1"),
            ("Content-Type", "application/json;charset=UTF-8"),
            ("User-Agent", "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"),
            ("Origin", "https://yun.139.com"), ("Referer", "https://yun.139.com/"), ("Accept", "application/json, text/plain, */*")
        ]
    }
}

// MARK: - My Drive management

extension C139Resolver: DriveManager {
    public var driveRootId: String { "/" }

    static let outLinkURL = "https://yun.139.com/orchestration/personalCloud-rebuild/outlink/v1.0/getOutLink"
    static let quotaURL = "https://user-njs.yun.139.com/user/disk/quota/detail"
    static let pcUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

    /// POST /hcy/file/list: null nextPageCursor is the last page; paging by updated_at may repeat boundary items, so dedupe by fid
    public func listDrive(_ folderId: String) async throws -> [ShareFile] {
        let authorization = try await driveAuth().authorization
        let parent = folderId.isEmpty || folderId == "0" ? "/" : folderId
        var all: [ShareFile] = []
        var seen = Set<String>()
        var cursor: OrderedJSON = .null
        var last = ""
        for _ in 0..<200 {
            let json = try await personalPost(personalBase + "/hcy/file/list", Self.driveListBody(parentId: parent, cursor: cursor),
                                              authorization: authorization, fallback: "Failed to get the file list")
            all += Self.parseDriveList(json["data"], parent: parent).filter { !$0.fid.isEmpty && seen.insert($0.fid).inserted }
            let next = json["data"]["nextPageCursor"].string
            if next.isEmpty || next == "null" || next == last { break }
            last = next
            cursor = .string(next)
        }
        return all
    }

    /// POST /hcy/file/getDownloadUrl: OBS presigned direct link (valid 900 seconds); the response has no file name, so use the list's
    public func driveDownloadLink(_ file: ShareFile) async throws -> DownloadLink {
        let authorization = try await driveAuth().authorization
        let json = try await personalPost(personalBase + "/hcy/file/getDownloadUrl", .object([("fileId", .string(file.fid))]),
                                          authorization: authorization, fallback: "Failed to get the download link")
        let link = json["data"]["url"].string
        guard !link.isEmpty else { throw CloudnError("139 Cloud returned no download link") }
        let size = file.size > 0 ? file.size : json["data"]["size"].int64
        return DownloadLink(fileName: file.name.nilIfBlank ?? json["data"]["name"].string, url: link, size: size,
                            headers: ["User-Agent": Self.pcUA, "Referer": "https://yun.139.com/"])
    }

    /// POST /hcy/file/create (type=folder; the server auto-renames duplicates)
    public func createFolder(_ name: String, in parentId: String) async throws {
        let authorization = try await driveAuth().authorization
        _ = try await personalPost(personalBase + "/hcy/file/create", Self.createFolderBody(name: name, parentId: parentId.nilIfBlank ?? "/"),
                                   authorization: authorization, fallback: "Failed to create the folder")
    }

    public func rename(_ file: ShareFile, to name: String) async throws {
        let authorization = try await driveAuth().authorization
        let body = OrderedJSON.object([("fileId", .string(file.fid)), ("name", .string(name)), ("description", .string(""))])
        _ = try await personalPost(personalBase + "/hcy/file/update", body, authorization: authorization, fallback: "Rename failed")
    }

    /// POST /hcy/file/batchMove → poll the async task
    public func move(_ files: [ShareFile], to folderId: String) async throws {
        guard !files.isEmpty else { return }
        let authorization = try await driveAuth().authorization
        let body = OrderedJSON.object([("fileIds", .array(files.map { OrderedJSON.string($0.fid) })), ("toParentFileId", .string(folderId.nilIfBlank ?? "/"))])
        let json = try await personalPost(personalBase + "/hcy/file/batchMove", body, authorization: authorization, fallback: "Move failed")
        try await waitTask(json["data"]["taskId"].string, authorization: authorization)
    }

    /// POST /hcy/recyclebin/batchTrash (move to the recycle bin) → poll the async task
    public func delete(_ files: [ShareFile]) async throws {
        guard !files.isEmpty else { return }
        let authorization = try await driveAuth().authorization
        let body = OrderedJSON.object([("fileIds", .array(files.map { OrderedJSON.string($0.fid) }))])
        let json = try await personalPost(personalBase + "/hcy/recyclebin/batchTrash", body, authorization: authorization, fallback: "Delete failed")
        try await waitTask(json["data"]["taskId"].string, authorization: authorization)
    }

    /// orchestration getOutLink: needs Cookie + mcloud-skey; the access code is generated by the server
    public func createShare(_ files: [ShareFile], expiry: ShareExpiry) async throws -> DriveShareLink {
        guard !files.isEmpty else { throw CloudnError("Select files to share") }
        try expiry.require(in: shareExpiryOptions)
        let (cookie, authorization) = try await driveAuth()
        guard let account = Self.account(in: cookie) else { throw SharePlatform.c139.loginRequired }
        let name = files.count == 1 ? files[0].name : "Share of \(files.count) files"
        let body = Self.outLinkBody(account: account, files: files, name: name, days: expiry.isForever ? nil : expiry.days)
        let json = try await personalPost(Self.outLinkURL, body, authorization: authorization, cookie: cookie, skey: true, fallback: "Failed to create the share")
        guard let link = Self.parseOutLink(json["data"]) else { throw CloudnError("Failed to create the share: no link returned") }
        return link
    }

    /// user/disk/quota/detail: diskSize / quotaList[0].usedSize (in MB)
    public func quota() async -> DriveQuota? {
        guard let cookie = await credentials.cookie(for: .c139), let authorization = Self.authorization(in: cookie),
              let account = Self.account(in: cookie) else { return nil }
        let body = OrderedJSON.object([
            ("userDomainId", .string("")),
            ("commonAccountInfo", .object([("account", .string(account)), ("accountType", .int(1))]))
        ])
        guard let json = try? await personalPost(Self.quotaURL, body, authorization: authorization, cookie: cookie, skey: true,
                                                 fallback: "Failed to get storage details") else { return nil }
        return Self.parseQuota(json["data"])
    }

    // MARK: Internal

    private func driveAuth() async throws -> (cookie: String, authorization: String) {
        guard let cookie = await credentials.cookie(for: .c139), let authorization = Self.authorization(in: cookie) else {
            throw SharePlatform.c139.loginRequired
        }
        return (cookie, authorization)
    }

    /// Personal drive plaintext POST: channel headers + mcloud-sign (over the plaintext body); sharing / quota also send Cookie + mcloud-skey; success means success and code ∈ {"0000","0"}
    private func personalPost(_ url: String, _ body: OrderedJSON, authorization: String, cookie: String? = nil, skey: Bool = false,
                              fallback: String) async throws -> JSON {
        let plain = body.text
        var headers = Self.personalHeaders(authorization: authorization) + [
            ("mcloud-sign", Self.signHeader(plain)),
            ("Sec-Fetch-Site", "same-site"), ("Sec-Fetch-Mode", "cors"), ("Sec-Fetch-Dest", "empty")
        ]
        if let cookie, !cookie.isEmpty {
            headers.append(("Cookie", cookie))
            if skey, let value = CookieUtil.value(of: "skey", in: cookie)?.nilIfBlank { headers.append(("mcloud-skey", value)) }
        }
        let r = try await client.send(HTTPRequest(url: url, method: "POST", headers: headers, body: Data(plain.utf8)))
        guard let json = r.json, json.isObject else { throw CloudnError("Failed to parse the 139 Cloud response (HTTP \(r.status))") }
        try Self.checkPersonal(json, fallback: fallback)
        return json
    }

    /// POST /hcy/task/get: done when status == "Succeed" or progress >= 100; any non-0000 errCode in batchFileResults counts as failure
    private func waitTask(_ taskId: String, authorization: String) async throws {
        guard !taskId.isEmpty else { return }
        try await Task.sleep(nanoseconds: 500_000_000)
        for _ in 0..<30 {
            let json = try await personalPost(personalBase + "/hcy/task/get", .object([("taskId", .string(taskId))]),
                                              authorization: authorization, fallback: "Failed to query the task")
            if try Self.taskFinished(json["data"]) { return }
            try await Task.sleep(nanoseconds: 800_000_000)
        }
        throw CloudnError("139 Cloud task timed out; refresh later to check")
    }

    static func checkPersonal(_ json: JSON, fallback: String) throws {
        let code = json["code"].string
        if (!json.has("success") || json["success"].bool) && (code == "0000" || code == "0") { return }
        throw CloudnError(json["message"].string.nilIfBlank ?? "\(fallback) (\(code))")
    }

    /// Returns true when the task is done, false when not, throws on failure
    static func taskFinished(_ data: JSON) throws -> Bool {
        let info = data["taskInfo"]
        if info["status"].string == "Succeed" || info["progress"].int >= 100 { return true }
        if let failed = data["batchFileResults"].array.first(where: { !$0["errCode"].string.isEmpty && $0["errCode"].string != "0000" }) {
            throw CloudnError("139 Cloud task failed (\(failed["errCode"].string))")
        }
        return false
    }

    /// Same as folderListBody but without restricting type (files + folders); the first page's pageCursor must be a real JSON null
    static func driveListBody(parentId: String, cursor: OrderedJSON) -> OrderedJSON {
        .object([
            ("pageInfo", .object([("pageSize", .int(100)), ("pageCursor", cursor)])),
            ("orderBy", .string("updated_at")), ("orderDirection", .string("DESC")), ("parentFileId", .string(parentId)),
            ("imageThumbnailStyleList", .array([.string("Small"), .string("Large")]))
        ])
    }

    /// data.items[]: type == "folder" is a folder; token stores fileId (fetching links only needs fileId)
    static func parseDriveList(_ data: JSON, parent: String) -> [ShareFile] {
        data["items"].array.map {
            ShareFile(fid: $0["fileId"].string, name: $0["name"].string, size: $0["size"].int64, isDirectory: $0["type"].string == "folder",
                      parentId: parent, token: $0["fileId"].string, modified: $0["updatedAt"].string)
        }
    }

    static func createFolderBody(name: String, parentId: String) -> OrderedJSON {
        .object([("parentFileId", .string(parentId)), ("name", .string(name)), ("description", .string("")),
                 ("type", .string("folder")), ("fileRenameMode", .string("force_rename"))])
    }

    /// Files go in coIDLst, folders in caIDLst; period is in days, omitted = never expires (0 isn't never)
    static func outLinkBody(account: String, files: [ShareFile], name: String, days: Int? = nil) -> OrderedJSON {
        var fields: [(String, OrderedJSON)] = [
            ("subLinkType", .int(0)), ("encrypt", .int(1)),
            ("coIDLst", .array(files.filter { !$0.isDirectory }.map { OrderedJSON.string($0.fid) })),
            ("caIDLst", .array(files.filter(\.isDirectory).map { OrderedJSON.string($0.fid) })),
            ("pubType", .int(1)), ("dedicatedName", .string(name)), ("periodUnit", .int(1))
        ]
        if let days { fields.append(("period", .int(Int64(days)))) }
        fields += [
            ("viewerLst", .array([])),
            ("extInfo", .object([("isWatermark", .int(0)), ("shareChannel", .string("3001"))])),
            ("commonAccountInfo", .object([("account", .string(account)), ("accountType", .int(1))]))
        ]
        return .object([("getOutLinkReq", .object(fields))])
    }

    /// data.getOutLinkRes.getOutLinkResSet[0] → linkUrl / passwd
    static func parseOutLink(_ data: JSON) -> DriveShareLink? {
        let set = data["getOutLinkRes"]["getOutLinkResSet"][0]
        let url = set["linkUrl"].string
        return url.isEmpty ? nil : DriveShareLink(url: url, pwd: set["passwd"].string)
    }

    /// Used prefers quotaList[0].usedSize (personal cloud), otherwise diskSize - freeDiskSize
    static func parseQuota(_ data: JSON) -> DriveQuota? {
        guard data.isObject else { return nil }
        let mb: Int64 = 1024 * 1024
        let total = data["diskSize"].int64 * mb
        let first = data["quotaList"][0]
        let used = first.isObject ? first["usedSize"].int64 * mb : total - data["freeDiskSize"].int64 * mb
        return DriveQuota(used: used, total: total)
    }
}

// MARK: - Upload to My Drive (personal drive hcy API, based on OpenList drivers/139 personal_new, AGPL-3.0)

extension C139Resolver: DriveUploader {
    /// Single-file limit for the web client type is 50GB
    public var uploadSizeLimit: Int64? { 50 << 30 }

    static func uploadPartSize(for size: Int64) -> Int64 { size > 30 << 30 ? 512 << 20 : 100 << 20 }

    /// file/create (done immediately when the same content exists or instant upload applies) → PUT presigned URLs per chunk (at most 100 chunks per batch) → file/complete
    public func upload(_ file: URL, name: String, to folderId: String, progress: UploadProgress) async throws {
        let (cookie, authorization) = try await driveAuth()
        let size = FileChunks.size(of: file)
        var sha = SHA256Hasher()
        try FileChunks.scan(file, progress: progress.hashing(total: size)) { _, d in sha.update(d) }
        let hash = Crypto.hex(sha.finalize())
        let parts = UploadUtil.parts(size: size, partSize: Self.uploadPartSize(for: size))
        let infos = Self.partInfos(parts)

        let created = try await personalPost(personalBase + "/hcy/file/create",
                                             Self.uploadCreateBody(name: name, size: size, hash: hash, parentId: folderId,
                                                                   parts: Array(infos.prefix(100))),
                                             authorization: authorization, fallback: "Upload failed")
        let data = created["data"]
        var urls = Self.parseUploadURLs(data["partInfos"])
        if data["exist"].bool || data["rapidUpload"].bool || urls.isEmpty { progress(.finishing, 1); return }
        let fileId = data["fileId"].string, uploadId = data["uploadId"].string
        var sent: Int64 = 0
        for (i, part) in parts.enumerated() {
            let n = i + 1
            if urls[n] == nil {
                // More than 100 chunks: request URLs for later batches separately
                let batch = Array(infos[i..<min(i + 100, infos.count)])
                let more = try await personalPost(personalBase + "/hcy/file/getUploadUrl",
                                                  Self.uploadURLBody(fileId: fileId, uploadId: uploadId, parts: batch,
                                                                     account: Self.account(in: cookie) ?? ""),
                                                  authorization: authorization, fallback: "Failed to get upload URLs")
                urls.merge(Self.parseUploadURLs(more["data"]["partInfos"])) { $1 }
            }
            guard let url = urls[n] else { throw CloudnError("139 Cloud returned no upload URL for chunk \(n)") }
            let base = sent
            var attempt = 0
            while true {
                let r = try await client.upload(HTTPRequest(url: url, method: "PUT",
                                                            headers: [("Content-Type", "application/octet-stream"),
                                                                      ("Origin", "https://yun.139.com"), ("Referer", "https://yun.139.com/")]),
                                                body: .file(file, offset: part.offset, length: part.length)) { done in
                    progress(.uploading, Double(base + done) / Double(max(1, size)))
                }
                if r.isSuccess { break }
                attempt += 1
                guard attempt < 3 else { throw CloudnError("139 Cloud chunk upload failed (HTTP \(r.status))") }
            }
            sent += part.length
        }
        progress(.finishing, 0)
        _ = try await personalPost(personalBase + "/hcy/file/complete",
                                   .object([("contentHash", .string(hash)), ("contentHashAlgorithm", .string("SHA256")),
                                            ("fileId", .string(fileId)), ("uploadId", .string(uploadId))]),
                                   authorization: authorization, fallback: "Upload completion confirmation failed")
        progress(.finishing, 1)
    }

    static func partInfos(_ parts: [(offset: Int64, length: Int64)]) -> [OrderedJSON] {
        parts.enumerated().map { i, p in
            .object([("partNumber", .int(Int64(i + 1))), ("partSize", .int(p.length)),
                     ("parallelHashCtx", .object([("partOffset", .int(p.offset))]))])
        }
    }

    static func uploadCreateBody(name: String, size: Int64, hash: String, parentId: String, parts: [OrderedJSON]) -> OrderedJSON {
        .object([("contentHash", .string(hash)), ("contentHashAlgorithm", .string("SHA256")),
                 ("contentType", .string("application/octet-stream")), ("parallelUpload", .bool(false)),
                 ("partInfos", .array(parts)), ("size", .int(size)), ("parentFileId", .string(parentId.nilIfBlank ?? "/")),
                 ("name", .string(name)), ("type", .string("file")), ("fileRenameMode", .string("auto_rename"))])
    }

    static func uploadURLBody(fileId: String, uploadId: String, parts: [OrderedJSON], account: String) -> OrderedJSON {
        .object([("fileId", .string(fileId)), ("uploadId", .string(uploadId)), ("partInfos", .array(parts)),
                 ("commonAccountInfo", .object([("account", .string(account)), ("accountType", .int(1))]))])
    }

    static func parseUploadURLs(_ json: JSON) -> [Int: String] {
        var out: [Int: String] = [:]
        for p in json.array where !p["uploadUrl"].string.isEmpty { out[p["partNumber"].int] = p["uploadUrl"].string }
        return out
    }
}
