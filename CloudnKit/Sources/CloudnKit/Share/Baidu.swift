// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Baidu Netdisk share parsing: share/verify for sekey → xpan/share listing → save to a temp folder → locatedownload for a plaintext direct link → delete the saved copy.
// Protocol details based on YunX's (AGPL-3.0) BaiduApi / BaiduResolveRepository.
// My Drive management based on YunX's (AGPL-3.0) BaiduApi drive APIs and BaiduCloudViewModel.
import Foundation

public final class BaiduResolver: ShareResolver, @unchecked Sendable {
    public var platform: SharePlatform { .baidu }
    public var supportsGuestDownload: Bool { false }

    public static let loginURL = "https://pan.baidu.com/"
    /// Mobile login page (designed for phone keyboards and screens, no desktop page scaling needed); also writes BDUSS on .baidu.com after signing in
    public static let mobileLoginURL = "https://wappass.baidu.com/passport/?login&tpl=netdisk&u=https%3A%2F%2Fpan.baidu.com%2Fwap%2Fhome"
    public static let mobileUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"
    public static let webUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
    static let netdiskUA = "netdisk;12.24.6;piano;android-android;16;JSbridge4.4.0;jointBridge;1.1.0"
    static let appId = "250528"
    static let tempDirName = "Cloudn temp saves"

    private let credentials: CredentialStore
    let client: HTTPClient
    private let state = State()

    /// surl → (share_id, uk), required for saving, returned by the list API
    private actor State {
        var shareInfo: [String: (shareId: String, uk: String)] = [:]
        var bdstoken: [String: String] = [:]
        func setInfo(_ surl: String, _ shareId: String, _ uk: String) { shareInfo[surl] = (shareId, uk) }
        func setToken(_ cookie: String, _ v: String) { bdstoken[cookie] = v }
    }

    public init(credentials: CredentialStore, client: HTTPClient = .shared) {
        self.credentials = credentials
        self.client = client
    }

    func loginCookie() async -> String? {
        guard let c = await credentials.cookie(for: .baidu), Self.isValidCookie(c) else { return nil }
        return c
    }

    public static func isValidCookie(_ cookie: String) -> Bool { CookieUtil.value(of: "BDUSS", in: cookie)?.isEmpty == false }

    // MARK: ShareResolver

    public func openSession(_ share: ParsedShare, pwd: String?) async throws -> ShareSession {
        let cookie = await loginCookie() ?? ""
        let effective = pwd?.nilIfBlank ?? share.pwd ?? ""
        // Public shares skip verify; with an empty sekey the listing works directly
        var sekey = ""
        if !effective.isEmpty { sekey = try await verify(share.shareId, pwd: effective, cookie: cookie) }
        var session = ShareSession(platform: .baidu, shareId: share.shareId, stoken: sekey, title: "Baidu Netdisk share", rootId: "/")
        let page = try await listPage(session, dir: "/", page: 1, cookie: cookie)
        let title = page.title.substringAfterLast("/").trimmed
        if !title.isEmpty {
            session = ShareSession(platform: .baidu, shareId: share.shareId, stoken: sekey, title: title, rootId: "/")
        }
        return session
    }

    public func list(_ session: ShareSession, dirId: String) async throws -> [ShareFile] {
        let cookie = await loginCookie() ?? ""
        var all: [ShareFile] = []
        var page = 1
        while page <= 100 {
            let result = try await listPage(session, dir: dirId.nilIfBlank ?? "/", page: page, cookie: cookie)
            all += result.files
            if result.files.count < 100 { break }
            page += 1
        }
        return all
    }

    /// Save to a temp folder → locatedownload for the appall plaintext direct link (signed, still valid after deleting the saved copy) → delete the saved copy right away
    public func downloadLink(_ session: ShareSession, file: ShareFile) async throws -> DownloadLink {
        guard let cookie = await loginCookie() else {
            throw CloudnError("Baidu Netdisk requires signing in to download; sign in to Baidu Netdisk on the \"Me\" tab")
        }
        let info = try await shareInfo(session, cookie: cookie)
        let bdstoken = try await self.bdstoken(cookie)
        let dir = await createTempDir(cookie: cookie, bdstoken: bdstoken)
        let saved: String
        do {
            guard let first = try await transfer(info: info, sekey: session.stoken, fsIds: [file.fid], toDir: dir, cookie: cookie, bdstoken: bdstoken).first else {
                throw CloudnError("Save failed: no new file returned")
            }
            saved = first
        } catch {
            if dir != "/" {
                await Task.detached { [self] in await delete(dir, cookie: cookie, bdstoken: bdstoken) }.value
            }
            throw error
        }
        let cleanupTarget = dir != "/" ? dir : saved
        let link: String
        do {
            link = try await locateDownload(saved, cookie: cookie)
        } catch {
            // The cloud temp file must still be deleted when the download is cancelled, so detach from the current task's cancellation
            await Task.detached { [self] in await delete(cleanupTarget, cookie: cookie, bdstoken: bdstoken) }.value
            throw error
        }
        await Task.detached { [self] in await delete(cleanupTarget, cookie: cookie, bdstoken: bdstoken) }.value
        return DownloadLink(fileName: file.name, url: link, size: file.size,
                            headers: ["User-Agent": Self.netdiskUA, "Cookie": cookie])
    }

    // MARK: Account

    public func fetchNickname(cookie: String) async -> String? {
        guard let result = await templateVariable(cookie, fields: #"["username"]"#) else { return nil }
        return result["username"].string.nilIfBlank ?? "Baidu Netdisk user"
    }

    // MARK: Sharing

    private func verify(_ surl: String, pwd: String, cookie: String) async throws -> String {
        let r = try await client.send(.postForm("https://pan.baidu.com/share/verify?surl=\(surl)", [("pwd", pwd), ("vcode_str", ""), ("vcode", "")],
                                                headers: [("Cookie", cookie), ("User-Agent", Self.webUA), ("Referer", "https://pan.baidu.com/s/1\(surl)")]))
        guard let json = r.json, json.isObject else { throw CloudnError("Failed to parse the response (HTTP \(r.status))") }
        if json["errno"].int == -12 || json["errno"].int == -9 { throw CloudnError("Wrong access code; check it and resolve again", code: json["errno"].int) }
        try Self.check(json, fallback: "Failed to verify the access code")
        // randsk is already URL-encoded and used directly as sekey / BDCLND
        let randsk = json["randsk"].string
        guard !randsk.isEmpty else { throw CloudnError("No share key returned") }
        return randsk
    }

    struct Page {
        let title: String
        let files: [ShareFile]
    }

    private func listPage(_ session: ShareSession, dir: String, page: Int, cookie: String) async throws -> Page {
        let surl = session.shareId
        let sekey = session.stoken
        let isRoot = dir == "/"
        // Subfolders need root=0 (with root=1 Baidu ignores dir), and must carry BDCLND (= randsk)
        var url = "https://pan.baidu.com/rest/2.0/xpan/share?method=list&shorturl=\(surl)&page=\(page)&num=100" +
            "&root=\(isRoot ? 1 : 0)&dir=\(dir.formEncoded)"
        if !sekey.isEmpty { url += "&sekey=\(sekey)" }
        let r = try await client.send(.get(url, headers: [("Cookie", Self.withBDCLND(cookie, sekey)), ("User-Agent", Self.webUA),
                                                          ("Referer", "https://pan.baidu.com/s/1\(surl)")]))
        guard let json = r.json, json.isObject else { throw CloudnError("Failed to parse the response (HTTP \(r.status))") }
        let errno = json["errno"].int
        if errno != 0 && sekey.isEmpty {
            throw CloudnError(errno == -6 ? "This share needs an access code, or signing in to Baidu Netdisk first" : "This share needs an access code", code: errno)
        }
        try Self.check(json, fallback: "Failed to get the share file list")
        await state.setInfo(surl, json["share_id"].string, json["uk"].string)
        let files = json["list"].array.map { item -> ShareFile in
            let isDir = item["isdir"].string == "1"
            let path = item["path"].string
            // Folders navigate by path, files fetch links by fs_id; token always stores fs_id, which saving folders needs
            return ShareFile(fid: isDir ? path : item["fs_id"].string, name: item["server_filename"].string, size: item["size"].int64,
                             isDirectory: isDir, parentId: dir, token: item["fs_id"].string, modified: item["server_mtime"].string)
        }
        return Page(title: json["title"].string, files: files)
    }

    private func shareInfo(_ session: ShareSession, cookie: String) async throws -> (shareId: String, uk: String) {
        if let info = await state.shareInfo[session.shareId], !info.shareId.isEmpty { return info }
        _ = try await listPage(session, dir: "/", page: 1, cookie: cookie)
        guard let info = await state.shareInfo[session.shareId], !info.shareId.isEmpty else { throw CloudnError("Couldn't get share info") }
        return info
    }

    static func withBDCLND(_ cookie: String, _ sekey: String) -> String {
        guard !sekey.isEmpty, CookieUtil.value(of: "BDCLND", in: cookie) == nil else { return cookie }
        return cookie.isEmpty ? "BDCLND=\(sekey)" : "\(cookie); BDCLND=\(sekey)"
    }

    // MARK: Saving and link fetching

    private func templateVariable(_ cookie: String, fields: String) async -> JSON? {
        let url = "https://pan.baidu.com/api/gettemplatevariable?clienttype=0&app_id=\(Self.appId)&web=1&fields=\(fields.formEncoded)"
        guard let r = try? await client.send(.get(url, headers: [("Cookie", cookie), ("User-Agent", Self.webUA)])),
              let json = r.json, json["errno"].int == 0, json.has("errno") else { return nil }
        return json["result"]
    }

    func bdstoken(_ cookie: String) async throws -> String {
        if let cached = await state.bdstoken[cookie] { return cached }
        guard let token = await templateVariable(cookie, fields: #"["bdstoken"]"#)?["bdstoken"].string, !token.isEmpty else {
            throw CloudnError("Baidu Netdisk login expired; sign in again on the \"Me\" tab")
        }
        await state.setToken(cookie, token)
        return token
    }

    /// Create a separate temp subfolder for each save (safe for concurrency, no need to list the root first); fall back to the root if creation fails
    private func createTempDir(cookie: String, bdstoken: String) async -> String {
        let dir = "/\(Self.tempDirName)/tr_\(Int64(Date().timeIntervalSince1970 * 1000))_\(Int.random(in: 1000...9999))"
        let create = "https://pan.baidu.com/api/create?a=commit&channel=chunlei&web=1&app_id=\(Self.appId)&clienttype=0&bdstoken=\(bdstoken)"
        let r = try? await client.send(.postForm(create, [("path", dir), ("isdir", "1"), ("block_list", "[]"), ("method", "post"), ("dataType", "json")],
                                                 headers: [("Cookie", cookie), ("User-Agent", Self.netdiskUA), ("Referer", "https://yun.baidu.com/disk/main")]))
        return r?.json?["errno"].int == 0 && r?.json?.has("errno") == true ? dir : "/"
    }

    /// Synchronous save, returning the full paths after saving (in the same order as fsIds)
    private func transfer(info: (shareId: String, uk: String), sekey: String, fsIds: [String], toDir: String,
                          cookie: String, bdstoken: String) async throws -> [String] {
        let url = "https://pan.baidu.com/share/transfer?shareid=\(info.shareId)&from=\(info.uk)&channel=chunlei&sekey=\(sekey)" +
            "&ondup=newcopy&web=1&app_id=\(Self.appId)&bdstoken=\(bdstoken)&clienttype=0"
        let r = try await client.send(.postForm(url, [("fsidlist", Self.fsidList(fsIds)), ("path", toDir)],
                                                headers: [("Cookie", Self.withBDCLND(cookie, sekey)), ("User-Agent", Self.webUA),
                                                          ("Origin", "https://pan.baidu.com"), ("Referer", "https://pan.baidu.com/s/")]))
        guard let json = r.json, json.isObject else { throw CloudnError("Failed to parse the response (HTTP \(r.status))") }
        try Self.check(json, fallback: "Save failed")
        return json["extra"]["list"].array.map { $0["to"].string }.filter { !$0.isEmpty }
    }

    /// fsidlist param: `["1","2"]`
    static func fsidList(_ ids: [String]) -> String {
        "[" + ids.map { "\"\($0)\"" }.joined(separator: ",") + "]"
    }

    /// Subfolders of a folder in the personal drive (the folder id is the full path)
    private func personalFolders(_ dir: String, cookie: String) async throws -> [ShareFile] {
        var all: [ShareFile] = []
        for page in 1...20 {
            let url = "https://pan.baidu.com/api/list?clienttype=0&app_id=\(Self.appId)&web=1&order=name&desc=0" +
                "&dir=\(dir.formEncoded)&num=1000&page=\(page)"
            let r = try await client.send(.get(url, headers: [("Cookie", cookie), ("User-Agent", Self.netdiskUA)]))
            guard let json = r.json, json.isObject else { throw CloudnError("Failed to parse the response (HTTP \(r.status))") }
            try Self.check(json, fallback: "Failed to get folders")
            let items = json["list"].array
            all += items.filter { $0["isdir"].int == 1 }.map {
                ShareFile(fid: $0["path"].string, name: $0["server_filename"].string, size: 0, isDirectory: true, parentId: dir)
            }
            if items.count < 1000 { break }
        }
        return all
    }

    /// locatedownload returns several candidates: prefer https plaintext direct links with encrypt=0 (the d2-ant one is an encrypted channel, excluded)
    private func locateDownload(_ path: String, cookie: String) async throws -> String {
        let time = Int64(Date().timeIntervalSince1970)
        let url = "https://d.pcs.baidu.com/rest/2.0/pcs/file?method=locatedownload&app_id=\(Self.appId)&clienttype=17&ver=4.0" +
            "&ant=1&check_blue=1&es=1&esl=1&apn_id=1_-1&freeisp=0&queryfree=0&use=1&dtype=1&eck=1&ehps=1" +
            "&err_ver=1.0&network_type=WIFI&channel=0&path=\(path.formEncoded)&time=\(time)" +
            "&rand=5ed606e9da222cde0474cdf70eda884b&devuid=0F1E9FC2E084472DA5A61C4CF4C759AF" +
            "&cuid=0F1E9FC2E084472DA5A61C4CF4C759AF&deviceid=348642637967375013" +
            "&psign=860a071f77c860e8cea06e4e54c518f3&version=2.2.111.34&version_app=12.24.6&vip=0"
        let r = try await client.send(HTTPRequest(url: url, method: "POST",
                                                  headers: [("Cookie", cookie), ("User-Agent", Self.netdiskUA), ("Content-Type", "application/x-www-form-urlencoded")],
                                                  body: Data("0".utf8)))
        guard let json = r.json, json.isObject else { throw CloudnError("Failed to parse the response (HTTP \(r.status))") }
        try Self.check(json, fallback: "Failed to get the download link")
        guard let link = Self.pickURL(json["urls"].array) else { throw CloudnError("Baidu Netdisk returned no download link") }
        return link
    }

    static func pickURL(_ candidates: [JSON]) -> String? {
        let valid = candidates.filter { !$0["url"].string.isEmpty }
        let plain = valid.filter { $0.has("encrypt") && $0["encrypt"].int == 0 }
        return plain.first(where: { $0["url"].string.hasPrefix("https") })?["url"].string
            ?? plain.first?["url"].string
            ?? valid.first(where: { $0["url"].string.hasPrefix("https") })?["url"].string
            ?? valid.first?["url"].string
    }

    private func delete(_ path: String, cookie: String, bdstoken: String) async {
        let url = "https://pan.baidu.com/api/filemanager?async=2&onnest=fail&opera=delete&bdstoken=\(bdstoken)" +
            "&newVerify=1&clienttype=0&app_id=\(Self.appId)&web=1"
        _ = try? await client.send(.postForm(url, [("filelist", Self.pathList([path]))],
                                             headers: [("Cookie", cookie), ("User-Agent", Self.netdiskUA)]))
    }

    static func check(_ json: JSON, fallback: String) throws {
        let errno = json["errno"].int
        guard errno != 0 else { return }
        let msg = json.string("err_msg", "show_msg")
        throw CloudnError(msg.isEmpty ? "\(fallback) (errno=\(errno))" : msg, code: errno)
    }
}

// MARK: - Save to My Drive

extension BaiduResolver: ShareSaver {
    public var rootFolderId: String { "/" }

    public func listFolders(_ parentId: String) async throws -> [ShareFile] {
        guard let cookie = await loginCookie() else { throw SharePlatform.baidu.loginRequired }
        return try await personalFolders(parentId, cookie: cookie)
    }

    public func save(_ session: ShareSession, files: [ShareFile], to folderId: String) async throws {
        guard let cookie = await loginCookie() else { throw SharePlatform.baidu.loginRequired }
        let info = try await shareInfo(session, cookie: cookie)
        let bdstoken = try await self.bdstoken(cookie)
        // List entries' token is fs_id (folders have one too); files from old sessions fall back to fid
        let ids = files.map { $0.token.isEmpty || $0.token.hasPrefix("/") ? $0.fid : $0.token }
        for start in stride(from: 0, to: ids.count, by: 100) {
            _ = try await transfer(info: info, sekey: session.stoken, fsIds: Array(ids[start..<min(start + 100, ids.count)]),
                                   toDir: folderId, cookie: cookie, bdstoken: bdstoken)
        }
    }
}

// MARK: - My Drive management

/// Baidu operates by absolute path: fid = full path (navigation / rename / move / delete / link fetching), token = fs_id (creating shares)
extension BaiduResolver: DriveManager {
    public var driveRootId: String { "/" }
    public var driveCapabilities: DriveCapabilities { .all }

    static let diskReferer = "https://yun.baidu.com/disk/main"

    public func listDrive(_ folderId: String) async throws -> [ShareFile] {
        guard let cookie = await loginCookie() else { throw SharePlatform.baidu.loginRequired }
        let dir = folderId.nilIfBlank ?? "/"
        var all: [ShareFile] = []
        for page in 1...100 {
            let listURL = "https://yun.baidu.com/api/list?clienttype=0&app_id=\(Self.appId)&web=1&order=time&desc=1" +
                "&dir=\(dir.formEncoded)&num=100&page=\(page)"
            let r = try await client.send(.get(listURL, headers: [("Cookie", cookie), ("User-Agent", Self.netdiskUA),
                                                                  ("X-Requested-With", "XMLHttpRequest"), ("Referer", Self.diskReferer)]))
            guard let json = r.json, json.isObject else { throw CloudnError("Failed to parse the response (HTTP \(r.status))") }
            try Self.check(json, fallback: "Failed to get the file list")
            let items = Self.parseDriveList(json, dir: dir)
            all += items
            if items.count < 100 { break }
        }
        return all
    }

    /// locatedownload fetches a plaintext direct link by path; downloads carry the netdisk UA + cookie
    public func driveDownloadLink(_ file: ShareFile) async throws -> DownloadLink {
        guard !file.isDirectory else { throw CloudnError("Folders can't be downloaded directly") }
        guard let cookie = await loginCookie() else { throw SharePlatform.baidu.loginRequired }
        let link = try await locateDownload(file.fid, cookie: cookie)
        return DownloadLink(fileName: file.name, url: link, size: file.size,
                            headers: ["User-Agent": Self.netdiskUA, "Cookie": cookie])
    }

    /// The official folder creation uses api/create?a=commit (filemanager?opera=mkdir always gives errno=2 with cookie-only auth)
    public func createFolder(_ name: String, in parentId: String) async throws {
        guard let cookie = await loginCookie() else { throw SharePlatform.baidu.loginRequired }
        let bdstoken = try await self.bdstoken(cookie)
        let create = "https://pan.baidu.com/api/create?a=commit&channel=chunlei&web=1&app_id=\(Self.appId)&clienttype=0&bdstoken=\(bdstoken)"
        let r = try await client.send(.postForm(create, [("path", Self.childPath(parentId, name)), ("isdir", "1"), ("block_list", "[]"),
                                                         ("method", "post"), ("dataType", "json")],
                                                headers: [("Cookie", cookie), ("User-Agent", Self.netdiskUA), ("Referer", Self.diskReferer)]))
        guard let json = r.json, json.isObject else { throw CloudnError("Failed to parse the response (HTTP \(r.status))") }
        try Self.check(json, fallback: "Failed to create the folder")
    }

    public func rename(_ file: ShareFile, to name: String) async throws {
        try await fileManager("rename", host: "yun.baidu.com", asyncMode: 0, newVerify: false,
                              filelist: Self.renameFilelist(path: file.fid, name: name))
    }

    public func move(_ files: [ShareFile], to folderId: String) async throws {
        guard !files.isEmpty else { return }
        try await fileManager("move", host: "pan.baidu.com", asyncMode: 2, newVerify: false,
                              filelist: Self.moveFilelist(paths: files.map(\.fid), dest: folderId.nilIfBlank ?? "/"))
    }

    public func delete(_ files: [ShareFile]) async throws {
        guard !files.isEmpty else { return }
        try await fileManager("delete", host: "pan.baidu.com", asyncMode: 2, newVerify: true,
                              filelist: Self.pathList(files.map(\.fid)))
    }

    /// share/set: period in days (0 = never expires) + a random 4-character access code
    public func createShare(_ files: [ShareFile], expiry: ShareExpiry) async throws -> DriveShareLink {
        try expiry.require(in: shareExpiryOptions)
        let fsIds = files.map(\.token).filter { !$0.isEmpty }
        guard !fsIds.isEmpty, fsIds.count == files.count else { throw CloudnError("Refresh the list and try sharing again") }
        guard let cookie = await loginCookie() else { throw SharePlatform.baidu.loginRequired }
        let bdstoken = try await self.bdstoken(cookie)
        let pwd = Self.randomSharePwd()
        let setURL = "https://pan.baidu.com/share/set?channel=chunlei&web=1&app_id=\(Self.appId)&bdstoken=\(bdstoken)&clienttype=0"
        let r = try await client.send(.postForm(setURL, [("fid_list", Self.shareFidList(fsIds)), ("schannel", "4"), ("channel_list", "[]"),
                                                         ("period", String(expiry.days)), ("pwd", pwd)],
                                                headers: [("Cookie", cookie), ("User-Agent", Self.netdiskUA), ("Referer", Self.diskReferer)]))
        guard let json = r.json, json.isObject else { throw CloudnError("Failed to parse the response (HTTP \(r.status))") }
        try Self.check(json, fallback: "Failed to create the share")
        guard let link = Self.parseShareLink(json) else { throw CloudnError("No share link returned") }
        return DriveShareLink(url: link, pwd: pwd)
    }

    public func quota() async -> DriveQuota? {
        guard let cookie = await loginCookie() else { return nil }
        let quotaURL = "https://yun.baidu.com/api/quota?clienttype=0&app_id=\(Self.appId)&web=1&channel=chunlei" +
            "&version=\(Int64(Date().timeIntervalSince1970 * 1000))"
        guard let r = try? await client.send(.get(quotaURL, headers: [("Cookie", cookie), ("User-Agent", Self.netdiskUA),
                                                                      ("X-Requested-With", "XMLHttpRequest"), ("Referer", Self.diskReferer)])),
              let json = r.json else { return nil }
        return Self.parseQuota(json)
    }

    // MARK: Management helpers

    /// filemanager batch operations (filelist is JSON text, by full path)
    private func fileManager(_ opera: String, host: String, asyncMode: Int, newVerify: Bool, filelist: String) async throws {
        guard let cookie = await loginCookie() else { throw SharePlatform.baidu.loginRequired }
        let bdstoken = try await self.bdstoken(cookie)
        let target = "https://\(host)/api/filemanager?async=\(asyncMode)&onnest=fail&opera=\(opera)&bdstoken=\(bdstoken)" +
            (newVerify ? "&newVerify=1" : "") + "&clienttype=0&app_id=\(Self.appId)&web=1"
        let r = try await client.send(.postForm(target, [("filelist", filelist)],
                                                headers: [("Cookie", cookie), ("User-Agent", Self.netdiskUA), ("Referer", Self.diskReferer)]))
        guard let json = r.json, json.isObject else { throw CloudnError("Failed to parse the response (HTTP \(r.status))") }
        try Self.check(json, fallback: "Operation failed")
    }

    static func parseDriveList(_ json: JSON, dir: String) -> [ShareFile] {
        json["list"].array.map { item -> ShareFile in
            let isDir = item["isdir"].int == 1
            return ShareFile(fid: item["path"].string, name: item["server_filename"].string, size: isDir ? 0 : item["size"].int64,
                             isDirectory: isDir, parentId: dir, token: item["fs_id"].string, modified: item["server_mtime"].string)
        }
    }

    /// Parent folder + name → full path
    static func childPath(_ parent: String, _ name: String) -> String {
        var base = parent.nilIfBlank ?? "/"
        while base.hasSuffix("/") { base.removeLast() }
        return base + "/" + name
    }

    /// `[{"path":"/a","newname":"b"}]`
    static func renameFilelist(path: String, name: String) -> String {
        OrderedJSON.array([.object([("path", .string(path)), ("newname", .string(name))])]).text
    }

    /// `[{"path":"/a/x","dest":"/b","newname":"x"}]` (newname keeps the original name)
    static func moveFilelist(paths: [String], dest: String) -> String {
        OrderedJSON.array(paths.map { p -> OrderedJSON in
            .object([("path", .string(p)), ("dest", .string(dest)), ("newname", .string(p.substringAfterLast("/")))])
        }).text
    }

    /// `["/a","/b"]`
    static func pathList(_ paths: [String]) -> String {
        OrderedJSON.array(paths.map { OrderedJSON.string($0) }).text
    }

    /// share/set's fid_list: fs_id is a number, unquoted `[1,2]`
    static func shareFidList(_ ids: [String]) -> String {
        "[" + ids.joined(separator: ",") + "]"
    }

    static func randomSharePwd() -> String {
        let chars = Array("abcdefghijkmnpqrstuvwxyz23456789")
        return String((0..<4).map { _ in chars[Int.random(in: 0..<chars.count)] })
    }

    static func parseShareLink(_ json: JSON) -> String? {
        json.string("shorturl", "link").nilIfBlank
    }

    /// api/quota: used / total when errno=0
    static func parseQuota(_ json: JSON) -> DriveQuota? {
        guard json.has("errno"), json["errno"].int == 0, json.has("total") else { return nil }
        return DriveQuota(used: json["used"].int64, total: json["total"].int64)
    }
}

// MARK: - Upload to My Drive

/// Based on OpenList's (AGPL-3.0) baidu_netdisk driver. OpenList calls xpan/file?method=precreate|create with an OAuth access_token;
/// here there's only the BDUSS cookie, so the web's api/precreate, api/create (same form fields) and cookie-authenticated pcs superfile2 are used.
/// ⚠ The behavior of these web APIs under cookie auth comes from the web client and hasn't been verified on a real account yet
extension BaiduResolver: DriveUploader {
    /// Regular users: fixed 4MB per chunk, at most 2048 chunks
    static let defaultSliceSize: Int64 = 4 << 20
    /// slice-md5 only covers the first 256KB
    static let sliceMD5Length: Int64 = 256 << 10
    static let uploadFallbackHost = "https://d.pcs.baidu.com"
    /// uploadid expired during chunked upload (internal error code, triggers a new precreate)
    static let uploadIdExpiredCode = -900_001

    /// precreate → (return_type 2 means instant upload) → locateupload for the upload host → superfile2 uploads missing chunks one by one → create
    public func upload(_ file: URL, name: String, to folderId: String, progress: UploadProgress) async throws {
        guard let cookie = await loginCookie() else { throw SharePlatform.baidu.loginRequired }
        let size = FileChunks.size(of: file)
        guard size > 0 else { throw CloudnError("Baidu Netdisk doesn't support uploading empty files") }
        let sliceSize = Self.uploadSliceSize(for: size)
        let hashes = try Self.uploadHashes(file, sliceSize: sliceSize, progress: progress.hashing(total: size))
        let bdstoken = try await self.bdstoken(cookie)
        let path = Self.childPath(folderId, name)
        let target = Self.targetPath(folderId)
        let times = Self.fileTimes(file)
        let blockList = Self.blockListJSON(hashes.blocks)
        let parts = UploadUtil.parts(size: size, partSize: sliceSize)
        let precreateURL = "https://pan.baidu.com/api/precreate?bdstoken=\(bdstoken)&app_id=\(Self.appId)&channel=chunlei&web=1&clienttype=0"

        var pre = try await uploadForm(precreateURL, Self.precreateForm(path: path, size: size, blockList: blockList, contentMD5: hashes.contentMD5,
                                                                        sliceMD5: hashes.sliceMD5, targetPath: target,
                                                                        mtime: times.mtime, ctime: times.ctime),
                                       cookie: cookie, fallback: "Pre-upload failed")
        // Instant upload: the server already has a file with the same content
        if pre["return_type"].int == 2 { progress(.finishing, 1); return }
        var uploadId = pre["uploadid"].string
        for round in 0..<2 {
            guard !uploadId.isEmpty else { throw CloudnError("Baidu Netdisk returned no upload ID") }
            do {
                try await uploadBlocks(file, missing: Self.missingBlocks(pre, count: parts.count), parts: parts, blocks: hashes.blocks,
                                       path: path, uploadId: uploadId, cookie: cookie, progress: progress)
                break
            } catch let e as CloudnError where e.code == Self.uploadIdExpiredCode && round == 0 {
                // uploadid expired: precreate again without content-md5 / slice-md5, re-uploading all chunks
                pre = try await uploadForm(precreateURL, Self.precreateForm(path: path, size: size, blockList: blockList, contentMD5: "",
                                                                            sliceMD5: "", targetPath: target,
                                                                            mtime: times.mtime, ctime: times.ctime),
                                           cookie: cookie, fallback: "Pre-upload failed")
                if pre["return_type"].int == 2 { progress(.finishing, 1); return }
                uploadId = pre["uploadid"].string
            }
        }

        progress(.finishing, 0)
        let createURL = "https://pan.baidu.com/api/create?isdir=0&rtype=1&bdstoken=\(bdstoken)&app_id=\(Self.appId)&channel=chunlei&web=1&clienttype=0"
        _ = try await uploadForm(createURL, Self.createForm(path: path, size: size, uploadId: uploadId, blockList: blockList, targetPath: target,
                                                            mtime: times.mtime, ctime: times.ctime),
                                 cookie: cookie, fallback: "Failed to create the file")
        progress(.finishing, 1)
    }

    // MARK: Digests

    struct UploadHashes: Equatable {
        /// md5 of the whole file
        let contentMD5: String
        /// md5 of the first 256KB (the whole file if shorter)
        let sliceMD5: String
        /// md5 of each chunk
        let blocks: [String]
    }

    /// Read the file once, computing the whole-file md5, each chunk's md5 and the first 256KB's md5
    static func uploadHashes(_ file: URL, sliceSize: Int64, progress: ((Int64) -> Void)? = nil) throws -> UploadHashes {
        var whole = MD5Hasher()
        var head = MD5Hasher()
        var block = MD5Hasher()
        var headFill: Int64 = 0
        var blockFill: Int64 = 0
        var blocks: [String] = []
        let headLimit = Self.sliceMD5Length
        try FileChunks.scan(file, chunkSize: 1 << 20, progress: progress) { _, d in
            whole.update(d)
            if headFill < headLimit {
                let take = Int(min(headLimit - headFill, Int64(d.count)))
                head.update(d.prefix(take))
                headFill += Int64(take)
            }
            var start = d.startIndex
            while start < d.endIndex {
                let room = Int(sliceSize - blockFill)
                let end = min(d.endIndex, start + room)
                block.update(d[start..<end])
                blockFill += Int64(end - start)
                start = end
                if blockFill == sliceSize {
                    blocks.append(Crypto.hex(block.finalize()))
                    block = MD5Hasher()
                    blockFill = 0
                }
            }
        }
        if blockFill > 0 { blocks.append(Crypto.hex(block.finalize())) }
        return UploadHashes(contentMD5: Crypto.hex(whole.finalize()), sliceMD5: Crypto.hex(head.finalize()), blocks: blocks)
    }

    /// Chunk size: 4MB if it fits within 2048 chunks; larger files are member-only, using 16MB (VIP) / 32MB (SVIP) like OpenList
    static func uploadSliceSize(for size: Int64) -> Int64 {
        let maxParts: Int64 = 2048
        let vip: Int64 = 16 << 20
        if size <= maxParts * defaultSliceSize { return defaultSliceSize }
        if size <= maxParts * vip { return vip }
        return 32 << 20
    }

    // MARK: Pure functions (for unit tests)

    /// block_list: `["md5","md5"]`
    static func blockListJSON(_ blocks: [String]) -> String {
        OrderedJSON.array(blocks.map { OrderedJSON.string($0) }).text
    }

    /// target_path: the destination folder, ending in /
    static func targetPath(_ folderId: String) -> String {
        let dir = folderId.nilIfBlank ?? "/"
        return dir.hasSuffix("/") ? dir : dir + "/"
    }

    /// rtype 1 = auto-rename on name conflicts (OpenList uses 3 = overwrite); content-md5 / slice-md5 omitted when empty (redo after uploadid expiry)
    static func precreateForm(path: String, size: Int64, blockList: String, contentMD5: String, sliceMD5: String, targetPath: String,
                              mtime: Int64, ctime: Int64) -> [(String, String)] {
        var form: [(String, String)] = [("path", path), ("size", String(size)), ("isdir", "0"), ("autoinit", "1"), ("rtype", "1"),
                                        ("block_list", blockList)]
        if !contentMD5.isEmpty && !sliceMD5.isEmpty {
            form.append(("content-md5", contentMD5))
            form.append(("slice-md5", sliceMD5))
        }
        form.append(("target_path", targetPath))
        form.append(("local_mtime", String(mtime)))
        form.append(("local_ctime", String(ctime)))
        return form
    }

    static func createForm(path: String, size: Int64, uploadId: String, blockList: String, targetPath: String,
                           mtime: Int64, ctime: Int64) -> [(String, String)] {
        var form: [(String, String)] = [("path", path), ("size", String(size)), ("isdir", "0"), ("rtype", "1")]
        form.append(("uploadid", uploadId))
        form.append(("block_list", blockList))
        form.append(("target_path", targetPath))
        form.append(("local_mtime", String(mtime)))
        form.append(("local_ctime", String(ctime)))
        return form
    }

    /// precreate's returned block_list is the chunk numbers still missing; if empty, re-upload everything
    static func missingBlocks(_ json: JSON, count: Int) -> [Int] {
        let listed = json["block_list"].array.map { $0.int }.filter { $0 >= 0 && $0 < count }
        return listed.isEmpty ? Array(0..<count) : listed
    }

    /// locateupload: servers[0].server, then bak_servers; d.pcs.baidu.com when neither exists
    static func parseUploadHost(_ json: JSON?) -> String {
        var servers: [JSON] = json?["servers"].array ?? []
        servers += json?["bak_servers"].array ?? []
        for s in servers {
            let host = normalizeUploadHost(s["server"].string)
            if !host.isEmpty { return host }
        }
        return uploadFallbackHost
    }

    /// Normalize to https://host (iOS disallows plaintext http by default)
    static func normalizeUploadHost(_ server: String) -> String {
        var s = server.trimmed
        while s.hasSuffix("/") { s.removeLast() }
        if s.isEmpty { return "" }
        if s.hasPrefix("http://") { return "https://" + String(s.dropFirst(7)) }
        return s.hasPrefix("https://") ? s : "https://" + s
    }

    static func superfileURL(host: String, path: String, uploadId: String, partseq: Int) -> String {
        let query = "method=upload&app_id=\(appId)&channel=chunlei&clienttype=0&web=1&type=tmpfile&path=\(path.formEncoded)" +
            "&uploadid=\(uploadId.formEncoded)&uploadsign=0&partseq=\(partseq)"
        return host + "/rest/2.0/pcs/superfile2?" + query
    }

    /// superfile2 response: {"md5":…,"partseq":"i","uploadid":…}. Mentions of uploadid with invalid / expired / not found count as expired;
    /// non-zero error_code or errno fails; the returned md5 should match this local chunk
    static func checkSuperfile(_ text: String, status: Int, expectedMD5: String) throws {
        let lower = text.lowercased()
        if lower.contains("uploadid") && (lower.contains("invalid") || lower.contains("expired") || lower.contains("not found")) {
            throw CloudnError("The Baidu Netdisk upload ID expired", code: uploadIdExpiredCode)
        }
        guard (200..<300).contains(status), let json = JSON(text: text), json.isObject else {
            throw CloudnError("Baidu Netdisk chunk upload failed (HTTP \(status))")
        }
        let errorCode = json["error_code"].int
        let errno = json["errno"].int
        guard errorCode == 0 && errno == 0 else {
            let msg = json.string("error_msg", "errmsg", "err_msg")
            throw CloudnError(msg.isEmpty ? "Baidu Netdisk chunk upload failed (error_code=\(errorCode) errno=\(errno))" : msg,
                              code: errorCode != 0 ? errorCode : errno)
        }
        let md5 = json["md5"].string.lowercased()
        // A returned md5 that differs from the local one is only logged: the meaning of this Baidu field hasn't been verified on a real device, and create re-checks against block_list when merging
        if !md5.isEmpty && md5 != expectedMD5.lowercased() { Log.info("Baidu chunk md5 differs from local: \(md5) ≠ \(expectedMD5)") }
    }

    /// Modification / creation time of the local file (seconds)
    static func fileTimes(_ file: URL) -> (mtime: Int64, ctime: Int64) {
        let attrs = (try? FileManager.default.attributesOfItem(atPath: file.path)) ?? [:]
        let modified = (attrs[.modificationDate] as? Date) ?? Date()
        let created = (attrs[.creationDate] as? Date) ?? modified
        return (Int64(modified.timeIntervalSince1970), Int64(created.timeIntervalSince1970))
    }

    // MARK: Requests

    /// Web form APIs (precreate / create): cookie + netdisk UA + Referer, errors judged by errno
    private func uploadForm(_ url: String, _ form: [(String, String)], cookie: String, fallback: String) async throws -> JSON {
        let r = try await client.send(.postForm(url, form, headers: [("Cookie", cookie), ("User-Agent", Self.netdiskUA),
                                                                     ("Referer", Self.diskReferer)]))
        guard let json = r.json, json.isObject else { throw CloudnError("Failed to parse the response (HTTP \(r.status))") }
        let errno = json["errno"].int
        if errno == -6 || errno == 111 { throw CloudnError("Baidu Netdisk login expired; sign in again on the \"Me\" tab", code: errno) }
        try Self.check(json, fallback: fallback)
        return json
    }

    /// locateupload needs no auth; falls back to the default upload host on failure
    private func uploadHost(path: String, uploadId: String) async -> String {
        let url = "https://d.pcs.baidu.com/rest/2.0/pcs/file?method=locateupload&appid=\(Self.appId)&upload_version=2.0" +
            "&path=\(path.formEncoded)&uploadid=\(uploadId.formEncoded)"
        let r = try? await client.send(.get(url, headers: [("User-Agent", Self.netdiskUA)]))
        return Self.parseUploadHost(r?.json)
    }

    /// Upload missing chunks in order (multipart/form-data, file field "file", one chunk read into memory); up to 3 tries per chunk, uploadid expiry throws immediately
    private func uploadBlocks(_ file: URL, missing: [Int], parts: [(offset: Int64, length: Int64)], blocks: [String], path: String,
                              uploadId: String, cookie: String, progress: UploadProgress) async throws {
        let host = await uploadHost(path: path, uploadId: uploadId)
        var totalBytes: Int64 = 0
        for i in missing { totalBytes += parts[i].length }
        let total = Double(max(1, totalBytes))
        var sent: Int64 = 0
        for i in missing {
            let part = parts[i]
            let slice = try FileChunks.read(file, offset: part.offset, length: Int(part.length))
            let form = MultipartForm()
            let body = form.body(fileField: "file", fileName: "blob", content: slice)
            let url = Self.superfileURL(host: host, path: path, uploadId: uploadId, partseq: i)
            let headers: [(String, String)] = [("Cookie", cookie), ("User-Agent", Self.netdiskUA), ("Content-Type", form.contentType)]
            let base = sent
            let length = part.length
            var lastError: Error = CloudnError("Baidu Netdisk chunk upload failed")
            var ok = false
            for _ in 0..<3 where !ok {
                do {
                    let r = try await client.upload(HTTPRequest(url: url, method: "POST", headers: headers), body: .data(body)) { done in
                        progress(.uploading, Double(base + min(done, length)) / total)
                    }
                    try Self.checkSuperfile(r.text, status: r.status, expectedMD5: blocks[i])
                    ok = true
                } catch let e as CloudnError where e.code == Self.uploadIdExpiredCode {
                    throw e
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    lastError = error
                }
            }
            if !ok { throw lastError }
            sent += part.length
        }
    }
}
