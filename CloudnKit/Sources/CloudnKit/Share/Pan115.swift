// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// 115 Drive share parsing: share/snap listing → share/downurl for direct links; when the web side refuses large files (50029),
// a signed-in user saves to a temp folder, then uses the encrypted "desktop client" API proapi.115.com/app/chrome/downurl for the link, cleaning up after the download.
// Protocol details based on YunX's (AGPL-3.0) Pan115Api / Pan115Crypto / Pan115ResolveRepository.
// My Drive management based on YunX (AGPL-3.0): files listing, files/add / batch_rename / move, rb/delete,
// share/send + updateshare to create shares, files/index_info for quota; direct links try the desktop API first, falling back to files/download.
import Foundation

public final class Pan115Resolver: ShareResolver, @unchecked Sendable {
    public var platform: SharePlatform { .pan115 }
    public var supportsGuestDownload: Bool { true }

    public static let loginURL = "https://115.com/"
    public static let webUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/127.0.0.0 Safari/537.36"
    public static let cookieDomains = ["115.com"]
    static let referer = "https://115.com/"
    static let tempDirName = "Cloudn temp saves"
    static let pageLimit = 100

    private let credentials: CredentialStore
    let client: HTTPClient
    private let apiBase: String
    private let state = State()

    /// 115 checks the client version: a too-old version in the UA gets 50029 right away, so the version is pulled from the official API
    private actor State {
        var clientVersion = "36.0.1"
        var versionFetched = false
        /// The "public share" agreement (user/allow_protocol) has been accepted
        var protocolAllowed = false
        func setVersion(_ v: String) { clientVersion = v }
        func markProtocolAllowed() -> Bool {
            defer { protocolAllowed = true }
            return protocolAllowed
        }
        func markFetched() -> Bool {
            defer { versionFetched = true }
            return versionFetched
        }
    }

    public init(credentials: CredentialStore, client: HTTPClient = .shared, apiBase: String = "https://webapi.115.com") {
        self.credentials = credentials
        self.client = client
        self.apiBase = apiBase
    }

    private func loginCookie() async -> String? {
        guard let c = await credentials.cookie(for: .pan115), Self.isValidCookie(c) else { return nil }
        return c
    }

    public static func isValidCookie(_ cookie: String) -> Bool {
        CookieUtil.value(of: "UID", in: cookie)?.isEmpty == false
    }

    // MARK: ShareResolver

    public func openSession(_ share: ParsedShare, pwd: String?) async throws -> ShareSession {
        let code = pwd?.nilIfBlank ?? share.pwd ?? ""
        // Probe the root first: validates the access code and gets the sharer's UID (direct links' user_id can only be the sharer) and title
        let data = try await snap(share.shareId, code: code, cid: "0", offset: 0, cookie: await loginCookie() ?? "")
        let uid = data["userinfo"]["user_id"].string
        let title = data["shareinfo"]["share_title"].string
        return ShareSession(platform: .pan115, shareId: share.shareId, stoken: "\(code)|\(uid)",
                            title: title.isEmpty ? "115 Drive share" : title, rootId: "0")
    }

    public func list(_ session: ShareSession, dirId: String) async throws -> [ShareFile] {
        let (code, _) = Self.decodeToken(session.stoken)
        let cookie = await loginCookie() ?? ""
        var all: [ShareFile] = []
        var offset = 0
        while offset < 100_000 {
            let data = try await snap(session.shareId, code: code, cid: dirId.nilIfBlank ?? "0", offset: offset, cookie: cookie)
            let files = Self.parseShareFiles(data["list"].array)
            all += files
            offset += files.count
            let total = data["count"].int
            if files.isEmpty || files.count < Self.pageLimit || (total > 0 && all.count >= total) { break }
        }
        return all
    }

    public func downloadLink(_ session: ShareSession, file: ShareFile) async throws -> DownloadLink {
        let (code, uid) = Self.decodeToken(session.stoken)
        guard !uid.isEmpty else { throw CloudnError("Missing the sharer's ID; resolve the share link again") }
        let cookie = await loginCookie()
        await refreshClientVersion()
        do {
            return try await shareDownURL(session.shareId, code: code, uid: uid, file: file, cookie: cookie ?? "")
        } catch {
            // The web side refuses direct links for large files; if signed in, use "save + desktop API"
            guard let cookie else {
                if let e = error as? CloudnError, e.code == 50029 || e.code == 50028 {
                    throw CloudnError("This file is large and 115 only issues direct links to clients: sign in to 115 Drive on the \"Me\" tab and try again", code: e.code)
                }
                throw error
            }
            return try await viaTempTransfer(session.shareId, code: code, file: file, cookie: cookie)
        }
    }

    /// cleanupToken = "<temp root cid>|<this subfolder cid>"
    public func cleanup(token: String) async {
        let parts = token.components(separatedBy: "|")
        guard parts.count == 2, let cookie = await loginCookie() else { return }
        _ = try? await post(apiBase + "/rb/delete", [("pid", parts[0]), ("fid[0]", parts[1]), ("ignore_warn", "1")], cookie: cookie)
    }

    // MARK: Account

    /// Validate the cookie: when signed in, data is the masked phone number
    public func fetchNickname(cookie: String) async -> String? {
        guard let json = try? await get(apiBase + "/user/info?ct=json", cookie: cookie), Self.ok(json) else { return nil }
        return json["data"].string.nilIfBlank ?? "115 Drive user"
    }

    // MARK: Sharing

    private func snap(_ shareCode: String, code: String, cid: String, offset: Int, cookie: String) async throws -> JSON {
        let url = apiBase + "/share/snap?share_code=\(shareCode.formEncoded)&receive_code=\(code.formEncoded)" +
            "&offset=\(offset)&limit=\(Self.pageLimit)&asc=0&cid=\(cid.formEncoded)&format=json"
        let json = try await get(url, cookie: cookie, referer: Self.shareReferer(shareCode, code))
        try Self.check(json, fallback: "Failed to get the share list")
        return json["data"]
    }

    /// share/downurl: requires the client UA; the response headers issue a path-bound CDN cookie that downloads must carry
    private func shareDownURL(_ shareCode: String, code: String, uid: String, file: ShareFile, cookie: String) async throws -> DownloadLink {
        var url = apiBase + "/share/downurl?dl=1&user_id=\(uid.formEncoded)&share_code=\(shareCode.formEncoded)&file_id=\(file.fid.formEncoded)"
        if !code.isEmpty { url += "&receive_code=\(code.formEncoded)" }
        let ua = await clientUA()
        let r = try await client.send(.get(url, headers: headers(cookie: cookie, referer: Self.shareReferer(shareCode, code), ua: ua)))
        guard let json = r.json, json.isObject else { throw CloudnError("Failed to parse the response (HTTP \(r.status))") }
        try Self.check(json, fallback: "Failed to get the download link")
        let data = json["data"]
        let link = data["file_url_302"].string.nilIfBlank ?? data["file_url"].string.nilIfBlank ?? data["url"]["url"].string
        guard !link.isEmpty else { throw CloudnError("115 returned no download link") }
        return DownloadLink(fileName: file.name, url: link, size: Int64(data["fs"].string) ?? file.size,
                            headers: downloadHeaders(login: cookie, cdn: Self.cdnCookie(r.header("Set-Cookie")), ua: ua))
    }

    /// Save to "Cloudn temp saves/tr_<unique>" → claim the pickcode by file name → fetch the link via the desktop API; cleanupToken is cleaned up after the download
    private func viaTempTransfer(_ shareCode: String, code: String, file: ShareFile, cookie: String) async throws -> DownloadLink {
        let root = try await listPersonal(cid: "0", cookie: cookie)
        let tempRoot: String
        if let existing = root.first(where: { $0.isDirectory && $0.name == Self.tempDirName }) {
            tempRoot = existing.fid
        } else {
            tempRoot = try await createDir(Self.tempDirName, parent: "0", cookie: cookie)
        }
        let sub = try await createDir("tr_\(Int64(Date().timeIntervalSince1970 * 1000))_\(Int.random(in: 0..<1_000_000))", parent: tempRoot, cookie: cookie)
        let cleanupToken = "\(tempRoot)|\(sub)"
        do {
            let json = try await post(apiBase + "/share/receive", [("share_code", shareCode), ("receive_code", code), ("file_id", file.fid), ("cid", sub)],
                                      cookie: cookie)
            try Self.check(json, fallback: "Save failed")
            // receive doesn't return the new file id: list the destination folder and claim by file name
            var saved: ShareFile?
            for attempt in 0..<6 where saved == nil {
                if attempt > 0 { try await Task.sleep(nanoseconds: 500_000_000) }
                saved = (try? await listPersonal(cid: sub, cookie: cookie))?.first { !$0.isDirectory && Self.matches($0.name, file.name) }
            }
            guard let saved, !saved.token.isEmpty else { throw CloudnError("The shared file wasn't found after saving; try again later") }
            let link = try await appDownloadLink(pickCode: saved.token, cookie: cookie)
            return DownloadLink(fileName: file.name, url: link.url, size: link.size > 0 ? link.size : file.size,
                                headers: link.headers, cleanupToken: cleanupToken)
        } catch {
            await Task.detached { [self] in await cleanup(token: cleanupToken) }.value
            throw error
        }
    }

    /// When a file with the same name exists, 115 names it "name(1).ext"
    static func matches(_ candidate: String, _ name: String) -> Bool {
        if candidate == name { return true }
        let ext = name.contains(".") ? name.substringAfterLast(".") : ""
        let base = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
        guard candidate.hasPrefix(base + "(") else { return false }
        return ext.isEmpty ? candidate.hasSuffix(")") : candidate.hasSuffix(")." + ext)
    }

    private func listPersonal(cid: String, cookie: String) async throws -> [ShareFile] {
        try await personalPage(cid: cid, offset: 0, cookie: cookie).files
    }

    /// One page of the personal drive (newest uploads first): files are parsed entries, items the raw count (for paging), total the folder's total
    private func personalPage(cid: String, offset: Int, cookie: String) async throws -> (files: [ShareFile], items: Int, total: Int) {
        let url = apiBase + "/files?aid=1&cid=\(cid.formEncoded)&o=user_ptime&asc=0&offset=\(offset)&show_dir=1&limit=\(Self.pageLimit)" +
            "&snap=0&natsort=1&record_open_time=1&count_folders=1&format=json"
        let json = try await get(url, cookie: cookie)
        try Self.check(json, fallback: "Failed to get the file list")
        let items = json["data"].array
        return (Self.parsePersonalFiles(items), items.count, json["count"].int)
    }

    /// Subfolders of a folder in the personal drive (offset paging; folders come first, so stop at the first file)
    private func personalFolders(_ cid: String, cookie: String) async throws -> [ShareFile] {
        var all: [ShareFile] = []
        var offset = 0
        while offset < 20_000 {
            let url = apiBase + "/files?aid=1&cid=\(cid.formEncoded)&o=file_name&asc=1&offset=\(offset)&show_dir=1&limit=\(Self.pageLimit)" +
                "&snap=0&natsort=1&count_folders=1&format=json"
            let json = try await get(url, cookie: cookie)
            try Self.check(json, fallback: "Failed to get folders")
            let items = json["data"].array
            let folders = items.filter { $0["fid"].string.isEmpty && !$0["cid"].string.isEmpty }
            all += folders.map { ShareFile(fid: $0["cid"].string, name: $0["n"].string, size: 0, isDirectory: true, parentId: cid) }
            offset += items.count
            if items.count < Self.pageLimit || folders.count < items.count { break }
        }
        return all
    }

    private func createDir(_ name: String, parent: String, cookie: String, fallback: String = "Failed to create the temp folder") async throws -> String {
        let json = try await post(apiBase + "/files/add", [("pid", parent), ("cname", name)], cookie: cookie)
        try Self.check(json, fallback: fallback)
        let cid = json["cid"].string.nilIfBlank ?? json["data"]["cid"].string
        guard !cid.isEmpty else { throw CloudnError(fallback) }
        return cid
    }

    /// Desktop API: data = encrypt({"pickcode":…}); the response data is decrypted with the same key
    private func appDownloadLink(pickCode: String, cookie: String) async throws -> DownloadLink {
        let key = (0..<16).map { _ in UInt8.random(in: 0...255) }
        let payload = OrderedJSON.object([("pickcode", .string(pickCode))]).text
        let ua = await clientUA()
        let url = "https://proapi.115.com/app/chrome/downurl?t=\(Int64(Date().timeIntervalSince1970))"
        let r = try await client.send(.postForm(url, [("data", Pan115Crypto.encode(payload, key: key))],
                                                headers: headers(cookie: cookie, referer: Self.referer, ua: ua)))
        guard let json = r.json, json.isObject else { throw CloudnError("Failed to parse the response (HTTP \(r.status))") }
        try Self.check(json, fallback: "Failed to get the download link")
        guard let plain = Pan115Crypto.decode(json["data"].string, key: key), let decoded = JSON(text: plain),
              let info = decoded.keys.map({ decoded[$0] }).first(where: { $0["url"].isObject }) else {
            throw CloudnError("The 115 desktop API returned no download link")
        }
        let link = info["url"]["url"].string
        guard !link.isEmpty else { throw CloudnError("The 115 desktop API returned no download link") }
        return DownloadLink(fileName: info["file_name"].string, url: link, size: info["file_size"].int64,
                            headers: downloadHeaders(login: cookie, cdn: Self.cdnCookie(r.header("Set-Cookie")), ua: ua))
    }

    // MARK: Requests

    func refreshClientVersion() async {
        guard !(await state.markFetched()) else { return }
        guard let json = try? await get("https://appversion.115.com/1/web/1.0/api/chrome", cookie: "") else { return }
        let v = json["data"]["win"]["version_code"].string.trimmed
        if !v.isEmpty, v.count <= 16, v.first?.isNumber == true, v.allSatisfy({ $0.isNumber || $0 == "." }) {
            await state.setVersion(v)
        }
    }

    func clientUA() async -> String {
        let version = await state.clientVersion
        return "Mozilla/5.0 115Browser/\(version)"
    }

    func headers(cookie: String, referer: String, ua: String = Pan115Resolver.webUA) -> [(String, String)] {
        var h: [(String, String)] = [("User-Agent", ua), ("Accept", "application/json, text/plain, */*"),
                                     ("X-Requested-With", "XMLHttpRequest"), ("Referer", referer)]
        if !cookie.isEmpty { h.append(("Cookie", cookie)) }
        return h
    }

    private func downloadHeaders(login: String, cdn: String?, ua: String) -> [String: String] {
        let cookie = [login, cdn ?? ""].filter { !$0.isEmpty }.joined(separator: "; ")
        var h = ["User-Agent": ua, "Referer": Self.referer]
        if !cookie.isEmpty { h["Cookie"] = cookie }
        return h
    }

    private func get(_ url: String, cookie: String, referer: String = Pan115Resolver.referer) async throws -> JSON {
        let r = try await client.send(.get(url, headers: headers(cookie: cookie, referer: referer)))
        guard let json = r.json, json.isObject else { throw CloudnError("Failed to parse the response (HTTP \(r.status))") }
        return json
    }

    private func post(_ url: String, _ fields: [(String, String)], cookie: String) async throws -> JSON {
        let r = try await client.send(.postForm(url, fields, headers: headers(cookie: cookie, referer: Self.referer)))
        guard let json = r.json, json.isObject else { throw CloudnError("Failed to parse the response (HTTP \(r.status))") }
        return json
    }

    // MARK: Parsing

    static func shareReferer(_ shareCode: String, _ code: String) -> String {
        code.isEmpty ? "https://115cdn.com/s/\(shareCode)" : "https://115cdn.com/s/\(shareCode)?password=\(code)&"
    }

    static func decodeToken(_ token: String) -> (code: String, uid: String) {
        guard let i = token.firstIndex(of: "|") else { return (token, "") }
        return (String(token[..<i]), String(token[token.index(after: i)...]))
    }

    /// Personal drive list: folders have no fid (own id in cid, parent in pid); a file's cid is its parent, pc is the pickcode
    static func parsePersonalFiles(_ items: [JSON]) -> [ShareFile] {
        items.compactMap { item in
            let fid = item["fid"].string
            let isDir = fid.isEmpty
            let id = isDir ? item["cid"].string : fid
            guard !id.isEmpty else { return nil }
            return ShareFile(fid: id, name: item["n"].string, size: isDir ? 0 : item["s"].int64, isDirectory: isDir,
                             parentId: isDir ? item["pid"].string : item["cid"].string, token: item["pc"].string,
                             modified: item["t"].string)
        }
    }

    /// Share list: fc == 0 is a folder (id from cid), otherwise a file (id from fid)
    static func parseShareFiles(_ items: [JSON]) -> [ShareFile] {
        items.compactMap { item in
            let fid = item["fid"].string
            let isDir = item.has("fc") ? item["fc"].int == 0 : fid.isEmpty
            let id = isDir ? item["cid"].string : fid
            guard !id.isEmpty else { return nil }
            return ShareFile(fid: id, name: item["n"].string, size: isDir ? 0 : item["s"].int64, isDirectory: isDir,
                             parentId: isDir ? item["pid"].string : item["cid"].string, modified: item["t"].string)
        }
    }

    /// Pick the Set-Cookie whose path is bound to the object path (the direct-link CDN only accepts it), otherwise the first one
    static func cdnCookie(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let entries = Rx(#",\s*(?=[^;,\s=]+=)"#).replacing(in: raw, with: "\n").split(separator: "\n").map(String.init)
        var fallback: String?
        for entry in entries {
            let pair = entry.substringBefore(";").trimmed
            guard let eq = pair.firstIndex(of: "="), eq != pair.startIndex else { continue }
            let name = pair[..<eq].lowercased()
            if ["expires", "path", "domain", "max-age", "samesite"].contains(name) { continue }
            if fallback == nil { fallback = pair }
            if let path = Rx(#"(?:^|[;\s])path=([^;]+)"#, ignoreCase: true).first(in: entry)?.trimmed, !path.isEmpty, path != "/" {
                return pair
            }
        }
        return fallback
    }

    static func ok(_ json: JSON) -> Bool { json["state"].bool }

    static func check(_ json: JSON, fallback: String) throws {
        guard !ok(json) else { return }
        let errno = json.has("errno") ? json["errno"].int : json["errNo"].int
        let message: String
        switch errno {
        case 990001: message = "115 login expired; sign in again on the \"Me\" tab"
        case 4100012: message = "This share needs an access code; enter it and try again"
        case 4100008: message = "Wrong access code; check it and try again"
        case 4100026: message = "The share link doesn't exist or was deleted"
        case 990009: message = "The previous operation hasn't finished; try again later"
        default: message = json.string("error", "msg").nilIfBlank ?? fallback
        }
        throw CloudnError(message, code: errno)
    }
}

/// Encryption for 115's desktop download protocol: request data = base64(RSA(key ‖ symmetrically transformed plaintext));
/// response base64 → restore with the RSA public key → drop the 16-byte salt → reverse the symmetric transform for the plaintext.
/// RSA on the client side is just a public-key modPow (the server "encrypts" with the private key, the public key restores it).
enum Pan115Crypto {
    static let keyTable: [UInt8] = [
        0xf0, 0xe5, 0x69, 0xae, 0xbf, 0xdc, 0xbf, 0x8a, 0x1a, 0x45, 0xe8, 0xbe, 0x7d, 0xa6, 0x73, 0xb8,
        0xde, 0x8f, 0xe7, 0xc4, 0x45, 0xda, 0x86, 0xc4, 0x9b, 0x64, 0x8b, 0x14, 0x6a, 0xb4, 0xf1, 0xaa,
        0x38, 0x01, 0x35, 0x9e, 0x26, 0x69, 0x2c, 0x86, 0x00, 0x6b, 0x4f, 0xa5, 0x36, 0x34, 0x62, 0xa6,
        0x2a, 0x96, 0x68, 0x18, 0xf2, 0x4a, 0xfd, 0xbd, 0x6b, 0x97, 0x8f, 0x4d, 0x8f, 0x89, 0x13, 0xb7,
        0x6c, 0x8e, 0x93, 0xed, 0x0e, 0x0d, 0x48, 0x3e, 0xd7, 0x2f, 0x88, 0xd8, 0xfe, 0xfe, 0x7e, 0x86,
        0x50, 0x95, 0x4f, 0xd1, 0xeb, 0x83, 0x26, 0x34, 0xdb, 0x66, 0x7b, 0x9c, 0x7e, 0x9d, 0x7a, 0x81,
        0x32, 0xea, 0xb6, 0x33, 0xde, 0x3a, 0xa9, 0x59, 0x34, 0x66, 0x3b, 0xaa, 0xba, 0x81, 0x60, 0x48,
        0xb9, 0xd5, 0x81, 0x9c, 0xf8, 0x6c, 0x84, 0x77, 0xff, 0x54, 0x78, 0x26, 0x5f, 0xbe, 0xe8, 0x1e,
        0x36, 0x9f, 0x34, 0x80, 0x5c, 0x45, 0x2c, 0x9b, 0x76, 0xd5, 0x1b, 0x8f, 0xcc, 0xc3, 0xb8, 0xf5
    ]
    static let longKey: [UInt8] = [0x78, 0x06, 0xad, 0x4c, 0x33, 0x86, 0x5d, 0x18, 0x4c, 0x01, 0x3f, 0x46]
    static let modulus = BigUInt(hex: "8686980c0f5a24c4b9d43020cd2c22703ff3f450756529058b1cf88f09b86021" +
        "36477198a6e2683149659bd122c33592fdb5ad47944ad1ea4d36c6b172aad633" +
        "8c3bb6ac6227502d010993ac967d1aef00f0c8e038de2e4d3bc2ec368af2e9f1" +
        "0a6f1eda4f7262f136420c07c331b871bf139f74f3010e3c4fe57df3afb71683")!
    static let exponent = BigUInt(0x10001)
    static let block = 128

    static func encode(_ payload: String, key: [UInt8]) -> String {
        var body = Array(payload.utf8)
        xor(&body, deriveKey(key, 4))
        body.reverse()
        xor(&body, longKey)
        return Data(rsaEncrypt(key + body)).base64EncodedString()
    }

    static func decode(_ data: String, key: [UInt8]) -> String? {
        guard let raw = Crypto.base64Decode(data), let plain = rsaDecrypt([UInt8](raw)), plain.count > 16 else { return nil }
        let salt = Array(plain[0..<16])
        var body = Array(plain[16...])
        xor(&body, deriveKey(salt, 12))
        body.reverse()
        xor(&body, deriveKey(key, 4))
        return String(decoding: body, as: UTF8.self)
    }

    /// key[i] = ((seed[i] + T[size*i]) & 0xff) ^ T[size*(size-1-i)]
    static func deriveKey(_ seed: [UInt8], _ size: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: size)
        for i in 0..<size {
            let left: UInt8 = keyTable[size * i]
            let right: UInt8 = keyTable[size * (size - 1 - i)]
            let sum: UInt8 = seed[i % seed.count] &+ left
            out[i] = sum ^ right
        }
        return out
    }

    /// Handle the len % 4 prefix first; the rest realigns from the start of the key
    static func xor(_ data: inout [UInt8], _ key: [UInt8]) {
        let offset = data.count % 4
        for i in 0..<data.count {
            data[i] ^= i < offset ? key[i % key.count] : key[(i - offset) % key.count]
        }
    }

    /// PKCS#1 v1.5-style blocks (117 bytes per block, padded with 0xff), then public-key modPow
    static func rsaEncrypt(_ input: [UInt8]) -> [UInt8] {
        var out = [UInt8]()
        var offset = 0
        while offset < input.count {
            let size = min(block - 11, input.count - offset)
            var b = [UInt8](repeating: 0xff, count: block)
            b[0] = 0
            b[1] = 2
            let separator = block - size - 1
            b[separator] = 0
            b.replaceSubrange((separator + 1)..<block, with: input[offset..<(offset + size)])
            out += BigUInt(bytes: b).power(exponent, modulus: modulus).bytes(length: block)
            offset += size
        }
        return out
    }

    static func rsaDecrypt(_ input: [UInt8]) -> [UInt8]? {
        var out = [UInt8]()
        var offset = 0
        while offset < input.count {
            let size = min(block, input.count - offset)
            let plain = BigUInt(bytes: Array(input[offset..<(offset + size)])).power(exponent, modulus: modulus).bytes(length: block)
            guard let sep = plain[2...].firstIndex(of: 0) else { return nil }
            out += plain[(sep + 1)...]
            offset += size
        }
        return out
    }
}

// MARK: - Save to My Drive

extension Pan115Resolver: ShareSaver {
    public var rootFolderId: String { "0" }

    public func listFolders(_ parentId: String) async throws -> [ShareFile] {
        guard let cookie = await loginCookie() else { throw SharePlatform.pan115.loginRequired }
        return try await personalFolders(parentId, cookie: cookie)
    }

    /// share/receive: multiple file_ids joined with commas (folders pass their cid)
    public func save(_ session: ShareSession, files: [ShareFile], to folderId: String) async throws {
        guard let cookie = await loginCookie() else { throw SharePlatform.pan115.loginRequired }
        let (code, _) = Self.decodeToken(session.stoken)
        for start in stride(from: 0, to: files.count, by: 100) {
            let ids = files[start..<min(start + 100, files.count)].map(\.fid).joined(separator: ",")
            let json = try await post(apiBase + "/share/receive",
                                      [("share_code", session.shareId), ("receive_code", code), ("file_id", ids), ("cid", folderId)],
                                      cookie: cookie)
            try Self.check(json, fallback: "Save failed")
        }
    }
}

// MARK: - My Drive

extension Pan115Resolver: DriveManager {
    public var driveRootId: String { "0" }

    /// GET /files: fetch everything with offset paging (limit is capped, so it must loop)
    public func listDrive(_ folderId: String) async throws -> [ShareFile] {
        let cookie = try await driveCookie()
        let cid = folderId.nilIfBlank ?? "0"
        var all: [ShareFile] = []
        var offset = 0
        while offset < 100_000 {
            let page = try await personalPage(cid: cid, offset: offset, cookie: cookie)
            all += page.files
            offset += page.items
            if page.items == 0 || page.items < Self.pageLimit || (page.total > 0 && offset >= page.total) { break }
        }
        return all
    }

    /// Try the encrypted desktop API first (the web side always gives 50028 for large files), falling back to the web's files/download on failure
    public func driveDownloadLink(_ file: ShareFile) async throws -> DownloadLink {
        guard !file.isDirectory else { throw CloudnError("Folders can't be downloaded directly") }
        let cookie = try await driveCookie()
        guard !file.token.isEmpty else { throw CloudnError("Missing pickcode; can't get the download link") }
        await refreshClientVersion()
        if let link = try? await appDownloadLink(pickCode: file.token, cookie: cookie) {
            return DownloadLink(fileName: file.name, url: link.url, size: link.size > 0 ? link.size : file.size, headers: link.headers)
        }
        return try await webDownloadLink(file, cookie: cookie)
    }

    public func createFolder(_ name: String, in parentId: String) async throws {
        let cookie = try await driveCookie()
        _ = try await createDir(name, parent: parentId.nilIfBlank ?? "0", cookie: cookie, fallback: "Failed to create the folder")
    }

    /// POST /files/batch_rename
    public func rename(_ file: ShareFile, to name: String) async throws {
        let cookie = try await driveCookie()
        let json = try await post(apiBase + "/files/batch_rename", Self.renameFields(id: file.fid, name: name), cookie: cookie)
        try Self.check(json, fallback: "Rename failed")
    }

    /// POST /files/move (async: when the response has move_proid, poll files/move_progress)
    public func move(_ files: [ShareFile], to folderId: String) async throws {
        let ids = files.map(\.fid).filter { !$0.isEmpty }
        guard !ids.isEmpty else { return }
        let cookie = try await driveCookie()
        let json = try await post(apiBase + "/files/move", Self.moveFields(ids: ids, to: folderId), cookie: cookie)
        try Self.check(json, fallback: "Move failed")
        let moveId = json["move_proid"].string.nilIfBlank ?? json["data"]["move_proid"].string
        guard !moveId.isEmpty else { return }
        for _ in 0..<20 {
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard let progress = try? await get(apiBase + "/files/move_progress?move_proid=\(moveId.formEncoded)", cookie: cookie),
                  Self.ok(progress), progress["data"].isObject else { return }
            let data = progress["data"]
            if data["percent"].double >= 100 || data["count"].int <= 0 { return }
        }
    }

    /// POST /rb/delete (to the recycle bin): grouped by parent folder; errno=800007 needs one more confirmation
    public func delete(_ files: [ShareFile]) async throws {
        let cookie = try await driveCookie()
        let groups = Dictionary(grouping: files.filter { !$0.fid.isEmpty }, by: { $0.parentId.nilIfBlank ?? "0" })
        for (pid, items) in groups {
            let fields = Self.deleteFields(ids: items.map(\.fid), pid: pid)
            var json = try await post(apiBase + "/rb/delete", fields, cookie: cookie)
            if Self.errorNo(json) == 800007 { json = try await post(apiBase + "/rb/delete", fields, cookie: cookie) }
            try Self.check(json, fallback: "Delete failed")
        }
    }

    public var shareExpiryOptions: [ShareExpiry] { ShareExpiry.pan115 }

    /// share/send creates the share (first accept the share agreement, ignore_warn=0 precheck) → updateshare sets the expiry (the create API has no expiry field, default 15 days)
    public func createShare(_ files: [ShareFile], expiry: ShareExpiry) async throws -> DriveShareLink {
        try expiry.require(in: shareExpiryOptions)
        let cookie = try await driveCookie()
        guard let userId = Self.userId(fromCookie: cookie) else { throw CloudnError("The login state is missing the user ID; sign in to 115 Drive again") }
        let ids = files.map(\.fid).filter { !$0.isEmpty }
        guard !ids.isEmpty else { throw CloudnError("Select files to share") }
        if !(await state.markProtocolAllowed()) {
            _ = try? await post(apiBase + "/user/allow_protocol", [("action", "pubshare")], cookie: cookie)
        }
        let idText = ids.joined(separator: ",")
        _ = try? await post(apiBase + "/share/send", [("user_id", userId), ("file_ids", idText), ("ignore_warn", "0")], cookie: cookie)
        let json = try await post(apiBase + "/share/send", [("user_id", userId), ("file_ids", idText), ("ignore_warn", "1")], cookie: cookie)
        try Self.check(json, fallback: "Failed to create the share")
        guard let link = Self.parseShareLink(json) else { throw CloudnError("Failed to create the share: the response has no share code") }
        // Failing to change the expiry doesn't affect the created share (it uses the server's default)
        _ = try? await post(apiBase + "/share/updateshare", [("share_code", link.code), ("share_duration", Self.shareDuration(expiry))], cookie: cookie)
        return link.link
    }

    /// GET /files/index_info: data.space_info.all_total / all_use
    public func quota() async -> DriveQuota? {
        guard let cookie = await loginCookie(),
              let json = try? await get(apiBase + "/files/index_info?count_space_nums=1", cookie: cookie), Self.ok(json) else { return nil }
        return Self.parseQuota(json)
    }

    func driveCookie() async throws -> String {
        guard let cookie = await loginCookie() else { throw SharePlatform.pan115.loginRequired }
        return cookie
    }

    /// Web direct link GET /files/download?pickcode= (large files give 50028); downloads must carry the CDN cookie issued in the response headers
    private func webDownloadLink(_ file: ShareFile, cookie: String) async throws -> DownloadLink {
        let ua = await clientUA()
        let url = apiBase + "/files/download?pickcode=\(file.token.formEncoded)"
        let r = try await client.send(.get(url, headers: headers(cookie: cookie, referer: Self.referer, ua: ua)))
        guard let json = r.json, json.isObject else { throw CloudnError("Failed to parse the response (HTTP \(r.status))") }
        try Self.check(json, fallback: "Failed to get the download link")
        let data = json["data"]
        let link = data["file_url"].string
        guard !link.isEmpty else { throw CloudnError("115 returned no download link") }
        let size = data["file_size"].int64
        return DownloadLink(fileName: file.name, url: link, size: size > 0 ? size : file.size,
                            headers: downloadHeaders(login: cookie, cdn: Self.cdnCookie(r.header("Set-Cookie")), ua: ua))
    }

    // MARK: Request bodies / parsing

    static func errorNo(_ json: JSON) -> Int { json.has("errno") ? json["errno"].int : json["errNo"].int }

    /// UID in the cookie looks like "<user_id>_<…>"
    static func userId(fromCookie cookie: String) -> String? {
        CookieUtil.value(of: "UID", in: cookie)?.substringBefore("_").nilIfBlank
    }

    static func renameFields(id: String, name: String) -> [(String, String)] {
        [("fid", id), ("file_name", name), ("files_new_name[\(id)]", name)]
    }

    static func moveFields(ids: [String], to pid: String) -> [(String, String)] {
        var fields: [(String, String)] = [("pid", pid.nilIfBlank ?? "0")]
        for (i, id) in ids.enumerated() { fields.append(("fid[\(i)]", id)) }
        return fields
    }

    static func deleteFields(ids: [String], pid: String) -> [(String, String)] {
        var fields: [(String, String)] = [("pid", pid.nilIfBlank ?? "0")]
        for (i, id) in ids.enumerated() { fields.append(("fid[\(i)]", id)) }
        fields.append(("ignore_warn", "1"))
        return fields
    }

    /// share/send's share info is in the inner data (the top level only has state/errno); read both levels
    /// share_duration: string number of days, "-1" = never expires
    static func shareDuration(_ expiry: ShareExpiry) -> String { expiry.isForever ? "-1" : String(expiry.days) }

    static func parseShareLink(_ json: JSON) -> (code: String, link: DriveShareLink)? {
        let data = json["data"]
        func field(_ name: String) -> String { data[name].string.nilIfBlank ?? json[name].string }
        let code = field("share_code")
        guard !code.isEmpty else { return nil }
        let url = field("share_url").nilIfBlank ?? "https://115cdn.com/s/\(code)"
        let pwd = field("receive_code").nilIfBlank ?? field("sys_receive_code")
        return (code, DriveShareLink(url: url, pwd: pwd))
    }

    static func parseQuota(_ json: JSON) -> DriveQuota? {
        let space = json["data"]["space_info"]
        guard space.isObject else { return nil }
        let total = space["all_total"]["size"].int64
        let used = space["all_use"]["size"].int64
        guard total > 0 || used > 0 else { return nil }
        return DriveQuota(used: used, total: total)
    }
}

// MARK: - Upload to My Drive (based on SheltonZhu/115driver pkg/driver/upload.go and OpenList drivers/115, AGPL-3.0)

extension Pan115Resolver: DriveUploader {
    static let uploadInfoURL = "https://proapi.115.com/app/uploadinfo"
    static let initUploadURL = "https://uplb.115.com/4.0/initupload.php"
    static let ossTokenURL = "https://uplb.115.com/3.0/gettoken.php"
    static let ossEndpoint = "oss-cn-shenzhen.aliyuncs.com"
    static let ossUA = "aliyun-sdk-android/2.9.1"
    static let uploadTokenSalt = "Qclm8MGWUv59TnrR0XPg"
    /// Up to 10MB is a single PUT (like OpenList); larger uses sequential chunks
    static let singlePutLimit: Int64 = 10 << 20
    /// STS credentials expire in about 1 hour; renewed every 50 minutes during chunking
    static let ossTokenRefresh: TimeInterval = 50 * 60

    /// Whole-file SHA-1 → uploadinfo → initupload (ec115 encrypted; on status 7 resend with a range SHA-1) → instant upload done,
    /// or gettoken for STS credentials → OSS single PUT / sequential chunks, with a 115 callback on merge to store it
    public func upload(_ file: URL, name: String, to folderId: String, progress: UploadProgress) async throws {
        let cookie = try await driveCookie()
        let size = FileChunks.size(of: file)
        // Compute digests first, then send the requests back to back: 115 instant upload is time-limited and reports sig invalid if delayed
        var sha1 = SHA1Hasher()
        try FileChunks.scan(file, progress: progress.hashing(total: size)) { _, d in sha1.update(d) }
        let fileId = Crypto.hex(sha1.finalize()).uppercased()

        // The version in appversion, token and UA must match, so take one snapshot here
        await refreshClientVersion()
        let version = await state.clientVersion
        let ua = "Mozilla/5.0 115Browser/\(version)"
        let account = try await uploadAccount(cookie: cookie, ua: ua)
        if account.sizeLimit > 0 && size > account.sizeLimit {
            throw CloudnError("The file exceeds 115's single-file upload limit (\(Self.sizeText(account.sizeLimit)))")
        }

        let target = "U_1_" + (folderId.nilIfBlank ?? "0")
        var signKey = ""
        var signVal = ""
        var accepted: InitUploadTicket?
        for _ in 0..<5 {
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            let fields = Self.initUploadForm(account: account, name: name, size: size, fileId: fileId, target: target, version: version,
                                             timestamp: String(now), signKey: signKey, signVal: signVal)
            let result = try await initUpload(fields, timestamp: now, cookie: cookie, ua: ua)
            if result.status != 7 {
                accepted = result
                break
            }
            // The server spot-checks a range of the file: send back that range's SHA-1 and resend right away with new t / token / k_ec
            guard let range = Self.parseSignCheck(result.signCheck), !result.signKey.isEmpty else {
                throw CloudnError("Invalid 115 upload check parameters (\(result.signCheck))")
            }
            signKey = result.signKey
            signVal = try Self.rangeSHA1(file, start: range.start, end: range.end)
        }
        guard let ticket = accepted else { throw CloudnError("115 upload check failed; try again later") }
        // Instant upload: the drive already has the same file
        if ticket.status == 2 {
            progress(.finishing, 1)
            return
        }
        guard ticket.status == 1, !ticket.bucket.isEmpty, !ticket.object.isEmpty else {
            throw CloudnError(ticket.statusMessage.nilIfBlank ?? "115 upload init failed (status \(ticket.status))")
        }

        var signer = try await ossSigner(cookie: cookie, ua: ua)
        var signedAt = Date()
        let callback = Self.ossCallbackHeaders(ticket)
        let bucket = ticket.bucket
        let object = ticket.object

        if size <= Self.singlePutLimit {
            let request = Self.ossRequest(signer, method: "PUT", bucket: bucket, object: object, query: [],
                                          contentType: "application/octet-stream", extra: callback)
            let r = try await client.upload(request, body: .file(file, offset: 0, length: size)) { done in
                progress(.uploading, size > 0 ? Double(done) / Double(size) : 1)
            }
            progress(.finishing, 0)
            try Self.checkOSSCallback(status: r.status, body: r.body, fallback: "Upload failed")
            progress(.finishing, 1)
            return
        }

        // Chunks: must carry sequential + x-oss-enable-sha1 so OSS computes the whole-file SHA-1 for 115's callback to verify; so chunks can only go one by one in order
        let initiateQuery: [(String, String)] = [("sequential", ""), ("uploads", ""), ("x-oss-enable-sha1", "")]
        let initiate = try await client.upload(Self.ossRequest(signer, method: "POST", bucket: bucket, object: object, query: initiateQuery,
                                                               contentType: "application/octet-stream"),
                                               body: .data(Data()))
        guard initiate.isSuccess, let uploadId = UploadUtil.xmlValue("UploadId", in: initiate.text), !uploadId.isEmpty else {
            throw Self.ossError(status: initiate.status, body: initiate.body, fallback: "Failed to initialize the multipart upload")
        }
        let parts = Self.uploadParts(size: size)
        var etags: [String] = []
        etags.reserveCapacity(parts.count)
        var sent: Int64 = 0
        for (i, part) in parts.enumerated() {
            let n = i + 1
            let base = sent
            var attempt = 0
            while true {
                if Date().timeIntervalSince(signedAt) > Self.ossTokenRefresh {
                    signer = try await ossSigner(cookie: cookie, ua: ua)
                    signedAt = Date()
                }
                let query: [(String, String)] = [("partNumber", String(n)), ("uploadId", uploadId)]
                let request = Self.ossRequest(signer, method: "PUT", bucket: bucket, object: object, query: query,
                                              contentType: "application/octet-stream")
                let r = try await client.upload(request, body: .file(file, offset: part.offset, length: part.length)) { done in
                    progress(.uploading, Double(base + done) / Double(max(1, size)))
                }
                if r.isSuccess, let etag = r.header("ETag"), !etag.isEmpty {
                    etags.append(etag)
                    break
                }
                attempt += 1
                guard attempt < 3 else { throw Self.ossError(status: r.status, body: r.body, fallback: "115 chunk \(n) upload failed") }
            }
            sent += part.length
        }

        progress(.finishing, 0)
        if Date().timeIntervalSince(signedAt) > Self.ossTokenRefresh {
            signer = try await ossSigner(cookie: cookie, ua: ua)
        }
        let xml = UploadUtil.completeXML(etags)
        let complete = try await client.upload(Self.ossRequest(signer, method: "POST", bucket: bucket, object: object,
                                                               query: [("uploadId", uploadId)], contentType: "application/xml",
                                                               extra: callback),
                                               body: .data(Data(xml.utf8)))
        try Self.checkOSSCallback(status: complete.status, body: complete.body, fallback: "Merging chunks failed")
        progress(.finishing, 1)
    }

    struct UploadAccount: Equatable {
        let userId: String
        let userKey: String
        let sizeLimit: Int64
    }

    struct InitUploadTicket: Equatable {
        /// 1 = needs upload, 2 = instant upload done, 7 = needs a range check sent back
        var status: Int
        var statusMessage: String
        var pickCode: String
        var bucket: String
        var object: String
        var callback: String
        var callbackVar: String
        var signKey: String
        var signCheck: String
    }

    /// POST proapi.115.com/app/uploadinfo: user_id, userkey (for computing sig) and the single-file limit
    private func uploadAccount(cookie: String, ua: String) async throws -> UploadAccount {
        var h = headers(cookie: cookie, referer: Self.referer, ua: ua)
        h.append(("Content-Type", "application/x-www-form-urlencoded"))
        let r = try await client.send(HTTPRequest(url: Self.uploadInfoURL, method: "POST", headers: h, body: Data()))
        guard let json = r.json, json.isObject else { throw CloudnError("Failed to parse the response (HTTP \(r.status))") }
        return try Self.parseUploadInfo(json)
    }

    /// initupload: the form is encoded like Go url.Values.Encode, ec115-encrypted as the body, k_ec in the query string; the response is ciphertext too
    private func initUpload(_ fields: [(String, String)], timestamp: Int64, cookie: String, ua: String) async throws -> InitUploadTicket {
        let body = EC115.encrypt(Array(Self.goFormEncode(fields).utf8))
        let url = Self.initUploadURL + "?k_ec=" + Self.goQueryEscape(EC115.encodeToken(timestamp: timestamp))
        var h = headers(cookie: cookie, referer: Self.referer, ua: ua)
        h.append(("Content-Type", "application/x-www-form-urlencoded"))
        let r = try await client.send(HTTPRequest(url: url, method: "POST", headers: h, body: Data(body)))
        // Errors like an expired login sometimes come back as plaintext JSON
        var decoded: JSON?
        if let plain = EC115.decrypt([UInt8](r.body)) { decoded = JSON(data: Data(plain)) }
        if decoded?.isObject != true { decoded = r.json }
        guard let json = decoded, json.isObject else { throw CloudnError("Failed to parse the 115 upload init response (HTTP \(r.status))") }
        return try Self.parseInitUpload(json)
    }

    /// GET uplb.115.com/3.0/gettoken.php: OSS STS temporary credentials
    private func ossSigner(cookie: String, ua: String) async throws -> OSSSigner {
        let r = try await client.send(.get(Self.ossTokenURL, headers: headers(cookie: cookie, referer: Self.referer, ua: ua)))
        guard let json = r.json, json.isObject else { throw CloudnError("Failed to get 115 upload credentials (HTTP \(r.status))") }
        return try Self.parseOSSToken(json)
    }

    // MARK: Upload: signing / request bodies / parsing

    /// sig = UPPER(sha1(userkey + sha1(user_id + fileid + target + "0") + "000000"))
    static func uploadSig(userId: String, userKey: String, fileId: String, target: String) -> String {
        let inner = Crypto.sha1Hex("\(userId)\(fileId)\(target)0")
        return Crypto.sha1Hex("\(userKey)\(inner)000000").uppercased()
    }

    /// token = md5(salt + fileid + file size + sign_key + sign_val + user_id + t + md5(user_id) + version)
    static func uploadToken(userId: String, fileId: String, size: Int64, signKey: String, signVal: String,
                            timestamp: String, version: String) -> String {
        let userMD5 = Crypto.md5Hex(userId)
        let raw = "\(uploadTokenSalt)\(fileId)\(size)\(signKey)\(signVal)\(userId)\(timestamp)\(userMD5)\(version)"
        return Crypto.md5Hex(raw)
    }

    /// initupload form; sign_key / sign_val only appear when sending back a range check
    static func initUploadForm(account: UploadAccount, name: String, size: Int64, fileId: String, target: String, version: String,
                               timestamp: String, signKey: String, signVal: String) -> [(String, String)] {
        let sig = uploadSig(userId: account.userId, userKey: account.userKey, fileId: fileId, target: target)
        let token = uploadToken(userId: account.userId, fileId: fileId, size: size, signKey: signKey, signVal: signVal,
                                timestamp: timestamp, version: version)
        var fields: [(String, String)] = []
        fields.append(("appid", "0"))
        fields.append(("appversion", version))
        fields.append(("userid", account.userId))
        fields.append(("filename", name))
        fields.append(("filesize", String(size)))
        fields.append(("fileid", fileId))
        fields.append(("target", target))
        fields.append(("sig", sig))
        fields.append(("topupload", "true"))
        fields.append(("t", timestamp))
        fields.append(("token", token))
        if !signKey.isEmpty && !signVal.isEmpty {
            fields.append(("sign_key", signKey))
            fields.append(("sign_val", signVal))
        }
        return fields
    }

    /// Go url.QueryEscape: alphanumerics and -_.~ as-is, space as +, everything else as UTF-8 bytes %XX (uppercase)
    static func goQueryEscape(_ s: String) -> String {
        let digits: [UInt8] = Array("0123456789ABCDEF".utf8)
        var out = [UInt8]()
        out.reserveCapacity(s.utf8.count)
        for b in s.utf8 {
            switch b {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x2E, 0x5F, 0x7E:
                out.append(b)
            case 0x20:
                out.append(0x2B)
            default:
                out.append(0x25)
                out.append(digits[Int(b >> 4)])
                out.append(digits[Int(b & 0x0F)])
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Go url.Values.Encode: sorted by key (byte order), same keys keep their order, keys and values both QueryEscaped
    static func goFormEncode(_ fields: [(String, String)]) -> String {
        let ordered = fields.enumerated().sorted { a, b in
            if a.element.0 != b.element.0 { return a.element.0.utf8.lexicographicallyPrecedes(b.element.0.utf8) }
            return a.offset < b.offset
        }
        var pairs: [String] = []
        for item in ordered {
            pairs.append(Self.goQueryEscape(item.element.0) + "=" + Self.goQueryEscape(item.element.1))
        }
        return pairs.joined(separator: "&")
    }

    /// Chunking follows 115driver SplitFile: under k GB split evenly into k×1000 chunks (k = 1…9), larger into 10000, with the last chunk absorbing the remainder;
    /// if chunks would be under 100KB, use fixed 100KB chunks instead
    static func uploadParts(size: Int64) -> [(offset: Int64, length: Int64)] {
        guard size > 0 else { return [] }
        let gb: Int64 = 1 << 30
        var count: Int64 = 10_000
        var k: Int64 = 1
        while k < 10 {
            if size < k * gb {
                count = k * 1000
                break
            }
            k += 1
        }
        let minPart: Int64 = 100 << 10
        let each = size / count
        if each < minPart { return UploadUtil.parts(size: size, partSize: minPart) }
        var parts: [(offset: Int64, length: Int64)] = []
        parts.reserveCapacity(Int(count))
        let remainder = size % count
        for i in 0..<count {
            let length: Int64 = i == count - 1 ? each + remainder : each
            parts.append((offset: i * each, length: length))
        }
        return parts
    }

    static func parseUploadInfo(_ json: JSON) throws -> UploadAccount {
        if json.has("state") { try check(json, fallback: "Failed to get upload info") }
        if json.has("upload_allowed") && !json["upload_allowed"].bool {
            throw CloudnError(json["upload_allowed_msg"].string.nilIfBlank ?? "This account can't upload files right now")
        }
        let userId = json["user_id"].string
        let userKey = json["userkey"].string
        guard !userId.isEmpty, userId != "0", !userKey.isEmpty else { throw CloudnError("Failed to get upload info; sign in to 115 Drive again") }
        return UploadAccount(userId: userId, userKey: userKey, sizeLimit: json["size_limit"].int64)
    }

    /// statuscode 0 / 701 is normal; anything other than status 1 / 2 / 7 counts as failure
    static func parseInitUpload(_ json: JSON) throws -> InitUploadTicket {
        if !json.has("status") && json.has("state") { try check(json, fallback: "Upload init failed") }
        let code = json["statuscode"].int
        let message = json["statusmsg"].string
        guard code == 0 || code == 701 else {
            throw CloudnError(message.nilIfBlank ?? "Upload init failed (\(code))", code: code)
        }
        let status = json["status"].int
        guard [1, 2, 7].contains(status) else {
            throw CloudnError(message.nilIfBlank ?? "Upload init failed (status \(status))", code: code)
        }
        let cb = json["callback"]
        return InitUploadTicket(status: status, statusMessage: message, pickCode: json["pickcode"].string,
                                bucket: json["bucket"].string, object: json["object"].string,
                                callback: cb["callback"].string, callbackVar: cb["callback_var"].string,
                                signKey: json["sign_key"].string, signCheck: json["sign_check"].string)
    }

    /// sign_check looks like "start-end" (inclusive)
    static func parseSignCheck(_ text: String) -> (start: Int64, end: Int64)? {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let start = Int64(parts[0].trimmingCharacters(in: .whitespaces)),
              let end = Int64(parts[1].trimmingCharacters(in: .whitespaces)),
              // Compute end - start + 1 as a length: with end at Int64.max it would overflow and crash
              start >= 0, end >= start, end < Int64.max else { return nil }
        return (start, end)
    }

    static func parseOSSToken(_ json: JSON) throws -> OSSSigner {
        // 115 once changed AccessKeyID to AccessKeyId: accept both spellings
        let id = json["AccessKeyId"].string.nilIfBlank ?? json["AccessKeyID"].string
        let secret = json["AccessKeySecret"].string
        guard json["StatusCode"].string == "200", !id.isEmpty, !secret.isEmpty else {
            let status = json["StatusCode"].string
            throw CloudnError("Failed to get 115 upload credentials" + (status.isEmpty || status == "200" ? "" : " (\(status))"))
        }
        return OSSSigner(accessKeyId: id, accessKeySecret: secret, securityToken: json["SecurityToken"].string)
    }

    /// Callback params are Base64'd into x-oss-callback / x-oss-callback-var (x-oss- headers, included in signing); empty values aren't sent
    static func ossCallbackHeaders(_ ticket: InitUploadTicket) -> [(String, String)] {
        var out: [(String, String)] = []
        if !ticket.callback.isEmpty { out.append(("x-oss-callback", Data(ticket.callback.utf8).base64EncodedString())) }
        if !ticket.callbackVar.isEmpty { out.append(("x-oss-callback-var", Data(ticket.callbackVar.utf8).base64EncodedString())) }
        return out
    }

    /// A signed OSS request (virtual-hosted domain; empty query values write only the key)
    static func ossRequest(_ signer: OSSSigner, method: String, bucket: String, object: String, query: [(String, String)],
                           contentType: String, extra: [(String, String)] = [], date: Date = Date()) -> HTTPRequest {
        var signed = signer.headers(method: method, bucket: bucket, key: object, query: query, contentType: contentType,
                                    extra: extra, date: date)
        signed.append(("User-Agent", ossUA))
        var url = "https://\(bucket).\(ossEndpoint)/\(UploadUtil.encodePath(object))"
        var items: [String] = []
        for (k, v) in query { items.append(v.isEmpty ? k : k + "=" + Self.goQueryEscape(v)) }
        if !items.isEmpty { url += "?" + items.joined(separator: "&") }
        return HTTPRequest(url: url, method: method, headers: signed)
    }

    /// The body of a single PUT / chunk merge is 115's callback result {"state":true,"code":0,"data":{…}}; on callback failure OSS returns 203 + XML
    static func checkOSSCallback(status: Int, body: Data, fallback: String) throws {
        guard (200..<300).contains(status), status != 203 else { throw ossError(status: status, body: body, fallback: fallback) }
        guard let json = JSON(data: body), json.isObject else { return }
        if json.has("state") && !json["state"].bool {
            let msg = json.string("message", "error", "msg")
            throw CloudnError(msg.isEmpty ? fallback : "\(fallback): \(msg)", code: json["code"].int)
        }
    }

    static func ossError(status: Int, body: Data, fallback: String) -> CloudnError {
        let msg = UploadUtil.xmlValue("Message", in: String(decoding: body, as: UTF8.self)) ?? ""
        return CloudnError(msg.isEmpty ? "\(fallback) (HTTP \(status))" : "\(fallback): \(msg)", code: status)
    }

    /// SHA-1 (uppercase) of file range [start, end], read 1MB at a time
    static func rangeSHA1(_ file: URL, start: Int64, end: Int64) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(start))
        var left = end - start + 1
        var hasher = SHA1Hasher()
        while left > 0 {
            guard let d = try handle.read(upToCount: Int(min(left, 1 << 20))), !d.isEmpty else { break }
            hasher.update(d)
            left -= Int64(d.count)
        }
        return Crypto.hex(hasher.finalize()).uppercased()
    }

    static func sizeText(_ bytes: Int64) -> String {
        bytes >= 1 << 30 ? "\(bytes >> 30)GB" : "\(bytes >> 20)MB"
    }
}
