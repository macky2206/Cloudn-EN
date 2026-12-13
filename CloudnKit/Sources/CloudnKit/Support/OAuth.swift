// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// OAuth 2.0 authorization code + PKCE (public client, no secret): used for Microsoft / Google "My Drive" login.
// The app opens authorizeURL with the system's ASWebAuthenticationSession, and exchanges the code from the callback for tokens here.
import Foundation

public struct OAuthProvider: Sendable, Equatable {
    public let name: String
    public let clientId: String
    public let authorizeEndpoint: String
    public let tokenEndpoint: String
    public let redirectURI: String
    public let scopes: [String]
    /// Extra authorization page parameters (account picker, requesting an offline token, etc.)
    public let extraAuthorizeParams: [(String, String)]

    public static func == (a: OAuthProvider, b: OAuthProvider) -> Bool { a.name == b.name && a.clientId == b.clientId }

    /// Scheme of the callback URL (intercepted by ASWebAuthenticationSession)
    public var callbackScheme: String { URL(string: redirectURI)?.scheme ?? "" }

    public static let microsoft = OAuthProvider(
        name: "Microsoft", clientId: "f6a6cccb-4eb1-476c-89fa-c3ce80650d62",
        authorizeEndpoint: "https://login.microsoftonline.com/common/oauth2/v2.0/authorize",
        tokenEndpoint: "https://login.microsoftonline.com/common/oauth2/v2.0/token",
        redirectURI: "cloudn://oauth/microsoft",
        scopes: ["Files.ReadWrite.All", "offline_access", "User.Read"],
        extraAuthorizeParams: [("prompt", "select_account")])

    /// iOS-type client: the callback uses the "reversed client ID" as scheme; offline + consent are needed to get a refresh_token
    public static let google = OAuthProvider(
        name: "Google", clientId: "150941028615-uchr3htd2p0cg83gcpbhdja5fa3bb942.apps.googleusercontent.com",
        authorizeEndpoint: "https://accounts.google.com/o/oauth2/v2/auth",
        tokenEndpoint: "https://oauth2.googleapis.com/token",
        redirectURI: "com.googleusercontent.apps.150941028615-uchr3htd2p0cg83gcpbhdja5fa3bb942:/oauth2redirect",
        scopes: ["https://www.googleapis.com/auth/drive"],
        extraAuthorizeParams: [("access_type", "offline"), ("prompt", "consent select_account")])

    /// One authorization request: with a PKCE verifier and an anti-forgery state
    public struct Request: Sendable {
        public let url: URL
        public let verifier: String
        public let state: String
    }

    public func makeRequest() -> Request {
        let verifier = Self.randomString(64)
        let state = Self.randomString(24)
        var items = [URLQueryItem(name: "client_id", value: clientId), URLQueryItem(name: "response_type", value: "code"),
                     URLQueryItem(name: "redirect_uri", value: redirectURI), URLQueryItem(name: "scope", value: scopes.joined(separator: " ")),
                     URLQueryItem(name: "code_challenge", value: Self.challenge(for: verifier)),
                     URLQueryItem(name: "code_challenge_method", value: "S256"), URLQueryItem(name: "state", value: state)]
        items += extraAuthorizeParams.map { URLQueryItem(name: $0.0, value: $0.1) }
        var components = URLComponents(string: authorizeEndpoint)!
        components.queryItems = items
        return Request(url: components.url!, verifier: verifier, state: state)
    }

    /// Callback URL → authorization code; throws a readable error when the user cancels, state mismatches or the server reports an error
    public func code(from callback: URL, request: Request) throws -> String {
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        if let error = value("error") {
            let detail = Self.brief(value("error_description")?.replacingOccurrences(of: "+", with: " ") ?? "").nilIfBlank ?? error
            throw CloudnError(error == "access_denied" ? "Authorization cancelled" : "\(name) sign-in failed: \(detail)")
        }
        guard value("state") == request.state else { throw CloudnError("\(name) sign-in failed: callback verification mismatch, please try again") }
        guard let code = value("code"), !code.isEmpty else { throw CloudnError("\(name) sign-in failed: no authorization code received") }
        return code
    }

    public func exchange(code: String, request: Request, client: HTTPClient = .shared) async throws -> OAuthCredential {
        try await token([("client_id", clientId), ("grant_type", "authorization_code"), ("code", code), ("redirect_uri", redirectURI),
                         ("code_verifier", request.verifier), ("scope", scopes.joined(separator: " "))], previous: nil, client: client)
    }

    public func refresh(_ cred: OAuthCredential, client: HTTPClient = .shared) async throws -> OAuthCredential {
        try await token([("client_id", clientId), ("grant_type", "refresh_token"), ("refresh_token", cred.refreshToken),
                         ("scope", scopes.joined(separator: " "))], previous: cred, client: client)
    }

    private func token(_ fields: [(String, String)], previous: OAuthCredential?, client: HTTPClient) async throws -> OAuthCredential {
        let r = try await client.send(.postForm(tokenEndpoint, fields))
        // Temporary server failure / rate limiting: not an expired login, just retry later
        if r.status == 429 || r.status >= 500 { throw CloudnError("\(name) sign-in service is temporarily unavailable (HTTP \(r.status)); try again later") }
        guard let json = r.json else { throw CloudnError("\(name) sign-in failed (HTTP \(r.status))") }
        let access = json["access_token"].string
        guard r.isSuccess, !access.isEmpty else {
            let code = json["error"].string
            if code == "invalid_grant" { throw CloudnError("\(name) login expired; sign in again on the \"Me\" tab", code: 401) }
            throw CloudnError("\(name) sign-in failed: \(Self.brief(json["error_description"].string).nilIfBlank ?? code.nilIfBlank ?? "HTTP \(r.status)")")
        }
        let lifetime = json["expires_in"].int64 > 0 ? json["expires_in"].int64 : 3600
        return OAuthCredential(refreshToken: json["refresh_token"].string.nilIfBlank ?? previous?.refreshToken ?? "", accessToken: access,
                               expiresAt: Int64(Date().timeIntervalSince1970) + lifetime, name: previous?.name ?? "")
    }

    /// Keep only the first line of the server's error description (Microsoft's includes Trace ID, Correlation ID, timestamp and other diagnostic lines), truncated when too long
    static func brief(_ description: String) -> String {
        var line = description.components(separatedBy: .newlines).first { !$0.trimmed.isEmpty }?.trimmed ?? ""
        if let r = line.range(of: " Trace ID:") { line = String(line[..<r.lowerBound]).trimmed }
        return line.count > 120 ? String(line.prefix(120)) + "…" : line
    }

    static func challenge(for verifier: String) -> String {
        base64URL(Crypto.sha256(Data(verifier.utf8)))
    }

    static func base64URL(_ bytes: [UInt8]) -> String {
        Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func randomString(_ length: Int) -> String {
        let chars = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        var g = SystemRandomNumberGenerator()
        return String((0..<length).map { _ in chars[Int.random(in: 0..<chars.count, using: &g)] })
    }
}

/// OAuth login credentials (JSON stored in the Keychain)
public struct OAuthCredential: Equatable, Sendable {
    public var refreshToken: String
    public var accessToken: String
    /// Access token expiry (Unix seconds)
    public var expiresAt: Int64
    /// Account display name
    public var name: String

    public init(refreshToken: String, accessToken: String, expiresAt: Int64, name: String) {
        self.refreshToken = refreshToken
        self.accessToken = accessToken
        self.expiresAt = expiresAt
        self.name = name
    }

    public static func parse(_ raw: String) -> OAuthCredential? {
        guard let json = JSON(text: raw.trimmed), json.isObject, !json["refresh_token"].string.isEmpty else { return nil }
        return OAuthCredential(refreshToken: json["refresh_token"].string, accessToken: json["access_token"].string,
                               expiresAt: json["expires_at"].int64, name: json["name"].string)
    }

    public var serialized: String {
        String(decoding: JSON.serialize(["refresh_token": refreshToken, "access_token": accessToken, "expires_at": expiresAt, "name": name]),
               as: UTF8.self)
    }

    /// Still valid for at least 5 minutes
    public var isFresh: Bool { !accessToken.isEmpty && expiresAt - 300 > Int64(Date().timeIntervalSince1970) }

    /// Access token of the saved account; nil when not signed in. Renews and writes back when it's about to expire, or when rejected is exactly the one the server just refused (401).
    /// If another request already renewed (the saved token is no longer rejected), use the new one directly; concurrent renewals merge into one
    static func accessToken(_ kind: AccountKind, provider: OAuthProvider, credentials: CredentialStore, client: HTTPClient,
                            rejecting rejected: String? = nil) async throws -> String? {
        guard let raw = await credentials.cookie(for: kind)?.nilIfBlank, let cred = parse(raw) else { return nil }
        if cred.isFresh, cred.accessToken != rejected { return cred.accessToken }
        let renewed = try await CredentialRenewal.shared.renew(kind, raw: raw) {
            let renewed = try await provider.refresh(cred, client: client)
            await credentials.updateCookie(renewed.serialized, replacing: raw, for: kind)
            return renewed.serialized
        }
        return parse(renewed)?.accessToken
    }
}
