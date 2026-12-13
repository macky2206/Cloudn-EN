// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Lanzou Cloud anonymous share parsing: share page HTML → folder paging (filemoreajax) / single file → ajaxm for download params → probe the direct link.
// Signed-in "My Drive": cookie → mydisk.php for uid/vei → doupload.php tasks; personal file downloads first get a share link via task=22, then go through share link fetching.
// Protocol details based on YunX's (AGPL-3.0) LanzouApi; My Drive management based on YunX's (AGPL-3.0) LanzouCloudViewModel.
import Foundation

public final class LanzouResolver: ShareResolver, @unchecked Sendable {
    public var platform: SharePlatform { .lanzou }
    public var supportsGuestDownload: Bool { true }

    static let ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
    static let hostRx = Rx(#"^(?:[a-z0-9-]+\.)*(?:lanzou[a-z0-9-]*|lan[zs]o[ux])\.(?:com|net|org|cn)$"#, ignoreCase: true)

    private let credentials: CredentialStore
    private let client: HTTPClient
    private let cookies = CookieJar()
    private let pages = PageCache()
    private let login = LoginCache()

    public init(credentials: CredentialStore = NoCredentials(), client: HTTPClient = .shared) {
        self.credentials = credentials
        self.client = client
    }

    struct Page: Sendable {
        let shareURL: String
        let origin: String
        let title: String
        let isFolder: Bool
        let needsPwd: Bool
        let html: String
        let folderParams: (lx: String, fid: String, t: String, k: String)?
        let displaySize: Int64
    }

    private actor PageCache {
        var pages: [String: Page] = [:]
        func get(_ k: String) -> Page? { pages[k] }
        func set(_ k: String, _ p: Page) { pages[k] = p }
    }

    /// Personal drive doupload params (uid / vei) cached per login cookie
    private actor LoginCache {
        var key = ""
        var uid = ""
        var vei = ""
        func get(_ k: String) -> (uid: String, vei: String)? { !k.isEmpty && k == key && !uid.isEmpty ? (uid, vei) : nil }
        func set(_ k: String, uid u: String, vei v: String) { key = k; uid = u; vei = v }
        func clear() { key = ""; uid = ""; vei = "" }
    }

    /// Cookies recorded per host (acw_sc__v2 challenge and down_ip)
    private actor CookieJar {
        var jar: [String: [String: String]] = [:]
        func set(_ host: String, _ name: String, _ value: String) { jar[host, default: [:]][name] = value }
        func header(_ host: String, extra: String? = nil) -> String {
            var parts = (jar[host] ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
            if let extra, !extra.isEmpty { parts.append(extra) }
            return parts.joined(separator: "; ")
        }
    }

    public static func isLanzouHost(_ host: String) -> Bool { hostRx.matches(host) }

    static func normalize(_ url: String) -> String {
        var u = url.trimmed
        if u.lowercased().hasPrefix("http://") { u = "https://" + u.dropFirst(7) }
        u = u.substringBefore("#")
        while u.hasSuffix("/") { u.removeLast() }
        return u
    }

    // MARK: ShareResolver

    public func openSession(_ share: ParsedShare, pwd: String?) async throws -> ShareSession {
        let effectivePwd = pwd?.nilIfBlank ?? share.pwd ?? ""
        let page = try await resolvePage(share.url)
        if page.needsPwd && effectivePwd.isEmpty {
            throw CloudnError("This Lanzou share needs an access code; enter it and resolve again")
        }
        await pages.set(page.shareURL, page)
        return ShareSession(platform: .lanzou, shareId: page.shareURL, stoken: effectivePwd, title: page.title, rootId: "")
    }

    public func list(_ session: ShareSession, dirId: String) async throws -> [ShareFile] {
        guard let page = await pages.get(session.shareId) else { throw CloudnError("The Lanzou share session expired; resolve again") }
        if !page.isFolder {
            return [ShareFile(fid: page.shareURL, name: page.title, size: page.displaySize, isDirectory: false, token: page.shareURL)]
        }
        return try await listFolder(page, pwd: session.stoken)
    }

    public func downloadLink(_ session: ShareSession, file: ShareFile) async throws -> DownloadLink {
        let pwd = session.stoken.nilIfBlank
        // Files in a folder each have their own share page (token is its URL); parse that page before getting download params
        let page: Page
        if let cached = await pages.get(file.token), !cached.isFolder {
            page = cached
        } else {
            page = try await resolvePage(file.token)
            await pages.set(page.shareURL, page)
        }
        return try await link(for: page, file: file, pwd: page.needsPwd ? pwd : nil)
    }

    // MARK: Share page

    func resolvePage(_ shareURL: String) async throws -> Page {
        let normalized = Self.normalize(shareURL)
        let html = try await fetchFollowingLanzou(normalized)
        guard let u = URL(string: normalized), let host = u.host else { throw CloudnError("Invalid Lanzou share link") }
        let origin = "https://\(host)"
        let needsPwd = html.contains("请输入密码") || html.contains("id=\"pwbox\"") || html.contains("input_password") || html.contains("密码不正确")
        let isFolder = html.contains("filemoreajax") || html.contains("class=\"filemore\"") || html.contains("file_more")
        var params: (String, String, String, String)?
        if isFolder, let lx = Self.jsVar(html, "lx") ?? Self.jsVarRaw(html, "lx"),
           let t = Self.jsVar(html, "t") ?? Self.indirectVar(html, "t"),
           let k = Self.jsVar(html, "k") ?? Self.indirectVar(html, "k") {
            let fid = Self.jsVar(html, "fid") ?? Self.jsVarRaw(html, "fid") ?? u.lastPathComponent
            params = (lx, fid, t, k)
        }
        let sizeRx = Rx(#"(?:文件大小|大小)\s*[:：]\s*(?:<[^>]+>\s*)*([\d.]+\s*[KMGT]?)"#, ignoreCase: true)
        let displaySize = sizeRx.first(in: html).map(ByteFormat.parseDisplay) ?? 0
        let title = Self.extractTitle(html)
        return Page(shareURL: normalized, origin: origin, title: title.isEmpty ? "Lanzou share" : title, isFolder: isFolder,
                    needsPwd: needsPwd, html: html, folderParams: params, displaySize: displaySize)
    }

    private func listFolder(_ page: Page, pwd: String) async throws -> [ShareFile] {
        guard let p = page.folderParams else { throw CloudnError("Lanzou share paging error; try again") }
        var all: [ShareFile] = []
        var seen = Set<String>()
        var pg = 1
        var retries = 0
        while pg <= 500 {
            let json: JSON
            do {
                json = try await formPostJSON("\(page.origin)/filemoreajax.php", [
                    ("lx", p.lx), ("fid", p.fid), ("uid", Self.jsVar(page.html, "uid") ?? ""), ("pg", String(pg)),
                    ("rep", "0"), ("t", p.t), ("k", p.k), ("up", "1"), ("vip", "0"), ("webfoldersign", ""), ("pwd", pwd)
                ], referer: page.shareURL, origin: page.origin)
            } catch {
                retries += 1
                if retries > 2 { throw CloudnError("Too many requests to Lanzou; try again later") }
                try await Task.sleep(nanoseconds: 400_000_000)
                continue
            }
            switch json["zt"].int {
            case 1: break
            case 2: return all
            case 3: throw CloudnError("Wrong Lanzou access code; check it and resolve again")
            case 4:
                // Rate limited: wait a moment and retry the same page
                retries += 1
                if retries > 3 { throw CloudnError("Too many requests to Lanzou; try again later") }
                try await Task.sleep(nanoseconds: 1_200_000_000)
                continue
            default:
                let info = json["info"].string
                throw CloudnError(info.isEmpty ? "Lanzou parsing failed; check the share link and access code and try again" : "Lanzou: \(info)")
            }
            let items = json["text"].array
            if items.isEmpty { break }
            var added = 0
            for item in items {
                let id = item["id"].string
                guard !id.isEmpty, seen.insert(id).inserted else { continue }
                let name = item.string("name_all", "name")
                all.append(ShareFile(fid: id, name: name, size: ByteFormat.parseDisplay(item["size"].string), isDirectory: false,
                                     token: "\(page.origin)/\(id)", modified: item["time"].string))
                added += 1
            }
            if added == 0 { break }
            pg += 1
            retries = 0
            // Lanzou rate-limits consecutive paging strictly
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        return all
    }

    // MARK: Fetching direct links

    private func link(for page: Page, file: ShareFile, pwd: String?) async throws -> DownloadLink {
        var html = page.html
        // Files without a password: the real download params are in a same-origin iframe page
        if let src = Rx(#"<iframe[^>]+src=["']([^"']+)["']"#).first(in: html) {
            let iframe = VideoHTTP.absolutize(base: page.origin + "/", src)
            guard URL(string: iframe)?.host?.lowercased() == URL(string: page.shareURL)?.host?.lowercased() else {
                throw CloudnError("Unexpected Lanzou download page URL; check the share link")
            }
            html = try await fetchPage(iframe, referer: page.shareURL)
        }
        guard let fileId = Rx(#"(?:ajaxm|ajaxfile)\.php\?file=(\d+)"#).first(in: html) ?? Rx(#"file=(\d+)"#).first(in: html) else {
            throw CloudnError("Lanzou parsing failed; check the share link and access code and try again")
        }
        let ajaxURL = Self.ajaxURL(html, origin: page.origin, fileId: fileId, withPwd: pwd != nil)
        guard let sign = Self.jsVar(html, "wp_sign") ?? Self.jsVar(html, "skdklds") ?? Self.jsVar(html, "sign") ?? Self.inputValue(html, "sign") else {
            throw CloudnError("The Lanzou share page is missing download params; resolve again")
        }
        var fields: [(String, String)] = [("action", "downprocess"), ("sign", sign)]
        if let pwd {
            fields += [("p", pwd), ("kd", "1")]
        } else {
            let key = Self.jsVar(html, "ajaxdata") ?? Self.jsVar(html, "websignkey") ?? Self.inputValue(html, "websignkey") ?? ""
            fields += [("signs", Self.jsVar(html, "signs") ?? key), ("websignkey", key), ("websign", Self.jsVar(html, "websign") ?? ""),
                       ("kd", Self.jsVarRaw(html, "kdns") ?? "1"), ("ves", "1")]
        }
        let json = try await formPostJSON(ajaxURL, fields, referer: page.shareURL, origin: page.origin)
        try Self.validateAjax(json)
        let dom = json["dom"].string
        let rel = json["url"].string
        guard !dom.isEmpty, !rel.isEmpty, !rel.hasPrefix("/"), !rel.contains("://"),
              let domURL = URL(string: dom), let domHost = domURL.host else {
            throw CloudnError("Lanzou parsing failed; check the share link and access code and try again")
        }
        let jump = "https://\(domHost)/file/\(rel)"
        let (finalURL, size) = try await probe(jump, shareOrigin: page.origin)
        let nodeOrigin = URL(string: finalURL).flatMap { $0.host }.map { "https://\($0)" } ?? "https://pan.lanzoui.com"
        let name = file.name.isEmpty ? json["inf"].string : file.name
        return DownloadLink(fileName: name.isEmpty ? page.title : name, url: finalURL, size: size > 0 ? size : file.size,
                            headers: ["User-Agent": Self.ua, "Referer": nodeOrigin + "/", "Cookie": "down_ip=1"])
    }

    /// Follow the download node's redirects, handling the acw_sc__v2 challenge and the "verify and download" page; returns the real direct link and size
    private func probe(_ jump: String, shareOrigin: String) async throws -> (String, Int64) {
        var url = jump
        var visited = Set<String>()
        var challenged = Set<String>()
        var confirmed = Set<String>()
        for _ in 0..<8 {
            guard let host = URL(string: url)?.host else { throw CloudnError("The Lanzou download URL is temporarily unavailable; try again later") }
            guard visited.insert(url).inserted else { throw CloudnError("The Lanzou download URL redirects in a loop; resolve again") }
            let r = try await client.send(HTTPRequest(url: url, method: "HEAD", headers: await nodeHeaders(host: host, shareOrigin: shareOrigin), followRedirects: false))
            switch r.status {
            case 300..<400:
                guard let loc = r.header("Location") else { throw CloudnError("The Lanzou download URL is temporarily unavailable; try again later") }
                url = VideoHTTP.absolutize(base: url, loc)
            case 200, 206:
                if (r.header("Content-Type") ?? "").contains("text/html") {
                    let body = try await client.send(HTTPRequest(url: url, headers: await nodeHeaders(host: host, shareOrigin: shareOrigin))).text
                    if let challenge = Self.challengeCookie(body) {
                        guard challenged.insert(host).inserted else { throw CloudnError("Lanzou requires further verification; try again later") }
                        await cookies.set(host, "acw_sc__v2", challenge)
                        visited.remove(url)
                        continue
                    }
                    if body.contains("验证并下载"), confirmed.insert(host).inserted, let next = try await submitVerify(url, html: body) {
                        url = next
                        continue
                    }
                    throw CloudnError("Lanzou returned a verification page; try again later")
                }
                var size = Self.totalSize(r)
                if size <= 0 { size = try await rangeProbe(url, host: host, shareOrigin: shareOrigin) }
                return (url, size)
            case 403, 404, 410: throw CloudnError("The Lanzou download URL expired; resolve again later")
            case 429: throw CloudnError("Too many Lanzou download requests; try again later")
            default:
                let size = try await rangeProbe(url, host: host, shareOrigin: shareOrigin)
                if size > 0 { return (url, size) }
                throw CloudnError("The Lanzou download URL is temporarily unavailable; try again later")
            }
        }
        throw CloudnError("The Lanzou download URL is temporarily unavailable; try again later")
    }

    private func nodeHeaders(host: String, shareOrigin: String) async -> [(String, String)] {
        [("User-Agent", Self.ua), ("Referer", shareOrigin + "/"), ("Cookie", await cookies.header(host, extra: "down_ip=1"))]
    }

    private func rangeProbe(_ url: String, host: String, shareOrigin: String) async throws -> Int64 {
        var h = await nodeHeaders(host: host, shareOrigin: shareOrigin)
        h.append(("Range", "bytes=0-0"))
        let r = try await client.send(HTTPRequest(url: url, headers: h, followRedirects: false))
        return Self.totalSize(r)
    }

    /// New confirmation page: data : { 'file':'…','el':el,'sign':'…' }; wait 2 seconds, then POST ajax.php
    private func submitVerify(_ nodeURL: String, html: String) async throws -> String? {
        guard let u = URL(string: nodeURL), let host = u.host else { return nil }
        let block = Rx(#"data\s*:\s*\{([^{}]*)\}"#, dotAll: true).allMatches(in: html).map { $0[1] }
            .first(where: { $0.contains("'file'") || $0.contains("\"file\"") })
        guard let file = block.flatMap({ Rx(#"['"]?file['"]?\s*:\s*['"]([^'"]+)['"]"#).first(in: $0) })
                ?? Rx(#"name=["']file["'][^>]*value=["']([^"']+)["']"#).first(in: html),
              let sign = block.flatMap({ Rx(#"['"]?sign['"]?\s*:\s*['"]([^'"]+)['"]"#).first(in: $0) })
                ?? Self.jsVar(html, "sign") ?? Self.inputValue(html, "sign") else { return nil }
        try await Task.sleep(nanoseconds: 2_000_000_000)
        let ajax = URL(string: "ajax.php", relativeTo: u)?.absoluteString ?? "https://\(host)/ajax.php"
        let json = try await formPostJSON(ajax, [("file", file), ("el", "2"), ("sign", sign)], referer: nodeURL, origin: "https://\(host)")
        let next = json["url"].string
        guard json["zt"].int == 1, !next.isEmpty else { throw CloudnError(next.isEmpty ? "Lanzou requires further verification; try again later" : next) }
        if next == "?SignError" { throw CloudnError("The Lanzou download verification expired; resolve again") }
        return next
    }

    // MARK: HTTP

    private func fetchFollowingLanzou(_ start: String) async throws -> String {
        var current = start
        var challenged = Set<String>()
        for _ in 0..<8 {
            guard let host = URL(string: current)?.host else { throw CloudnError("Invalid Lanzou share link") }
            var headers: [(String, String)] = [("User-Agent", Self.ua), ("Referer", current)]
            let c = await cookies.header(host)
            if !c.isEmpty { headers.append(("Cookie", c)) }
            let r = try await client.send(HTTPRequest(url: current, headers: headers, followRedirects: false))
            if (300..<400).contains(r.status) {
                guard let loc = r.header("Location") else { throw CloudnError("Lanzou page redirect error") }
                let next = VideoHTTP.absolutize(base: current, loc)
                guard let nextHost = URL(string: next)?.host, Self.isLanzouHost(nextHost) else { throw CloudnError("Invalid Lanzou share link") }
                current = next
                continue
            }
            let body = r.text
            if let challenge = Self.challengeCookie(body) {
                guard challenged.insert(host).inserted else { throw CloudnError("Lanzou requires further verification; try again later") }
                await cookies.set(host, "acw_sc__v2", challenge)
                continue
            }
            if body.contains("文件取消分享了") || body.contains("文件已取消") || (body.contains("不存在") && !body.contains("filemore")) {
                throw CloudnError("The Lanzou file's share was cancelled or it doesn't exist")
            }
            if body.contains("请求过于频繁") { throw CloudnError("Too many requests to Lanzou; try again later") }
            return body
        }
        throw CloudnError("Too many Lanzou page redirects; resolve again")
    }

    private func fetchPage(_ url: String, referer: String) async throws -> String {
        let host = URL(string: url)?.host ?? ""
        var headers: [(String, String)] = [("User-Agent", Self.ua), ("Referer", referer)]
        let c = await cookies.header(host)
        if !c.isEmpty { headers.append(("Cookie", c)) }
        let r = try await client.send(HTTPRequest(url: url, headers: headers))
        guard r.isSuccess else { throw CloudnError("The Lanzou file's share was cancelled or it doesn't exist") }
        return r.text
    }

    private func formPostJSON(_ url: String, _ fields: [(String, String)], referer: String, origin: String) async throws -> JSON {
        let host = URL(string: url)?.host ?? ""
        var headers: [(String, String)] = [("User-Agent", Self.ua), ("Referer", referer), ("Origin", origin), ("X-Requested-With", "XMLHttpRequest")]
        let c = await cookies.header(host)
        if !c.isEmpty { headers.append(("Cookie", c)) }
        let r = try await client.send(.postForm(url, fields, headers: headers, followRedirects: false))
        if r.status == 429 { throw CloudnError("Too many requests to Lanzou; try again later") }
        guard let json = r.json, json.isObject else {
            if r.text.trimmed.hasPrefix("<") { throw CloudnError("Lanzou returned a verification page; try again later") }
            throw CloudnError("Unexpected response from the Lanzou parsing service (HTTP \(r.status)); try again later")
        }
        return json
    }

    // MARK: Pure functions (for unit tests)

    static func validateAjax(_ json: JSON) throws {
        if json["zt"].int == 1 { return }
        let inf = json["inf"].string
        if inf.contains("密码") || inf.contains("提取码") { throw CloudnError("Wrong Lanzou access code; check it and resolve again") }
        if ["不存在", "取消", "过期", "删除"].contains(where: inf.contains) { throw CloudnError("The Lanzou file's share was cancelled or it doesn't exist") }
        if ["频繁", "次数", "稍后"].contains(where: inf.contains) { throw CloudnError("Too many requests to Lanzou; try again later") }
        throw CloudnError("Lanzou parsing failed; check the share link and access code and try again")
    }

    static func totalSize(_ r: HTTPResponse) -> Int64 {
        if let cr = r.header("Content-Range"), let total = Int64(cr.substringAfterLast("/").trimmed) { return total }
        if r.status == 200, let len = r.header("Content-Length").flatMap({ Int64($0.trimmed) }) { return len }
        return 0
    }

    static func extractTitle(_ html: String) -> String {
        if let t = Rx(#"<title>([^<]*)</title>"#).first(in: html) {
            let clean = t.replacingOccurrences(of: " - 蓝奏云", with: "").replacingOccurrences(of: "蓝奏云", with: "").trimmed
            if !clean.isEmpty && !clean.contains("密码") && !clean.contains("文件") { return clean }
        }
        if let n = Rx(#"class=["']n["']>([^<]+)<"#).first(in: html) { return n.trimmed }
        if let n = Rx(#"<div[^>]*class=["']b["'][^>]*>\s*<span>([^<]+)</span>"#).first(in: html) { return n.trimmed }
        if let n = Rx(#"var\s+filename\s*=\s*['"]([^'"]+)['"]"#).first(in: html) { return n }
        if let n = Rx(#"<div[^>]*id=["']filenajax["'][^>]*>([^<]+)<"#).first(in: html) { return n.trimmed }
        return ""
    }

    static func jsVar(_ html: String, _ name: String) -> String? {
        Rx(#"(?:(?:var|let|const)\s+)?\b"# + Rx.escape(name) + #"\s*=\s*['"]([^'"]*)['"]"#).first(in: html)
    }

    static func jsVarRaw(_ html: String, _ name: String) -> String? {
        Rx(#"(?:var|let|const)\s+"# + Rx.escape(name) + #"\s*=\s*([^;,\n\r]+)"#).first(in: html)?
            .trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
    }

    /// Indirect references like 't':varName in folder pages: find the variable name in data first, then take that variable's value
    static func indirectVar(_ html: String, _ key: String) -> String? {
        guard let varName = Rx(#"['"]"# + Rx.escape(key) + #"['"]\s*:\s*([A-Za-z_][A-Za-z0-9_]*)"#).first(in: html) else { return nil }
        return jsVar(html, varName)
    }

    static func inputValue(_ html: String, _ name: String) -> String? {
        Rx(#"<input[^>]*name=["']"# + Rx.escape(name) + #"["'][^>]*value=["']([^"']*)["']"#).first(in: html)
            ?? Rx(#"<input[^>]*value=["']([^"']*)["'][^>]*name=["']"# + Rx.escape(name) + #"["']"#).first(in: html)
    }

    static func ajaxURL(_ html: String, origin: String, fileId: String, withPwd: Bool) -> String {
        if let d = jsVar(html, "domain1"), d.contains("/ajax") { return d }
        if let d = jsVar(html, "domain2"), d.contains("/ajax") { return d }
        if let abs = Rx(#"https?://[^'"\s]+/(?:ajaxm|ajaxfile)\.php\?file=\d+"#).first(in: html, group: 0) { return abs }
        if let rel = Rx(#"['"](/?(?:ajaxm|ajaxfile)\.php\?file=\d+)['"]"#).first(in: html) {
            return origin + (rel.hasPrefix("/") ? rel : "/" + rel)
        }
        return withPwd ? "\(origin)/ajaxfile.php?file=\(fileId)" : "\(origin)/ajaxm.php?file=\(fileId)"
    }

    static func challengeCookie(_ source: String) -> String? {
        guard let arg1 = Rx(#"\barg1\s*=\s*'([0-9A-Fa-f]{40})'"#).first(in: source) else { return nil }
        return acwScV2(arg1)
    }

    /// acw_sc__v2: the 40-hex-digit arg1 is reordered by fixed positions and XORed byte by byte with a mask (a public fixed transform, no page script is run)
    static func acwScV2(_ arg1: String) -> String {
        let pos = [15, 35, 29, 24, 33, 16, 1, 38, 10, 9, 19, 31, 40, 27, 22, 23, 25, 13, 6, 11,
                   39, 18, 20, 8, 14, 21, 32, 26, 2, 30, 7, 4, 17, 5, 3, 28, 34, 37, 12, 36]
        let mask = Array("3000176000856006061501533003690027800375")
        let chars = Array(arg1)
        var q = [Character](repeating: "0", count: pos.count)
        for (x, ch) in chars.enumerated() {
            for (z, p) in pos.enumerated() where p == x + 1 { q[z] = ch }
        }
        var out = ""
        var i = 0
        while i + 2 <= q.count && i + 2 <= mask.count {
            let a = Int(String(q[i..<i + 2]), radix: 16) ?? 0
            let b = Int(String(mask[i..<i + 2]), radix: 16) ?? 0
            out += String(format: "%02x", a ^ b)
            i += 2
        }
        return out
    }
}

// MARK: My Drive management

extension LanzouResolver: DriveManager {
    static let diskOrigin = "https://pc.woozooo.com"
    static let rootFolder = "-1"
    static let folderPrefix = "d:"
    static let filePrefix = "f:"

    public var driveRootId: String { Self.rootFolder }
    /// No quota API; folders can't be moved (move reports this separately)
    public var driveCapabilities: DriveCapabilities { .all }

    /// Folders (task=47, all at once) + files (task=5, paged by pg)
    public func listDrive(_ folderId: String) async throws -> [ShareFile] {
        let folder = Self.folderArg(folderId)
        let folderJSON = try await doupload([("task", "47"), ("folder_id", folder)], allowEnd: true)
        var all = Self.parseFolders(folderJSON, parent: folderId)
        var seen = Set<String>()
        for pg in 1...1000 {
            let json = try await doupload([("task", "5"), ("folder_id", folder), ("pg", String(pg))], allowEnd: true)
            let files = Self.parseFiles(json, parent: folderId)
            var added = 0
            for f in files where seen.insert(f.fid).inserted { all.append(f); added += 1 }
            if files.isEmpty || added == 0 { break }
        }
        return all
    }

    /// Lanzou has no personal drive direct-link API: first get the file's share link via task=22, then fetch the link through the anonymous share
    public func driveDownloadLink(_ file: ShareFile) async throws -> DownloadLink {
        guard !file.isDirectory else { throw CloudnError("Folders can't be downloaded directly") }
        let json = try await doupload([("task", "22"), ("file_id", Self.rawId(file.fid))])
        guard let info = Self.parseShareInfo(json, folder: false) else { throw CloudnError("Lanzou returned no share link") }
        let page = try await resolvePage(info.url)
        guard !page.isFolder else { throw CloudnError("Lanzou share page error; try again later") }
        await pages.set(page.shareURL, page)
        let target = ShareFile(fid: page.shareURL, name: file.name, size: file.size, isDirectory: false, token: page.shareURL)
        return try await link(for: page, file: target, pwd: page.needsPwd ? info.pwd.nilIfBlank : nil)
    }

    public func createFolder(_ name: String, in parentId: String) async throws {
        let json = try await doupload([("task", "2"), ("parent_id", Self.folderArg(parentId)), ("folder_name", name), ("folder_description", "")])
        guard Rx(#"^\d+$"#).matches(json["text"].string) else { throw CloudnError("Lanzou returned no info for the new folder; refresh to check") }
    }

    public func rename(_ file: ShareFile, to name: String) async throws {
        if file.isDirectory {
            _ = try await doupload([("task", "4"), ("folder_id", Self.rawId(file.fid)), ("folder_name", name), ("folder_description", "")])
        } else {
            _ = try await doupload([("task", "46"), ("file_id", Self.rawId(file.fid)), ("file_name", name), ("type", "2")])
        }
    }

    /// Files can only be moved one at a time
    public func move(_ files: [ShareFile], to folderId: String) async throws {
        if files.contains(where: \.isDirectory) { throw CloudnError("Lanzou Cloud doesn't support moving folders yet") }
        let target = Self.folderArg(folderId)
        for f in files { _ = try await doupload([("task", "20"), ("folder_id", target), ("file_id", Self.rawId(f.fid))]) }
    }

    public func delete(_ files: [ShareFile]) async throws {
        for f in files {
            if f.isDirectory {
                _ = try await doupload([("task", "3"), ("folder_id", Self.rawId(f.fid))])
            } else {
                _ = try await doupload([("task", "6"), ("file_id", Self.rawId(f.fid))])
            }
        }
    }

    /// Lanzou share links have no expiry
    public var shareExpiryOptions: [ShareExpiry] { [.forever] }

    /// Files task=22, folders task=18 (both use the file_id param); only one item can be shared at a time
    public func createShare(_ files: [ShareFile], expiry: ShareExpiry) async throws -> DriveShareLink {
        guard let file = files.first else { throw CloudnError("Select files to share") }
        try expiry.require(in: shareExpiryOptions)
        guard files.count == 1 else { throw CloudnError("Lanzou can only share one file or folder at a time") }
        let json = try await doupload([("task", file.isDirectory ? "18" : "22"), ("file_id", Self.rawId(file.fid))])
        guard let info = Self.parseShareInfo(json, folder: file.isDirectory) else { throw CloudnError("Lanzou returned no share link") }
        return DriveShareLink(url: info.url, pwd: info.enabled ? info.pwd : "")
    }

    // MARK: Account and requests

    /// Login cookie + uid / vei from mydisk.php
    private func diskAccount() async throws -> (cookie: String, uid: String, vei: String) {
        guard let cookie = await credentials.cookie(for: .lanzou)?.nilIfBlank else { throw SharePlatform.lanzou.loginRequired }
        if let cached = await login.get(cookie) { return (cookie, cached.uid, cached.vei) }
        guard let params = await LanzouAccount.loginParams(cookie: cookie, client: client) else {
            throw CloudnError("Lanzou login expired; sign in again on the \"Me\" tab")
        }
        await login.set(cookie, uid: params.uid, vei: params.vei)
        return (cookie, params.uid, params.vei)
    }

    /// Common doupload.php request; with allowEnd, zt==2 (end of list) also counts as success
    private func doupload(_ fields: [(String, String)], allowEnd: Bool = false) async throws -> JSON {
        let acc = try await diskAccount()
        let url = "\(Self.diskOrigin)/doupload.php?uid=\(acc.uid)&vei=\(acc.vei.formEncoded)"
        let headers: [(String, String)] = [("Cookie", acc.cookie), ("User-Agent", Self.ua), ("Referer", Self.diskOrigin + "/mydisk.php"),
                                           ("Origin", Self.diskOrigin), ("X-Requested-With", "XMLHttpRequest")]
        let r = try await client.send(.postForm(url, fields, headers: headers))
        if r.status == 401 || r.status == 403 {
            await login.clear()
            throw CloudnError("Lanzou login expired; sign in again on the \"Me\" tab")
        }
        guard let json = r.json, json.isObject else { throw CloudnError("Lanzou file operation failed; check permissions and file type on the official site") }
        do {
            try Self.checkDoupload(json, allowEnd: allowEnd)
        } catch let e as CloudnError where e.code == 9 {
            await login.clear()
            throw e
        }
        return json
    }

    // MARK: Pure functions (for unit tests)

    static func rawId(_ id: String) -> String {
        if id.hasPrefix(folderPrefix) { return String(id.dropFirst(folderPrefix.count)) }
        if id.hasPrefix(filePrefix) { return String(id.dropFirst(filePrefix.count)) }
        return id
    }

    /// Folder param: strip the prefix; an empty string means the root -1
    static func folderArg(_ id: String) -> String { rawId(id).nilIfBlank ?? rootFolder }

    static func checkDoupload(_ json: JSON, allowEnd: Bool) throws {
        let zt = json.has("zt") ? json["zt"].int : -1
        if zt == 1 || (zt == 2 && allowEnd) { return }
        switch zt {
        case 4: throw CloudnError("Too many requests to Lanzou; try again later", code: 4)
        case 9: throw CloudnError("Lanzou login expired; sign in again on the \"Me\" tab", code: 9)
        default:
            let info = json["info"].isObject ? "" : json["info"].string
            throw CloudnError(info.isEmpty ? "Lanzou file operation failed (\(zt)); check permissions and file type on the official site" : "Lanzou: \(info)", code: zt)
        }
    }

    static func parseFolders(_ json: JSON, parent: String) -> [ShareFile] {
        json["text"].array.compactMap { (item: JSON) -> ShareFile? in
            let id = item.string("fol_id", "id")
            guard !id.isEmpty else { return nil }
            return ShareFile(fid: folderPrefix + id, name: item.string("name", "name_all"), size: 0, isDirectory: true,
                             parentId: parent, modified: item["time"].string)
        }
    }

    static func parseFiles(_ json: JSON, parent: String) -> [ShareFile] {
        json["text"].array.compactMap { (item: JSON) -> ShareFile? in
            let id = item["id"].string
            guard !id.isEmpty else { return nil }
            return ShareFile(fid: filePrefix + id, name: item.string("name_all", "name"), size: ByteFormat.parseDisplay(item["size"].string),
                             isDirectory: false, parentId: parent, modified: item["time"].string)
        }
    }

    /// info from task=22 / 18: files take f_id, folders new_url; is_newd is the share domain; onof == "1" means an access code is enabled
    static func parseShareInfo(_ json: JSON, folder: Bool) -> (url: String, pwd: String, enabled: Bool)? {
        let info = json["info"]
        guard info.isObject else { return nil }
        let raw = (folder ? info.string("new_url", "f_id") : info.string("f_id", "new_url")).trimmed
        guard !raw.isEmpty else { return nil }
        let pwd = info["pwd"].string
        let enabled = info.has("onof") ? info["onof"].string == "1" : !pwd.isEmpty
        return (shareURL(raw, domain: info["is_newd"].string.trimmed), pwd, enabled)
    }

    static func shareURL(_ raw: String, domain: String) -> String {
        if raw.contains("://") { return raw }
        let base = domain.isEmpty ? "https://pan.lanzoui.com" : (domain.contains("://") ? domain : "https://" + domain)
        var origin = base
        if let u = URL(string: base), let host = u.host { origin = (u.scheme ?? "https") + "://" + host }
        var path = raw
        while path.hasPrefix("/") { path.removeFirst() }
        return origin + "/" + path
    }
}

// MARK: - Upload to My Drive (html5up.php, based on OpenList drivers/lanzou, AGPL-3.0)

extension LanzouResolver: DriveUploader {
    /// Regular accounts: 100MB per file; file type is decided by the server (most videos, images etc. aren't allowed)
    public var uploadSizeLimit: Int64? { 100 << 20 }

    public func upload(_ file: URL, name: String, to folderId: String, progress: UploadProgress) async throws {
        let acc = try await diskAccount()
        let size = FileChunks.size(of: file)
        guard size <= 100 << 20 else { throw CloudnError("Regular Lanzou Cloud accounts allow at most 100MB per file") }
        let form = MultipartForm(fields: [("task", "1"), ("vie", "2"), ("ve", "2"), ("id", "WU_FILE_0"), ("name", name),
                                          ("folder_id_bb_n", Self.folderArg(folderId))])
        let body = try form.write(fileField: "upload_file", fileName: name, file: file)
        defer { try? FileManager.default.removeItem(at: body) }
        let total = FileChunks.size(of: body)
        let r = try await client.upload(HTTPRequest(url: Self.diskOrigin + "/html5up.php", method: "POST",
                                                    headers: [("Cookie", acc.cookie), ("User-Agent", Self.ua),
                                                              ("Referer", Self.diskOrigin + "/mydisk.php"), ("Origin", Self.diskOrigin),
                                                              ("Content-Type", form.contentType)]),
                                        body: .file(body, offset: 0, length: total)) { done in
            progress(.uploading, Double(done) / Double(max(1, total)))
        }
        guard let json = r.json, json.isObject else { throw CloudnError("Lanzou upload failed (HTTP \(r.status)); the file type may not be allowed") }
        try Self.checkDoupload(json, allowEnd: false)
        progress(.finishing, 1)
    }
}
