// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Aliyun Drive share parsing: get_share_by_anonymous for the title → get_share_token for a share token (with access code) → adrive/v3/file/list for listing (no login);
// downloading requires login: exchange refresh_token for access_token, then call get_share_link_download_url.
// Protocol details based on OpenList's (AGPL-3.0) aliyundrive_share driver.
import Foundation

public final class AliyunResolver: ShareResolver, @unchecked Sendable {
    public var platform: SharePlatform { .aliyun }
    public var supportsGuestDownload: Bool { false }

    static let api = "https://api.alipan.com"
    static let authAPI = "https://auth.alipan.com/v2/account/token"
    static let webSite = "https://www.alipan.com"
    public static let loginURL = "https://www.alipan.com/sign/in"
    static let ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
    /// Client identifier required by the share API (rate limited without it)
    static let canary = "client=web,app=share,version=v2.3.1"
    /// The web version stores the login state JSON in localStorage's token
    public static let readScript = "(function(){try{return localStorage.getItem('token')||''}catch(e){return ''}})()"

    let credentials: CredentialStore
    let client: HTTPClient
    let tokens = TokenCache()
    /// Personal drive account info cached by access token (re-fetched when the token changes, naturally following account switches)
    let driveCache = DriveCache()

    public init(credentials: CredentialStore = NoCredentials(), client: HTTPClient = .shared) {
        self.credentials = credentials
        self.client = client
    }

    // MARK: ShareResolver

    public func openSession(_ share: ParsedShare, pwd: String?) async throws -> ShareSession {
        let code = pwd?.nilIfBlank ?? share.pwd ?? ""
        let info = try? await call("/adrive/v3/share_link/get_share_by_anonymous?share_id=\(share.shareId)",
                                   ["share_id": share.shareId], fallback: "Failed to get share info")
        if let info, info["has_pwd"].bool, code.isEmpty {
            throw CloudnError("This Aliyun Drive share requires an access code; enter it and resolve again")
        }
        let token = try await shareToken(share.shareId, pwd: code)
        await tokens.setPwd(share.shareId, code)
        let title = info?.string("share_name", "share_title", "display_name").nilIfBlank ?? "Aliyun Drive share"
        let root = Self.folderId(in: share.url) ?? "root"
        return ShareSession(platform: .aliyun, shareId: share.shareId, stoken: token, title: title, rootId: root)
    }

    public func list(_ session: ShareSession, dirId: String) async throws -> [ShareFile] {
        var all: [ShareFile] = []
        var marker = ""
        for _ in 0..<200 {
            let body: [String: Any] = ["share_id": session.shareId, "parent_file_id": dirId.nilIfBlank ?? "root", "limit": 100,
                                       "order_by": "name", "order_direction": "ASC", "marker": marker]
            let json = try await shareCall("/adrive/v3/file/list", body, session: session, fallback: "Failed to get the share's file list")
            all += json["items"].array.map { Self.parseFile($0, parent: dirId) }
            marker = json["next_marker"].string
            if marker.isEmpty { break }
        }
        return all
    }

    public func downloadLink(_ session: ShareSession, file: ShareFile) async throws -> DownloadLink {
        guard let access = try await accessToken() else {
            throw CloudnError("Aliyun Drive shares require signing in to download; sign in to Aliyun Drive on the \"Me\" tab first")
        }
        let body: [String: Any] = ["drive_id": file.token, "file_id": file.fid, "expire_sec": 600, "share_id": session.shareId]
        let json: JSON
        do {
            json = try await shareCall("/v2/file/get_share_link_download_url", body, session: session, fallback: "Failed to get the download URL", access: access)
        } catch let e as CloudnError where e.code == Self.accessExpired {
            // The access token expired early (e.g. signed out elsewhere): renew once and retry
            guard let fresh = try await accessToken(rejecting: access) else { throw e }
            json = try await shareCall("/v2/file/get_share_link_download_url", body, session: session, fallback: "Failed to get the download URL", access: fresh)
        }
        let url = json.string("download_url", "url")
        guard !url.isEmpty else { throw CloudnError("Aliyun Drive returned no download URL") }
        return DownloadLink(fileName: file.name, url: url, size: file.size, headers: ["User-Agent": Self.ua, "Referer": Self.webSite + "/"])
    }

    // MARK: Links

    /// The link points directly to a folder in the share: /s/<share>/folder/<folder>
    static func folderId(in url: String) -> String? {
        Rx(#"/s/[A-Za-z0-9]+/folder/([A-Za-z0-9]+)"#).first(in: url)
    }

    static func parseFile(_ j: JSON, parent: String) -> ShareFile {
        ShareFile(fid: j["file_id"].string, name: j["name"].string, size: j["size"].int64, isDirectory: j["type"].string == "folder",
                  parentId: parent, token: j["drive_id"].string, modified: ISO8601DateFormatter.listText(j["updated_at"].string))
    }

    // MARK: Share token

    private func shareToken(_ shareId: String, pwd: String) async throws -> String {
        let json = try await call("/v2/share_link/get_share_token", ["share_id": shareId, "share_pwd": pwd], fallback: "Failed to get the share token")
        let token = json["share_token"].string
        guard !token.isEmpty else { throw CloudnError("Failed to get the Aliyun Drive share token") }
        await tokens.setShare(shareId, token)
        return token
    }

    /// Requests with the share token; when it expires (about 2 hours), get a new one and retry once
    private func shareCall(_ path: String, _ body: [String: Any], session: ShareSession, fallback: String, access: String? = nil) async throws -> JSON {
        let current = await tokens.share(session.shareId) ?? session.stoken
        do {
            return try await call(path, body, fallback: fallback, shareToken: current, access: access)
        } catch let e as CloudnError where e.code == Self.shareTokenExpired {
            let fresh = try await shareToken(session.shareId, pwd: await tokens.pwd(session.shareId) ?? "")
            return try await call(path, body, fallback: fallback, shareToken: fresh, access: access)
        }
    }

    static let shareTokenExpired = 4011
    static let accessExpired = 4012

    private func call(_ path: String, _ body: [String: Any], fallback: String, shareToken: String? = nil, access: String? = nil) async throws -> JSON {
        var headers: [(String, String)] = [("User-Agent", Self.ua), ("X-Canary", Self.canary), ("Origin", Self.webSite),
                                           ("Referer", Self.webSite + "/")]
        if let shareToken { headers.append(("x-share-token", shareToken)) }
        if let access { headers.append(("Authorization", "Bearer " + access)) }
        let r = try await client.send(.postJSON(Self.api + path, body, headers: headers))
        guard let json = r.json else { throw CloudnError("Failed to parse the Aliyun Drive response (HTTP \(r.status))") }
        if r.isSuccess, json["code"].string.isEmpty { return json }
        throw Self.error(json, status: r.status, fallback: fallback)
    }

    static func error(_ json: JSON, status: Int, fallback: String) -> CloudnError {
        let code = json["code"].string
        let message = json["message"].string
        switch code {
        case "ShareLinkTokenInvalid": return CloudnError("The Aliyun Drive share token expired", code: shareTokenExpired)
        case "AccessTokenInvalid", "AccessTokenExpired": return CloudnError("Aliyun Drive login expired; sign in again on the \"Me\" tab", code: accessExpired)
        case "InvalidResource.SharePwd", "SharePwdIncorrect": return CloudnError("Incorrect Aliyun Drive access code")
        case "ShareLink.Cancelled": return CloudnError("The Aliyun Drive share was cancelled")
        case "ShareLink.Expired": return CloudnError("The Aliyun Drive share has expired")
        case "ShareLink.Forbidden": return CloudnError("The Aliyun Drive share was banned for violations")
        case "NotFound.ShareLink": return CloudnError("The Aliyun Drive share doesn't exist")
        case "TooManyRequests": return CloudnError("Too many requests to Aliyun Drive; try again later")
        default:
            return CloudnError("Aliyun Drive: \(message.nilIfBlank ?? "\(fallback) (HTTP \(status))")")
        }
    }

    // MARK: Login

    /// Current account's access_token; nil if not signed in. Renewed with refresh_token and written back when about to expire (or just rejected).
    /// refresh_token changes on every renewal and the old one is invalidated: concurrent renewals are merged into one (CredentialRenewal)
    func accessToken(rejecting rejected: String? = nil) async throws -> String? {
        guard var raw = await credentials.cookie(for: .aliyun)?.nilIfBlank, var cred = AliyunCredential.parse(raw) else { return nil }
        // Already renewed during login validation (the saved refresh_token is invalidated): swap in the new credentials from that renewal
        if let newer = await CredentialRenewal.shared.validatedRenewal(.aliyun, refreshToken: cred.refreshToken),
           let parsed = AliyunCredential.parse(newer) {
            await credentials.updateCookie(newer, replacing: raw, for: .aliyun)
            raw = newer
            cred = parsed
        }
        if !cred.accessToken.isEmpty, cred.accessToken != rejected, cred.expiresAt - 300 > Int64(Date().timeIntervalSince1970) {
            return cred.accessToken
        }
        let (stored, current, http, store) = (raw, cred, client, credentials)
        let renewed = try await CredentialRenewal.shared.renew(.aliyun, raw: stored) {
            let renewed = try await AliyunCredential.refresh(current, client: http)
            await store.updateCookie(renewed.serialized, replacing: stored, for: .aliyun)
            return renewed.serialized
        }
        return AliyunCredential.parse(renewed)?.accessToken
    }

    /// Login state check: goes through the renewal flow (the new refresh_token from renewal is written back); can't use AccountValidator, which validates without saving
    public func checkLogin() async -> Bool {
        (try? await accessToken()) != nil
    }

    actor DriveCache {
        private var access = ""
        private var account: DriveAccount?
        func get(_ token: String) -> DriveAccount? { token == access ? account : nil }
        func set(_ token: String, _ a: DriveAccount) { access = token; account = a }
        /// The device signature only depends on the user id and costs two elliptic curve scalar multiplications: cached per user
        private var signatures: [String: (deviceId: String, signature: String, publicKey: String)] = [:]
        func signature(_ userId: String) -> (deviceId: String, signature: String, publicKey: String)? {
            if let s = signatures[userId] { return s }
            let s = AliyunResolver.deviceSignature(userId: userId)
            signatures[userId] = s
            return s
        }
    }

    actor TokenCache {
        var shares: [String: String] = [:]
        var pwds: [String: String] = [:]
        func share(_ id: String) -> String? { shares[id] }
        func setShare(_ id: String, _ t: String) { shares[id] = t }
        func pwd(_ id: String) -> String? { pwds[id] }
        func setPwd(_ id: String, _ p: String) { pwds[id] = p }
    }
}

/// Aliyun Drive login credentials: the web localStorage token JSON, or a manually pasted refresh_token
public struct AliyunCredential: Equatable, Sendable {
    public var refreshToken: String
    public var accessToken: String
    /// access_token expiry (Unix seconds); 0 for unknown
    public var expiresAt: Int64
    public var nickname: String

    public static func parse(_ raw: String) -> AliyunCredential? {
        let text = raw.trimmed
        if let json = JSON(text: text), json.isObject {
            let refresh = json.string("refresh_token", "refreshToken")
            guard !refresh.isEmpty else { return nil }
            var expires = json["expires_at"].int64
            if expires == 0, let date = ISO8601DateFormatter.flexible(json["expire_time"].string) {
                expires = Int64(date.timeIntervalSince1970)
            }
            return AliyunCredential(refreshToken: refresh, accessToken: json.string("access_token", "accessToken"), expiresAt: expires,
                                    nickname: json.string("nick_name", "user_name", "nickname"))
        }
        // Bare refresh_token: 32 hex characters
        guard text.count >= 20, text.count <= 128, text.allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }
        return AliyunCredential(refreshToken: text, accessToken: "", expiresAt: 0, nickname: "")
    }

    public var serialized: String {
        String(decoding: JSON.serialize(["refresh_token": refreshToken, "access_token": accessToken, "expires_at": expiresAt,
                                         "nick_name": nickname]), as: UTF8.self)
    }

    /// Exchange refresh_token for a new access_token (also returns a new refresh_token)
    public static func refresh(_ cred: AliyunCredential, client: HTTPClient) async throws -> AliyunCredential {
        let r = try await client.send(.postJSON(AliyunResolver.authAPI, ["refresh_token": cred.refreshToken, "grant_type": "refresh_token"],
                                                headers: [("User-Agent", AliyunResolver.ua)]))
        // Rate limiting / server failures aren't login expiry
        if r.status == 429 || r.status >= 500 { throw CloudnError("Aliyun Drive login renewal failed (HTTP \(r.status)); try again later") }
        guard let json = r.json else { throw CloudnError("Aliyun Drive login renewal failed (HTTP \(r.status))") }
        let access = json["access_token"].string
        guard r.isSuccess, !access.isEmpty else {
            throw CloudnError("Aliyun Drive login expired; sign in again on the \"Me\" tab", code: AliyunResolver.accessExpired)
        }
        let lifetime = json["expires_in"].int64 > 0 ? json["expires_in"].int64 : 7200
        return AliyunCredential(refreshToken: json["refresh_token"].string.nilIfBlank ?? cred.refreshToken, accessToken: access,
                                expiresAt: Int64(Date().timeIntervalSince1970) + lifetime,
                                nickname: json.string("nick_name", "user_name").nilIfBlank ?? cred.nickname)
    }

    /// Validation: if access_token is still valid, query user info (doesn't consume refresh_token); otherwise renew once
    public static func nickname(_ cred: AliyunCredential, client: HTTPClient) async -> String? {
        if !cred.accessToken.isEmpty, cred.expiresAt == 0 || cred.expiresAt > Int64(Date().timeIntervalSince1970) {
            if let r = try? await client.send(.postJSON("https://api.alipan.com/v2/user/get", [String: Any](),
                                                        headers: [("Authorization", "Bearer " + cred.accessToken), ("User-Agent", AliyunResolver.ua)])),
               r.isSuccess, let json = r.json, !json["user_id"].string.isEmpty {
                return json.string("nick_name", "user_name").nilIfBlank ?? cred.nickname.nilIfBlank ?? "Aliyun Drive user"
            }
        }
        guard let renewed = try? await refresh(cred, client: client) else { return nil }
        // The old refresh_token was used up by this renewal, but the app then saves the old credentials: record the new ones, and the resolver swaps them in the first time it reads the old ones
        await CredentialRenewal.shared.recordValidated(.aliyun, consumedRefreshToken: cred.refreshToken, renewed: renewed.serialized)
        return renewed.nickname.nilIfBlank ?? "Aliyun Drive user"
    }
}

private final class AliyunDateFormatters: @unchecked Sendable {
    static let shared = AliyunDateFormatters()
    private let lock = NSLock()
    private let list: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()
    private let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    func listText(_ iso: String) -> String {
        guard let date = flexible(iso) else { return iso }
        lock.lock(); defer { lock.unlock() }
        return list.string(from: date)
    }

    func flexible(_ s: String) -> Date? {
        guard !s.isEmpty else { return nil }
        lock.lock(); defer { lock.unlock() }
        return isoFractional.date(from: s) ?? isoPlain.date(from: s)
    }
}

extension ISO8601DateFormatter {
    /// Modification time shown in the list: ISO 8601 converted to local "yyyy-MM-dd HH:mm"; returned as-is if unrecognized
    static func listText(_ iso: String) -> String {
        AliyunDateFormatters.shared.listText(iso)
    }

    /// ISO 8601 time with or without milliseconds
    static func flexible(_ s: String) -> Date? {
        AliyunDateFormatters.shared.flexible(s)
    }
}
