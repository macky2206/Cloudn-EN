// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// In-app password / SMS code sign-in. Protocol details based on YunX's (AGPL-3.0)
// Pan123Api.passwordLogin, GuangYaApi, XunleiApi (v3/login, sendsms, smslogin, signin/token), ILanzouApi.login, LanzouApi.login.
import Foundation

/// SMS code challenge: returned when sending the code, passed back unchanged when submitting it (with intermediate state the platform needs)
public struct SMSChallenge: Sendable {
    public let phone: String
    public let state: [String: String]
    public let message: String

    public init(phone: String, state: [String: String], message: String = "Verification code sent") {
        self.phone = phone
        self.state = state
        self.message = message
    }
}

/// The platform requires completing a security check in a web page first (like Xunlei's new-device review_panel); sign in again once it passes
public struct LoginVerificationRequired: Error, LocalizedError, Sendable {
    /// Verification page URL (with the required params already appended)
    public let url: String
    /// Init script injected after the page loads
    public let script: String
    /// UA for loading the verification page
    public let userAgent: String

    public var errorDescription: String? { "Security verification required" }
}

/// URL check for the in-app verification page: only allows Xunlei https pages and recognizes the completion callback
public enum LoginVerificationPolicy {
    public static func isTrustedPage(_ url: String?) -> Bool { XunleiLogin.isTrustedVerifyPage(url) }
    public static func isCallback(_ url: String?) -> Bool { XunleiLogin.isVerifyCallback(url) }
}

/// In-app sign-in: on success returns the credential string to store in the account (cookie / token / credential JSON)
public protocol PasswordLogin: Sendable {
    var supportsPassword: Bool { get }
    var supportsSMS: Bool { get }
    /// Placeholder for the account field (phone / email / username)
    var accountHint: String { get }
    func login(account: String, password: String) async throws -> String
    func sendSMS(phone: String) async throws -> SMSChallenge
    func loginSMS(_ challenge: SMSChallenge, code: String) async throws -> String
}

public extension PasswordLogin {
    var supportsPassword: Bool { true }
    var supportsSMS: Bool { false }
    var accountHint: String { "Phone / email / username" }
    func sendSMS(phone: String) async throws -> SMSChallenge { throw CloudnError("This platform doesn't support SMS code sign-in") }
    func loginSMS(_ challenge: SMSChallenge, code: String) async throws -> String { throw CloudnError("This platform doesn't support SMS code sign-in") }
}

public enum PasswordLogins {
    public static func provider(for kind: AccountKind, client: HTTPClient = .shared) -> PasswordLogin? {
        switch kind {
        case .pan123: return Pan123Login(client: client)
        case .guangya: return GuangYaLogin(client: client)
        case .xunlei: return XunleiLogin(client: client)
        case .ilanzou: return ILanzouLogin(client: client)
        case .lanzou: return LanzouLogin(client: client)
        case .pikpak: return PikPakLogin(client: client)
        case .cloud189: return Cloud189Login(client: client)
        default: return nil
        }
    }

    static func randomHex(_ n: Int) -> String {
        String((0..<n).map { _ in "0123456789abcdef".randomElement()! })
    }
}

// MARK: - 123Pan

/// user.123pan.cn/api/user/sign_in → data.token (same source and shape as the web's localStorage authorToken)
struct Pan123Login: PasswordLogin {
    let client: HTTPClient

    func login(account: String, password: String) async throws -> String {
        let passport = account.trimmed
        guard !passport.isEmpty, !password.isEmpty else { throw CloudnError("Enter your account and password") }
        let r = try await client.send(.postJSON("https://user.123pan.cn/api/user/sign_in",
                                                ["passport": passport, "password": password, "remember": false] as [String: Any],
                                                headers: [("platform", "web"), ("app-version", "132"), ("loginuuid", PasswordLogins.randomHex(32)),
                                                          ("Origin", "https://user.123pan.cn"), ("Referer", "https://user.123pan.cn/"),
                                                          ("User-Agent", Pan123Resolver.webUA)]))
        guard let json = r.json, json.isObject else { throw CloudnError("123Pan sign-in failed (HTTP \(r.status))") }
        // The sign-in API's success code is 200 (other APIs use 0)
        guard json["code"].int == 200, case let token = json["data"]["token"].string, !token.isEmpty else {
            let msg = json["message"].string
            throw CloudnError(msg.contains("密码") || msg.contains("账号") ? msg : "123Pan sign-in failed; check your account and password")
        }
        return token
    }
}

// MARK: - GuangYa Drive

/// GuangYa login credentials (stored as JSON): token pair + device signature (account and business APIs must use the same device)
public struct GuangYaCredential: Equatable, Sendable {
    public var accessToken: String
    public var refreshToken: String
    public var deviceId: String
    public var deviceSign: String
    /// Access token expiry (timestamp in seconds, 0 means unknown)
    public var expiresAt: Int64

    public static func parse(_ raw: String) -> GuangYaCredential? {
        guard let json = JSON(text: raw.trimmed), json.isObject else {
            // A bare access_token pasted manually
            let token = raw.trimmed
            guard token.count >= 16, !token.contains(" ") else { return nil }
            let device = PasswordLogins.randomHex(32)
            return GuangYaCredential(accessToken: token, refreshToken: "", deviceId: device,
                                     deviceSign: "wdi10." + device + PasswordLogins.randomHex(32), expiresAt: 0)
        }
        let access = json.string("access_token", "accessToken")
        guard !access.isEmpty else { return nil }
        let device = json["device_id"].string.nilIfBlank ?? PasswordLogins.randomHex(32)
        return GuangYaCredential(accessToken: access, refreshToken: json.string("refresh_token", "refreshToken"), deviceId: device,
                                 deviceSign: json["device_sign"].string.nilIfBlank ?? "wdi10." + device + PasswordLogins.randomHex(32),
                                 expiresAt: json["expires_at"].int64)
    }

    public var serialized: String {
        OrderedJSON.object([("access_token", .string(accessToken)), ("refresh_token", .string(refreshToken)),
                            ("device_id", .string(deviceId)), ("device_sign", .string(deviceSign)), ("expires_at", .int(expiresAt))]).text
    }
}

struct GuangYaLogin: PasswordLogin {
    let client: HTTPClient
    static let clientId = "aMe-8VSlkrbQXpUR"
    static let accountBase = "https://account.guangyapan.com"

    var supportsSMS: Bool { true }

    func login(account: String, password: String) async throws -> String {
        let device = Self.newDevice()
        let username = Self.normalize(account)
        guard !username.isEmpty, !password.isEmpty else { throw CloudnError("Enter your account and password") }
        let meta = Self.meta(for: username)
        for _ in 0..<3 {
            let captcha = try await initCaptcha(device: device, meta: meta, action: "POST:/v1/auth/signin")
            var headers = Self.accountHeaders(device)
            if let captcha = captcha.token { headers.append(("X-Captcha-Token", captcha)) }
            let r = try await client.send(.postJSON(Self.accountBase + "/v1/auth/signin",
                                                    ["client_id": Self.clientId, "username": username, "password": password], headers: headers))
            let json = r.json ?? JSON(nil)
            let code = json.string("code", "error")
            if code == "captcha_required" || code == "captcha_invalid" { continue }
            guard Self.isSuccess(json) else { throw CloudnError(Self.signinError(json)) }
            return try Self.credential(json, device: device).serialized
        }
        throw CloudnError("GuangYa security verification failed; try again later or use SMS sign-in")
    }

    func sendSMS(phone: String) async throws -> SMSChallenge {
        let device = Self.newDevice()
        let number = Self.normalize(phone)
        let meta: [String: Any] = ["phone_number": number]
        for _ in 0..<3 {
            let captcha = try await initCaptcha(device: device, meta: meta, action: "POST:/v1/auth/verification")
            if captcha.needsWeb { throw CloudnError("GuangYa requires a web CAPTCHA; try again later or use password sign-in") }
            // Always send X-Captcha-Token (even as an empty string): the server decides the flow by whether this header exists
            let headers = Self.accountHeaders(device) + [("X-Captcha-Token", captcha.token ?? "")]
            let r = try await client.send(.postJSON(Self.accountBase + "/v1/auth/verification",
                                                    ["client_id": Self.clientId, "phone_number": number, "target": "ANY"], headers: headers))
            let json = r.json ?? JSON(nil)
            let code = json.string("code", "error")
            if code == "captcha_required" || code == "captcha_invalid" { continue }
            try Self.ensure(json, fallback: "Failed to send the verification code")
            let node = json["data"].isObject ? json["data"] : json
            let id = node["verification_id"].string
            guard !id.isEmpty else { throw CloudnError("Too many verification code requests; try again later") }
            return SMSChallenge(phone: number, state: ["verification_id": id, "is_user": node["is_user"].bool ? "1" : "0",
                                                       "device_id": device.id, "device_sign": device.sign])
        }
        throw CloudnError("GuangYa security verification failed; try again later")
    }

    func loginSMS(_ challenge: SMSChallenge, code: String) async throws -> String {
        guard Rx(#"^[0-9]{4,8}$"#).matches(code) else { throw CloudnError("The SMS code is wrong or expired; request a new one") }
        let device = (id: challenge.state["device_id"] ?? "", sign: challenge.state["device_sign"] ?? "")
        let verify = try await client.send(.postJSON(Self.accountBase + "/v1/auth/verification/verify", [
            "client_id": Self.clientId, "verification_id": challenge.state["verification_id"] ?? "", "verification_code": code
        ], headers: Self.accountHeaders(device)))
        let vjson = verify.json ?? JSON(nil)
        try Self.ensure(vjson, fallback: "The SMS code is wrong or expired; request a new one")
        let token = (vjson["data"].isObject ? vjson["data"] : vjson)["verification_token"].string
        guard !token.isEmpty else { throw CloudnError("The SMS code is wrong or expired; request a new one") }
        let phone = challenge.phone
        let isUser = challenge.state["is_user"] == "1"
        let body: [String: Any]
        let path: String
        if isUser {
            path = "/v1/auth/signin"
            body = ["client_id": Self.clientId, "username": phone, "verification_code": code, "verification_token": token]
        } else {
            // New-user SMS registration: nickname is the first 3 digits + **** + last 4
            let digits = phone.filter(\.isNumber)
            let local = digits.count > 11 ? String(digits.suffix(11)) : digits
            let name = local.count >= 7 ? String(local.prefix(3)) + "****" + String(local.suffix(4)) : local
            path = "/v1/auth/signup"
            body = ["client_id": Self.clientId, "phone_number": phone, "name": name, "verification_code": code, "verification_token": token]
        }
        // Sign-in / registration also needs the CAPTCHA token: without it the server treats this as a confidential client and reports "Please add client_secret field"
        let captcha = try await initCaptcha(device: device, meta: ["phone_number": phone], action: "POST:" + path)
        let headers = Self.accountHeaders(device) + [("X-Captcha-Token", captcha.token ?? "")]
        let r = try await client.send(.postJSON(Self.accountBase + path, body, headers: headers))
        let json = r.json ?? JSON(nil)
        try Self.ensure(json, fallback: "The SMS code is wrong or expired; request a new one")
        return try Self.credential(json, device: device).serialized
    }

    /// Renew with refresh_token (called by GuangYaResolver)
    static func refresh(_ cred: GuangYaCredential, client: HTTPClient) async -> GuangYaCredential? {
        guard !cred.refreshToken.isEmpty else { return nil }
        let device = (id: cred.deviceId, sign: cred.deviceSign)
        guard let r = try? await client.send(.postJSON(accountBase + "/v1/auth/token", [
            "client_id": clientId, "grant_type": "refresh_token", "refresh_token": cred.refreshToken
        ], headers: accountHeaders(device) + [("X-Action", "401")])), let json = r.json, isSuccess(json),
              let renewed = try? credential(json, device: device) else { return nil }
        return renewed
    }

    /// Account info: GET /v1/user/me, returns the nickname (nil for an invalid token)
    static func nickname(_ cred: GuangYaCredential, client: HTTPClient) async -> String? {
        let device = (id: cred.deviceId, sign: cred.deviceSign)
        guard let r = try? await client.send(.get(accountBase + "/v1/user/me", headers: accountHeaders(device) + [("Authorization", "Bearer " + cred.accessToken)])),
              r.isSuccess, let json = r.json, isSuccess(json) else { return nil }
        let node = json["data"].isObject ? json["data"] : json
        guard !node.string("sub", "user_id", "userId").isEmpty else { return nil }
        return node.string("nickname", "nick_name", "name", "username").nilIfBlank ?? "GuangYa Drive user"
    }

    // MARK: Internal

    struct Captcha {
        let token: String?
        let needsWeb: Bool
    }

    private func initCaptcha(device: (id: String, sign: String), meta: [String: Any], action: String) async throws -> Captcha {
        let r = try await client.send(.postJSON(Self.accountBase + "/v1/shield/captcha/init", [
            "client_id": Self.clientId, "action": action, "device_id": device.id, "captcha_token": "", "meta": meta
        ] as [String: Any], headers: Self.accountHeaders(device)))
        let json = r.json ?? JSON(nil)
        return Captcha(token: json["captcha_token"].string.nilIfBlank, needsWeb: !json["url"].string.isEmpty)
    }

    /// This device's fixed GuangYa device (device ID + signature both persisted)
    static func newDevice() -> (id: String, sign: String) {
        let id = DeviceFingerprint.hex("guangya.device")
        return (id, "wdi10." + id + DeviceFingerprint.hex("guangya.sign"))
    }

    /// The full set of X-Device-* headers the account API requires (X-Device-Id is the 32 characters after "." in the signature)
    static func accountHeaders(_ device: (id: String, sign: String)) -> [(String, String)] {
        let afterDot = device.sign.split(separator: ".", maxSplits: 1).last.map(String.init) ?? ""
        let headerId = afterDot.count >= 32 ? String(afterDot.prefix(32)) : device.id
        return [
            ("X-Client-Id", clientId), ("X-Client-Version", "0.0.1"), ("X-Device-Id", headerId.formEncoded),
            ("X-Device-Model", "chrome%2F131.0.0.0"), ("X-Device-Name", "PC-Chrome"), ("X-Device-Sign", device.sign.formEncoded),
            ("X-Os-Version", "Win32"), ("X-Platform-Version", "1"), ("X-Protocol-Version", "301"), ("X-Sdk-Version", "9.1.3"),
            ("Accept", "application/json, text/plain, */*"), ("User-Agent", GuangYaResolver.ua)
        ]
    }

    /// 11-digit phone number → "+86 1xxxxxxxxxx"; extra spaces removed when it already has a +86 prefix
    static func normalize(_ raw: String) -> String {
        let s = raw.trimmed
        let digits = s.filter(\.isNumber)
        if s.hasPrefix("+86") { return "+86 " + (digits.hasPrefix("86") ? String(digits.dropFirst(2)) : digits) }
        if s.count == 11 && s.allSatisfy(\.isNumber) { return "+86 " + s }
        return s
    }

    static func meta(for account: String) -> [String: Any] {
        if account.hasPrefix("+") { return ["phone_number": account] }
        if account.contains("@") { return ["email": account] }
        return ["username": account]
    }

    static func isSuccess(_ json: JSON) -> Bool {
        if json.has("success") && !json["success"].bool { return false }
        if !json["error"].string.isEmpty { return false }
        let code = json["code"].string
        return code.isEmpty || code == "0"
    }

    static func ensure(_ json: JSON, fallback: String) throws {
        guard !isSuccess(json) else { return }
        let code = json.string("code", "error")
        let msg = json.string("msg", "message", "error_description")
        if (msg + code).lowercased().contains("captcha") { throw CloudnError("GuangYa security verification failed; try again") }
        if code.lowercased().contains("frequent") || code == "429" || msg.contains("频繁") { throw CloudnError("Too many verification code requests; try again later") }
        throw CloudnError(msg.isEmpty ? fallback : msg)
    }

    static func signinError(_ json: JSON) -> String {
        switch json.string("code", "error") {
        case "too_many_requests": return "Too many GuangYa sign-in attempts; try again later"
        case "invalid_password", "invalid_account_or_password", "invalid_credentials", "unauthenticated", "user_not_found":
            return "Wrong GuangYa account or password; check and try again"
        case "password_required", "password_not_set": return "This GuangYa account has no password set; use SMS code sign-in"
        case "verification_required", "verification_code_required": return "GuangYa requires SMS verification; use SMS code sign-in"
        default: return json.string("msg", "message", "error_description").nilIfBlank ?? "GuangYa sign-in failed; check your account and password"
        }
    }

    static func credential(_ json: JSON, device: (id: String, sign: String)) throws -> GuangYaCredential {
        let data = json["data"].isObject ? json["data"] : json
        let access = data.string("access_token", "accessToken")
        guard !access.isEmpty else { throw CloudnError("GuangYa sign-in failed: no token returned") }
        let expiresIn = data["expires_in"].int64
        return GuangYaCredential(accessToken: access, refreshToken: data.string("refresh_token", "refreshToken"),
                                 deviceId: device.id, deviceSign: device.sign,
                                 expiresAt: expiresIn > 0 ? Int64(Date().timeIntervalSince1970) + expiresIn : 0)
    }
}

// MARK: - Xunlei

/// Xunlei app-channel sign-in: v3/login (password) or sendsms + smslogin → sessionID → signin/token for access_token.
/// A new device's first password sign-in almost always triggers SMS verification (review_panel); then suggest SMS sign-in.
struct XunleiLogin: PasswordLogin {
    let client: HTTPClient
    static let appClientSecret = "Xp6vsy4tN9toTVdMSpomVdXpRmES"
    static let appKey = "34a062aaa22f906fca4fefe9fb3a3021"
    static let authBase = "https://xluser-ssl.xunlei.com"

    var supportsSMS: Bool { true }
    var accountHint: String { "Phone / email / Xunlei account" }

    struct Device {
        let id: String
        let peer: String
        var sign: String { "div101." + id + Crypto.md5Hex(Crypto.sha1Hex(id + XunleiResolver.appPackage + "40" + XunleiLogin.appKey)) }

        /// This device's fixed device ID and peerId: repeat sign-ins aren't treated as a new device
        static var local: Device { Device(id: DeviceFingerprint.hex("xunlei.device"), peer: DeviceFingerprint.hex("xunlei.peer")) }
    }

    func login(account: String, password: String) async throws -> String {
        guard !account.trimmed.isEmpty, !password.isEmpty else { throw CloudnError("Enter your account and password") }
        let device = Device.local
        var body = Self.baseBody(device, clientVersion: "25.0.5.25", sdkVersion: "513006")
        body += [("userName", .string(account.trimmed)), ("passWord", .string(password)), ("verifyKey", .string("")),
                 ("verifyCode", .string("")), ("isMd5Pwd", .string("0"))]
        let json = try await post("/xluser.core.login/v3/login", body, ua: "android-ok-http-client/xl-acc-sdk/version-5.1.3.513006")
        return try await finish(json, device: device, username: account.trimmed)
    }

    func sendSMS(phone: String) async throws -> SMSChallenge {
        let device = Device.local
        var body = Self.baseBody(device, clientVersion: XunleiResolver.appClientVersion, sdkVersion: "231500")
        body += [("mobile", .string(phone.trimmed)), ("register", .string("0"))]
        let json = try await post("/xluser.core.login/v3/sendsms", body, ua: "android-ok-http-client/xl-acc-sdk/version-5.0.12.512000")
        let token = json["token"].string
        guard json["errorCode"].string == "0" || !token.isEmpty else {
            throw CloudnError(json["errorDesc"].string.nilIfBlank ?? "Failed to send the verification code; try again later")
        }
        return SMSChallenge(phone: phone.trimmed, state: ["creditkey": json["creditkey"].string, "token": token,
                                                          "device_id": device.id, "peer_id": device.peer],
                            message: json["errorDesc"].string.nilIfBlank ?? "Verification code sent")
    }

    func loginSMS(_ challenge: SMSChallenge, code: String) async throws -> String {
        let device = Device(id: challenge.state["device_id"] ?? "", peer: challenge.state["peer_id"] ?? "")
        var body = Self.baseBody(device, clientVersion: XunleiResolver.appClientVersion, sdkVersion: "231500", creditKey: challenge.state["creditkey"] ?? "")
        body += [("mobile", .string(challenge.phone)), ("smsCode", .string(code.trimmed)), ("token", .string(challenge.state["token"] ?? "")),
                 ("register", .string("0"))]
        let json = try await post("/xluser.core.login/v3/smslogin", body, ua: "android-ok-http-client/xl-acc-sdk/version-5.0.12.512000")
        return try await finish(json, device: device, username: challenge.phone)
    }

    /// Successful sign-in gives sessionID → captcha/init → signin/token for access_token
    private func finish(_ json: JSON, device: Device, username: String) async throws -> String {
        let ok = json["errorCode"].string == "0" || json["error"].string == "success"
        guard ok, case let session = json["sessionID"].string, !session.isEmpty else {
            if json["error"].string == "review_panel" || json["errorCode"].string == "1007" || !json["verifyType"].string.isEmpty {
                // With a verification page, complete the web verification in-app (the device becomes trusted; sign in again), otherwise only SMS works
                let review = json["reviewurl"].string
                if Self.isTrustedVerifyPage(review) {
                    throw LoginVerificationRequired(url: Self.verifyURL(review, deviceId: device.id),
                                                    script: Self.verifyInitScript(deviceId: device.id), userAgent: XunleiResolver.appUA)
                }
                throw CloudnError("Xunlei requires SMS verification; use SMS code sign-in")
            }
            throw CloudnError(json.string("errorDesc", "error_description").nilIfBlank ?? "Xunlei sign-in failed; check your account and password")
        }
        let ts = String(Int64(Date().timeIntervalSince1970 * 1000))
        let captchaBody = OrderedJSON.object([
            ("action", .string("POST:/v1/auth/signin/token")), ("captcha_token", .string("")),
            ("client_id", .string(XunleiResolver.appClientId)), ("device_id", .string(device.id)),
            ("meta", .object([("username", .string(username)), ("client_version", .string(XunleiResolver.appClientVersion)),
                              ("package_name", .string(XunleiResolver.appPackage)), ("timestamp", .string(ts)),
                              ("captcha_sign", .string(XunleiResolver.captchaSign(deviceId: device.id, timestamp: ts))),
                              ("user_id", .string(json["userID"].string))])),
            ("redirect_uri", .string("xlaccsdk01://xunlei.com/callback?state=harbor"))
        ])
        let appHeaders: [(String, String)] = [("User-Agent", XunleiResolver.appUA), ("Accept", "application/json;charset=UTF-8"),
                                              ("Content-Type", "application/json"), ("X-Client-Id", XunleiResolver.appClientId),
                                              ("X-Device-Id", device.id), ("X-Client-Version", XunleiResolver.appClientVersion)]
        let captcha = (try? await client.send(HTTPRequest(url: Self.authBase + "/v1/shield/captcha/init", method: "POST",
                                                          headers: appHeaders, body: Data(captchaBody.text.utf8))))?.json?["captcha_token"].string ?? ""
        var tokenHeaders = appHeaders
        if !captcha.isEmpty { tokenHeaders.append(("X-Captcha-Token", captcha)) }
        let tokenBody = OrderedJSON.object([("client_id", .string(XunleiResolver.appClientId)), ("client_secret", .string(Self.appClientSecret)),
                                            ("provider", .string("access_end_point_token")), ("signin_token", .string(session))])
        let r = try await client.send(HTTPRequest(url: Self.authBase + "/v1/auth/signin/token", method: "POST", headers: tokenHeaders,
                                                  body: Data(tokenBody.text.utf8)))
        let tokens = r.json ?? JSON(nil)
        let access = tokens.string("access_token", "accessToken")
        guard !access.isEmpty else { throw CloudnError(tokens.string("error_description", "error").nilIfBlank ?? "Xunlei token exchange failed; try again") }
        return XunleiCredential(accessToken: access, refreshToken: tokens.string("refresh_token", "refreshToken"),
                                deviceId: device.id, captchaToken: captcha, source: "app").serialized
    }

    // MARK: Web security verification (based on YunX's XunleiVerifyWebViewScreen / XunleiVerificationPolicy)

    /// Only trust https xunlei.com and its subdomains
    static func isTrustedVerifyPage(_ url: String?) -> Bool {
        guard let url, let u = URL(string: url), u.scheme?.lowercased() == "https", let host = u.host?.lowercased() else { return false }
        return host == "xunlei.com" || host.hasSuffix(".xunlei.com")
    }

    /// Callback URL the page redirects to after verification
    static func isVerifyCallback(_ url: String?) -> Bool {
        guard let url, let u = URL(string: url) else { return false }
        return u.scheme?.lowercased() == "xlaccsdk01" && u.host?.lowercased() == "xunlei.com" && u.path == "/callback"
    }

    /// The page only reads deviceid from the address bar, so it must be in the URL; otherwise "get verification code" reports that deviceid can't be empty
    static func verifyURL(_ review: String, deviceId: String) -> String {
        guard !deviceId.isEmpty else { return review }
        return review + (review.contains("?") ? "&" : "?") + "deviceid=" + deviceId.formEncoded
    }

    /// Initialize the verification panel: fill in the app environment variables; init needs a non-empty IFRAME_BOX_ID (otherwise it calls the missing isMobileSDK, errors and the page goes blank);
    /// a successful verification is reported back via XLJSWebViewBridge.onVerifyResult
    static func verifyInitScript(deviceId: String) -> String {
        let pkg = OrderedJSON.string("ANDROID-" + XunleiResolver.appPackage).text
        let cv = OrderedJSON.string(XunleiResolver.appClientVersion).text
        let did = OrderedJSON.string(deviceId).text
        return """
        (function(){
          try { window.env='android'; window.appid='40'; window.appName=\(pkg); window.clientVersion=\(cv);
                window.deviceid=\(did); window.platformVersion='10'; window.event='login3'; } catch(e) {}
          function fire(){
            if (window.__xunleiInited) return true;
            if (window.XlCaptcha && typeof window.XlCaptcha.init === 'function') {
              try {
                if (typeof window.XlCaptcha.isMobileSDK !== 'function') { window.XlCaptcha.isMobileSDK = function(){ return false; }; }
                window.XlCaptcha.init({ appid:'40', appName:\(pkg), clientVersion:\(cv), deviceid:\(did), event:'login3',
                  platformVersion:'10', IFRAME_BOX_ID:'captch-wrap',
                  VERTIFYSUCCFUNC: function(res){ try { window.XLJSWebViewBridge.onVerifyResult(JSON.stringify(res || {})); } catch(e){} } });
                window.__xunleiInited = true;
                return true;
              } catch(e) {}
            }
            return false;
          }
          if (!fire()) { var t = setInterval(function(){ if (fire()) { clearInterval(t); } }, 120); setTimeout(function(){ clearInterval(t); }, 10000); }
        })();
        """
    }

    private func post(_ path: String, _ body: [(String, OrderedJSON)], ua: String) async throws -> JSON {
        let r = try await client.send(HTTPRequest(url: Self.authBase + path, method: "POST",
                                                  headers: [("User-Agent", ua), ("Content-Type", "application/json")],
                                                  body: Data(OrderedJSON.object(body).text.utf8)))
        guard let json = r.json, json.isObject else { throw CloudnError("Failed to parse the Xunlei sign-in response (HTTP \(r.status))") }
        return json
    }

    /// Common sign-in request body (fields match the official app's captured traffic)
    static func baseBody(_ device: Device, clientVersion: String, sdkVersion: String, creditKey: String = "") -> [(String, OrderedJSON)] {
        [("protocolVersion", .string("301")), ("sequenceNo", .string(String(Int.random(in: 10_000_000...99_999_999)))),
         ("platformVersion", .string("10")), ("isCompressed", .string("0")), ("appid", .string("40")),
         ("clientVersion", .string(clientVersion)), ("peerID", .string(device.peer)),
         ("appName", .string("ANDROID-com.xunlei.downloadprovider")), ("sdkVersion", .string(sdkVersion)),
         ("devicesign", .string(device.sign)), ("netWorkType", .string("WIFI")), ("providerName", .string("NONE")),
         ("deviceModel", .string("M2004J7AC")), ("deviceName", .string("Xiaomi_M2004j7ac")), ("OSVersion", .string("12")),
         ("creditkey", .string(creditKey)), ("hl", .string("zh-CN"))]
    }
}

// MARK: - Lanzou Cloud Plus

/// Lanzou Plus credentials (stored as JSON): appToken + device uuid + userId (needed for the downloadId when fetching links)
public struct ILanzouCredential: Equatable, Sendable {
    public var appToken: String
    public var uuid: String
    public var userId: String

    public static func parse(_ raw: String) -> ILanzouCredential? {
        guard let json = JSON(text: raw.trimmed), json.isObject, !json["appToken"].string.isEmpty else { return nil }
        return ILanzouCredential(appToken: json["appToken"].string, uuid: json["uuid"].string, userId: json["userId"].string)
    }

    public var serialized: String {
        OrderedJSON.object([("appToken", .string(appToken)), ("uuid", .string(uuid)), ("userId", .string(userId))]).text
    }
}

struct ILanzouLogin: PasswordLogin {
    let client: HTTPClient
    var accountHint: String { "Lanzou Cloud Plus account" }

    func login(account: String, password: String) async throws -> String {
        let name = account.trimmed
        guard !name.isEmpty, !password.isEmpty else { throw CloudnError("Enter your Lanzou Plus account and password") }
        let base = "https://apis.ilanzou.com"
        let uuidURL = base + "/unproved/getUuid?" + ILanzouResolver.query(ILanzouResolver.commonParams(uuid: "", devModel: "chrome") + [("extra", "2")])
        let uuid = (try await client.send(.get(uuidURL, headers: ILanzouResolver.headers))).json?["uuid"].string ?? ""
        guard ILanzouResolver.uuidRx.matches(uuid) else { throw CloudnError("Lanzou Plus returned no valid device ID; try again later") }
        let loginURL = base + "/unproved/login?" + ILanzouResolver.query(ILanzouResolver.commonParams(uuid: uuid, devModel: "chrome") + [("extra", "2")])
        let r = try await client.send(.postJSON(loginURL, ["loginName": name, "loginPwd": password], headers: ILanzouResolver.headers))
        guard let json = r.json, json.isObject else {
            throw CloudnError(r.status == 409 ? "Lanzou Plus access verification failed; try again later" : "Lanzou Plus sign-in failed (HTTP \(r.status))")
        }
        guard json["code"].int == 200, case let token = json["data"]["appToken"].string, token.count >= 16 else {
            throw CloudnError(json["msg"].string.nilIfBlank ?? "Lanzou Plus sign-in failed; check your account and password")
        }
        let info = await ILanzouResolver.accountInfo(appToken: token, uuid: uuid, client: client)
        return ILanzouCredential(appToken: token, uuid: uuid, userId: info?.userId ?? "").serialized
    }
}

// MARK: - Lanzou Cloud

/// accounts.woozooo.com form sign-in (may first return an acw_sc__v2 CAPTCHA page) → a redirect URL issues the pc.woozooo.com login cookie
struct LanzouLogin: PasswordLogin {
    let client: HTTPClient
    var accountHint: String { "Lanzou Cloud account (phone number)" }
    static let accounts = "https://accounts.woozooo.com/accounts.php"

    func login(account: String, password: String) async throws -> String {
        let name = account.trimmed
        guard !name.isEmpty, !password.isEmpty else { throw CloudnError("Enter your Lanzou Cloud account and password") }
        var jar = CookieJar()
        let headers: [(String, String)] = [
            ("User-Agent", LanzouResolver.ua), ("Origin", "https://accounts.woozooo.com"),
            ("Referer", "https://accounts.woozooo.com/accounts.php?action=login&ref=pc.woozooo.com"),
            ("X-Requested-With", "XMLHttpRequest"), ("Accept", "application/json, text/javascript, */*; q=0.01")
        ]
        var body = ""
        for _ in 0..<5 {
            let r = try await client.send(.postForm(Self.accounts, [("task", "uselogin"), ("username", name), ("password", password),
                                                                    ("ref", "pc.woozooo.com")],
                                                    headers: headers + jar.header(for: Self.accounts)))
            jar.absorb(r)
            body = r.text
            // CAPTCHA page: compute acw_sc__v2 and retry
            guard body.contains("arg1="), !body.contains("\"zt\""), let cookie = LanzouResolver.challengeCookie(body) else { break }
            jar.set("accounts.woozooo.com", "acw_sc__v2", cookie)
        }
        guard let json = JSON(text: body), json.isObject else { throw CloudnError("Lanzou Cloud sign-in failed; try again later") }
        guard json["zt"].string == "1" else { throw CloudnError(json["msgs"].string.nilIfBlank ?? "Lanzou Cloud sign-in failed; check your account and password") }
        let relay = json["msgs"].string
        if !relay.isEmpty { try await follow(relay, jar: &jar) }
        // Visit the file page once more: pins PHPSESSID (vei is bound to that session)
        try await follow(LanzouAccount.filesPage, jar: &jar)
        let cookie = jar.cookieString(host: "pc.woozooo.com")
        guard cookie.contains("ylogin"), cookie.contains("phpdisk_info") else { throw CloudnError("Lanzou Cloud sign-in got no valid credentials; try again") }
        return cookie
    }

    /// Follow redirects manually, collecting Set-Cookie at each hop (HTTPClient doesn't manage cookies, and automatic redirects would drop cookies issued by intermediate responses)
    private func follow(_ start: String, jar: inout CookieJar) async throws {
        var url = start
        for _ in 0..<8 {
            let r = try await client.send(.get(url, headers: [("User-Agent", LanzouResolver.ua), ("Referer", "https://accounts.woozooo.com/")]
                                                + jar.header(for: url), followRedirects: false))
            jar.absorb(r)
            guard (300..<400).contains(r.status), let loc = r.header("Location") else { return }
            url = URL(string: loc, relativeTo: URL(string: url))?.absoluteString ?? loc
        }
    }

    /// Simple cookie jar stored per host
    struct CookieJar {
        var jar: [String: [String: String]] = [:]

        mutating func set(_ host: String, _ name: String, _ value: String) { jar[host, default: [:]][name] = value }

        mutating func absorb(_ r: HTTPResponse) {
            guard let host = URL(string: r.url)?.host else { return }
            for c in r.cookies { set(host, c.name, c.value) }
        }

        func cookieString(host: String) -> String {
            (jar[host] ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
        }

        func header(for url: String) -> [(String, String)] {
            guard let host = URL(string: url)?.host else { return [] }
            let c = cookieString(host: host)
            return c.isEmpty ? [] : [("Cookie", c)]
        }
    }
}

/// Lanzou Cloud personal drive login state: only valid if uid / vei can be read from the mydisk file page
public enum LanzouAccount {
    static let filesPage = "https://pc.woozooo.com/mydisk.php?item=files&action=index"

    public static func isValidCookie(_ cookie: String) -> Bool { cookie.contains("ylogin") && cookie.contains("phpdisk_info") }

    /// Validate and return (uid, vei)
    public static func loginParams(cookie: String, client: HTTPClient = .shared) async -> (uid: String, vei: String)? {
        guard isValidCookie(cookie),
              let r = try? await client.send(.get(filesPage, headers: [("Cookie", cookie), ("User-Agent", LanzouResolver.ua),
                                                                       ("Referer", "https://pc.woozooo.com/mydisk.php")])),
              r.isSuccess else { return nil }
        let html = r.text
        guard let uid = Rx(#"uid['"]?\s*[=:]\s*['"]?(\d{1,20})"#).first(in: html),
              let vei = Rx(#"vei['"]?\s*[=:]\s*['"]?([A-Za-z0-9_\-+/=]{1,256})"#).first(in: html) else { return nil }
        return (uid, vei)
    }
}
