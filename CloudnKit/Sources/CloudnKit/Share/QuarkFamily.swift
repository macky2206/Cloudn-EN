// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Quark / UC Drive share parsing. Both use the same clouddrive API, differing only in domains, the pr parameter, UA and a few fields.
// Protocol details based on YunX's (AGPL-3.0) QuarkApi / UCApi and their repository layer.
// My Drive management based on YunX's (AGPL-3.0) QuarkApi / UCApi drive APIs and QuarkCloudViewModel / UCCoudViewModel.
import Foundation

public struct QuarkFamilyConfig: Sendable {
    public enum Listing: Sendable { case sharepageDetail, transferShareDetail }

    let platform: SharePlatform
    let account: AccountKind
    let apiBase: String
    let prQuery: String
    /// UA for logged-in APIs and downloads
    let apiUA: String
    /// UA for guest link fetching / guest downloads (UC's guest path has stricter risk control and needs the client UA + Sec-Ch-Ua)
    let guestUA: String
    let guestSecChUa: String?
    let webOrigin: String
    let tokenExtra: [String: Bool]
    let listing: Listing
    let pageSize: Int
    let downloadURL: String
    /// Whether logged-in downloads need Origin
    let downloadOrigin: Bool
    /// Whether to fall back to "save to a temp folder, then fetch the link" when save-free link fetching fails
    let transferFallback: Bool
    let accountInfoURL: String

    var referer: String { webOrigin + "/" }

    public static let quark = QuarkFamilyConfig(
        platform: .quark,
        account: .quark,
        apiBase: "https://drive-pc.quark.cn",
        prQuery: "pr=ucpro&fr=pc",
        apiUA: "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) quark-cloud-drive/2.5.20 Chrome/100.0.4896.160 Electron/18.3.5.12-a038f7b798 Safari/537.36 Channel/pckk_other_ch",
        guestUA: "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) quark-cloud-drive/2.5.20 Chrome/100.0.4896.160 Electron/18.3.5.12-a038f7b798 Safari/537.36 Channel/pckk_other_ch",
        guestSecChUa: nil,
        webOrigin: "https://pan.quark.cn",
        tokenExtra: ["support_visit_limit_private_share": true],
        listing: .sharepageDetail,
        pageSize: 100,
        downloadURL: "https://drive-pc.quark.cn/1/clouddrive/file/download?pr=ucpro&fr=pc&sys=win32&ve=3.23.2",
        downloadOrigin: false,
        transferFallback: true,
        accountInfoURL: "https://pan.quark.cn/account/info"
    )

    public static let uc = QuarkFamilyConfig(
        platform: .uc,
        account: .uc,
        apiBase: "https://pc-api.uc.cn",
        prQuery: "pr=UCBrowser&fr=pc",
        apiUA: "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
        guestUA: "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) uc-cloud-drive/2.5.20 Chrome/100.0.4896.160 Electron/18.3.5.4-b478491100 Safari/537.36 Channel/pckk_other_ch",
        guestSecChUa: "\"Not=A?Brand\";v=\"99\", \"Chromium\";v=\"100\", \"Google Chrome\";v=\"100\"",
        webOrigin: "https://drive.uc.cn",
        tokenExtra: ["share_for_transfer": true],
        listing: .transferShareDetail,
        pageSize: 50,
        downloadURL: "https://pc-api.uc.cn/1/clouddrive/file/download?entry=ft&fr=pc&pr=UCBrowser",
        downloadOrigin: true,
        transferFallback: false,
        accountInfoURL: "https://drive.uc.cn/account/info"
    )

    /// Login page (for WebView login)
    public var loginURL: String { platform == .quark ? "https://pan.quark.cn/?fr=pc&platform=pc" : "https://drive.uc.cn/" }
    /// Login page WebView UA (desktop page)
    public var loginUserAgent: String {
        platform == .quark
            ? "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36 QuarkPC/6.0.8.649"
            : apiUA
    }
    public var cookieDomain: String { platform == .quark ? "quark.cn" : "uc.cn" }
}

public final class QuarkFamilyResolver: ShareResolver, @unchecked Sendable {
    public let config: QuarkFamilyConfig
    private let credentials: CredentialStore
    let client: HTTPClient
    private let state = State()

    static let tempDirName = "Cloudn temp saves"
    /// __puus expires in about 3 hours; renew proactively at 90 minutes
    static let refreshInterval: TimeInterval = 90 * 60
    static let trackedCookies: Set<String> = ["__puus", "__pus"]

    private actor State {
        var guestPugs = ""
        var lastRefresh: Date = .distantPast
        var refreshTask: Task<Void, Never>?
        func setPugs(_ v: String) { guestPugs = v }
        func refreshIfNeeded(interval: TimeInterval, work: @Sendable @escaping () async -> Void) async {
            if let existing = refreshTask {
                await existing.value
                return
            }
            guard Date().timeIntervalSince(lastRefresh) > interval else { return }
            lastRefresh = Date()
            let task = Task { await work() }
            refreshTask = task
            await task.value
            refreshTask = nil
        }
    }

    public var platform: SharePlatform { config.platform }
    public var supportsGuestDownload: Bool { true }

    private let options: ResolverOptions

    public init(config: QuarkFamilyConfig, credentials: CredentialStore, client: HTTPClient = .shared,
                options: ResolverOptions = ResolverOptions()) {
        self.config = config
        self.credentials = credentials
        self.client = client
        self.options = options
    }

    private func url(_ path: String, _ extra: String = "") -> String {
        "\(config.apiBase)\(path)?\(config.prQuery)\(extra)"
    }

    private func loginCookie() async -> String? {
        guard let c = await credentials.cookie(for: config.account), Self.isValidCookie(c) else { return nil }
        return c
    }

    /// Missing key cookie fields means not signed in
    public static func isValidCookie(_ cookie: String) -> Bool {
        cookie.contains("__pus=")
    }

    // MARK: Session and listing

    public func openSession(_ share: ParsedShare, pwd: String?) async throws -> ShareSession {
        let cookie = await loginCookie()
        var body: [String: Any] = ["pwd_id": share.shareId, "passcode": (pwd?.nilIfBlank ?? share.pwd) ?? ""]
        for (k, v) in config.tokenExtra { body[k] = v }
        let data = try await callData(.postJSON(url("/1/clouddrive/share/sharepage/token"), body, headers: apiHeaders(cookie)), cookie: cookie)
        let stoken = data["stoken"].string
        guard !stoken.isEmpty else { throw CloudnError("Couldn't get the share token") }
        let title = data["title"].string
        return ShareSession(platform: platform, shareId: share.shareId, stoken: stoken, title: title.isEmpty ? config.platform.displayName + " share" : title)
    }

    public func list(_ session: ShareSession, dirId: String) async throws -> [ShareFile] {
        let cookie = await loginCookie()
        var all: [ShareFile] = []
        var page = 1
        while page <= 100 {
            let batch = try await listPage(session, dirId: dirId, page: page, cookie: cookie)
            all += batch
            if batch.count < config.pageSize { break }
            page += 1
        }
        return all
    }

    private func listPage(_ session: ShareSession, dirId: String, page: Int, cookie: String?) async throws -> [ShareFile] {
        let req: HTTPRequest
        switch config.listing {
        case .sharepageDetail:
            let q = "&pwd_id=\(session.shareId)&stoken=\(session.stoken.urlQueryEncoded)&pdir_fid=\(dirId)&ver=2&force=0" +
                "&_page=\(page)&_size=\(config.pageSize)&_fetch_banner=0&_fetch_share=0&fetch_relate_conversation=0" +
                "&_fetch_total=1&_sort=file_type:asc,file_name:asc"
            req = .get(url("/1/clouddrive/share/sharepage/detail", q),
                       headers: apiHeaders(cookie) + [("Origin", config.webOrigin), ("Referer", config.referer)])
        case .transferShareDetail:
            // UC must use transfer_share/detail (with stoken): the returned share_fid_token is bound to stoken, so link fetching passes verification
            let q = "&entry=ft&pwd_id=\(session.shareId)&pdir_fid=\(dirId)&fetch_file_list=1&passcode=" +
                "&_page=\(page)&_size=\(config.pageSize)&_fetch_total=1&_fetch_task=1&_fetch_share=1&_sort=" +
                "&stoken=\(session.stoken.urlQueryEncoded)"
            req = .get(url("/1/clouddrive/transfer_share/detail", q),
                       headers: apiHeaders(cookie) + [("Origin", "https://fast.uc.cn"), ("Referer", "https://fast.uc.cn/")])
        }
        let data = try await callData(req, cookie: cookie)
        let items = data["list"].isArray ? data["list"].array : data["detail_info"]["list"].array
        return items.map { item in
            ShareFile(
                fid: item["fid"].string,
                name: item.string("file_name", "fname"),
                size: item["size"].int64,
                isDirectory: item["dir"].bool || item["isdir"].int == 1,
                parentId: item["pdir_fid"].string,
                token: item["share_fid_token"].string,
                modified: item["updated_at"].string
            )
        }
    }

    // MARK: Fetching direct links

    public func downloadLink(_ session: ShareSession, file: ShareFile) async throws -> DownloadLink {
        guard let cookie = await freshCookie() else { return try await guestLink(session, file: file) }

        if config.platform == .uc, FileNames.kind(of: file.name) == .video,
           let preview = try? await ucVideoPreview(session, file: file, cookie: cookie) {
            // UC replaces videos with a promo for non-members; the share-state video_preview gives the original-quality direct link
            return preview
        }
        if !options.directFirst && config.transferFallback {
            return try await transferAndLink(session, file: file, cookie: cookie)
        }
        do {
            return try await shareLinkWithoutSave(session, file: file, cookie: cookie)
        } catch {
            guard config.transferFallback else { throw error }
            // Some share types require saving before fetching the link
            return try await transferAndLink(session, file: file, cookie: cookie)
        }
    }

    /// Logged-in save-free link fetching: the share token is exchanged directly for a direct link, leaving no temp folder in the user's drive
    private func shareLinkWithoutSave(_ session: ShareSession, file: ShareFile, cookie: String) async throws -> DownloadLink {
        var body: [String: Any] = ["fids": [file.fid], "fids_token": [file.token], "pwd_id": session.shareId, "stoken": session.stoken]
        if config.platform == .quark {
            body["speedup_session"] = ""
            body["token"] = ""
        }
        let r = try await client.send(.postJSON(config.downloadURL, body, headers: apiHeaders(cookie)))
        await absorbCookies(r, cookie: cookie)
        let current = await freshCookieNoRefresh() ?? cookie
        return try parseLink(r, file: file, headers: loginDownloadHeaders(current)) { code, message in
            switch code {
            case 31001: return "\(self.config.platform.displayName) login expired; sign in again on the \"Me\" tab"
            default: return message
            }
        }
    }

    /// Guest link fetching: the same download endpoint without the account cookie; the server issues a guest __pugs with the response, which downloads must carry
    private func guestLink(_ session: ShareSession, file: ShareFile) async throws -> DownloadLink {
        var body: [String: Any] = ["fids": [file.fid], "fids_token": [file.token], "pwd_id": session.shareId, "stoken": session.stoken]
        if config.platform == .quark {
            body["speedup_session"] = ""
            body["token"] = ""
        }
        let cached = await state.guestPugs
        var headers: [(String, String)] = [("User-Agent", config.guestUA)]
        if let sec = config.guestSecChUa { headers.append(("Sec-Ch-Ua", sec)) }
        if !cached.isEmpty { headers.append(("Cookie", cached)) }
        let r = try await client.send(.postJSON(config.downloadURL, body, headers: headers))
        // The direct link is bound to the __pugs issued in the same response, so prefer this one
        let pugs = r.cookie("__pugs").map { "__pugs=\($0)" } ?? cached
        if !pugs.isEmpty { await state.setPugs(pugs) }
        var dl: [String: String] = ["User-Agent": config.guestUA, "Referer": config.referer]
        if !pugs.isEmpty { dl["Cookie"] = pugs }
        if let sec = config.guestSecChUa { dl["Sec-Ch-Ua"] = sec; dl["Origin"] = config.webOrigin }
        let name = config.platform.displayName
        return try parseLink(r, file: file, headers: dl) { code, message in
            switch code {
            case 23018: return self.config.platform == .quark
                ? "This file exceeds the guest download size limit (about 50MB for Quark); sign in to Quark Drive first"
                : "This file exceeds the guest download size limit; sign in to \(name) first"
            case 31001: return "This share requires signing in to \(name) to download"
            case 14001: return "The share expired or the access code is wrong; resolve again"
            case 41020: return "The file token expired; resolve the share again"
            default: return message
            }
        }
    }

    private func ucVideoPreview(_ session: ShareSession, file: ShareFile, cookie: String) async throws -> DownloadLink? {
        let q = "?pr=UCBrowser&fr=h5&pwd_id=\(session.shareId.urlQueryEncoded)&stoken=\(session.stoken.urlQueryEncoded)" +
            "&fid=\(file.fid.urlQueryEncoded)&fid_token=\(file.token.urlQueryEncoded)"
        let r = try await client.send(.get("\(config.apiBase)/1/clouddrive/share/sharepage/video_preview" + q,
                                           headers: apiHeaders(cookie) + [("Origin", config.webOrigin), ("Referer", config.referer)]))
        guard let json = r.json, json["status"].int == 200 || json["code"].int == 0 else { return nil }
        let info = json["data"]["play_info"]
        let direct = info["url"].string
        guard !direct.isEmpty else { return nil }
        return DownloadLink(fileName: file.name, url: direct, size: info["size"].int64 > 0 ? info["size"].int64 : file.size,
                            headers: loginDownloadHeaders(cookie))
    }

    /// Quark fallback: save to "Cloudn temp saves/tr_<unique>" → fetch the direct link; the unique subfolder avoids save deduplication (which would return a deleted fid)
    private func transferAndLink(_ session: ShareSession, file: ShareFile, cookie: String) async throws -> DownloadLink {
        let base = try await ensureTempDir(cookie: cookie)
        let subName = "tr_\(Int(Date().timeIntervalSince1970 * 1000))_\(Int.random(in: 0..<1_000_000))"
        let sub = try await createFolder(subName, parent: base, cookie: cookie)
        let savedFid = try await saveShare(session, files: [file], parent: file.parentId, to: sub, cookie: cookie, attempts: 10)
        let r = try await client.send(.postJSON(config.downloadURL, ["fids": [savedFid]], headers: apiHeaders(cookie)))
        await absorbCookies(r, cookie: cookie)
        let current = await freshCookieNoRefresh() ?? cookie
        let link = try parseLink(r, file: file, headers: loginDownloadHeaders(current)) { _, m in m }
        return DownloadLink(fileName: link.fileName, url: link.url, size: link.size, headers: link.headers, cleanupToken: sub)
    }

    private func ensureTempDir(cookie: String) async throws -> String {
        if let dir = try await personalFolders("0", cookie: cookie).first(where: { $0.name == Self.tempDirName }) {
            return dir.fid
        }
        return try await createFolder(Self.tempDirName, parent: "0", cookie: cookie)
    }

    /// Subfolders of a folder in the personal drive (paged via file/sort)
    private func personalFolders(_ parent: String, cookie: String) async throws -> [ShareFile] {
        var all: [ShareFile] = []
        for page in 1...50 {
            let q = "&uc_param_str=&pdir_fid=\(parent.urlQueryEncoded)&_page=\(page)&_size=100&_fetch_total=1" +
                "&_fetch_sub_dirs=0&_sort=file_type:asc,updated_at:desc"
            let data = try await callData(.get(url("/1/clouddrive/file/sort", q),
                                               headers: apiHeaders(cookie) + [("Origin", config.webOrigin), ("Referer", config.referer)]), cookie: cookie)
            let items = data["list"].array
            all += items.filter { $0["dir"].bool || $0["isdir"].int == 1 }.map {
                ShareFile(fid: $0["fid"].string, name: $0.string("file_name", "fname"), size: 0, isDirectory: true, parentId: parent,
                          modified: $0["updated_at"].string)
            }
            if items.count < 100 { break }
        }
        return all
    }

    /// sharepage/save + poll the task; one batch of files must come from the same parent folder. Returns the first saved fid
    private func saveShare(_ session: ShareSession, files: [ShareFile], parent: String, to target: String,
                           cookie: String, attempts: Int) async throws -> String {
        let save = try await callData(.postJSON(url("/1/clouddrive/share/sharepage/save"), [
            "pwd_id": session.shareId, "stoken": session.stoken, "pdir_fid": parent,
            "to_pdir_fid": target, "fid_list": files.map(\.fid), "fid_token_list": files.map(\.token), "scene": "link"
        ], headers: apiHeaders(cookie)), cookie: cookie)
        let taskId = save["task_id"].string
        guard !taskId.isEmpty else { throw CloudnError("Save failed") }
        guard let savedFid = try await pollSaveTask(taskId, cookie: cookie, attempts: attempts) else {
            throw CloudnError("The save is still in progress; check \(config.platform.displayName) later")
        }
        return savedFid
    }

    private func createFolder(_ name: String, parent: String, cookie: String) async throws -> String {
        let data = try await callData(.postJSON(url("/1/clouddrive/file"), [
            "pdir_fid": parent, "file_name": name, "dir_path": "", "dir_init_lock": false
        ], headers: apiHeaders(cookie)), cookie: cookie)
        let fid = data["fid"].string
        guard !fid.isEmpty else { throw CloudnError("Failed to create the temp folder") }
        return fid
    }

    private func pollSaveTask(_ taskId: String, cookie: String, attempts: Int) async throws -> String? {
        for _ in 0..<attempts {
            if let r = try? await client.send(.get(url("/1/clouddrive/task", "&task_id=\(taskId.urlQueryEncoded)&retry_index=0"), headers: apiHeaders(cookie))),
               let json = r.json, json["status"].int == 200 {
                let data = json["data"]
                let finished = data["finished_at"].int64 > 0 || data["status"].int == 2 || data["task_status"].int == 2
                let fid = data["save_as"]["save_as_top_fids"][0].string
                if finished && !fid.isEmpty { return fid }
            }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        return nil
    }

    /// Delete the temporary save subfolder (with its files) after the download finishes; failure doesn't affect the download
    public func cleanup(token: String) async {
        guard !token.isEmpty, let cookie = await loginCookie() else { return }
        _ = try? await client.send(.postJSON(url("/1/clouddrive/file/delete", "&uc_param_str="), [
            "action_type": 2, "filelist": [token], "exclude_fids": [String]()
        ], headers: apiHeaders(cookie)))
    }

    // MARK: Account

    /// Validate the cookie and return the nickname; nil if invalid
    public func fetchNickname(cookie: String) async -> String? {
        guard let r = try? await client.send(.get(config.accountInfoURL, headers: [("Cookie", cookie), ("User-Agent", config.apiUA)])),
              r.isSuccess, let json = r.json, json["success"].bool else { return nil }
        let name = json["data"]["nickname"].string
        return name.isEmpty ? "\(config.platform.displayName) user" : name
    }

    /// Returns a cookie whose __puus hasn't expired: past the refresh interval, strip __puus and request /config so the server issues a new one; concurrent requests are merged into one
    func freshCookie() async -> String? {
        guard let cookie = await loginCookie() else { return nil }
        await state.refreshIfNeeded(interval: Self.refreshInterval) { [self] in
            guard let latest = await loginCookie() else { return }
            let req = HTTPRequest.get(url("/1/clouddrive/config"), headers: [
                ("Cookie", CookieUtil.removing("__puus", from: latest)), ("User-Agent", config.apiUA), ("Referer", config.referer)
            ])
            if let r = try? await client.send(req) {
                await absorbCookies(r, cookie: latest)
            }
        }
        return await loginCookie() ?? cookie
    }

    private func freshCookieNoRefresh() async -> String? { await loginCookie() }

    /// If the response renewed __puus/__pus, merge and write back to the account
    private func absorbCookies(_ r: HTTPResponse, cookie: String?) async {
        guard let cookie, !r.cookies.isEmpty else { return }
        let merged = CookieUtil.merge(cookie, with: r.cookies, tracked: Self.trackedCookies)
        if merged != cookie { await credentials.updateCookie(merged, replacing: cookie, for: config.account) }
    }

    // MARK: Request construction and response parsing

    private func apiHeaders(_ cookie: String?) -> [(String, String)] {
        var h: [(String, String)] = [("User-Agent", config.apiUA)]
        if let cookie, !cookie.isEmpty { h.append(("Cookie", cookie)) }
        return h
    }

    private func loginDownloadHeaders(_ cookie: String) -> [String: String] {
        var h = ["Cookie": cookie, "User-Agent": config.apiUA, "Referer": config.referer]
        if config.downloadOrigin { h["Origin"] = config.webOrigin }
        return h
    }

    /// Common response: only status == 200 counts as success, returning data; on failure the server message is passed through (like 「提取码错误」, wrong access code)
    private func callData(_ req: HTTPRequest, cookie: String?) async throws -> JSON {
        let r = try await client.send(req)
        await absorbCookies(r, cookie: cookie)
        guard let json = r.json, json.isObject else { throw CloudnError("Failed to parse the response (HTTP \(r.status))") }
        guard json["status"].int == 200 else {
            let msg = json["message"].string
            throw CloudnError(msg.isEmpty ? "Request failed (HTTP \(r.status))" : msg, code: json["code"].int)
        }
        return json["data"]
    }

    private func parseLink(_ r: HTTPResponse, file: ShareFile, headers: [String: String],
                           message: (Int, String) -> String) throws -> DownloadLink {
        guard let json = r.json, json.isObject else { throw CloudnError("Failed to parse the response (HTTP \(r.status))") }
        let code = json["code"].int
        if json["status"].int != 200 && code != 0 {
            let m = json["message"].string
            throw CloudnError(message(code, m.isEmpty ? "Failed to get the download link" : m), code: code)
        }
        let item = json["data"][0]
        let link = item["download_url"].string
        guard !link.isEmpty else { throw CloudnError("No download link returned") }
        let name = item.string("file_name", "filename")
        return DownloadLink(fileName: name.isEmpty ? file.name : name, url: link,
                            size: item["size"].int64 > 0 ? item["size"].int64 : file.size, headers: headers)
    }
}

// MARK: - Save to My Drive

extension QuarkFamilyResolver: ShareSaver {
    public var rootFolderId: String { "0" }

    public func listFolders(_ parentId: String) async throws -> [ShareFile] {
        guard let cookie = await freshCookie() else { throw config.platform.loginRequired }
        return try await personalFolders(parentId, cookie: cookie)
    }

    public func save(_ session: ShareSession, files: [ShareFile], to folderId: String) async throws {
        guard let cookie = await freshCookie() else { throw config.platform.loginRequired }
        // One save can only contain entries from the same parent folder
        for (parent, group) in Dictionary(grouping: files, by: \.parentId) {
            for start in stride(from: 0, to: group.count, by: 100) {
                let batch = Array(group[start..<min(start + 100, group.count)])
                _ = try await saveShare(session, files: batch, parent: parent, to: folderId, cookie: cookie, attempts: 60)
            }
        }
    }
}

// MARK: - My Drive management

extension QuarkFamilyConfig {
    /// UC drive pages (list / quota / personal drive download fallback) use the uc-cloud-drive client UA; Quark keeps apiUA
    var driveUA: String {
        platform == .uc
            ? "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) uc-cloud-drive/1.6.1 Chrome/100.0.4896.160 Electron/18.3.5.16-b62cf9c50d Safari/537.36 Channel/ucpan_other_ch"
            : apiUA
    }
    /// Quark's file management APIs carry uc_param_str; UC's don't
    var manageExtra: String { platform == .quark ? "&uc_param_str=" : "" }
}

extension QuarkFamilyResolver: DriveManager {
    public var driveRootId: String { "0" }
    public var driveCapabilities: DriveCapabilities { .all }

    public func listDrive(_ folderId: String) async throws -> [ShareFile] {
        guard let cookie = await freshCookie() else { throw config.platform.loginRequired }
        let parent = folderId.nilIfBlank ?? "0"
        var all: [ShareFile] = []
        for page in 1...100 {
            let req = HTTPRequest.get(url("/1/clouddrive/file/sort", Self.driveListQuery(config, parent: parent, page: page)),
                                      headers: driveHeaders(cookie))
            let data = try await callData(req, cookie: cookie)
            let items = Self.parseDriveItems(data, parent: parent)
            all += items
            if items.count < 100 { break }
        }
        return all
    }

    public func driveDownloadLink(_ file: ShareFile) async throws -> DownloadLink {
        guard !file.isDirectory else { throw CloudnError("Folders can't be downloaded directly") }
        guard let cookie = await freshCookie() else { throw config.platform.loginRequired }
        if config.platform == .uc, FileNames.kind(of: file.name) == .video,
           let preview = try? await ucVideoLinkViaShare(file, cookie: cookie) {
            // UC replaces videos with a promo for non-members: automatically create a 1-day share and use the share-state video_preview for the original-quality direct link
            return preview
        }
        do {
            return try await personalLink(file, cookie: cookie)
        } catch {
            guard config.platform == .uc else { throw error }
            // UC falls back to the personal drive channel
            return try await ucCloudLink(file, cookie: cookie)
        }
    }

    public func createFolder(_ name: String, in parentId: String) async throws {
        guard let cookie = await freshCookie() else { throw config.platform.loginRequired }
        _ = try await createFolder(name, parent: parentId.nilIfBlank ?? "0", cookie: cookie)
    }

    public func rename(_ file: ShareFile, to name: String) async throws {
        guard let cookie = await freshCookie() else { throw config.platform.loginRequired }
        _ = try await callData(.postJSON(url("/1/clouddrive/file/rename", config.manageExtra),
                                         ["fid": file.fid, "file_name": name] as [String: Any], headers: apiHeaders(cookie)), cookie: cookie)
    }

    public func move(_ files: [ShareFile], to folderId: String) async throws {
        guard !files.isEmpty else { return }
        guard let cookie = await freshCookie() else { throw config.platform.loginRequired }
        let body: [String: Any] = ["action_type": 1, "to_pdir_fid": folderId, "filelist": files.map(\.fid), "exclude_fids": [String]()]
        let data = try await callData(.postJSON(url("/1/clouddrive/file/move", config.manageExtra), body, headers: apiHeaders(cookie)), cookie: cookie)
        _ = try await waitTask(data["task_id"].string, cookie: cookie, attempts: 10)
    }

    public func delete(_ files: [ShareFile]) async throws {
        guard !files.isEmpty else { return }
        guard let cookie = await freshCookie() else { throw config.platform.loginRequired }
        let body: [String: Any] = ["action_type": 2, "filelist": files.map(\.fid), "exclude_fids": [String]()]
        let data = try await callData(.postJSON(url("/1/clouddrive/file/delete", config.manageExtra), body, headers: apiHeaders(cookie)), cookie: cookie)
        _ = try await waitTask(data["task_id"].string, cookie: cookie, attempts: 10)
    }

    /// Share without an access code
    public func createShare(_ files: [ShareFile], expiry: ShareExpiry) async throws -> DriveShareLink {
        guard !files.isEmpty else { throw CloudnError("Select files to share") }
        let expiredType = try Self.expiredType(expiry)
        guard let cookie = await freshCookie() else { throw config.platform.loginRequired }
        let shareId = try await createShareId(files, expiredType: expiredType, cookie: cookie)
        let info = try await shareInfo(shareId, cookie: cookie)
        let link = info["share_url"].string
        guard !link.isEmpty else { throw CloudnError("No share link returned") }
        return DriveShareLink(url: link, pwd: info["passcode"].string)
    }

    public func quota() async -> DriveQuota? {
        guard let cookie = await freshCookie() else { return nil }
        var headers: [(String, String)] = [("Cookie", cookie), ("User-Agent", config.driveUA)]
        if config.platform == .uc { headers += [("Origin", config.webOrigin), ("Referer", config.referer)] }
        guard let r = try? await client.send(.get(url("/1/clouddrive/member", "&fetch_subscribe=true&_ch=home"), headers: headers)),
              let json = r.json else { return nil }
        await absorbCookies(r, cookie: cookie)
        return Self.parseQuota(json)
    }

    // MARK: Management helpers

    /// file/sort query string (Quark also carries uc_param_str / fetch_all_file / fetch_risk_file_name)
    static func driveListQuery(_ config: QuarkFamilyConfig, parent: String, page: Int) -> String {
        if config.platform == .quark {
            return "&uc_param_str=&pdir_fid=\(parent.urlQueryEncoded)&_page=\(page)&_size=100&_fetch_total=1" +
                "&_fetch_sub_dirs=0&_sort=file_type:asc,updated_at:desc&fetch_all_file=1&fetch_risk_file_name=1"
        }
        return "&pdir_fid=\(parent.urlQueryEncoded)&_page=\(page)&_size=100&_fetch_total=1" +
            "&_fetch_sub_dirs=0&_sort=file_type%3Aasc%2Cupdated_at%3Adesc"
    }

    static func parseDriveItems(_ data: JSON, parent: String) -> [ShareFile] {
        data["list"].array.map { item -> ShareFile in
            let isDir = item["dir"].bool || item["isdir"].int == 1
            return ShareFile(fid: item["fid"].string, name: item.string("file_name", "fname"), size: isDir ? 0 : item["size"].int64,
                             isDirectory: isDir, parentId: item["pdir_fid"].string.nilIfBlank ?? parent,
                             modified: item["updated_at"].string)
        }
    }

    /// /1/clouddrive/share request body; url_type 1 = no access code, expired_type 1 never / 2 one day / 3 seven days / 4 thirty days
    /// expired_type: 1 never, 2 one day, 3 seven days, 4 thirty days
    static func expiredType(_ expiry: ShareExpiry) throws -> Int {
        switch expiry.days {
        case 0: return 1
        case 1: return 2
        case 7: return 3
        case 30: return 4
        default: throw CloudnError("This drive doesn't support a share expiry of \"\(expiry.label)\"")
        }
    }

    static func shareCreateBody(_ platform: SharePlatform, fids: [String], title: String, expiredType: Int) -> [String: Any] {
        var body: [String: Any] = ["fid_list": fids, "title": title.nilIfBlank ?? "Shared files", "url_type": 1, "expired_type": expiredType]
        if platform == .uc {
            body["public_search"] = 1
        } else {
            body["support_error_code"] = ["41060"]
        }
        return body
    }

    static func shareTitle(_ files: [ShareFile]) -> String {
        files.count == 1 ? files[0].name : "Share of \(files.count) files"
    }

    /// /1/clouddrive/member: data.use_capacity / total_capacity
    static func parseQuota(_ json: JSON) -> DriveQuota? {
        let data = json["data"]
        guard data.isObject, data.has("total_capacity") else { return nil }
        return DriveQuota(used: data["use_capacity"].int64, total: data["total_capacity"].int64)
    }

    private func driveHeaders(_ cookie: String) -> [(String, String)] {
        [("Cookie", cookie), ("User-Agent", config.driveUA), ("Origin", config.webOrigin), ("Referer", config.referer)]
    }

    /// Personal drive links: the download API with only fids (Quark: the same path as the save fallback; UC: the entry=ft high-speed channel)
    private func personalLink(_ file: ShareFile, cookie: String) async throws -> DownloadLink {
        let r = try await client.send(.postJSON(config.downloadURL, ["fids": [file.fid]], headers: apiHeaders(cookie)))
        await absorbCookies(r, cookie: cookie)
        let current = await freshCookieNoRefresh() ?? cookie
        return try parseLink(r, file: file, headers: loginDownloadHeaders(current)) { _, m in m }
    }

    /// UC personal drive download channel (not entry=ft)
    private func ucCloudLink(_ file: ShareFile, cookie: String) async throws -> DownloadLink {
        let r = try await client.send(.postJSON(url("/1/clouddrive/file/download", "&sys=win32&ve=1.6.1"), ["fids": [file.fid]], headers: [
            ("Cookie", cookie), ("User-Agent", config.driveUA), ("Origin", config.webOrigin), ("Referer", config.referer),
            ("Content-Type", "application/json;charset=UTF-8")
        ]))
        await absorbCookies(r, cookie: cookie)
        let current = await freshCookieNoRefresh() ?? cookie
        return try parseLink(r, file: file, headers: loginDownloadHeaders(current)) { _, m in m }
    }

    /// UC video: create a 1-day share without an access code → share/password for pwd_id → parse the share → video_preview original-quality direct link
    private func ucVideoLinkViaShare(_ file: ShareFile, cookie: String) async throws -> DownloadLink? {
        let shareId = try await createShareId([file], expiredType: 2, cookie: cookie)
        // share_id is the internal id; share parsing needs the public pwd_id
        let info = try? await shareInfo(shareId, cookie: cookie)
        let pwdId = info?["pwd_id"].string.nilIfBlank ?? shareId
        let session = try await openSession(ParsedShare(shareId: pwdId, pwd: nil, platform: config.platform, url: ""), pwd: nil)
        let items = try await list(session, dirId: "0")
        guard let target = items.first(where: { $0.fid == file.fid }) ?? items.first(where: { !$0.isDirectory }) else { return nil }
        guard let link = try await ucVideoPreview(session, file: target, cookie: cookie) else { return nil }
        return DownloadLink(fileName: file.name, url: link.url, size: link.size, headers: link.headers)
    }

    /// Creating a share is an async task: poll task_id until share_id
    private func createShareId(_ files: [ShareFile], expiredType: Int, cookie: String) async throws -> String {
        let body = Self.shareCreateBody(config.platform, fids: files.map(\.fid), title: Self.shareTitle(files), expiredType: expiredType)
        let data = try await callData(.postJSON(url("/1/clouddrive/share", config.manageExtra), body, headers: apiHeaders(cookie)), cookie: cookie)
        let taskId = data["task_id"].string
        guard !taskId.isEmpty else { throw CloudnError("Failed to create the share") }
        guard let task = try await waitTask(taskId, cookie: cookie, attempts: 15) else { throw CloudnError("Creating the share timed out; try again later") }
        let shareId = task["share_id"].string
        guard !shareId.isEmpty else { throw CloudnError("Failed to create the share: no share id returned") }
        return shareId
    }

    /// share/password: share_id → share_url / passcode / pwd_id
    private func shareInfo(_ shareId: String, cookie: String) async throws -> JSON {
        try await callData(.postJSON(url("/1/clouddrive/share/password", config.manageExtra), ["share_id": shareId],
                                     headers: apiHeaders(cookie)), cookie: cookie)
    }

    /// Poll /1/clouddrive/task until done, returning the task data; nil on timeout; nil right away if task_id is empty
    private func waitTask(_ taskId: String, cookie: String, attempts: Int) async throws -> JSON? {
        guard !taskId.isEmpty else { return nil }
        for _ in 0..<attempts {
            if let r = try? await client.send(.get(url("/1/clouddrive/task", "&task_id=\(taskId.urlQueryEncoded)&retry_index=0"), headers: apiHeaders(cookie))),
               let json = r.json, json["status"].int == 200 {
                let data = json["data"]
                if data["finished_at"].int64 > 0 || data["status"].int == 2 { return data }
            }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        return nil
    }
}

// MARK: - Upload to My Drive (based on OpenList drivers/quark_uc, AGPL-3.0)

extension QuarkFamilyResolver: DriveUploader {
    static let ossUA = "aliyun-sdk-js/6.6.1 Chrome 98.0.4758.80 on Windows 10 64-bit"
    static let uploadMime = "application/octet-stream"

    /// upload/pre → update/hash (instant upload) → for each chunk ask the server for an OSS signature, then PUT → merge (with callback) → upload/finish
    public func upload(_ file: URL, name: String, to folderId: String, progress: UploadProgress) async throws {
        guard let cookie = await freshCookie() else { throw config.platform.loginRequired }
        let size = FileChunks.size(of: file)
        var md5 = MD5Hasher(), sha1 = SHA1Hasher()
        try FileChunks.scan(file, progress: progress.hashing(total: size)) { _, d in md5.update(d); sha1.update(d) }
        let md5Hex = Crypto.hex(md5.finalize()), sha1Hex = Crypto.hex(sha1.finalize())
        let headers = apiHeaders(cookie) + [("Referer", config.referer)]

        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let pre = try await callRaw(.postJSON(url("/1/clouddrive/file/upload/pre"), [
            "ccp_hash_update": true, "dir_name": "", "file_name": name, "format_type": Self.uploadMime,
            "l_created_at": now, "l_updated_at": now, "pdir_fid": folderId.nilIfBlank ?? "0", "size": size
        ] as [String: Any], headers: headers), cookie: cookie)
        let data = pre["data"]
        if data["finish"].bool { progress(.finishing, 1); return }
        let taskId = data["task_id"].string
        let hash = try await callRaw(.postJSON(url("/1/clouddrive/file/update/hash"),
                                               ["md5": md5Hex, "sha1": sha1Hex, "task_id": taskId], headers: headers), cookie: cookie)
        if hash["data"]["finish"].bool { progress(.finishing, 1); return }

        let ticket = OSSTicket(bucket: data["bucket"].string, objectKey: data["obj_key"].string, uploadId: data["upload_id"].string,
                               authInfo: data["auth_info"].string, host: Self.host(of: data["upload_url"].string),
                               callbackURL: data["callback"]["callbackUrl"].string, callbackBody: data["callback"]["callbackBody"].string)
        let partSize = max(pre["metadata"]["part_size"].int64, 100 * 1024)
        let parts = UploadUtil.parts(size: size, partSize: partSize)
        var etags: [String] = []
        var sent: Int64 = 0
        for (i, part) in parts.enumerated() {
            let n = i + 1
            let t = UploadUtil.httpDate()
            let meta = "PUT\n\n\(Self.uploadMime)\n\(t)\nx-oss-date:\(t)\nx-oss-user-agent:\(Self.ossUA)\n" +
                "/\(ticket.bucket)/\(ticket.objectKey)?partNumber=\(n)&uploadId=\(ticket.uploadId)"
            let auth = try await ossAuth(meta, ticket: ticket, taskId: taskId, cookie: cookie, headers: headers)
            let base = sent
            let r = try await client.upload(HTTPRequest(url: ticket.objectURL + "?partNumber=\(n)&uploadId=\(ticket.uploadId)", method: "PUT",
                                                        headers: [("Authorization", auth), ("Content-Type", Self.uploadMime),
                                                                  ("Referer", config.referer), ("x-oss-date", t),
                                                                  ("x-oss-user-agent", Self.ossUA)]),
                                            body: .file(file, offset: part.offset, length: part.length)) { done in
                progress(.uploading, Double(base + done) / Double(max(1, size)))
            }
            guard r.isSuccess, let etag = r.header("ETag") else { throw CloudnError("Chunk upload failed (HTTP \(r.status))") }
            etags.append(etag)
            sent += part.length
        }

        progress(.finishing, 0)
        let xml = Self.completeXML(etags)
        let contentMD5 = Data(MD5Hasher.digest(Data(xml.utf8))).base64EncodedString()
        let callback = Data(OrderedJSON.object([("callbackUrl", .string(ticket.callbackURL)),
                                                ("callbackBody", .string(ticket.callbackBody))]).text.utf8).base64EncodedString()
        let t = UploadUtil.httpDate()
        let meta = "POST\n\(contentMD5)\napplication/xml\n\(t)\nx-oss-callback:\(callback)\nx-oss-date:\(t)\nx-oss-user-agent:\(Self.ossUA)\n" +
            "/\(ticket.bucket)/\(ticket.objectKey)?uploadId=\(ticket.uploadId)"
        let auth = try await ossAuth(meta, ticket: ticket, taskId: taskId, cookie: cookie, headers: headers)
        let done = try await client.upload(HTTPRequest(url: ticket.objectURL + "?uploadId=\(ticket.uploadId)", method: "POST",
                                                       headers: [("Authorization", auth), ("Content-MD5", contentMD5),
                                                                 ("Content-Type", "application/xml"), ("Referer", config.referer),
                                                                 ("x-oss-callback", callback), ("x-oss-date", t), ("x-oss-user-agent", Self.ossUA)]),
                                           body: .data(Data(xml.utf8)))
        guard done.isSuccess else { throw CloudnError("Merging chunks failed (HTTP \(done.status))") }
        _ = try await callRaw(.postJSON(url("/1/clouddrive/file/upload/finish"), ["obj_key": ticket.objectKey, "task_id": taskId],
                                        headers: headers), cookie: cookie)
        progress(.finishing, 1)
        // The server stores asynchronously; wait a moment before refreshing the list
        try? await Task.sleep(nanoseconds: 1_000_000_000)
    }

    struct OSSTicket {
        let bucket: String
        let objectKey: String
        let uploadId: String
        let authInfo: String
        let host: String
        let callbackURL: String
        let callbackBody: String

        var objectURL: String { "https://\(bucket).\(host)/\(UploadUtil.encodePath(objectKey))" }
    }

    /// Server-side signing: hand the string to sign to upload/auth and get Authorization back
    private func ossAuth(_ meta: String, ticket: OSSTicket, taskId: String, cookie: String, headers: [(String, String)]) async throws -> String {
        let json = try await callRaw(.postJSON(url("/1/clouddrive/file/upload/auth"),
                                               ["auth_info": ticket.authInfo, "auth_meta": meta, "task_id": taskId], headers: headers),
                                     cookie: cookie)
        let key = json["data"]["auth_key"].string
        guard !key.isEmpty else { throw CloudnError("Failed to get the upload signature") }
        return key
    }

    /// Checks status like callData but returns the whole response (the chunk size is in top-level metadata)
    private func callRaw(_ req: HTTPRequest, cookie: String) async throws -> JSON {
        let r = try await client.send(req)
        await absorbCookies(r, cookie: cookie)
        guard let json = r.json, json.isObject else { throw CloudnError("Failed to parse the response (HTTP \(r.status))") }
        guard json["status"].int == 200 else {
            let msg = json["message"].string
            throw CloudnError(msg.isEmpty ? "Upload failed (HTTP \(r.status))" : msg, code: json["code"].int)
        }
        return json
    }

    static func host(of uploadURL: String) -> String {
        var s = uploadURL
        for p in ["https://", "http://"] where s.hasPrefix(p) { s.removeFirst(p.count) }
        return s.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    static func completeXML(_ etags: [String]) -> String {
        var s = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<CompleteMultipartUpload>\n"
        for (i, e) in etags.enumerated() { s += "<Part>\n<PartNumber>\(i + 1)</PartNumber>\n<ETag>\(e)</ETag>\n</Part>\n" }
        return s + "</CompleteMultipartUpload>"
    }
}
