// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Xunlei Drive share parsing: drive/v1/share lists anonymously (subfolders via share/detail) → logged-in save to a temp folder →
// file details for the direct link → delete the saved copy. Login credentials come from the web's localStorage (access / refresh token + device ID).
// Protocol details (including captcha_sign's ten rounds of salted md5) based on YunX's (AGPL-3.0) XunleiApi / XunleiWebCredential.
// My Drive management based on YunX (AGPL-3.0): drive/v1/files list / create / PATCH rename, files:batchMove / batchTrash,
// POST drive/v1/share to create shares, drive/v1/about for quota.
import Foundation

/// Xunlei web login credentials, stored as JSON in the account's cookie slot
public struct XunleiCredential: Equatable, Sendable {
    public var accessToken: String
    public var refreshToken: String
    public var deviceId: String
    public var captchaToken: String
    /// Token source: web (web localStorage) or app (in-app password / SMS sign-in). They refresh differently
    public var source: String

    public init(accessToken: String, refreshToken: String, deviceId: String = "", captchaToken: String = "", source: String = "web") {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.deviceId = deviceId
        self.captchaToken = captchaToken
        self.source = source
    }

    /// Web OAuth client_id: web tokens can only be refreshed with it (without client_secret)
    public static let webClientId = "Xqp0kJBXWhwaTpB6"
    public static let loginURL = "https://pan.xunlei.com/"
    public static let desktopUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    /// Read the login state from the web's localStorage (credentials_<clientId>, sub-accounts credentials_<clientId>@<sub>),
    /// with the unexpired captcha token and deviceid cookie attached; empty string when not signed in
    public static let readScript = """
    (function(){try{
      var prefix='credentials_\(webClientId)';
      var sub=localStorage.getItem('current_sub');
      var raw=sub?localStorage.getItem(prefix+'@'+sub):localStorage.getItem(prefix);
      if(!raw)return '';
      var data=JSON.parse(raw);
      if(!data||typeof data!=='object'||Array.isArray(data))return '';
      try{
        var c=JSON.parse(localStorage.getItem('captcha_\(webClientId)')||'{}');
        if(c&&c.token&&Date.parse(c.expires_at)>Date.now())data.captcha_token=c.token;
      }catch(e){}
      try{
        var all=document.cookie.split(';');
        for(var i=0;i<all.length;i++){
          var s=all[i].trim();
          if(s.indexOf('deviceid=')!==0)continue;
          var d=decodeURIComponent(s.slice(9));
          data.device_id=(d.indexOf('.')>-1&&d.length>32)?d.split('.')[1].slice(0,32):d;
          break;
        }
      }catch(e){}
      return JSON.stringify(data);
    }catch(e){return ''}})()
    """

    /// Parse a stored string / web object / manually pasted bare access_token; nil for an invalid token (mid-login state)
    public static func parse(_ raw: String) -> XunleiCredential? {
        var text = raw.trimmed
        if text.hasPrefix("\""), let unquoted = JSON(text: text)?.raw as? String { text = unquoted.trimmed }
        guard !text.isEmpty else { return nil }
        if !text.hasPrefix("{") {
            let token = Rx(#"^Bearer\s+"#, ignoreCase: true).replacing(in: text, with: "").trimmed
            return isValidToken(token) ? XunleiCredential(accessToken: token, refreshToken: "") : nil
        }
        guard var obj = JSON(text: text), obj.isObject else { return nil }
        for _ in 0..<2 where obj.string("access_token", "accessToken", "refresh_token", "refreshToken").isEmpty {
            let nested = obj.object("credentials", "token", "data")
            guard nested.isObject else { break }
            obj = nested
        }
        let access = obj.string("access_token", "accessToken")
        let refresh = obj.string("refresh_token", "refreshToken")
        if !access.isEmpty && !isValidToken(access) { return nil }
        if !refresh.isEmpty && !isValidToken(refresh) { return nil }
        guard !access.isEmpty || !refresh.isEmpty else { return nil }
        let captcha = obj.string("captcha_token", "captchaToken")
        return XunleiCredential(accessToken: access, refreshToken: refresh, deviceId: obj.string("device_id", "deviceId"),
                                captchaToken: isValidToken(captcha) ? captcha : "", source: obj["source"].string == "app" ? "app" : "web")
    }

    public var serialized: String {
        OrderedJSON.object([("access_token", .string(accessToken)), ("refresh_token", .string(refreshToken)),
                            ("device_id", .string(deviceId)), ("captcha_token", .string(captchaToken)), ("source", .string(source))]).text
    }

    static let tokenRx = Rx(#"^[A-Za-z0-9._~+/=-]+$"#)

    public static func isValidToken(_ v: String) -> Bool {
        (16...16384).contains(v.count) && tokenRx.matches(v) && v != "null" && v != "undefined"
    }

    /// A field in the JWT payload (exp / sub)
    static func jwtClaim(_ token: String, _ key: String) -> JSON {
        let parts = token.components(separatedBy: ".")
        guard parts.count > 1, let data = Crypto.base64Decode(parts[1]), let json = JSON(data: data) else { return JSON(nil) }
        return json[key]
    }
}

public final class XunleiResolver: ShareResolver, @unchecked Sendable {
    public var platform: SharePlatform { .xunlei }
    public var supportsGuestDownload: Bool { false }

    static let webUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36"
    static let appClientId = "Xp6vsxz_7IYVw2BB"
    static let appClientVersion = "8.31.0.9726"
    static let appPackage = "com.xunlei.downloadprovider"
    static let appUA = "ANDROID-com.xunlei.downloadprovider/8.31.0.9726 netWorkType/5G appid/40 deviceName/Xiaomi_M2004j7ac " +
        "deviceModel/M2004J7AC OSVersion/12 protocolVersion/301 platformVersion/10 sdkVersion/512000 Oauth2Client/0.9 " +
        "(Linux 4_14_186-perf-gddfs8vbb238b) (JAVA 0)"
    static let captchaSalts = [
        "9uJNVj/wLmdwKrJaVj/omlQ", "Oz64Lp0GigmChHMf/6TNfxx7O9PyopcczMsnf", "Eb+L7Ce+Ej48u", "jKY0",
        "ASr0zCl6v8W4aidjPK5KHd1Lq3t+vBFf41dqv5+fnOd", "wQlozdg6r1qxh0eRmt3QgNXOvSZO6q/GXK",
        "gmirk+ciAvIgA/cxUUCema47jr/YToixTT+Q6O", "5IiCoM9B1/788ntB", "P07JH0h6qoM6TSUAK2aL9T5s2QBVeY9JWvalf", "+oK0AN"
    ]
    static let tempDirName = "Cloudn temp saves"

    private let credentials: CredentialStore
    private let client: HTTPClient
    let panBase: String
    private let authBase: String
    private let state = State()
    /// In-process device ID used when not signed in (or when the credentials have no device ID)
    /// This device's fixed device ID (shared by guest access and credentials without a device ID)
    private let guestDevice = DeviceFingerprint.hex("xunlei.device")

    private actor State {
        /// shareId → access code (needed for both the root listing and saving)
        var passCodes: [String: String] = [:]
        /// New captcha token refreshed after captcha_invalid
        var captcha: String?
        func setPass(_ id: String, _ v: String) { passCodes[id] = v }
        func setCaptcha(_ v: String) { captcha = v }
    }

    /// Identity for one request: access_token + device ID + captcha token (all three belong to the same account)
    struct Identity {
        let token: String
        let deviceId: String
        let captcha: String
        let userId: String
        /// Token obtained via web sign-in (belongs to the web client_id): the captcha token must also be requested as the web client
        var web = false

        func with(captcha: String) -> Identity {
            Identity(token: token, deviceId: deviceId, captcha: captcha, userId: userId, web: web)
        }
    }

    public init(credentials: CredentialStore, client: HTTPClient = .shared,
                panBase: String = "https://api-pan.xunlei.com", authBase: String = "https://xluser-ssl.xunlei.com") {
        self.credentials = credentials
        self.client = client
        self.panBase = panBase
        self.authBase = authBase
    }

    // MARK: ShareResolver

    public func openSession(_ share: ParsedShare, pwd: String?) async throws -> ShareSession {
        let pass = pwd?.nilIfBlank ?? share.pwd ?? ""
        await state.setPass(share.shareId, pass)
        let page = try await sharePage(share.shareId, pass: pass, pageToken: "", identity: await guestIdentity())
        let title = page.data["title"].string
        return ShareSession(platform: .xunlei, shareId: share.shareId, stoken: page.data["pass_code_token"].string,
                            title: title.isEmpty ? "Xunlei Drive share" : title, rootId: "")
    }

    public func list(_ session: ShareSession, dirId: String) async throws -> [ShareFile] {
        // The share API allows anonymous access; sending an expired Bearer gets judged unauthenticated, so listing is always anonymous
        let identity = await guestIdentity()
        let pass = await state.passCodes[session.shareId] ?? ""
        var files: [ShareFile] = []
        var pageToken = ""
        for _ in 0..<100 {
            let page: (data: JSON, next: String)
            if dirId.isEmpty || dirId == "0" {
                page = try await sharePage(session.shareId, pass: pass, pageToken: pageToken, identity: identity)
            } else {
                let url = panBase + "/drive/v1/share/detail?share_id=\(session.shareId.formEncoded)&parent_id=\(dirId.formEncoded)" +
                    "&pass_code_token=\(session.stoken.formEncoded)&limit=100&page_token=\(pageToken.formEncoded)&thumbnail_size=SIZE_SMALL"
                let data = try await pan("GET:/drive/v1/share/detail", url: url, identity: identity, anonymous: true)
                page = (data: data, next: data["next_page_token"].string)
            }
            files += page.data["files"].array.map(Self.parseFile)
            pageToken = page.next
            if pageToken.isEmpty { break }
        }
        return files
    }

    /// Save → file details for the direct link (signed) → delete the saved file
    public func downloadLink(_ session: ShareSession, file: ShareFile) async throws -> DownloadLink {
        let id = try await loginIdentity()
        let dir = try await ensureTempDir(id)
        let restored = try await restore(session, ids: [file.fid], to: dir, identity: id)
        // params.trace_file_ids is a JSON string: {"share file id":"new id after saving"}
        let trace = JSON(text: restored["params"]["trace_file_ids"].string)
        let savedId = trace?[file.fid].string.nilIfBlank ?? restored["file_id"].string
        guard !savedId.isEmpty else { throw CloudnError("Xunlei save failed; try again later") }
        defer {
            Task.detached { [self] in
                let del = OrderedJSON.object([("ids", .array([.string(savedId)])), ("space", .string(""))])
                _ = try? await pan("POST:/drive/v1/files:batchDelete", url: panBase + "/drive/v1/files:batchDelete", body: del, identity: id)
            }
        }
        let detailURL = panBase + "/drive/v1/files/\(savedId)?_magic=2021&usage=PLAY&thumbnail_size=SIZE_LARGE&with=public_share_tag"
        let detail = try await pan("GET:/drive/v1/files/\(savedId)", url: detailURL, identity: id)
        let link = detail["links"]["application/octet-stream"]["url"].string.nilIfBlank ?? detail["web_content_link"].string
        guard !link.isEmpty else { throw CloudnError("Xunlei returned no download link") }
        let size = detail["size"].int64
        return DownloadLink(fileName: file.name, url: link, size: size > 0 ? size : file.size, headers: ["User-Agent": Self.webUA])
    }

    // MARK: Account

    /// Validate web login credentials: actually call /drive/v1/about once; returns the nickname if valid (a generic name if unavailable)
    public func validate(_ credential: XunleiCredential) async -> Bool {
        guard !credential.accessToken.isEmpty else { return false }
        let id = Identity(token: credential.accessToken, deviceId: credential.deviceId.nilIfBlank ?? guestDevice,
                          captcha: credential.captchaToken, userId: XunleiCredential.jwtClaim(credential.accessToken, "sub").string)
        guard let r = try? await client.send(.get(panBase + "/drive/v1/about", headers: panHeaders(id))), r.isSuccess,
              let json = r.json else { return false }
        return json["data"].isObject || json["kind"].string == "drive#about"
    }

    /// Login state check: use the saved main account, renew and write back first if the token is about to expire, then read drive info once.
    /// Access tokens last only a few hours; looking at the token alone would misjudge "renewable" as expired
    public func checkLogin() async -> Bool {
        guard let id = try? await loginIdentity(), !id.token.isEmpty,
              let r = try? await client.send(.get(panBase + "/drive/v1/about", headers: panHeaders(id))), r.isSuccess,
              let json = r.json else { return false }
        return json["data"].isObject || json["kind"].string == "drive#about"
    }

    // MARK: Identity

    private func guestIdentity() async -> Identity {
        Identity(token: "", deviceId: guestDevice, captcha: "", userId: "")
    }

    /// Read login credentials; when the access_token is about to expire (< 60s), renew with refresh_token first and write back to the account
    private func loginIdentity() async throws -> Identity {
        guard let raw = await credentials.cookie(for: .xunlei), var cred = XunleiCredential.parse(raw) else {
            throw CloudnError("Xunlei Drive requires signing in to download; sign in to Xunlei Drive on the \"Me\" tab")
        }
        let exp = XunleiCredential.jwtClaim(cred.accessToken, "exp").int64
        if cred.accessToken.isEmpty || (exp > 0 && exp - Int64(Date().timeIntervalSince1970) < 60) {
            // refresh_token changes after each use: concurrent requests are merged into one renewal (CredentialRenewal)
            let current = cred
            let renewedRaw = try await CredentialRenewal.shared.renew(.xunlei, raw: raw) { [self] in
                guard let renewed = await refresh(current) else { throw CloudnError("Xunlei login expired; sign in again on the \"Me\" tab") }
                await credentials.updateCookie(renewed.serialized, replacing: raw, for: .xunlei)
                return renewed.serialized
            }
            guard let renewed = XunleiCredential.parse(renewedRaw) else { throw CloudnError("Xunlei login expired; sign in again on the \"Me\" tab") }
            cred = renewed
        }
        let device = cred.deviceId.nilIfBlank ?? guestDevice
        let captcha = await state.captcha ?? cred.captchaToken
        return Identity(token: cred.accessToken, deviceId: device, captcha: captcha,
                        userId: XunleiCredential.jwtClaim(cred.accessToken, "sub").string, web: cred.source != "app")
    }

    /// Web tokens can only be refreshed with the web client_id: JSON + desktop UA + Origin, and without client_secret;
    /// app tokens from in-app sign-in are refreshed via form with the app client_id + client_secret
    private func refresh(_ cred: XunleiCredential) async -> XunleiCredential? {
        guard !cred.refreshToken.isEmpty else { return nil }
        let device = cred.deviceId.nilIfBlank ?? guestDevice
        if cred.source == "app" {
            guard let r = try? await client.send(.postForm(authBase + "/v1/auth/token", [
                ("grant_type", "refresh_token"), ("client_id", Self.appClientId), ("client_secret", XunleiLogin.appClientSecret),
                ("refresh_token", cred.refreshToken)
            ], headers: [("X-Device-Id", device)])), let json = r.json, !json.string("access_token", "accessToken").isEmpty else { return nil }
            var renewed = cred
            renewed.accessToken = json.string("access_token", "accessToken")
            renewed.refreshToken = json.string("refresh_token", "refreshToken").nilIfBlank ?? cred.refreshToken
            return renewed
        }
        let body: [String: Any] = ["grant_type": "refresh_token", "client_id": XunleiCredential.webClientId, "refresh_token": cred.refreshToken]
        guard let r = try? await client.send(.postJSON(authBase + "/v1/auth/token", body, headers: [
            ("X-Device-Id", device), ("X-Client-Id", XunleiCredential.webClientId), ("Origin", "https://pan.xunlei.com"),
            ("Referer", "https://pan.xunlei.com/"), ("User-Agent", XunleiCredential.desktopUA),
            ("Sec-Ch-Ua", "\"Google Chrome\";v=\"131\", \"Chromium\";v=\"131\", \"Not_A Brand\";v=\"24\""),
            ("Sec-Ch-Ua-Mobile", "?0"), ("Sec-Ch-Ua-Platform", "\"Windows\"")
        ])), let json = r.json else { return nil }
        let access = json.string("access_token", "accessToken")
        guard !access.isEmpty else { return nil }
        var renewed = cred
        renewed.accessToken = access
        renewed.refreshToken = json.string("refresh_token", "refreshToken").nilIfBlank ?? cred.refreshToken
        return renewed
    }

    // MARK: Shares and drive

    private func sharePage(_ shareId: String, pass: String, pageToken: String, identity: Identity) async throws -> (data: JSON, next: String) {
        let url = panBase + "/drive/v1/share?share_id=\(shareId.formEncoded)&pass_code=\(pass.formEncoded)&limit=100" +
            "&page_token=\(pageToken.formEncoded)&thumbnail_size=SIZE_SMALL"
        let data = try await pan("GET:/drive/v1/share", url: url, identity: identity, anonymous: identity.token.isEmpty)
        // For access code problems the server still returns HTTP 200 + an empty list; share_status must be checked
        switch data["share_status"].string {
        case "PASS_CODE_EMPTY", "PASS_CODE_NEED": throw CloudnError("This share needs an access code; enter it and resolve again")
        case "PASS_CODE_ERROR": throw CloudnError("Wrong access code; check it and resolve again")
        default: break
        }
        return (data, data["next_page_token"].string)
    }

    /// share/restore: save share entries into parent (synchronous; trace_file_ids maps old to new ids)
    private func restore(_ session: ShareSession, ids: [String], to parent: String, identity: Identity) async throws -> JSON {
        let body = OrderedJSON.object([
            ("share_id", .string(session.shareId)), ("pass_code_token", .string(session.stoken)), ("parent_id", .string(parent)),
            ("ancestor_ids", .array([])), ("file_ids", .array(ids.map { .string($0) })), ("specify_parent_id", .bool(true))
        ])
        return try await pan("POST:/drive/v1/share/restore", url: panBase + "/drive/v1/share/restore", body: body, identity: identity)
    }

    /// Subfolders of a folder in the personal drive
    private func personalFolders(_ parent: String, identity: Identity) async throws -> [ShareFile] {
        let filters = #"{"kind":{"eq":"drive#folder"},"trashed":{"eq":false}}"#
        var all: [ShareFile] = []
        var pageToken = ""
        for _ in 0..<50 {
            let url = panBase + "/drive/v1/files?parent_id=\(parent.formEncoded)&page_token=\(pageToken.formEncoded)&limit=100" +
                "&with_audit=true&filters=\(filters.formEncoded)"
            let data = try await pan("GET:/drive/v1/files", url: url, identity: identity)
            all += data["files"].array.map(Self.parseFile).filter(\.isDirectory)
            pageToken = data["next_page_token"].string
            if pageToken.isEmpty { break }
        }
        return all
    }

    private func ensureTempDir(_ id: Identity) async throws -> String {
        if let dir = try await personalFolders("", identity: id).first(where: { $0.name == Self.tempDirName }) {
            return dir.fid
        }
        let body = OrderedJSON.object([("kind", .string("drive#folder")), ("name", .string(Self.tempDirName)),
                                       ("parent_id", .string("")), ("space", .string(""))])
        let created = try await pan("POST:/drive/v1/files", url: panBase + "/drive/v1/files", body: body, identity: id)
        let dirId = created["file"]["id"].string.nilIfBlank ?? created["id"].string
        guard !dirId.isEmpty else { throw CloudnError("Failed to create the Xunlei temp folder") }
        return dirId
    }

    static func parseFile(_ item: JSON) -> ShareFile {
        ShareFile(fid: item["id"].string, name: item["name"].string, size: item["size"].int64,
                  isDirectory: item["kind"].string == "drive#folder", parentId: item["parent_id"].string,
                  modified: item["modified_time"].string)
    }

    // MARK: Requests

    private func panHeaders(_ id: Identity) -> [(String, String)] {
        var h: [(String, String)] = [("User-Agent", Self.webUA), ("X-Device-Id", id.deviceId), ("X-Client-Version", Self.appClientVersion),
                                     ("Content-Type", "application/json"), ("Origin", "https://pan.xunlei.com"), ("Referer", "https://pan.xunlei.com/")]
        if !id.token.isEmpty { h.append(("Authorization", "Bearer \(id.token)")) }
        if !id.captcha.isEmpty { h.append(("X-Captcha-Token", id.captcha)) }
        return h
    }

    /// pan request; on captcha_invalid while signed in, re-init the captcha token for this action and retry once
    func pan(_ action: String, url: String, method: String? = nil, body: OrderedJSON? = nil, identity: Identity,
                     anonymous: Bool = false) async throws -> JSON {
        var id = identity
        for attempt in 0..<3 {
            var req = HTTPRequest(url: url, headers: panHeaders(id))
            if let body {
                req.method = "POST"
                req.body = Data(body.text.utf8)
            }
            if let method { req.method = method }
            let r = try await client.send(req)
            guard let json = r.json, json.isObject else { throw CloudnError("Failed to parse Xunlei response (HTTP \(r.status))") }
            let err = json["error"].string
            if r.isSuccess && !json.has("error") { return json["data"].isObject ? json["data"] : json }
            // Captcha-related errors (captcha_invalid / captcha_required / invalid code…): first re-init with the old token,
            // and if that fails, init a brand new one from scratch
            let captchaError = err.lowercased().contains("captcha") || json["error_description"].string.contains("验证码")
            if !anonymous && attempt < 2 && captchaError {
                Log.error("Xunlei \(action) needs a captcha refresh: error=\(err) code=\(json["error_code"].string)")
                let seed = attempt == 0 ? id : id.with(captcha: "")
                if let fresh = await initCaptcha(action: action, identity: seed) {
                    await state.setCaptcha(fresh)
                    id = id.with(captcha: fresh)
                    continue
                }
            }
            if !anonymous && captchaError && id.web {
                // Web sign-in credentials: the captcha token must be requested with the web script's signature, which the app can't renew
                throw CloudnError("The Xunlei web sign-in verification expired. On the \"Me\" tab, sign out of Xunlei and use \"Password Sign-In\" instead; it then works long-term")
            }
            if r.status == 401 || err == "unauthenticated" {
                throw CloudnError(anonymous ? "Xunlei refused anonymous access; try again later" : "Xunlei login expired; sign in again on the \"Me\" tab")
            }
            let msg = json.string("error_description", "message").nilIfBlank ?? err.nilIfBlank ?? "Xunlei request failed (HTTP \(r.status))"
            throw CloudnError(msg)
        }
        throw CloudnError("Xunlei still failed after refreshing the captcha; try again later")
    }

    private func initCaptcha(action: String, identity: Identity) async -> String? {
        if identity.web { return await initWebCaptcha(action: action, identity: identity) }
        let ts = String(Int64(Date().timeIntervalSince1970 * 1000))
        let body = OrderedJSON.object([
            ("client_id", .string(Self.appClientId)), ("action", .string(action)), ("device_id", .string(identity.deviceId)),
            ("redirect_uri", .string("xlaccsdk01://xunlei.com/callback?state=harbor")),
            ("meta", .object([("client_version", .string(Self.appClientVersion)), ("package_name", .string(Self.appPackage)),
                              ("timestamp", .string(ts)), ("captcha_sign", .string(Self.captchaSign(deviceId: identity.deviceId, timestamp: ts))),
                              ("user_id", .string(identity.userId))])),
            ("captcha_token", .string(identity.captcha))
        ])
        let req = HTTPRequest(url: authBase + "/v1/shield/captcha/init", method: "POST", headers: [
            ("User-Agent", Self.appUA), ("Accept", "application/json;charset=UTF-8"), ("Content-Type", "application/json"),
            ("X-Client-Id", Self.appClientId), ("X-Device-Id", identity.deviceId), ("X-Client-Version", Self.appClientVersion)
        ], body: Data(body.text.utf8))
        return (try? await client.send(req))?.json?["captcha_token"].string.nilIfBlank
    }

    /// Captcha token for the web client: without captcha_sign (the web's signing salt is unknown), the server may only give a restricted token; if none, leave it to the caller to prompt
    private func initWebCaptcha(action: String, identity: Identity) async -> String? {
        let body = OrderedJSON.object([
            ("client_id", .string(XunleiCredential.webClientId)), ("action", .string(action)), ("device_id", .string(identity.deviceId)),
            ("meta", .object([("package_name", .string("pan.xunlei.com")), ("user_id", .string(identity.userId)),
                              ("timestamp", .string(String(Int64(Date().timeIntervalSince1970 * 1000))))])),
            ("captcha_token", .string(identity.captcha))
        ])
        let req = HTTPRequest(url: authBase + "/v1/shield/captcha/init", method: "POST", headers: [
            ("User-Agent", XunleiCredential.desktopUA), ("Content-Type", "application/json"), ("Origin", "https://pan.xunlei.com"),
            ("Referer", "https://pan.xunlei.com/"), ("X-Client-Id", XunleiCredential.webClientId), ("X-Device-Id", identity.deviceId)
        ], body: Data(body.text.utf8))
        let r = try? await client.send(req)
        if let json = r?.json, json.has("error") { Log.error("Xunlei web captcha init failed: \(json["error"].string) \(json["error_description"].string)") }
        return r?.json?["captcha_token"].string.nilIfBlank
    }

    /// captcha_sign = "1." + repeated md5(previous round + salt), starting from client_id + version + package + device_id + millisecond timestamp
    static func captchaSign(deviceId: String, timestamp: String) -> String {
        var h = appClientId + appClientVersion + appPackage + deviceId + timestamp
        for salt in captchaSalts { h = Crypto.md5Hex(h + salt) }
        return "1." + h
    }
}

// MARK: - Save to My Drive

extension XunleiResolver: ShareSaver {
    public var rootFolderId: String { "" }

    public func listFolders(_ parentId: String) async throws -> [ShareFile] {
        try await personalFolders(parentId, identity: try await loginIdentity())
    }

    public func save(_ session: ShareSession, files: [ShareFile], to folderId: String) async throws {
        let id = try await loginIdentity()
        for start in stride(from: 0, to: files.count, by: 100) {
            let ids = files[start..<min(start + 100, files.count)].map(\.fid)
            _ = try await restore(session, ids: Array(ids), to: folderId, identity: id)
        }
    }
}

// MARK: - My Drive

extension XunleiResolver: DriveManager {
    public var driveRootId: String { "" }

    /// drive/v1/files (empty parent_id = root), paged by next_page_token
    public func listDrive(_ folderId: String) async throws -> [ShareFile] {
        let id = try await driveIdentity()
        var all: [ShareFile] = []
        var pageToken = ""
        for _ in 0..<100 {
            let url = Self.driveFilesURL(panBase, parent: Self.driveParent(folderId), pageToken: pageToken)
            let data = try await pan("GET:/drive/v1/files", url: url, identity: id)
            all += data["files"].array.map(Self.parseFile)
            pageToken = data["next_page_token"].string
            if pageToken.isEmpty { break }
        }
        return all
    }

    /// File details links.application/octet-stream.url (signed direct link); the UA must be the official app UA, a browser UA gets downgraded by the CDN to a whole-file 200
    public func driveDownloadLink(_ file: ShareFile) async throws -> DownloadLink {
        guard !file.isDirectory else { throw CloudnError("Folders can't be downloaded directly") }
        let id = try await driveIdentity()
        let url = panBase + "/drive/v1/files/\(file.fid)?_magic=2021&usage=PLAY&thumbnail_size=SIZE_LARGE" +
            "&with=hdr10&with=subtitle_files&with=task&with=public_share_tag"
        let detail = try await pan("GET:/drive/v1/files/\(file.fid)", url: url, identity: id)
        let link = detail["links"]["application/octet-stream"]["url"].string.nilIfBlank ?? detail["web_content_link"].string
        guard !link.isEmpty else { throw CloudnError("Xunlei returned no download link") }
        let size = detail["size"].int64
        return DownloadLink(fileName: file.name, url: link, size: size > 0 ? size : file.size, headers: ["User-Agent": Self.appUA])
    }

    public func createFolder(_ name: String, in parentId: String) async throws {
        let id = try await driveIdentity()
        _ = try await pan("POST:/drive/v1/files", url: panBase + "/drive/v1/files",
                          body: Self.createFolderBody(name: name, parent: Self.driveParent(parentId)), identity: id)
    }

    /// PATCH /drive/v1/files/{id}, body {"name"}
    public func rename(_ file: ShareFile, to name: String) async throws {
        let id = try await driveIdentity()
        let body = OrderedJSON.object([("name", .string(name))])
        _ = try await pan("PATCH:/drive/v1/files/\(file.fid)", url: panBase + "/drive/v1/files/\(file.fid)", method: "PATCH",
                          body: body, identity: id)
    }

    /// files:batchMove is an async task: after task_id is returned, wait a moment before letting the caller refresh
    public func move(_ files: [ShareFile], to folderId: String) async throws {
        guard !files.isEmpty else { return }
        let id = try await driveIdentity()
        let body = Self.moveBody(ids: files.map(\.fid), to: Self.driveParent(folderId))
        _ = try await pan("POST:/drive/v1/files:batchMove", url: panBase + "/drive/v1/files:batchMove", body: body, identity: id)
        try? await Task.sleep(nanoseconds: 1_500_000_000)
    }

    /// files:batchTrash: move to the recycle bin
    public func delete(_ files: [ShareFile]) async throws {
        guard !files.isEmpty else { return }
        let id = try await driveIdentity()
        _ = try await pan("POST:/drive/v1/files:batchTrash", url: panBase + "/drive/v1/files:batchTrash",
                          body: Self.trashBody(ids: files.map(\.fid)), identity: id)
        try? await Task.sleep(nanoseconds: 1_200_000_000)
    }

    /// POST /drive/v1/share: the access code is generated by the server and returned directly
    public func createShare(_ files: [ShareFile], expiry: ShareExpiry) async throws -> DriveShareLink {
        guard !files.isEmpty else { throw CloudnError("Select files to share") }
        try expiry.require(in: shareExpiryOptions)
        let id = try await driveIdentity()
        let title = files.count == 1 ? files[0].name : "Share of \(files.count) files"
        let data = try await pan("POST:/drive/v1/share", url: panBase + "/drive/v1/share",
                                 body: Self.shareBody(ids: files.map(\.fid), title: title, days: expiry.isForever ? -1 : expiry.days), identity: id)
        guard let link = Self.parseShareLink(data) else { throw CloudnError("Xunlei failed to create the share") }
        return link
    }

    /// GET /drive/v1/about: quota.limit / quota.usage
    public func quota() async -> DriveQuota? {
        guard let id = try? await driveIdentity(),
              let data = try? await pan("GET:/drive/v1/about", url: panBase + "/drive/v1/about", identity: id) else { return nil }
        return Self.parseQuota(data)
    }

    /// Not signed in always throws loginRequired; signed in reuses loginIdentity (including expiry renewal)
    func driveIdentity() async throws -> Identity {
        guard let raw = await credentials.cookie(for: .xunlei), XunleiCredential.parse(raw) != nil else {
            throw SharePlatform.xunlei.loginRequired
        }
        return try await loginIdentity()
    }

    // MARK: Request bodies / parsing

    static func driveParent(_ folderId: String) -> String { folderId == "0" ? "" : folderId }

    static func driveFilesURL(_ base: String, parent: String, pageToken: String) -> String {
        let filters = #"{"trashed":{"eq":false}}"#
        return base + "/drive/v1/files?parent_id=\(parent.formEncoded)&page_token=\(pageToken.formEncoded)&limit=100" +
            "&with_audit=true&filters=\(filters.formEncoded)"
    }

    /// space must be a string; a number gives 400
    static func createFolderBody(name: String, parent: String) -> OrderedJSON {
        .object([("kind", .string("drive#folder")), ("name", .string(name)), ("parent_id", .string(parent)), ("space", .string(""))])
    }

    static func moveBody(ids: [String], to parent: String) -> OrderedJSON {
        .object([("ids", .array(ids.map { .string($0) })),
                 ("to", .object([("parent_id", .string(parent)), ("space", .string(""))])), ("space", .string(""))])
    }

    static func trashBody(ids: [String]) -> OrderedJSON {
        .object([("ids", .array(ids.map { .string($0) })), ("space", .string(""))])
    }

    /// expiration_days is a string number of days, "-1" = never expires; restore_limit "-1" = unlimited saves
    static func shareBody(ids: [String], title: String, days: Int = -1) -> OrderedJSON {
        let params = OrderedJSON.object([("subscribe_push", .string("false")), ("WithPassCodeInLink", .string("true")),
                                         ("with_pass_code_in_link", .string("true"))])
        return .object([("file_ids", .array(ids.map { .string($0) })), ("share_to", .string("copy")), ("params", params),
                        ("title", .string(title.nilIfBlank ?? "Shared files")), ("restore_limit", .string("-1")),
                        ("expiration_days", .string(String(days)))])
    }

    static func parseShareLink(_ data: JSON) -> DriveShareLink? {
        let url = data["share_url"].string
        guard !url.isEmpty else { return nil }
        return DriveShareLink(url: url, pwd: data["pass_code"].string)
    }

    static func parseQuota(_ data: JSON) -> DriveQuota? {
        let q = data["quota"]
        guard q.isObject else { return nil }
        let total = q["limit"].int64
        let used = q["usage"].int64
        guard total > 0 || used > 0 else { return nil }
        return DriveQuota(used: used, total: total)
    }
}

// MARK: - Upload to My Drive

/// Based on OpenList's (AGPL-3.0) thunder / pikpak drivers: compute GCID → POST drive/v1/files (instant upload when the GCID exists) →
/// upload directly to object storage with the returned STS temporary credentials. Aliyun OSS uses V1 signing, others S3 SigV4 (region "xunlei")
extension XunleiResolver: DriveUploader {
    /// s3manager's default chunk is 5MB, at most 10000 chunks
    static let s3PartSize: Int64 = 5 << 20

    public func upload(_ file: URL, name: String, to folderId: String, progress: UploadProgress) async throws {
        let id = try await driveIdentity()
        let size = FileChunks.size(of: file)
        var gcid = GCIDHasher(size: size)
        try FileChunks.scan(file, progress: progress.hashing(total: size)) { _, d in gcid.update(d) }
        let hash = Crypto.hex(gcid.finalize()).uppercased()

        let created = try await pan("POST:/drive/v1/files", url: panBase + "/drive/v1/files",
                                    body: Self.uploadFileBody(name: name, parent: Self.driveParent(folderId), size: size, gcid: hash),
                                    identity: id)
        // Instant upload: the server already has a file with the same GCID (phase is done right away, or resumable upload is no longer requested)
        if Self.isRapidUpload(created) { progress(.finishing, 1); return }
        guard let ticket = Self.parseUploadTicket(created) else { throw CloudnError("Xunlei returned no upload credentials; try again later") }
        try await putObject(file, size: size, ticket: ticket, progress: progress)
        // Once object storage has everything, Xunlei stores it asynchronously (OpenList doesn't poll either); wait a moment before letting the caller refresh
        progress(.finishing, 1)
        try? await Task.sleep(nanoseconds: 1_000_000_000)
    }

    // MARK: GCID

    /// GCID: the file is split into blocks, and each block's 20-byte SHA-1 digest is fed in turn to an outer SHA-1; an empty file is SHA-1("")
    struct GCIDHasher {
        let blockSize: Int
        private var outer = SHA1Hasher()
        private var inner = SHA1Hasher()
        private var filled = 0

        init(size: Int64) { blockSize = Int(XunleiResolver.gcidBlockSize(size)) }

        mutating func update(_ data: Data) {
            var start = data.startIndex
            while start < data.endIndex {
                let end = min(data.endIndex, start + (blockSize - filled))
                inner.update(data[start..<end])
                filled += end - start
                start = end
                if filled == blockSize { flushBlock() }
            }
        }

        mutating func finalize() -> [UInt8] {
            if filled > 0 { flushBlock() }
            return outer.finalize()
        }

        private mutating func flushBlock() {
            outer.update(Data(inner.finalize()))
            inner = SHA1Hasher()
            filled = 0
        }
    }

    /// Block size starts at 256KB and doubles until there are at most 512 blocks (max 2MB). Like OpenList, compares "size / bs > 512" as a real number
    static func gcidBlockSize(_ size: Int64) -> Int64 {
        var bs: Int64 = 0x40000
        while size > 0x200 * bs && bs < 0x200000 { bs <<= 1 }
        return bs
    }

    /// GCID of a chunk of in-memory data (uppercase hex, as the web uses)
    static func gcid(_ data: Data) -> String {
        var h = GCIDHasher(size: Int64(data.count))
        h.update(data)
        return Crypto.hex(h.finalize()).uppercased()
    }

    // MARK: Request bodies / parsing

    /// Field order matches the web client; space must be a string (see createFolderBody)
    static func uploadFileBody(name: String, parent: String, size: Int64, gcid: String) -> OrderedJSON {
        .object([("kind", .string("drive#file")), ("parent_id", .string(parent)), ("name", .string(name)), ("size", .int(size)),
                 ("hash", .string(gcid)), ("upload_type", .string("UPLOAD_TYPE_RESUMABLE")), ("space", .string(""))])
    }

    /// file.phase is done, or the server's upload_type isn't resumable (OpenList treats this as no upload needed)
    static func isRapidUpload(_ json: JSON) -> Bool {
        if json["file"]["phase"].string == "PHASE_TYPE_COMPLETE" { return true }
        let type = json["upload_type"].string
        return !type.isEmpty && type != "UPLOAD_TYPE_RESUMABLE"
    }

    /// STS temporary credentials and object location in resumable.params
    struct UploadTicket: Equatable {
        let provider: String
        let bucket: String
        /// Host with the scheme, path and "bucket." prefix removed
        let endpoint: String
        let key: String
        let accessKeyId: String
        let accessKeySecret: String
        let securityToken: String

        var isAliyun: Bool { provider == "PROVIDER_ALIYUN" || endpoint.hasSuffix("aliyuncs.com") }
        /// Virtual-hosted style (AWS SDK default)
        var host: String { bucket + "." + endpoint }
        var path: String { "/" + UploadUtil.encodePath(key) }
        var objectURL: String { "https://" + host + path }
    }

    static func parseUploadTicket(_ json: JSON) -> UploadTicket? {
        let resumable = json["resumable"]
        let p = resumable["params"]
        let bucket = p["bucket"].string.trimmed
        let ticket = UploadTicket(provider: resumable["provider"].string, bucket: bucket,
                                  endpoint: objectEndpoint(p["endpoint"].string, bucket: bucket), key: p["key"].string,
                                  accessKeyId: p["access_key_id"].string, accessKeySecret: p["access_key_secret"].string,
                                  securityToken: p["security_token"].string)
        guard !ticket.bucket.isEmpty, !ticket.endpoint.isEmpty, !ticket.key.isEmpty, !ticket.accessKeyId.isEmpty,
              !ticket.accessKeySecret.isEmpty else { return nil }
        return ticket
    }

    /// endpoint may have a scheme, or may already be "bucket.host": keep only the host itself
    static func objectEndpoint(_ endpoint: String, bucket: String) -> String {
        var host = endpoint.trimmed
        for p in ["https://", "http://"] where host.hasPrefix(p) { host.removeFirst(p.count) }
        if let slash = host.firstIndex(of: "/") { host = String(host[..<slash]) }
        let prefix = bucket + "."
        if !bucket.isEmpty && host.hasPrefix(prefix) { host.removeFirst(prefix.count) }
        return host
    }

    /// Chunk size: 5MB; above 10000 chunks it grows to size / 9999 (same as s3manager)
    static func uploadPartSize(for size: Int64) -> Int64 {
        let maxParts: Int64 = 10000
        return size > maxParts * s3PartSize ? size / (maxParts - 1) : s3PartSize
    }

    /// URL query string: for empty values OSS writes "key", S3 writes "key=", matching each one's canonical string when signing
    static func objectQuery(_ query: [(String, String)], oss: Bool) -> String {
        var items: [String] = []
        for (k, v) in query {
            if v.isEmpty {
                items.append(oss ? k : k + "=")
            } else {
                items.append(k + "=" + S3SigV4.rfc3986(v))
            }
        }
        return items.joined(separator: "&")
    }

    // MARK: Object storage

    enum ObjectSigner {
        case oss(OSSSigner)
        case s3(S3SigV4)

        var isOSS: Bool {
            if case .oss = self { return true }
            return false
        }

        func headers(_ ticket: UploadTicket, method: String, query: [(String, String)], contentType: String, payload: Data) -> [(String, String)] {
            switch self {
            case .oss(let signer):
                return signer.headers(method: method, bucket: ticket.bucket, key: ticket.key, query: query, contentType: contentType)
            case .s3(let signer):
                var h = signer.headers(method: method, host: ticket.host, path: ticket.path, query: query, payload: payload)
                h.append(("Content-Type", contentType))
                return h
            }
        }
    }

    /// Less than one chunk: a single PUT; otherwise init → sequential chunks → merge
    private func putObject(_ file: URL, size: Int64, ticket: UploadTicket, progress: UploadProgress) async throws {
        let signer: ObjectSigner
        if ticket.isAliyun {
            signer = .oss(OSSSigner(accessKeyId: ticket.accessKeyId, accessKeySecret: ticket.accessKeySecret, securityToken: ticket.securityToken))
        } else {
            signer = .s3(S3SigV4(accessKeyId: ticket.accessKeyId, secret: ticket.accessKeySecret, sessionToken: ticket.securityToken,
                                 region: "xunlei"))
        }
        let octet = "application/octet-stream"
        let total = Double(max(1, size))
        let parts = UploadUtil.parts(size: size, partSize: Self.uploadPartSize(for: size))
        if parts.count <= 1 {
            var data = Data()
            if size > 0 { data = try FileChunks.read(file, offset: 0, length: Int(size)) }
            _ = try await objectRequest(ticket, signer: signer, method: "PUT", query: [], contentType: octet, body: data) { done in
                progress(.uploading, Double(done) / total)
            }
            return
        }

        let initiated = try await objectRequest(ticket, signer: signer, method: "POST", query: [("uploads", "")], contentType: octet, body: Data())
        guard let uploadId = UploadUtil.xmlValue("UploadId", in: initiated.text)?.nilIfBlank else {
            throw CloudnError("Xunlei object storage returned no multipart upload ID")
        }
        var etags: [String] = []
        var sent: Int64 = 0
        for (i, part) in parts.enumerated() {
            // S3 needs a SHA-256 of the chunk content, so one chunk (5MB by default) is read into memory
            let data = try FileChunks.read(file, offset: part.offset, length: Int(part.length))
            let base = sent
            let query: [(String, String)] = [("partNumber", String(i + 1)), ("uploadId", uploadId)]
            let r = try await objectRequest(ticket, signer: signer, method: "PUT", query: query, contentType: octet, body: data) { done in
                progress(.uploading, Double(base + done) / total)
            }
            guard let etag = r.header("ETag")?.nilIfBlank else { throw CloudnError("Xunlei chunk upload returned no ETag") }
            etags.append(etag)
            sent += part.length
        }

        progress(.finishing, 0)
        let xml = UploadUtil.completeXML(etags, s3Namespace: !signer.isOSS)
        let done = try await objectRequest(ticket, signer: signer, method: "POST", query: [("uploadId", uploadId)],
                                           contentType: "application/xml", body: Data(xml.utf8))
        // An S3 merge failure may be HTTP 200 + <Error>
        if done.text.contains("<Error>") {
            throw CloudnError("Xunlei failed to merge chunks: \(UploadUtil.xmlValue("Code", in: done.text) ?? "unknown error")")
        }
    }

    /// Send one signed request; on non-2xx re-sign and retry, 3 times total
    private func objectRequest(_ ticket: UploadTicket, signer: ObjectSigner, method: String, query: [(String, String)], contentType: String,
                               body: Data, onSent: (@Sendable (Int64) -> Void)? = nil) async throws -> HTTPResponse {
        let q = Self.objectQuery(query, oss: signer.isOSS)
        let url = ticket.objectURL + (q.isEmpty ? "" : "?" + q)
        var last: HTTPResponse?
        for _ in 0..<3 {
            let headers = signer.headers(ticket, method: method, query: query, contentType: contentType, payload: body)
            let r = try await client.upload(HTTPRequest(url: url, method: method, headers: headers), body: .data(body), progress: onSent)
            if r.isSuccess { return r }
            last = r
        }
        let code = last.flatMap { UploadUtil.xmlValue("Code", in: $0.text) } ?? ""
        throw CloudnError("Xunlei object storage upload failed (HTTP \(last?.status ?? 0)\(code.isEmpty ? "" : " " + code))")
    }
}
