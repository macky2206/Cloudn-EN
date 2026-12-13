// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Tianyi Cloud share parsing: getShareInfoByCodeV2 / checkAccessCode / listShareDir with anonymous access;
// direct links need sign-in: getFileDownloadUrl (with shareId), then follow one 302 for the real URL.
// Password sign-in based on OpenList (AGPL-3.0) drivers/189pc: unifyLoginForPC → appConf / encryptConf →
// RSA-encrypted account and password → loginSubmit → getSessionForPC for sessionKey / accessToken / refreshToken;
// new devices (-133) go through SMS second verification: sendSmsCodeForSecondAuth → submitForSecondAuth, saving DEVICEID after verification.
// Signed-in APIs use cloud.189.cn web APIs (?sessionKey= + AppKey signature), based on wes-lin/cloud189-sdk and
// OpenList drivers/189_share (power721/alist), tickstep/cloudpan189-api (Apache-2.0).
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Tianyi Cloud login credentials, in two forms:
/// - In-app password sign-in: JSON (accessToken / refreshToken / sessionKey / sessionSecret / loginName);
/// - Web sign-in: a 189.cn cookie string (with COOKIE_LOGIN_USER); sessionKey is obtained at runtime via getUserBriefInfo.
public struct Cloud189Credential: Equatable, Sendable {
    public var accessToken: String
    public var refreshToken: String
    public var sessionKey: String
    public var sessionSecret: String
    public var loginName: String
    /// Web sign-in cookie (mutually exclusive with tokens)
    public var cookie: String

    public init(accessToken: String = "", refreshToken: String = "", sessionKey: String = "", sessionSecret: String = "",
                loginName: String = "", cookie: String = "") {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.sessionKey = sessionKey
        self.sessionSecret = sessionSecret
        self.loginName = loginName
        self.cookie = cookie
    }

    public var isCookie: Bool { !cookie.isEmpty }

    public static func parse(_ raw: String) -> Cloud189Credential? {
        var text = raw.trimmed
        if text.hasPrefix("\""), let unquoted = JSON(text: text)?.raw as? String { text = unquoted.trimmed }
        guard !text.isEmpty else { return nil }
        if text.hasPrefix("{") {
            guard let obj = JSON(text: text), obj.isObject else { return nil }
            let cred = Cloud189Credential(accessToken: obj.string("accessToken", "access_token"),
                                          refreshToken: obj.string("refreshToken", "refresh_token"),
                                          sessionKey: obj.string("sessionKey", "session_key"),
                                          sessionSecret: obj.string("sessionSecret", "session_secret"),
                                          loginName: obj.string("loginName", "login_name", "nickname"),
                                          cookie: obj.string("cookie"))
            guard !cred.accessToken.isEmpty || !cred.refreshToken.isEmpty || !cred.sessionKey.isEmpty || cred.isCookie else { return nil }
            return cred
        }
        guard text.contains("COOKIE_LOGIN_USER=") else { return nil }
        return Cloud189Credential(cookie: text)
    }

    /// Web cookies are saved as-is (the app's web sign-in judges login state by them); tokens are stored as JSON
    public var serialized: String {
        if isCookie && accessToken.isEmpty && refreshToken.isEmpty && sessionKey.isEmpty { return cookie }
        var pairs: [(String, OrderedJSON)] = [("accessToken", .string(accessToken)), ("refreshToken", .string(refreshToken)),
                                              ("sessionKey", .string(sessionKey)), ("sessionSecret", .string(sessionSecret)),
                                              ("loginName", .string(loginName))]
        if isCookie { pairs.append(("cookie", .string(cookie))) }
        return OrderedJSON.object(pairs).text
    }
}

public final class Cloud189Resolver: ShareResolver, @unchecked Sendable {
    public var platform: SharePlatform { .cloud189 }
    public var supportsGuestDownload: Bool { false }

    let credentials: CredentialStore
    let client: HTTPClient
    let state = State()

    public init(credentials: CredentialStore = NoCredentials(), client: HTTPClient = .shared) {
        self.credentials = credentials
        self.client = client
    }

    public static let loginURL = "https://cloud.189.cn/web/login.html"
    public static let cookieDomains = ["189.cn"]

    /// Criterion for web sign-in completion
    public static func looksLoggedIn(cookie: String) -> Bool { cookie.contains("COOKIE_LOGIN_USER=") }

    static let webURL = "https://cloud.189.cn"
    static let apiURL = "https://api.cloud.189.cn"
    static let authURL = "https://open.e.189.cn"
    static let uploadURL = "https://upload.cloud.189.cn"
    /// Official PC appId: sign-in and session exchange must use the same one (OpenList 189pc)
    static let appId = "9317140619"
    static let clientType = "10020"
    static let version = "7.2.4.0"
    static let pcClient = "TELEPC"
    static let channelId = "web_cloud.189.cn"
    static let returnURL = "https://m.cloud.189.cn/zhuanti/2020/loginErrorPc/index.html"
    /// AppKey for signing web /api/open/ APIs (cloud189-sdk signatureAppKey)
    static let webAppKey = "600100422"
    static let userAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    static let expired = CloudnError("Tianyi Cloud login expired; sign in again on the \"Me\" tab", code: 401)

    actor State {
        /// Web cookie → sessionKey (from getUserBriefInfo, kept in memory only)
        var webKeys: [String: String] = [:]
        /// sessionKey → RSA public key for uploads
        var rsaKeys: [String: (key: Cloud189UploadKey, until: Date)] = [:]
        func webKey(_ raw: String) -> String? { webKeys[raw] }
        func setWebKey(_ raw: String, _ key: String?) { webKeys[raw] = key }
        func rsaKey(_ session: String) -> Cloud189UploadKey? {
            guard let k = rsaKeys[session], k.until > Date() else { return nil }
            return k.key
        }
        func setRSAKey(_ session: String, _ key: Cloud189UploadKey, until: Date) { rsaKeys[session] = (key, until) }
    }

    // MARK: Link detection and credentials

    private static let linkRx = Rx(#"(?:^|[/.])cloud\.189\.cn/(?:t/|web/share\?(?:[^#\s]*&)?code=|(?:web/)?share\.html#/t/)([A-Za-z0-9]+)"#, ignoreCase: true)
    private static let inlinePwdRx = Rx(#"(?:访问码|提取码|密码|access code|password)\s*[：:]\s*([A-Za-z0-9]{4,8})"#, ignoreCase: true)
    private static let queryPwdRx = Rx(#"[?&](?:pwd|accessCode)=([A-Za-z0-9]{4,8})"#, ignoreCase: true)

    /// Detect the share id and the link's own access code; nil if not this platform
    static func shareTarget(_ url: String) -> (id: String, pwd: String?)? {
        let decoded = url.removingPercentEncoding ?? url
        guard let code = linkRx.first(in: decoded) ?? linkRx.first(in: url) else { return nil }
        return (code, inlinePwdRx.first(in: decoded) ?? queryPwdRx.first(in: decoded))
    }

    /// Normalize credentials to the saved form
    static func normalizeCredential(_ raw: String) -> String {
        Cloud189Credential.parse(raw)?.serialized ?? raw.trimmed
    }

    /// Validate credentials and return the nickname; nil if invalid
    static func validate(cookie: String) async -> String? {
        guard let cred = Cloud189Credential.parse(cookie) else { return nil }
        return await accountName(cred, client: .shared)
    }

    /// Valid if a sessionKey can be obtained: nickname from getUserBriefInfo, or the login name if unavailable
    static func accountName(_ cred: Cloud189Credential, client: HTTPClient) async -> String? {
        if cred.isCookie {
            guard let info = try? await briefInfo(cookie: cred.cookie, sessionKey: "", client: client),
                  !info["sessionKey"].string.isEmpty else { return nil }
            return displayName(info, fallback: cred.loginName)
        }
        if !cred.sessionKey.isEmpty, let info = try? await briefInfo(cookie: "", sessionKey: cred.sessionKey, client: client),
           info["res_code"].string == "0" || !info["sessionKey"].string.isEmpty {
            return displayName(info, fallback: cred.loginName)
        }
        // sessionKey expired: renew the session once with just the accessToken (without consuming the refreshToken)
        guard !cred.accessToken.isEmpty, let renewed = try? await sessionForPC(accessToken: cred.accessToken, client: client) else { return nil }
        let info = try? await briefInfo(cookie: "", sessionKey: renewed.sessionKey, client: client)
        return info.map { displayName($0, fallback: renewed.loginName.nilIfBlank ?? cred.loginName) }
            ?? (renewed.loginName.nilIfBlank ?? cred.loginName.nilIfBlank ?? "Tianyi Cloud user")
    }

    static func displayName(_ info: JSON, fallback: String) -> String {
        info.string("nickname", "nickName", "userAccount", "loginName").nilIfBlank ?? fallback.nilIfBlank ?? "Tianyi Cloud user"
    }

    // MARK: Sharing

    /// Share params carried in the session (stored in ShareSession.stoken)
    struct ShareMeta: Equatable {
        var shareId: String
        var shareMode: String
        var accessCode: String
        var isFolder: Bool
        var fileId: String
        var fileName: String
        var fileSize: Int64

        var encoded: String {
            OrderedJSON.object([("shareId", .string(shareId)), ("shareMode", .string(shareMode)), ("accessCode", .string(accessCode)),
                                ("isFolder", .bool(isFolder)), ("fileId", .string(fileId)), ("fileName", .string(fileName)),
                                ("fileSize", .int(fileSize))]).text
        }

        static func decode(_ s: String) -> ShareMeta? {
            guard let j = JSON(text: s), j.isObject, !j["shareId"].string.isEmpty else { return nil }
            return ShareMeta(shareId: j["shareId"].string, shareMode: j["shareMode"].string, accessCode: j["accessCode"].string,
                             isFolder: j["isFolder"].bool, fileId: j["fileId"].string, fileName: j["fileName"].string,
                             fileSize: j["fileSize"].int64)
        }
    }

    private func shareHeaders(_ code: String) -> [(String, String)] {
        [("Accept", "application/json;charset=UTF-8"), ("User-Agent", Self.userAgent),
         ("Referer", "\(Self.webURL)/web/share?code=\(code)")]
    }

    public func openSession(_ share: ParsedShare, pwd: String?) async throws -> ShareSession {
        let code = share.shareId
        let access = pwd?.nilIfBlank?.trimmed ?? share.pwd?.trimmed ?? ""
        let info = try await shareGet("/api/open/share/getShareInfoByCodeV2.action", [("shareCode", code)], code: code)
        var shareId = Self.idString(info["shareId"])
        if shareId.isEmpty {
            guard !access.isEmpty else { throw CloudnError("This Tianyi Cloud share needs an access code; enter it and resolve again") }
            let check = try await shareGet("/api/open/share/checkAccessCode.action", [("shareCode", code), ("accessCode", access)], code: code)
            shareId = Self.idString(check["shareId"])
            guard !shareId.isEmpty else { throw CloudnError("Wrong Tianyi Cloud access code; check it and resolve again") }
        }
        let meta = Self.shareMeta(info, shareId: shareId, accessCode: access)
        guard !meta.fileId.isEmpty else { throw CloudnError("The Tianyi Cloud share info is empty; the link may have expired") }
        return ShareSession(platform: .cloud189, shareId: code, stoken: meta.encoded,
                            title: meta.fileName.nilIfBlank ?? "Tianyi Cloud share", rootId: meta.fileId)
    }

    static func shareMeta(_ info: JSON, shareId: String, accessCode: String) -> ShareMeta {
        ShareMeta(shareId: shareId, shareMode: info["shareMode"].string.nilIfBlank ?? "1", accessCode: accessCode,
                  isFolder: info["isFolder"].bool, fileId: idString(info["fileId"]), fileName: info["fileName"].string,
                  fileSize: info["fileSize"].int64)
    }

    /// id fields may be numbers (long integers above 2^53) or strings
    static func idString(_ j: JSON) -> String {
        let s = j.string
        return s == "0" ? "" : s
    }

    public func list(_ session: ShareSession, dirId: String) async throws -> [ShareFile] {
        guard let meta = ShareMeta.decode(session.stoken) else { throw CloudnError("The Tianyi Cloud share session expired; resolve again") }
        let dir = dirId.isEmpty ? meta.fileId : dirId
        // Single-file share: the root is that file
        if !meta.isFolder && dir == meta.fileId {
            return [ShareFile(fid: meta.fileId, name: meta.fileName, size: meta.fileSize, isDirectory: false, parentId: "")]
        }
        var files: [ShareFile] = []
        let pageSize = 100
        for page in 1...200 {
            let json = try await shareGet("/api/open/share/listShareDir.action", Self.listShareParams(meta, dir: dir, page: page, pageSize: pageSize),
                                          code: session.shareId)
            let (items, count) = Self.parseFileList(json, parent: dir)
            files += items
            if items.count < pageSize || files.count >= count { break }
        }
        return files
    }

    static func listShareParams(_ meta: ShareMeta, dir: String, page: Int, pageSize: Int) -> [(String, String)] {
        [("pageNum", String(page)), ("pageSize", String(pageSize)), ("fileId", dir), ("shareDirFileId", dir),
         ("isFolder", "true"), ("shareId", meta.shareId), ("shareMode", meta.shareMode), ("iconOption", "5"),
         ("orderBy", "filename"), ("descending", "false"), ("accessCode", meta.accessCode)]
    }

    /// fileListAO.folderList / fileList → file list (folders first) and total
    static func parseFileList(_ json: JSON, parent: String) -> (files: [ShareFile], count: Int) {
        let ao = json["fileListAO"]
        let folders = ao["folderList"].array.map {
            ShareFile(fid: idString($0["id"]), name: unescapeName($0["name"].string), size: 0, isDirectory: true,
                      parentId: idString($0["parentId"]).nilIfBlank ?? parent, modified: $0["lastOpTime"].string)
        }
        let files = ao["fileList"].array.map {
            ShareFile(fid: idString($0["id"]), name: unescapeName($0["name"].string), size: $0["size"].int64, isDirectory: false,
                      parentId: parent, token: $0["md5"].string, modified: $0["lastOpTime"].string)
        }
        let all = (folders + files).filter { !$0.fid.isEmpty }
        return (all, max(ao["count"].int, all.count))
    }

    /// Single quotes in 189 file names are sometimes escaped as \'
    static func unescapeName(_ name: String) -> String { name.replacingOccurrences(of: "\\'", with: "'") }

    /// Share direct link: signed-in getFileDownloadUrl (dt=1 + shareId) → follow the 302
    public func downloadLink(_ session: ShareSession, file: ShareFile) async throws -> DownloadLink {
        guard !file.isDirectory else { throw CloudnError("Folders can't be downloaded directly") }
        guard let meta = ShareMeta.decode(session.stoken) else { throw CloudnError("The Tianyi Cloud share session expired; resolve again") }
        let json = try await web("/api/open/file/getFileDownloadUrl.action", params: [("fileId", file.fid), ("dt", "1"), ("shareId", meta.shareId)])
        return try await downloadLink(json, name: file.name, size: file.size)
    }

    func downloadLink(_ json: JSON, name: String, size: Int64) async throws -> DownloadLink {
        guard let raw = json.string("fileDownloadUrl", "downloadUrl", "url").nilIfBlank else {
            throw CloudnError("Tianyi Cloud returned no download URL; try saving it to your own drive first")
        }
        let url = await resolveRedirect(Self.cleanDownloadURL(raw))
        return DownloadLink(fileName: name, url: url, size: size, headers: ["User-Agent": Self.userAgent])
    }

    static func cleanDownloadURL(_ raw: String) -> String {
        var url = raw.replacingOccurrences(of: "&amp;", with: "&")
        if url.hasPrefix("//") { url = "https:" + url }
        if url.hasPrefix("http://") { url = "https://" + url.dropFirst("http://".count) }
        return url
    }

    /// The download URL 302s to the CDN: take only 1 byte without following the redirect to get Location
    private func resolveRedirect(_ url: String) async -> String {
        let req = HTTPRequest(url: url, headers: [("User-Agent", Self.userAgent), ("Range", "bytes=0-0")], followRedirects: false, timeout: 15)
        guard let r = try? await client.send(req), [301, 302, 303, 307, 308].contains(r.status),
              let location = r.header("location")?.nilIfBlank else { return url }
        return location
    }

    private func shareGet(_ path: String, _ params: [(String, String)], code: String) async throws -> JSON {
        let url = Self.webURL + path + "?" + Self.query(params + [("noCache", String(Double.random(in: 0..<1)))])
        let r = try await client.send(HTTPRequest(url: url, headers: shareHeaders(code)))
        guard let json = r.json, json.isObject else {
            throw CloudnError(r.isSuccess ? "Tianyi Cloud returned unrecognized content" : "Tianyi Cloud request failed (HTTP \(r.status))")
        }
        if let err = Self.shareError(json) ?? Self.apiError(json, status: r.status) { throw err }
        return json
    }

    static func shareError(_ json: JSON) -> CloudnError? {
        let code = json["res_code"].string.nilIfBlank ?? json["errorCode"].string
        switch code {
        case "", "0": return nil
        case "ShareNotFound", "ShareInfoNotFound", "ShareNotFoundOrCancel", "ShareDirNotFound": return CloudnError("The Tianyi Cloud share doesn't exist or was cancelled")
        case "ShareExpiredError", "ShareExpire", "ShareOverdue": return CloudnError("The Tianyi Cloud share has expired")
        case "ShareAuditWaiting": return CloudnError("The Tianyi Cloud share is under review; try again later")
        case "ShareAuditNotPass", "ShareAuditNotPassed": return CloudnError("The Tianyi Cloud share didn't pass review")
        case "ShareAccessCodeError", "AccessCodeError", "ShareAccessCodeInvalid": return CloudnError("Wrong Tianyi Cloud access code; check it and resolve again")
        case "FileNotFound": return CloudnError("The Tianyi Cloud shared file was deleted")
        default: return nil
        }
    }

    // MARK: Signed-in requests

    /// Identity for one request: the saved credential string + parse result + current sessionKey
    struct Auth {
        let raw: String
        let cred: Cloud189Credential
        let sessionKey: String
    }

    func session() async throws -> Auth {
        guard let raw = await credentials.cookie(for: .cloud189)?.nilIfBlank, let cred = Cloud189Credential.parse(raw) else {
            throw CloudnError("Tianyi Cloud requires signing in to download; sign in to Tianyi Cloud on the \"Me\" tab")
        }
        if cred.isCookie {
            if let key = await state.webKey(raw) { return Auth(raw: raw, cred: cred, sessionKey: key) }
            return try await renewSession(Auth(raw: raw, cred: cred, sessionKey: ""))
        }
        if !cred.sessionKey.isEmpty { return Auth(raw: raw, cred: cred, sessionKey: cred.sessionKey) }
        return try await renewSession(Auth(raw: raw, cred: cred, sessionKey: ""))
    }

    /// sessionKey expired: web cookies re-exchange once; tokens renew the session with accessToken, then refreshToken if that fails (concurrent calls merged into one)
    func renewSession(_ auth: Auth) async throws -> Auth {
        if auth.cred.isCookie {
            await state.setWebKey(auth.raw, nil)
            guard let info = try? await Self.briefInfo(cookie: auth.cred.cookie, sessionKey: "", client: client),
                  let key = info["sessionKey"].string.nilIfBlank else { throw Self.expired }
            await state.setWebKey(auth.raw, key)
            return Auth(raw: auth.raw, cred: auth.cred, sessionKey: key)
        }
        let current = auth.cred
        let renewedRaw = try await CredentialRenewal.shared.renew(.cloud189, raw: auth.raw) { [self] in
            let renewed = try await Self.renew(current, client: client)
            await credentials.updateCookie(renewed.serialized, replacing: auth.raw, for: .cloud189)
            return renewed.serialized
        }
        guard let cred = Cloud189Credential.parse(renewedRaw), !cred.sessionKey.isEmpty else { throw Self.expired }
        return Auth(raw: renewedRaw, cred: cred, sessionKey: cred.sessionKey)
    }

    static func renew(_ cred: Cloud189Credential, client: HTTPClient) async throws -> Cloud189Credential {
        if !cred.accessToken.isEmpty, let s = try? await sessionForPC(accessToken: cred.accessToken, client: client) {
            return merge(cred, s)
        }
        guard !cred.refreshToken.isEmpty else { throw expired }
        let tokens = try await refreshToken(cred.refreshToken, client: client)
        var next = cred
        next.accessToken = tokens.accessToken
        next.refreshToken = tokens.refreshToken.nilIfBlank ?? cred.refreshToken
        guard let s = try? await sessionForPC(accessToken: next.accessToken, client: client) else { throw expired }
        return merge(next, s)
    }

    static func merge(_ cred: Cloud189Credential, _ s: Cloud189Credential) -> Cloud189Credential {
        var next = cred
        next.sessionKey = s.sessionKey
        next.sessionSecret = s.sessionSecret.nilIfBlank ?? cred.sessionSecret
        next.accessToken = s.accessToken.nilIfBlank ?? cred.accessToken
        next.refreshToken = s.refreshToken.nilIfBlank ?? cred.refreshToken
        next.loginName = s.loginName.nilIfBlank ?? cred.loginName
        return next
    }

    /// Common client params (OpenList clientSuffix)
    static func clientSuffix() -> [(String, String)] {
        [("clientType", pcClient), ("version", version), ("channelId", channelId),
         ("rand", "\(Int.random(in: 0..<100_000))_\(Int64.random(in: 0..<10_000_000_000))")]
    }

    /// getSessionForPC: accessToken (renewal) or redirectURL (sign-in) for sessionKey
    static func sessionForPC(accessToken: String = "", redirectURL: String = "", client: HTTPClient) async throws -> Cloud189Credential {
        var params = clientSuffix() + [("returnType", "JSON")]
        if !accessToken.isEmpty { params += [("appId", appId), ("accessToken", accessToken)] }
        if !redirectURL.isEmpty { params.append(("redirectURL", redirectURL)) }
        let req = HTTPRequest(url: apiURL + "/getSessionForPC.action?" + query(params), method: redirectURL.isEmpty ? "GET" : "POST",
                              headers: [("Accept", "application/json;charset=UTF-8"), ("User-Agent", userAgent),
                                        ("X-Request-ID", UUID().uuidString.lowercased())])
        let r = try await client.send(req)
        guard let json = r.json, json.isObject else { throw CloudnError("Tianyi Cloud sign-in failed (HTTP \(r.status))") }
        let key = json["sessionKey"].string
        guard !key.isEmpty else {
            let msg = json.string("res_message", "errorMsg", "message", "msg")
            throw CloudnError(msg.isEmpty ? "Tianyi Cloud sign-in failed" : "Tianyi Cloud sign-in failed: \(msg)")
        }
        return Cloud189Credential(accessToken: json["accessToken"].string, refreshToken: json["refreshToken"].string,
                                  sessionKey: key, sessionSecret: json["sessionSecret"].string, loginName: json["loginName"].string)
    }

    /// open.e.189.cn refreshToken.do (failures are also HTTP 200; check result / accessToken)
    static func refreshToken(_ token: String, client: HTTPClient) async throws -> (accessToken: String, refreshToken: String) {
        let req = HTTPRequest.postForm(authURL + "/api/oauth2/refreshToken.do",
                                       [("clientId", appId), ("refreshToken", token), ("grantType", "refresh_token"), ("format", "json")],
                                       headers: [("Accept", "application/json;charset=UTF-8"), ("User-Agent", userAgent)])
        let r = try await client.send(req)
        guard let json = r.json, json["result"].int == 0, let access = json["accessToken"].string.nilIfBlank else { throw expired }
        return (access, json["refreshToken"].string)
    }

    /// Brief account info (including the web sessionKey and nickname): either cookie or sessionKey
    static func briefInfo(cookie: String, sessionKey: String, client: HTTPClient) async throws -> JSON {
        var lastError: Error = expired
        for path in ["/api/portal/v2/getUserBriefInfo.action", "/v2/getUserBriefInfo.action"] {
            var params: [(String, String)] = [("noCache", String(Double.random(in: 0..<1)))]
            if !sessionKey.isEmpty { params.append(("sessionKey", sessionKey)) }
            var headers: [(String, String)] = [("Accept", "application/json;charset=UTF-8"), ("User-Agent", userAgent),
                                               ("Referer", webURL + "/web/main/")]
            if !cookie.isEmpty { headers.append(("Cookie", cookie)) }
            do {
                let r = try await client.send(HTTPRequest(url: webURL + path + "?" + query(params), headers: headers, followRedirects: false))
                guard let json = r.json, json.isObject else { continue }
                if let err = apiError(json, status: r.status) { lastError = err; continue }
                if json["sessionKey"].string.isEmpty && json.string("nickname", "userAccount", "loginName").isEmpty { continue }
                return json
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    /// cloud.189.cn web APIs: params + sessionKey; APIs under /api/open/ add an AppKey signature (Sign-Type 1, md5(sorted params + AppKey + Timestamp))
    static func webRequest(_ path: String, method: String = "GET", params: [(String, String)], sessionKey: String, cookie: String,
                           timestamp: String = String(Int64(Date().timeIntervalSince1970 * 1000))) -> HTTPRequest {
        var headers: [(String, String)] = [("Accept", "application/json;charset=UTF-8"), ("User-Agent", userAgent),
                                           ("Referer", webURL + "/web/main/")]
        if path.contains("/open/") {
            let signature = sign(params + [("Timestamp", timestamp), ("AppKey", webAppKey)])
            headers += [("Sign-Type", "1"), ("Signature", signature), ("Timestamp", timestamp), ("AppKey", webAppKey)]
        }
        if !cookie.isEmpty { headers.append(("Cookie", cookie)) }
        let session: [(String, String)] = sessionKey.isEmpty ? [] : [("sessionKey", sessionKey)]
        if method == "GET" {
            return HTTPRequest(url: webURL + path + "?" + query(params + session), headers: headers)
        }
        var req = HTTPRequest.postForm(webURL + path + (session.isEmpty ? "" : "?" + query(session)), params, headers: headers)
        req.method = method
        return req
    }

    /// cloud189-sdk getSignature: "key=value" sorted lexicographically, joined with &, then md5
    static func sign(_ params: [(String, String)]) -> String {
        let pairs = params.map { "\($0.0)=\($0.1)" }.sorted { Array($0.utf16).lexicographicallyPrecedes(Array($1.utf16)) }
        return Crypto.md5Hex(pairs.joined(separator: "&"))
    }

    /// Query string: values encoded per RFC 3986
    static func query(_ params: [(String, String)]) -> String {
        params.map { "\($0.0)=\(encode($0.1))" }.joined(separator: "&")
    }

    static let unreserved: CharacterSet = {
        var set = CharacterSet()
        set.insert(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return set
    }()

    static func encode(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: unreserved) ?? s }

    /// JS encodeURIComponent (file names are encoded like this before going into the encrypted params when uploading)
    static func encodeURIComponent(_ s: String) -> String {
        var set = unreserved
        set.insert(charactersIn: "!*'()")
        return s.addingPercentEncoding(withAllowedCharacters: set) ?? s
    }

    /// API errors: non-zero res_code, errorCode, errorVO.errorCode; HTTP failure as fallback
    static func apiError(_ json: JSON, status: Int) -> CloudnError? {
        let resCode = json["res_code"].string
        let code = (resCode.isEmpty || resCode == "0") ? (json["errorCode"].string.nilIfBlank ?? json["errorVO"]["errorCode"].string) : resCode
        if code.isEmpty {
            return (200..<300).contains(status) || status == 0 ? nil : CloudnError("Tianyi Cloud request failed (HTTP \(status))", code: status)
        }
        let message = json.string("res_message", "errorMsg", "message", "msg").nilIfBlank ?? json["errorVO"]["errorMsg"].string
        switch code {
        case "InvalidSessionKey", "UserInvalidOpenToken", "InvalidAccessToken", "NotLogin", "UserNotLogin": return expired
        case "FileAlreadyExists", "FolderAlreadyExists", "FileAlreadyExist": return CloudnError("A file with the same name already exists at the destination")
        case "FileNotFound", "FolderNotFound": return CloudnError("The file doesn't exist or was deleted")
        case "InsufficientStorageSpace": return CloudnError("Not enough Tianyi Cloud storage")
        case "ShareCreateOverload": return CloudnError("Today's share limit is reached; try again tomorrow")
        case "PermissionDenied", "NoPermission": return CloudnError("No permission for this operation")
        case "UserDayFlowOverLimited": return CloudnError("Tianyi Cloud's upload traffic for today is used up")
        default: return CloudnError(message.isEmpty ? "Tianyi Cloud request failed (\(code))" : "Tianyi Cloud: \(message)")
        }
    }

    static func isSessionError(_ text: String) -> Bool {
        ["InvalidSessionKey", "userSessionBO is null", "UserInvalidOpenToken", "InvalidAccessToken", "NotLogin"].contains { text.contains($0) }
    }

    /// Signed-in web API request: renew once and retry when the sessionKey expires
    func web(_ path: String, method: String = "GET", params: [(String, String)]) async throws -> JSON {
        var auth = try await session()
        for attempt in 0..<2 {
            let r = try await client.send(Self.webRequest(path, method: method, params: params, sessionKey: auth.sessionKey, cookie: auth.cred.cookie))
            if attempt == 0, Self.isSessionError(r.text) {
                auth = try await renewSession(auth)
                continue
            }
            guard let json = r.json, json.isObject else {
                throw CloudnError(r.isSuccess ? "Tianyi Cloud returned unrecognized content" : "Tianyi Cloud request failed (HTTP \(r.status))")
            }
            if let err = Self.apiError(json, status: r.status) { throw err }
            return json
        }
        throw Self.expired
    }
}

/// Tianyi Cloud password sign-in (OpenList drivers/189pc loginByPassword).
/// On a new device loginSubmit returns -133 (device second verification): keep this sign-in's params,
/// and on the "SMS Code" page sendSmsCodeForSecondAuth sends the code, submitForSecondAuth submits it (OpenList secondDeviceAuth).
/// After verification the server issues a DEVICEID cookie, saved per account; sending it next time skips SMS.
struct Cloud189Login: PasswordLogin {
    let client: HTTPClient
    var accountHint: String { "Phone / email" }
    var supportsSMS: Bool { true }

    typealias R = Cloud189Resolver

    /// Return code for device second verification
    static let secondAuthResult = -133
    /// Validity of second-verification params (after lt expires, only password sign-in again works)
    static let secondAuthTTL: TimeInterval = 10 * 60

    /// Login page params: lt / REQID request headers, paramId form field, captchaToken (old pages only), and the Referer for later requests
    struct LoginParams: Equatable {
        var lt: String
        var reqId: String
        var paramId: String
        var captchaToken: String
        var referer: String
    }

    /// Cookies during sign-in (open.e.189.cn ties lt to session cookies); DEVICEID is only sent to e.189.cn
    final class Jar: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [(name: String, value: String)] = []
        private var device = ""

        init(header: String = "", deviceId: String = "") {
            device = deviceId
            merge(header.split(separator: ";").compactMap { part in
                let kv = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                guard kv.count == 2, !kv[0].isEmpty else { return nil }
                return (kv[0], kv[1])
            })
        }

        var pairs: [(name: String, value: String)] { lock.withLock { stored } }
        var deviceId: String { lock.withLock { device } }

        func merge(_ cookies: [(name: String, value: String)]) {
            lock.withLock {
                for c in cookies {
                    if c.name == Cloud189Login.deviceCookie { if !c.value.isEmpty { device = c.value }; continue }
                    if let i = stored.firstIndex(where: { $0.name == c.name }) { stored[i].value = c.value } else { stored.append(c) }
                }
            }
        }

        /// Session cookies (without DEVICEID)
        var header: String { pairs.map { "\($0.name)=\($0.value)" }.joined(separator: "; ") }

        func header(for url: String) -> String {
            let host = URL(string: url)?.host?.lowercased() ?? ""
            let device = deviceId
            guard !device.isEmpty, host == "e.189.cn" || host.hasSuffix(".e.189.cn") else { return header }
            return (pairs.map { "\($0.name)=\($0.value)" } + ["\(Cloud189Login.deviceCookie)=\(device)"]).joined(separator: "; ")
        }
    }

    static let deviceCookie = "DEVICEID"

    /// Sign-in context to carry over for device second verification (all put into SMSChallenge.state)
    struct SecondAuth: Equatable {
        var account: String
        var lt: String
        var reqId: String
        var paramId: String
        var referer: String
        /// RSA-encrypted account (with the pre prefix)
        var userName: String
        var pubKey: String
        var pre: String
        /// The (encrypted / masked) phone number returned by loginSubmit -133, passed back unchanged
        var mobile: String
        var cookie: String
        var deviceId: String
        var finger: String

        static let keys = ["account", "lt", "reqId", "paramId", "referer", "userName", "pubKey", "pre", "mobile", "cookie", "deviceId", "finger"]

        var state: [String: String] {
            ["account": account, "lt": lt, "reqId": reqId, "paramId": paramId, "referer": referer, "userName": userName,
             "pubKey": pubKey, "pre": pre, "mobile": mobile, "cookie": cookie, "deviceId": deviceId, "finger": finger]
        }

        init(account: String, lt: String, reqId: String, paramId: String, referer: String, userName: String, pubKey: String,
             pre: String, mobile: String, cookie: String, deviceId: String, finger: String) {
            self.account = account; self.lt = lt; self.reqId = reqId; self.paramId = paramId; self.referer = referer
            self.userName = userName; self.pubKey = pubKey; self.pre = pre; self.mobile = mobile; self.cookie = cookie
            self.deviceId = deviceId; self.finger = finger
        }

        init?(state: [String: String]) {
            func v(_ k: String) -> String { state[k] ?? "" }
            guard !v("lt").isEmpty, !v("reqId").isEmpty, !v("userName").isEmpty, !v("pubKey").isEmpty, !v("mobile").isEmpty else { return nil }
            self.init(account: v("account"), lt: v("lt"), reqId: v("reqId"), paramId: v("paramId"), referer: v("referer"),
                      userName: v("userName"), pubKey: v("pubKey"), pre: v("pre"), mobile: v("mobile"), cookie: v("cookie"),
                      deviceId: v("deviceId"), finger: v("finger"))
        }

        var params: LoginParams { LoginParams(lt: lt, reqId: reqId, paramId: paramId, captchaToken: "", referer: referer) }
        var jar: Jar { Jar(header: cookie, deviceId: deviceId) }
    }

    /// When password sign-in hits -133, stash the context until the user gets a code on the "SMS Code" page (the provider is created fresh each time, so it must live in static storage)
    final class Pending: @unchecked Sendable {
        private let lock = NSLock()
        private var value: (auth: SecondAuth, at: Date)?
        func set(_ auth: SecondAuth?, now: Date = Date()) { lock.withLock { value = auth.map { ($0, now) } } }
        func get(now: Date = Date()) -> SecondAuth? {
            lock.withLock {
                guard let v = value, now.timeIntervalSince(v.at) < Cloud189Login.secondAuthTTL else { value = nil; return nil }
                return v.auth
            }
        }
    }

    static let pending = Pending()

    // MARK: Device identity

    /// user-finger: 10 digits, first non-zero (OpenList getUserFinger), fixed per install
    static var finger: String {
        let digits = DeviceFingerprint.hex("cloud189.finger", length: 16).compactMap(\.hexDigitValue).map(String.init).joined().prefix(10)
        guard let first = digits.first else { return "1000000000" }
        return (first == "0" ? "1" : "") + String(first == "0" ? digits.dropFirst() : digits)
    }

    private static func deviceKey(_ account: String) -> String {
        "cloudn.cloud189.deviceId." + Crypto.md5Hex(account.trimmed.lowercased())
    }

    /// DEVICEID issued by the server after SMS verification (saved per account)
    static func savedDeviceId(_ account: String) -> String { UserDefaults.standard.string(forKey: deviceKey(account)) ?? "" }

    static func saveDeviceId(_ id: String, account: String) {
        guard !id.isEmpty, !account.trimmed.isEmpty else { return }
        UserDefaults.standard.set(id, forKey: deviceKey(account))
    }

    // MARK: Account and password

    func login(account: String, password: String) async throws -> String {
        let account = account.trimmed
        guard !account.isEmpty, !password.isEmpty else { throw CloudnError("Enter your Tianyi Cloud account and password") }
        let jar = Jar(deviceId: Self.savedDeviceId(account))
        let finger = Self.finger
        var params = try await loginParams(jar: jar, finger: finger)

        // RSA public key (and prefixes like {NRP})
        let conf = try await postJSON(R.authURL + "/api/logbox/config/encryptConf.do", [("appId", R.appId)], params: nil, jar: jar, finger: "")
        let pubKey = conf["data"]["pubKey"].string
        let pre = conf["data"]["pre"].string
        guard !pubKey.isEmpty, let user = Cloud189RSA.encryptHex(account, publicKey: pubKey),
              let pass = Cloud189RSA.encryptHex(password, publicKey: pubKey) else { throw CloudnError("Tianyi Cloud sign-in failed: couldn't get the encryption public key") }
        let rsaUser = pre + user
        let rsaPass = pre + pass

        // When an image CAPTCHA is required, have the user switch to web sign-in (the app has no image CAPTCHA UI)
        let needURL = R.authURL + "/api/logbox/oauth2/needcaptcha.do"
        let need = try await client.send(.postForm(needURL, [("appKey", R.appId), ("accountType", "02"), ("userName", rsaUser)],
                                                   headers: headers(params, jar: jar, finger: finger, url: needURL)))
        jar.merge(need.cookies)
        if need.text.trimmed != "0" && !need.text.trimmed.isEmpty {
            throw CloudnError("Tianyi Cloud requires an image CAPTCHA; use web sign-in instead")
        }
        if params.paramId.isEmpty { params.paramId = try await paramId(params, jar: jar, finger: finger) }

        let form: [(String, String)] = [
            ("version", "v2.0"), ("apToken", ""), ("appKey", R.appId), ("pageKey", "normal"), ("accountType", "02"),
            ("userName", rsaUser), ("password", rsaPass), ("epd", rsaPass), ("validateCode", ""),
            ("captchaToken", params.captchaToken), ("returnUrl", R.returnURL), ("dynamicCheck", "FALSE"),
            ("clientType", R.clientType), ("cb_SaveName", "1"), ("isOauth2", "false"), ("state", ""), ("paramId", params.paramId),
        ]
        let result = try await postJSON(R.authURL + "/api/logbox/oauth2/loginSubmit.do", form, params: params, jar: jar, finger: finger)
        Self.saveDeviceId(jar.deviceId, account: account)

        // New device: keep the context and guide to the "SMS Code" page to complete verification
        if result["result"].int == Self.secondAuthResult, let mobile = result["mobile"].string.nilIfBlank {
            Self.pending.set(SecondAuth(account: account, lt: params.lt, reqId: params.reqId, paramId: params.paramId,
                                        referer: params.referer, userName: rsaUser, pubKey: pubKey, pre: pre, mobile: mobile,
                                        cookie: jar.header, deviceId: jar.deviceId, finger: finger))
            throw CloudnError("Tianyi Cloud needs to verify the new device: switch to \"SMS Code\", get a code, then sign in")
        }
        if let err = Self.loginError(result) { throw err }
        Self.pending.set(nil)
        return try await R.sessionForPC(redirectURL: result["toUrl"].string, client: client).serialized
    }

    /// loginSubmit result → error (nil on success)
    static func loginError(_ json: JSON) -> CloudnError? {
        let result = json["result"].int
        let msg = json.string("msg", "message")
        if result == secondAuthResult { return CloudnError("Tianyi Cloud requires SMS to verify the new device; use web sign-in instead") }
        if result == 0 && !json["toUrl"].string.isEmpty { return nil }
        if msg.contains("验证码") { return CloudnError("Tianyi Cloud requires a verification code; use web sign-in instead") }
        return CloudnError(msg.isEmpty ? "Tianyi Cloud sign-in failed" : "Tianyi Cloud sign-in failed: \(msg)")
    }

    // MARK: SMS code (new device second verification)

    func sendSMS(phone: String) async throws -> SMSChallenge {
        guard let auth = Self.pending.get() else {
            throw CloudnError("Tianyi Cloud's SMS code is for verifying a new device: sign in with \"Password\" first, and come back for a code when asked to verify the new device")
        }
        let jar = auth.jar
        let req = Self.sendSMSRequest(auth, cookie: jar.header(for: Self.sendSMSURL))
        let r = try await client.send(req)
        jar.merge(r.cookies)
        guard let json = r.json, json.isObject else { throw CloudnError("Tianyi Cloud failed to send the verification code (HTTP \(r.status))") }
        if let err = Self.smsError(json, action: "send the verification code") { throw err }
        var next = auth
        next.cookie = jar.header
        next.deviceId = jar.deviceId
        Self.pending.set(next)
        return SMSChallenge(phone: phone, state: next.state, message: Self.sentMessage(mobile: auth.mobile))
    }

    func loginSMS(_ challenge: SMSChallenge, code: String) async throws -> String {
        let code = code.trimmed
        guard !code.isEmpty else { throw CloudnError("Enter the SMS code") }
        guard let auth = SecondAuth(state: challenge.state) else { throw CloudnError("The verification code expired; request a new one") }
        guard let epd = Cloud189RSA.encryptHex(code, publicKey: auth.pubKey) else { throw CloudnError("Tianyi Cloud sign-in failed: couldn't encrypt the verification code") }
        let jar = auth.jar
        let req = Self.submitSMSRequest(auth, epd: auth.pre + epd, cookie: jar.header(for: Self.submitSMSURL))
        let r = try await client.send(req)
        jar.merge(r.cookies)
        // DEVICEID is issued after verification: save it so the next password sign-in won't require SMS
        Self.saveDeviceId(jar.deviceId, account: auth.account)
        guard let json = r.json, json.isObject else { throw CloudnError("Tianyi Cloud verification failed (HTTP \(r.status))") }
        if let err = Self.smsError(json, action: "verify") { throw err }
        guard let toUrl = json["toUrl"].string.nilIfBlank else {
            let msg = json.string("msg", "message")
            throw CloudnError(msg.isEmpty ? "Tianyi Cloud verification failed; sign in with your password again" : "Tianyi Cloud verification failed: \(msg)")
        }
        Self.pending.set(nil)
        return try await R.sessionForPC(redirectURL: toUrl, client: client).serialized
    }

    static let sendSMSURL = R.authURL + "/api/logbox/oauth2/sendSmsCodeForSecondAuth.do"
    static let submitSMSURL = R.authURL + "/api/logbox/oauth2/submitForSecondAuth.do"

    /// sendSmsCodeForSecondAuth: mobile uses the value returned with -133; the code goes to the account's bound phone
    static func sendSMSRequest(_ auth: SecondAuth, cookie: String) -> HTTPRequest {
        .postForm(sendSMSURL, [("mobile", auth.mobile), ("appKey", R.appId)],
                  headers: loginHeaders(auth.params, finger: auth.finger, cookie: cookie))
    }

    /// submitForSecondAuth: there's no separate code field; the code is encrypted with the login public key and put in epd
    static func submitSMSRequest(_ auth: SecondAuth, epd: String, cookie: String) -> HTTPRequest {
        .postForm(submitSMSURL, [
            ("mobile", auth.mobile), ("appKey", R.appId), ("userName", auth.userName), ("epd", epd), ("accountType", "02"),
            ("returnUrl", R.returnURL), ("isOauth2", "false"), ("cb_SaveName", "1"), ("state", ""), ("paramId", auth.paramId),
        ], headers: loginHeaders(auth.params, finger: auth.finger, cookie: cookie))
    }

    /// Result of sending / submitting: non-zero result means failure
    static func smsError(_ json: JSON, action: String) -> CloudnError? {
        let result = json["result"].string
        guard !result.isEmpty, result != "0" else { return nil }
        let msg = json.string("msg", "message")
        if msg.contains("图形") || msg.lowercased().contains("captcha") { return CloudnError("Tianyi Cloud requires an image CAPTCHA; use web sign-in instead") }
        if msg.contains("过期") || msg.contains("失效") || msg.contains("超时") {
            pending.set(nil)
            return CloudnError("Tianyi Cloud sign-in timed out; sign in with your password again, then get the code")
        }
        return CloudnError(msg.isEmpty ? "Tianyi Cloud failed to \(action) (\(result))" : "Tianyi Cloud failed to \(action): \(msg)")
    }

    /// Masked phone numbers (like 138****8000) are shown directly; encrypted strings aren't
    static func sentMessage(mobile: String) -> String {
        if mobile.count <= 16, mobile.contains("*"), mobile.allSatisfy({ $0.isNumber || $0 == "*" }) {
            return "Verification code sent to \(mobile) to verify the new device"
        }
        return "Verification code sent to the account's bound phone to verify the new device"
    }

    // MARK: Requests

    static func loginHeaders(_ p: LoginParams?, finger: String, cookie: String) -> [(String, String)] {
        var h: [(String, String)] = [("Accept", "application/json;charset=UTF-8"), ("User-Agent", R.userAgent)]
        if let p {
            h += [("REQID", p.reqId), ("lt", p.lt), ("Referer", p.referer.nilIfBlank ?? R.authURL)]
            if !finger.isEmpty { h.append(("user-finger", finger)) }
        }
        if !cookie.isEmpty { h.append(("Cookie", cookie)) }
        return h
    }

    private func headers(_ p: LoginParams?, jar: Jar, finger: String, url: String) -> [(String, String)] {
        Self.loginHeaders(p, finger: finger, cookie: jar.header(for: url))
    }

    private func postJSON(_ url: String, _ form: [(String, String)], params: LoginParams?, jar: Jar, finger: String) async throws -> JSON {
        let r = try await client.send(.postForm(url, form, headers: headers(params, jar: jar, finger: finger, url: url)))
        jar.merge(r.cookies)
        guard let json = r.json, json.isObject else { throw CloudnError("Tianyi Cloud sign-in failed (HTTP \(r.status))") }
        return json
    }

    /// Follow unifyLoginForPC's redirects to the logbox login page (manually, collecting cookies)
    private func loginParams(jar: Jar, finger: String) async throws -> LoginParams {
        var url = R.webURL + "/api/portal/unifyLoginForPC.action?" + R.query([
            ("appId", R.appId), ("clientType", R.clientType), ("returnURL", R.returnURL),
            ("timeStamp", String(Int64(Date().timeIntervalSince1970 * 1000))),
        ])
        var body = ""
        for _ in 0..<10 {
            let r = try await client.send(HTTPRequest(url: url, headers: headers(nil, jar: jar, finger: finger, url: url), followRedirects: false))
            jar.merge(r.cookies)
            if (300..<400).contains(r.status), let loc = r.header("location"), let next = URL(string: loc, relativeTo: URL(string: url)) {
                url = next.absoluteURL.absoluteString
                continue
            }
            body = r.text
            break
        }
        guard let params = Self.parseLoginParams(finalURL: url, page: body) else { throw CloudnError("Tianyi Cloud sign-in failed: couldn't get login params") }
        return params
    }

    /// The new login page puts lt / reqId in the redirect URL (paramId fetched separately); old pages write them in page variables
    static func parseLoginParams(finalURL: String, page: String) -> LoginParams? {
        if let comps = URLComponents(string: finalURL) {
            let items = comps.queryItems ?? []
            let lt = items.first { $0.name == "lt" }?.value ?? ""
            let reqId = items.first { $0.name == "reqId" }?.value ?? ""
            if !lt.isEmpty && !reqId.isEmpty {
                return LoginParams(lt: lt, reqId: reqId, paramId: Rx(#"paramId = "(.+?)""#).first(in: page) ?? "",
                                   captchaToken: Rx(#"'captchaToken' value='(.+?)'"#).first(in: page) ?? "", referer: finalURL)
            }
        }
        guard let lt = Rx(#"lt = "(.+?)""#).first(in: page), let reqId = Rx(#"reqId = "(.+?)""#).first(in: page) else { return nil }
        var referer = R.authURL + "/api/logbox/separate/web/index.html?appId=\(R.encode(R.appId))&lt=\(R.encode(lt))&reqId=\(R.encode(reqId))"
        if let enc = Rx(#"encryptUrl = "(.+?)""#).first(in: page) { referer += "&encryptUrl=\(R.encode(enc))" }
        return LoginParams(lt: lt, reqId: reqId, paramId: Rx(#"paramId = "(.+?)""#).first(in: page) ?? "",
                           captchaToken: Rx(#"'captchaToken' value='(.+?)'"#).first(in: page) ?? "", referer: referer)
    }

    /// The new login page's paramId is issued by appConf.do
    private func paramId(_ p: LoginParams, jar: Jar, finger: String) async throws -> String {
        let json = try await postJSON(R.authURL + "/api/logbox/oauth2/appConf.do", [("version", "2.0"), ("appKey", R.appId)],
                                      params: p, jar: jar, finger: finger)
        guard let id = json["data"]["paramId"].string.nilIfBlank else {
            let msg = json.string("msg", "message")
            throw CloudnError(msg.isEmpty ? "Tianyi Cloud sign-in failed: couldn't get login params" : "Tianyi Cloud sign-in failed: \(msg)")
        }
        return id
    }
}

// MARK: - RSA (PKCS#1 v1.5 public-key encryption)

/// RSA public-key encryption for Tianyi Cloud sign-in and upload signing: the public key is a base64 SubjectPublicKeyInfo (or PKCS#1 RSAPublicKey)
enum Cloud189RSA {
    struct PublicKey: Equatable {
        let modulus: BigUInt
        let exponent: BigUInt
        let size: Int
    }

    static func parse(_ base64: String) -> PublicKey? {
        let cleaned = base64.components(separatedBy: .newlines).filter { !$0.hasPrefix("-----") }.joined()
            .replacingOccurrences(of: " ", with: "")
        guard let data = Crypto.base64Decode(cleaned) else { return nil }
        return parse(der: Array(data))
    }

    /// DER: SEQUENCE { SEQUENCE { algorithm }, BIT STRING { SEQUENCE { INTEGER n, INTEGER e } } }
    static func parse(der: [UInt8]) -> PublicKey? {
        guard let outer = tlv(der, at: 0), outer.tag == 0x30 else { return nil }
        // Directly an RSAPublicKey
        if let first = tlv(der, at: outer.start), first.tag == 0x02 { return rsaKey(der, from: outer.start) }
        var pos = outer.start
        while pos < outer.end, let item = tlv(der, at: pos) {
            if item.tag == 0x03, item.end - item.start > 1 {
                let inner = Array(der[(item.start + 1)..<item.end])
                guard let seq = tlv(inner, at: 0), seq.tag == 0x30 else { return nil }
                return rsaKey(inner, from: seq.start)
            }
            pos = item.end
        }
        return nil
    }

    private static func rsaKey(_ bytes: [UInt8], from start: Int) -> PublicKey? {
        guard let n = tlv(bytes, at: start), n.tag == 0x02, let e = tlv(bytes, at: n.end), e.tag == 0x02 else { return nil }
        var nBytes = Array(bytes[n.start..<n.end])
        while nBytes.first == 0 { nBytes.removeFirst() }
        guard !nBytes.isEmpty else { return nil }
        return PublicKey(modulus: BigUInt(bytes: nBytes), exponent: BigUInt(bytes: Array(bytes[e.start..<e.end])), size: nBytes.count)
    }

    /// Read one TLV: returns the tag and the content's start/end indexes
    private static func tlv(_ b: [UInt8], at pos: Int) -> (tag: UInt8, start: Int, end: Int)? {
        guard pos + 1 < b.count else { return nil }
        let tag = b[pos]
        var len = Int(b[pos + 1])
        var start = pos + 2
        if len & 0x80 != 0 {
            let count = len & 0x7f
            guard count > 0, count <= 4, start + count <= b.count else { return nil }
            len = 0
            for i in 0..<count { len = len << 8 | Int(b[start + i]) }
            start += count
        }
        guard start + len <= b.count else { return nil }
        return (tag, start, start + len)
    }

    /// EM = 00 02 PS(non-zero random) 00 M, then m^e mod n
    static func encrypt(_ message: [UInt8], key: PublicKey) -> [UInt8]? {
        let k = key.size
        guard message.count <= k - 11 else { return nil }
        var em: [UInt8] = [0, 2]
        for _ in 0..<(k - 3 - message.count) { em.append(UInt8.random(in: 1...255)) }
        em.append(0)
        em += message
        return BigUInt(bytes: em).power(key.exponent, modulus: key.modulus).bytes(length: k)
    }

    /// Encrypt then convert to uppercase hex (the sign-in userName / password)
    static func encryptHex(_ text: String, publicKey: String) -> String? {
        guard let key = parse(publicKey), let out = encrypt(Array(text.utf8), key: key) else { return nil }
        return Crypto.hex(out).uppercased()
    }
}
