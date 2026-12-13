// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// PikPak: share parsing (drive/v1/share → share/detail listing → share/file_info direct links), password sign-in, token renewal and CAPTCHA tokens.
// Protocol details based on OpenList's (AGPL-3.0) drivers/pikpak, drivers/pikpak_share:
// client_id / client_secret / captcha_sign salt table / custom UA (devicesign), /v1/shield/captcha/init, /v1/auth/signin, /v1/auth/token,
// error codes 16 / 4121 / 4122 (token expired), 9 (captcha token expired), 4126 (refresh_token invalid);
// share saving via share/restore and share creation via POST drive/v1/share based on Quan666/PikPakAPI (MIT).
// My Drive, saving, upload and offline download are in PikPakDrive.swift.
import Foundation

// MARK: - Client parameters

/// Identity and signing parameters of the official PikPak clients (OpenList drivers/pikpak/util.go)
struct PikPakClientInfo: Equatable, Sendable {
    let name: String
    let id: String
    let secret: String
    let version: String
    let packageName: String
    let sdkVersion: String
    let algorithms: [String]

    static let android = PikPakClientInfo(
        name: "android", id: "YNxT9w7GMdWvEOKa", secret: "dbw2OtmVEeuUvIptb1Coyg", version: "1.53.2",
        packageName: "com.pikcloud.pikpak", sdkVersion: "2.0.6.206003",
        algorithms: [
            "SOP04dGzk0TNO7t7t9ekDbAmx+eq0OI1ovEx", "nVBjhYiND4hZ2NCGyV5beamIr7k6ifAsAbl",
            "Ddjpt5B/Cit6EDq2a6cXgxY9lkEIOw4yC1GDF28KrA", "VVCogcmSNIVvgV6U+AochorydiSymi68YVNGiz",
            "u5ujk5sM62gpJOsB/1Gu/zsfgfZO", "dXYIiBOAHZgzSruaQ2Nhrqc2im", "z5jUTBSIpBN9g4qSJGlidNAutX6", "KJE2oveZ34du/g1tiimm",
        ])

    static let web = PikPakClientInfo(
        name: "web", id: "YUMx5nI8ZU8Ap8pm", secret: "dbw2OtmVEeuUvIptb1Coyg", version: "2.0.0",
        packageName: "mypikpak.com", sdkVersion: "8.0.3",
        algorithms: [
            "C9qPpZLN8ucRTaTiUMWYS9cQvWOE", "+r6CQVxjzJV6LCV", "F", "pFJRC", "9WXYIDGrwTCz2OiVlgZa90qpECPD6olt", "/750aCr4lm/Sly/c",
            "RB+DT/gZCrbV", "", "CyLsf7hdkIRxRm215hl", "7xHvLi2tOYP0Y92b", "ZGTXXxu8E/MIWaEDB+Sm/", "1UI3",
            "E7fP5Pfijd+7K+t6Tg/NhuLq0eEUVChpJSkrKxpO", "ihtqpG6FMt65+Xk+tWUH2", "NhXXU9rg4XXdzo7u5o",
        ])

    static let webUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/117.0.0.0 Safari/537.36"

    static func named(_ name: String) -> PikPakClientInfo? {
        switch name {
        case "android": return .android
        case "web": return .web
        default: return nil
        }
    }

    /// captcha_sign = "1." + repeated md5(previous round + salt), starting from client_id + version + package + device_id + millisecond timestamp
    func captchaSign(deviceId: String, timestamp: String) -> String {
        var s = id + version + packageName + deviceId + timestamp
        for salt in algorithms { s = Crypto.md5Hex(s + salt) }
        return "1." + s
    }

    /// devicesign = "div101." + device_id + md5(sha1(device_id + package + "1" + "appkey"))
    static func deviceSign(deviceId: String, packageName: String) -> String {
        "div101." + deviceId + Crypto.md5Hex(Crypto.sha1Hex(deviceId + packageName + "1appkey"))
    }

    /// The Android client's custom UA (BuildCustomUserAgent); the web client uses a desktop browser UA
    func userAgent(deviceId: String, userId: String, now: Date = Date()) -> String {
        guard name == "android" else { return Self.webUA }
        let ms = Int64(now.timeIntervalSince1970 * 1000)
        let parts = [
            "ANDROID-\(packageName)/\(version)", "protocolVersion/200", "accesstype/", "clientid/\(id)", "clientversion/\(version)",
            "action_type/", "networktype/WIFI", "sessionid/", "deviceid/\(deviceId)", "providername/NONE",
            "devicesign/\(Self.deviceSign(deviceId: deviceId, packageName: packageName))", "refresh_token/", "sdkversion/\(sdkVersion)",
            "datetime/\(ms)", "usrno/\(userId)", "appname/android-\(packageName)", "session_origin/", "grant_type/", "appid/", "clientip/",
            "devicename/Xiaomi_M2004j7ac", "osversion/13", "platformversion/10", "accessmode/", "devicemodel/M2004J7AC",
        ]
        return parts.joined(separator: " ") + " "
    }
}

// MARK: - Credentials

/// PikPak login credentials, stored as JSON in the account's cookie slot; a manually pasted bare refresh_token is also accepted
public struct PikPakCredential: Equatable, Sendable {
    public var refreshToken: String
    public var accessToken: String
    /// access_token expiry (Unix seconds); 0 means unknown
    public var expiresAt: Int64
    public var deviceId: String
    public var captchaToken: String
    public var userId: String
    public var username: String
    /// The client the token belongs to (android / web); empty = unknown (bare refresh_token), tried in turn when renewing
    public var client: String

    public init(refreshToken: String, accessToken: String = "", expiresAt: Int64 = 0, deviceId: String = "", captchaToken: String = "",
                userId: String = "", username: String = "", client: String = "") {
        self.refreshToken = refreshToken
        self.accessToken = accessToken
        self.expiresAt = expiresAt
        self.deviceId = deviceId
        self.captchaToken = captchaToken
        self.userId = userId
        self.username = username
        self.client = client
    }

    static let tokenRx = Rx(#"^[A-Za-z0-9._~+/=-]+$"#)

    public static func parse(_ raw: String) -> PikPakCredential? {
        var text = raw.trimmed
        if text.hasPrefix("\""), let unquoted = JSON(text: text)?.raw as? String { text = unquoted.trimmed }
        guard !text.isEmpty else { return nil }
        if !text.hasPrefix("{") {
            // Bare refresh_token (like os.xxxx)
            guard (16...4096).contains(text.count), tokenRx.matches(text) else { return nil }
            return PikPakCredential(refreshToken: text)
        }
        guard let json = JSON(text: text), json.isObject else { return nil }
        let refresh = json.string("refresh_token", "refreshToken")
        guard !refresh.isEmpty, tokenRx.matches(refresh) else { return nil }
        // expires_at in the web's localStorage is an ISO time string; if no number is found leave 0 (and check the JWT's exp)
        var expires = json["expires_at"].int64
        if expires == 0 { expires = json["expiry"].int64 }
        let access = json.string("access_token", "accessToken")
        var client = PikPakClientInfo.named(json["client"].string)?.name ?? ""
        if client.isEmpty { client = clientName(fromAccessToken: access) }
        return PikPakCredential(refreshToken: refresh, accessToken: access, expiresAt: expires,
                                deviceId: json.string("device_id", "deviceId"), captchaToken: json.string("captcha_token", "captchaToken"),
                                userId: json.string("user_id", "sub"), username: json.string("username", "user_name"), client: client)
    }

    /// The aud of the access_token (JWT) is the client_id that issued it: credentials copied from the web are recognized as the web client by this
    static func clientName(fromAccessToken token: String) -> String {
        let aud = XunleiCredential.jwtClaim(token, "aud").string
        return [PikPakClientInfo.android, .web].first { $0.id == aud }?.name ?? ""
    }

    public var serialized: String {
        OrderedJSON.object([
            ("refresh_token", .string(refreshToken)), ("access_token", .string(accessToken)), ("expires_at", .int(expiresAt)),
            ("device_id", .string(deviceId)), ("captcha_token", .string(captchaToken)), ("user_id", .string(userId)),
            ("username", .string(username)), ("client", .string(client)),
        ]).text
    }

    /// Expiry of the access_token: if not stored, check exp in the JWT
    var accessExpiry: Int64 {
        if expiresAt > 0 { return expiresAt }
        return XunleiCredential.jwtClaim(accessToken, "exp").int64
    }

    /// Needs renewal first: no access_token, just rejected by the server, or expiring within 5 minutes
    func needsRefresh(rejecting rejected: String? = nil, now: Date = Date()) -> Bool {
        if accessToken.isEmpty || accessToken == rejected { return true }
        let exp = accessExpiry
        return exp > 0 && exp - 300 < Int64(now.timeIntervalSince1970)
    }

    var clientInfo: PikPakClientInfo { PikPakClientInfo.named(client) ?? .android }
}

// MARK: - Auth APIs

enum PikPakAuth {
    static let userBase = "https://user.mypikpak.net"
    static let expiredCode = 4126
    static var expired: CloudnError { CloudnError("PikPak login expired; sign in again on the \"Me\" tab", code: expiredCode) }

    /// This device's fixed device ID (repeat sign-ins aren't treated as a new device)
    static var localDevice: String { DeviceFingerprint.hex("pikpak.device") }

    /// OpenList GetAction: METHOD:path (without domain and query string)
    static func action(_ method: String, _ url: String) -> String {
        method + ":" + (Rx(#"://[^/]+((?:/[^/\s?#]+)*)"#).first(in: url) ?? "")
    }

    /// Pre-sign-in captcha meta: one of email / phone number / username
    static func loginMeta(_ username: String) -> [(String, OrderedJSON)] {
        if Rx(#"\w+([-+.]\w+)*@\w+([-.]\w+)*\.\w+([-.]\w+)*"#).matches(username) { return [("email", .string(username))] }
        if (11...18).contains(username.count) && username.allSatisfy({ $0.isNumber || $0 == "+" || $0 == " " }) {
            return [("phone_number", .string(username))]
        }
        return [("username", .string(username))]
    }

    static func captchaBody(action: String, captcha: String, client: PikPakClientInfo, deviceId: String,
                            meta: [(String, OrderedJSON)], timestamp: String) -> OrderedJSON {
        let sign: [(String, OrderedJSON)] = [("client_version", .string(client.version)), ("package_name", .string(client.packageName)),
                                             ("timestamp", .string(timestamp)),
                                             ("captcha_sign", .string(client.captchaSign(deviceId: deviceId, timestamp: timestamp)))]
        return .object([
            ("action", .string(action)), ("captcha_token", .string(captcha)), ("client_id", .string(client.id)),
            ("device_id", .string(deviceId)), ("meta", .object(meta + sign)),
            ("redirect_uri", .string("xlaccsdk01://xbase.cloud/callback?state=harbor")),
        ])
    }

    static func headers(_ client: PikPakClientInfo, deviceId: String, userId: String, access: String = "", captcha: String = "") -> [(String, String)] {
        var h: [(String, String)] = [("User-Agent", client.userAgent(deviceId: deviceId, userId: userId)), ("X-Device-ID", deviceId),
                                     ("X-Client-ID", client.id), ("Content-Type", "application/json; charset=utf-8"),
                                     ("Accept-Language", "zh-CN")]
        if !access.isEmpty { h.append(("Authorization", "Bearer " + access)) }
        if !captcha.isEmpty { h.append(("X-Captcha-Token", captcha)) }
        return h
    }

    /// /v1/shield/captcha/init: returns a new captcha token; errors when the server requires a CAPTCHA (gives a url and no token)
    static func initCaptcha(action: String, meta: [(String, OrderedJSON)], captcha: String, client: PikPakClientInfo, deviceId: String,
                            userId: String, access: String, http: HTTPClient, strict: Bool) async throws -> String {
        let ts = String(Int64(Date().timeIntervalSince1970 * 1000))
        let body = captchaBody(action: action, captcha: captcha, client: client, deviceId: deviceId, meta: meta, timestamp: ts)
        let req = HTTPRequest(url: userBase + "/v1/shield/captcha/init?client_id=" + client.id, method: "POST",
                              headers: headers(client, deviceId: deviceId, userId: userId, access: access), body: Data(body.text.utf8))
        let r = try await http.send(req)
        guard let json = r.json, json.isObject else { throw CloudnError("PikPak verification init failed (HTTP \(r.status))") }
        if isError(json) { throw error(json, status: r.status) }
        let token = json["captcha_token"].string
        if !json["url"].string.isEmpty && (strict || token.isEmpty) {
            throw CloudnError("PikPak requires completing a CAPTCHA; try again later, or sign in once in the official app first")
        }
        guard !token.isEmpty else { throw CloudnError("PikPak verification init failed; try again later") }
        return token
    }

    /// Exchange refresh_token for a new access_token (the refresh_token is renewed too). When the token's client is unknown, try the Android and web clients in turn
    static func refresh(_ cred: PikPakCredential, client http: HTTPClient) async throws -> PikPakCredential {
        let candidates = PikPakClientInfo.named(cred.client).map { [$0] } ?? [.android, .web]
        let device = cred.deviceId.nilIfBlank ?? localDevice
        var lastError: CloudnError = expired
        for info in candidates {
            let body = OrderedJSON.object([("client_id", .string(info.id)), ("client_secret", .string(info.secret)),
                                           ("grant_type", .string("refresh_token")), ("refresh_token", .string(cred.refreshToken))])
            let r = try await http.send(HTTPRequest(url: userBase + "/v1/auth/token?client_id=" + info.id, method: "POST",
                                                    headers: [("Content-Type", "application/json; charset=utf-8"), ("X-Device-ID", device),
                                                              ("Accept-Language", "zh-CN")],
                                                    body: Data(body.text.utf8)))
            // Rate limiting / server errors aren't an expired login
            if r.status == 429 || r.status >= 500 { throw CloudnError("PikPak login renewal failed (HTTP \(r.status)); try again later") }
            guard let json = r.json, json.isObject else { throw CloudnError("PikPak login renewal failed (HTTP \(r.status))") }
            if let renewed = applyToken(json, to: cred, client: info, deviceId: device) { return renewed }
            lastError = isAuthError(json) || json["error_code"].int == expiredCode || json["error"].string == "invalid_grant"
                ? expired : error(json, status: r.status)
        }
        throw lastError
    }

    /// Sign-in / renewal response → credentials; nil if no token was returned
    static func applyToken(_ json: JSON, to cred: PikPakCredential, client: PikPakClientInfo, deviceId: String,
                           now: Date = Date()) -> PikPakCredential? {
        let access = json["access_token"].string
        let refresh = json["refresh_token"].string
        guard !access.isEmpty, !isError(json) else { return nil }
        var out = cred
        out.accessToken = access
        out.refreshToken = refresh.nilIfBlank ?? cred.refreshToken
        let lifetime = json["expires_in"].int64 > 0 ? json["expires_in"].int64 : 7200
        out.expiresAt = Int64(now.timeIntervalSince1970) + lifetime
        out.userId = json["sub"].string.nilIfBlank ?? cred.userId
        out.deviceId = deviceId
        out.client = client.name
        return out
    }

    /// Nickname from GET /v1/user/me; nil for an invalid token
    static func nickname(_ cred: PikPakCredential, client http: HTTPClient) async -> String? {
        let info = cred.clientInfo
        let device = cred.deviceId.nilIfBlank ?? localDevice
        guard !cred.accessToken.isEmpty,
              let r = try? await http.send(.get(userBase + "/v1/user/me",
                                                headers: headers(info, deviceId: device, userId: cred.userId, access: cred.accessToken))),
              r.isSuccess, let json = r.json, !isError(json), !json["sub"].string.isEmpty || !json["name"].string.isEmpty else { return nil }
        return displayName(json, fallback: cred.username)
    }

    static func displayName(_ me: JSON, fallback: String) -> String {
        me.string("name", "email", "phone_number").nilIfBlank ?? fallback.nilIfBlank ?? "PikPak user"
    }

    // MARK: Errors

    static func isError(_ json: JSON) -> Bool {
        json["error_code"].int != 0 || !json["error"].string.isEmpty
    }

    /// access_token expired / invalid
    static func isAuthError(_ json: JSON) -> Bool {
        [16, 4121, 4122].contains(json["error_code"].int) || json["error"].string == "unauthenticated"
    }

    /// Captcha token expired / invalid
    static func isCaptchaError(_ json: JSON) -> Bool {
        json["error_code"].int == 9 || json["error"].string.lowercased().contains("captcha")
    }

    static func error(_ json: JSON, status: Int) -> CloudnError {
        let code = json["error_code"].int
        let err = json["error"].string
        let desc = json.string("error_description", "error_message", "message")
        switch err {
        case "invalid_account_or_password": return CloudnError("Wrong PikPak account or password")
        case "invalid_grant": return expired
        case "unauthenticated": return CloudnError("PikPak login expired; sign in again on the \"Me\" tab", code: expiredCode)
        case "file_space_not_enough": return CloudnError("Not enough PikPak storage")
        case "file_not_found", "file_in_recycle_bin": return CloudnError("The PikPak file doesn't exist or was deleted")
        case "permission_denied": return CloudnError("PikPak: no permission for this operation")
        case let e where e.hasPrefix("task_daily_create_limit") || e.hasPrefix("task_run_nums_limit"):
            return CloudnError("PikPak's offline download quota for today is used up (free accounts are limited)")
        default: break
        }
        if isCaptchaError(json) { return CloudnError("PikPak CAPTCHA verification failed; try again later") }
        if code == 10 { return CloudnError(desc.nilIfBlank.map { "PikPak: \($0)" } ?? "Too many PikPak operations; try again later") }
        if [16, 4121, 4122].contains(code) { return CloudnError("PikPak login expired; sign in again on the \"Me\" tab", code: expiredCode) }
        return CloudnError("PikPak: " + (desc.nilIfBlank ?? err.nilIfBlank ?? "Request failed (HTTP \(status))"))
    }
}

// MARK: - Resolver

public final class PikPakResolver: ShareResolver, @unchecked Sendable {
    public var platform: SharePlatform { .pikpak }
    public var supportsGuestDownload: Bool { false }

    static let downloadUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    let credentials: CredentialStore
    let client: HTTPClient
    let api: String
    let state = State()

    actor State {
        /// Account (user id + device ID) → most recently initialized captcha token
        var captchas: [String: String] = [:]
        /// shareId → access code (re-exchanged when pass_code_token expires)
        var passCodes: [String: String] = [:]
        /// shareId → latest pass_code_token
        var passTokens: [String: String] = [:]
        func captcha(_ key: String) -> String? { captchas[key] }
        func setCaptcha(_ key: String, _ v: String) { captchas[key] = v }
        func setPass(_ id: String, code: String, token: String) { passCodes[id] = code; passTokens[id] = token }
        func setPassToken(_ id: String, _ token: String) { passTokens[id] = token }
    }

    /// Identity for one request
    struct Identity: Sendable {
        let access: String
        let deviceId: String
        let userId: String
        let client: PikPakClientInfo
        var captcha: String
        var captchaKey: String { userId + "|" + deviceId }
    }

    public init(credentials: CredentialStore = NoCredentials(), client: HTTPClient = .shared, api: String = "https://api-drive.mypikpak.net") {
        self.credentials = credentials
        self.client = client
        self.api = api
    }

    // MARK: Link detection

    static let linkRx = Rx(#"(?:^|[/.])mypikpak\.(?:com|net)/s/([A-Za-z0-9_-]{6,})(?:/([A-Za-z0-9_-]{6,}))?"#, ignoreCase: true)
    static let pwdRx = Rx(#"[?&#](?:pwd|pass_code|passcode|password)=([A-Za-z0-9]+)"#, ignoreCase: true)

    /// mypikpak.com/s/<share id>[/<subfolder id>][?pwd=access code]
    static func shareTarget(_ url: String) -> (id: String, pwd: String?)? {
        guard let m = linkRx.firstMatch(in: url), !m[1].isEmpty else { return nil }
        return (m[1], pwdRx.first(in: url))
    }

    /// The link points directly to a folder inside the share
    static func folderId(in url: String) -> String? {
        linkRx.firstMatch(in: url).flatMap { $0[2].nilIfBlank }
    }

    // MARK: Account

    /// Normalize credentials to the saved form (JSON); a bare refresh_token gets this device's device ID
    static func normalizeCredential(_ raw: String) -> String {
        guard var cred = PikPakCredential.parse(raw) else { return raw.trimmed }
        if cred.deviceId.isEmpty { cred.deviceId = PikPakAuth.localDevice }
        return cred.serialized
    }

    /// Validate credentials and return the nickname; renew once if the access_token expired (new credentials go to CredentialRenewal, and the resolver swaps them in when it reads the old ones)
    static func validate(cookie: String) async -> String? {
        guard var cred = PikPakCredential.parse(cookie) else { return nil }
        if cred.deviceId.isEmpty { cred.deviceId = PikPakAuth.localDevice }
        if !cred.needsRefresh(), let name = await PikPakAuth.nickname(cred, client: .shared) { return name }
        guard let renewed = try? await PikPakAuth.refresh(cred, client: .shared) else { return nil }
        await CredentialRenewal.shared.recordValidated(.pikpak, consumedRefreshToken: cred.refreshToken, renewed: renewed.serialized)
        return await PikPakAuth.nickname(renewed, client: .shared) ?? renewed.username.nilIfBlank ?? "PikPak user"
    }

    /// Login state check: goes through renewal (the new refresh_token from renewal is written back)
    public func checkLogin() async -> Bool {
        guard let id = try? await identity() else { return false }
        return (try? await call("GET", api + "/drive/v1/about", identity: id)) != nil
    }

    // MARK: ShareResolver

    public func openSession(_ share: ParsedShare, pwd: String?) async throws -> ShareSession {
        let id = try await identity()
        let code = pwd?.nilIfBlank ?? share.pwd ?? ""
        let data = try await sharePage(share.shareId, passCode: code, identity: id)
        let token = data["pass_code_token"].string
        await state.setPass(share.shareId, code: code, token: token)
        return ShareSession(platform: .pikpak, shareId: share.shareId, stoken: token, title: Self.shareTitle(data),
                            rootId: Self.folderId(in: share.url) ?? "")
    }

    public func list(_ session: ShareSession, dirId: String) async throws -> [ShareFile] {
        let id = try await identity()
        let parent = dirId == "0" ? "" : dirId
        var files: [ShareFile] = []
        var pageToken = ""
        var retriedPass = false
        for _ in 0..<200 {
            let passToken = await state.passTokens[session.shareId] ?? session.stoken
            let url = Self.shareDetailURL(api, shareId: session.shareId, parent: parent, passToken: passToken, pageToken: pageToken)
            let data = try await call("GET", url, identity: id)
            let status = data["share_status"].string
            if status == "PASS_CODE_EMPTY" || status == "PASS_CODE_ERROR", !retriedPass {
                // pass_code_token expired: exchange a new one with the remembered access code
                retriedPass = true
                try await renewPassToken(session.shareId, identity: id)
                continue
            }
            try Self.checkShareStatus(data)
            files += data["files"].array.map { Self.parseFile($0, parent: parent) }
            pageToken = data["next_page_token"].string
            if pageToken.isEmpty { break }
        }
        return files
    }

    /// share/file_info: web_content_link, or the transcoded media link when missing
    public func downloadLink(_ session: ShareSession, file: ShareFile) async throws -> DownloadLink {
        guard !file.isDirectory else { throw CloudnError("Folders can't be downloaded directly") }
        let id = try await identity()
        let passToken = await state.passTokens[session.shareId] ?? session.stoken
        let url = api + "/drive/v1/share/file_info?share_id=\(session.shareId.formEncoded)&file_id=\(file.fid.formEncoded)" +
            "&pass_code_token=\(passToken.formEncoded)"
        let data = try await call("GET", url, identity: id)
        try Self.checkShareStatus(data)
        let info = data["file_info"]
        guard let link = Self.fileLink(info) else { throw CloudnError("PikPak returned no download link; save it to your own drive first, then download") }
        let size = info["size"].int64
        return DownloadLink(fileName: file.name, url: link, size: size > 0 ? size : file.size, headers: ["User-Agent": Self.downloadUA])
    }

    // MARK: Sharing

    private func sharePage(_ shareId: String, passCode: String, identity: Identity) async throws -> JSON {
        let url = api + "/drive/v1/share?share_id=\(shareId.formEncoded)&pass_code=\(passCode.formEncoded)&limit=100" +
            "&thumbnail_size=SIZE_LARGE"
        let data = try await call("GET", url, identity: identity)
        try Self.checkShareStatus(data)
        return data
    }

    private func renewPassToken(_ shareId: String, identity: Identity) async throws {
        let code = await state.passCodes[shareId] ?? ""
        let data = try await sharePage(shareId, passCode: code, identity: identity)
        await state.setPassToken(shareId, data["pass_code_token"].string)
    }

    static func shareDetailURL(_ api: String, shareId: String, parent: String, passToken: String, pageToken: String) -> String {
        let filters = #"{"phase":{"eq":"PHASE_TYPE_COMPLETE"},"trashed":{"eq":false}}"#
        return api + "/drive/v1/share/detail?share_id=\(shareId.formEncoded)&parent_id=\(parent.formEncoded)" +
            "&pass_code_token=\(passToken.formEncoded)&limit=100&page_token=\(pageToken.formEncoded)&thumbnail_size=SIZE_LARGE" +
            "&with_audit=true&filters=\(filters.formEncoded)"
    }

    /// Message when share_status isn't OK (HTTP 200 can still mean a wrong access code / expired share)
    static func checkShareStatus(_ data: JSON) throws {
        let status = data["share_status"].string
        switch status {
        case "", "OK": return
        case "PASS_CODE_EMPTY": throw CloudnError("This PikPak share needs an access code; enter it and resolve again")
        case "PASS_CODE_ERROR": throw CloudnError("Wrong PikPak access code; check it and resolve again")
        case "EXPIRED": throw CloudnError("The PikPak share has expired")
        case "DELETED", "NOT_FOUND": throw CloudnError("The PikPak share was cancelled or doesn't exist")
        case let s where s.hasPrefix("SENSITIVE"): throw CloudnError("The PikPak share is inaccessible due to a violation")
        default: throw CloudnError("Can't access the PikPak share: " + (data["share_status_text"].string.nilIfBlank ?? status))
        }
    }

    static func shareTitle(_ data: JSON) -> String {
        if let t = data.string("title").nilIfBlank ?? data["share_info"]["title"].string.nilIfBlank { return t }
        let files = data["files"].array
        if files.count == 1, let name = files[0]["name"].string.nilIfBlank { return name }
        return "PikPak share"
    }

    static func parseFile(_ item: JSON, parent: String) -> ShareFile {
        ShareFile(fid: item["id"].string, name: item["name"].string, size: item["size"].int64,
                  isDirectory: item["kind"].string == "drive#folder", parentId: item["parent_id"].string.nilIfBlank ?? parent,
                  modified: ISO8601DateFormatter.listText(item["modified_time"].string))
    }

    /// web_content_link first, then the first media link
    static func fileLink(_ info: JSON) -> String? {
        if let link = info["web_content_link"].string.nilIfBlank { return link }
        return info["medias"].array.lazy.compactMap { $0["link"]["url"].string.nilIfBlank }.first
    }

    // MARK: Identity

    /// The current account's identity; throws loginRequired when not signed in. Renews and writes back when the access_token is about to expire (or was just rejected).
    /// refresh_token changes on every renewal: concurrent renewals are merged into one (CredentialRenewal)
    func identity(rejecting rejected: String? = nil) async throws -> Identity {
        guard var raw = await credentials.cookie(for: .pikpak)?.nilIfBlank, var cred = PikPakCredential.parse(raw) else {
            throw SharePlatform.pikpak.loginRequired
        }
        // Already renewed during login validation (the saved refresh_token is invalidated): switch to the new credentials from that time
        if let newer = await CredentialRenewal.shared.validatedRenewal(.pikpak, refreshToken: cred.refreshToken),
           let parsed = PikPakCredential.parse(newer), parsed != cred {
            await credentials.updateCookie(newer, replacing: raw, for: .pikpak)
            raw = newer
            cred = parsed
        }
        if cred.deviceId.isEmpty { cred.deviceId = PikPakAuth.localDevice }
        if cred.needsRefresh(rejecting: rejected) {
            let (stored, current, http, store) = (raw, cred, client, credentials)
            let renewed = try await CredentialRenewal.shared.renew(.pikpak, raw: stored) {
                let renewed = try await PikPakAuth.refresh(current, client: http)
                await store.updateCookie(renewed.serialized, replacing: stored, for: .pikpak)
                return renewed.serialized
            }
            guard let parsed = PikPakCredential.parse(renewed) else { throw PikPakAuth.expired }
            cred = parsed
        }
        let key = cred.userId + "|" + cred.deviceId
        let captcha = await state.captcha(key) ?? cred.captchaToken
        return Identity(access: cred.accessToken, deviceId: cred.deviceId, userId: cred.userId, client: cred.clientInfo, captcha: captcha)
    }

    // MARK: Requests

    /// Logged-in request: renew and retry once on token expiry; on captcha token expiry re-init for this action and retry (OpenList request)
    func call(_ method: String, _ url: String, body: OrderedJSON? = nil, identity: Identity) async throws -> JSON {
        var id = identity
        let action = PikPakAuth.action(method, url)
        var renewed = false
        // No captcha token yet: request one first (if that fails, send the request anyway; handle captcha errors from the server with the flow below)
        if id.captcha.isEmpty { try? await refreshCaptcha(action, identity: &id) }
        for attempt in 0..<4 {
            var req = HTTPRequest(url: url, method: method,
                                  headers: PikPakAuth.headers(id.client, deviceId: id.deviceId, userId: id.userId, access: id.access, captcha: id.captcha))
            if let body { req.body = Data(body.text.utf8) }
            let r = try await client.send(req)
            let json: JSON
            if r.body.isEmpty || r.text.trimmed.isEmpty {
                guard r.isSuccess else { throw CloudnError("PikPak request failed (HTTP \(r.status))") }
                return JSON([String: Any]())
            } else if let parsed = r.json, parsed.isObject {
                json = parsed
            } else {
                throw CloudnError("Failed to parse the PikPak response (HTTP \(r.status))")
            }
            if !PikPakAuth.isError(json) && r.isSuccess { return json }
            if (PikPakAuth.isAuthError(json) || r.status == 401) && !renewed {
                renewed = true
                let fresh = try await self.identity(rejecting: id.access)
                id = Identity(access: fresh.access, deviceId: fresh.deviceId, userId: fresh.userId, client: fresh.client, captcha: id.captcha)
                continue
            }
            if PikPakAuth.isCaptchaError(json) && attempt < 3 {
                Log.error("PikPak \(action) needs a captcha refresh: error=\(json["error"].string) code=\(json["error_code"].int)")
                try await refreshCaptcha(action, identity: &id)
                continue
            }
            if !PikPakAuth.isError(json) { throw CloudnError("PikPak request failed (HTTP \(r.status))") }
            throw PikPakAuth.error(json, status: r.status)
        }
        throw CloudnError("PikPak still failed after refreshing verification; try again later")
    }

    /// Post-sign-in captcha token (meta carries user_id); once obtained it's shared by the same account within this process
    private func refreshCaptcha(_ action: String, identity id: inout Identity) async throws {
        let token = try await PikPakAuth.initCaptcha(action: action, meta: [("user_id", .string(id.userId))], captcha: id.captcha,
                                                     client: id.client, deviceId: id.deviceId, userId: id.userId, access: id.access,
                                                     http: client, strict: false)
        id.captcha = token
        await state.setCaptcha(id.captchaKey, token)
    }
}

// MARK: - Sign-in

/// PikPak password sign-in: captcha/init (action POST:/v1/auth/signin) → /v1/auth/signin → request a post-sign-in captcha token once more
struct PikPakLogin: PasswordLogin {
    let client: HTTPClient
    var accountHint: String { "Email / phone (with country code, like +86)" }

    func login(account: String, password: String) async throws -> String {
        let username = account.trimmed
        guard !username.isEmpty, !password.isEmpty else { throw CloudnError("Enter your account and password") }
        let info = PikPakClientInfo.android
        let device = PikPakAuth.localDevice
        let url = PikPakAuth.userBase + "/v1/auth/signin"
        let captcha = try await PikPakAuth.initCaptcha(action: PikPakAuth.action("POST", url), meta: PikPakAuth.loginMeta(username),
                                                       captcha: "", client: info, deviceId: device, userId: "", access: "",
                                                       http: client, strict: true)
        let body = Self.signinBody(username: username, password: password, captcha: captcha, client: info)
        let r = try await client.send(HTTPRequest(url: url + "?client_id=" + info.id, method: "POST",
                                                  headers: PikPakAuth.headers(info, deviceId: device, userId: "", captcha: captcha),
                                                  body: Data(body.text.utf8)))
        guard let json = r.json, json.isObject else { throw CloudnError("PikPak sign-in failed (HTTP \(r.status))") }
        guard var cred = PikPakAuth.applyToken(json, to: PikPakCredential(refreshToken: ""), client: info, deviceId: device),
              !cred.refreshToken.isEmpty else {
            throw PikPakAuth.isError(json) ? PikPakAuth.error(json, status: r.status) : CloudnError("PikPak sign-in failed; try again later")
        }
        cred.username = username
        // Post-sign-in captcha token (RefreshCaptchaTokenAtLogin in OpenList's Init); failing to get it doesn't affect sign-in, it's requested later when needed
        cred.captchaToken = (try? await PikPakAuth.initCaptcha(
            action: PikPakAuth.action("GET", "https://api-drive.mypikpak.net/drive/v1/files"), meta: [("user_id", .string(cred.userId))],
            captcha: captcha, client: info, deviceId: device, userId: cred.userId, access: cred.accessToken, http: client, strict: false)) ?? ""
        return cred.serialized
    }

    static func signinBody(username: String, password: String, captcha: String, client: PikPakClientInfo) -> OrderedJSON {
        .object([("captcha_token", .string(captcha)), ("client_id", .string(client.id)), ("client_secret", .string(client.secret)),
                 ("username", .string(username)), ("password", .string(password))])
    }
}
