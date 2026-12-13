// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// Optional login for international platforms (X, Instagram, Threads, TikTok, Reddit, Facebook): login pages, cookie domains and login-state criteria.
/// Web login happens in an in-app WKWebView; cookies from these domains are read and handed to AccountValidator for verification.
/// Login isn't required: without an account parsers use guest mode as usual; with one, it's used to parse restricted content and avoid guest limits.
public enum OverseasAccount {
    public static let kinds: [AccountKind] = [.twitter, .instagram, .threads, .tiktok, .reddit, .facebook]

    /// Login pages: all use the mobile website (with a mobile UA), which lays out properly in WKWebView without jumping when the keyboard appears
    public static func loginURL(_ kind: AccountKind) -> String? {
        switch kind {
        case .twitter: return "https://x.com/i/flow/login"
        case .instagram: return "https://www.instagram.com/accounts/login/"
        case .threads: return "https://www.threads.com/login"
        case .tiktok: return "https://www.tiktok.com/login"
        case .reddit: return "https://www.reddit.com/login/"
        case .facebook: return "https://m.facebook.com/login/"
        default: return nil
        }
    }

    /// Domains to read cookies from (including subdomains), earlier ones first
    public static func cookieDomains(_ kind: AccountKind) -> [String] {
        switch kind {
        case .twitter: return ["x.com", "twitter.com"]
        case .instagram: return ["instagram.com"]
        case .threads: return ["threads.com", "threads.net"]
        case .tiktok: return ["tiktok.com"]
        case .reddit: return ["reddit.com"]
        case .facebook: return ["facebook.com"]
        default: return []
        }
    }

    /// Key cookies that only appear after login (guests don't have them)
    public static func keyCookies(_ kind: AccountKind) -> [String] {
        switch kind {
        case .twitter: return ["auth_token", "ct0"]
        case .instagram, .threads: return ["sessionid", "ds_user_id"]
        case .tiktok: return ["sessionid"]
        // After login on new Reddit, reddit_session is a JWT; guests also have token_v2, so it can't be the criterion
        case .reddit: return ["reddit_session"]
        case .facebook: return ["c_user", "xs"]
        default: return []
        }
    }

    /// Web login complete criterion: all key cookies have non-empty values; for Instagram / Threads, sessionid containing a numeric user ID is enough
    public static func looksLoggedIn(_ kind: AccountKind, cookie: String) -> Bool {
        if kind == .instagram || kind == .threads {
            let sid = CookieUtil.value(of: "sessionid", in: cookie) ?? ""
            guard !sid.isEmpty, sid != "\"\"" else { return false }
            return igUserID(cookie: cookie) != nil
        }
        let keys = keyCookies(kind)
        guard !keys.isEmpty else { return false }
        for key in keys {
            let value = CookieUtil.value(of: key, in: cookie) ?? ""
            if value.isEmpty || value == "\"\"" { return false }
        }
        // Facebook's c_user is the numeric user ID; it's cleared or rewritten after logout
        if kind == .facebook {
            let uid = CookieUtil.value(of: "c_user", in: cookie) ?? ""
            return uid.allSatisfy(\.isNumber)
        }
        return true
    }

    /// Format hint for manually pasted cookies
    public static func manualHint(_ kind: AccountKind) -> String {
        let keys = keyCookies(kind)
        guard !keys.isEmpty else { return "" }
        return "Must include " + keys.joined(separator: " and ")
    }

    // MARK: User ID (for fallback names when the API is unavailable: including the ID tail so multiple accounts don't share a name and overwrite each other)

    /// X's twid: `u%3D123`, `"u=123"` → 123
    static func xUserID(cookie: String) -> String? {
        guard let raw = CookieUtil.value(of: "twid", in: cookie) else { return nil }
        var v = raw.removingPercentEncoding ?? raw
        v = v.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        if v.hasPrefix("u=") { v = String(v.dropFirst(2)) }
        guard !v.isEmpty, v.allSatisfy(\.isNumber) else { return nil }
        return v
    }

    /// Instagram / Threads user ID: prefer ds_user_id, falling back to extracting it from the sessionid prefix (`<numeric ID>%3A<token>`)
    static func igUserID(cookie: String) -> String? {
        if let raw = CookieUtil.value(of: "ds_user_id", in: cookie) {
            let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            if !trimmed.isEmpty, trimmed.allSatisfy(\.isNumber) { return trimmed }
        }
        guard let sid = CookieUtil.value(of: "sessionid", in: cookie) else { return nil }
        let decoded = (sid.removingPercentEncoding ?? sid).trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
        guard let prefix = decoded.split(separator: ":", maxSplits: 1).first,
              !prefix.isEmpty, prefix.allSatisfy(\.isNumber) else { return nil }
        return String(prefix)
    }

    static func userID(_ kind: AccountKind, cookie: String) -> String? {
        let raw: String?
        switch kind {
        case .twitter: return xUserID(cookie: cookie)
        case .instagram, .threads: return igUserID(cookie: cookie)
        case .facebook: raw = CookieUtil.value(of: "c_user", in: cookie)
        default: raw = nil
        }
        guard let id = raw, !id.isEmpty, id.allSatisfy(\.isNumber) else { return nil }
        return id
    }

    /// Display name when the API is temporarily unavailable (network, risk control, rate limiting) but the key cookies are all present
    public static func fallbackName(_ kind: AccountKind, cookie: String) -> String {
        let base = "\(kind.displayName) user"
        guard let id = userID(kind, cookie: cookie), id.count >= 4 else { return base }
        return "\(base) · \(id.suffix(4))"
    }

    /// Conclusion of one login-state probe
    enum Probe: Equatable {
        /// Signed in, with display name
        case valid(String)
        /// The platform explicitly says not signed in / session expired
        case invalid
        /// Uncertain (rate limiting, risk control, redesign): treated as signed in when the key cookies are all present
        case unknown
    }

    /// Probe conclusion → AccountValidator's return value: nil only when the platform explicitly says not signed in
    static func conclude(_ probe: Probe, kind: AccountKind, cookie: String) -> String? {
        switch probe {
        case .valid(let name): return name.isEmpty ? fallbackName(kind, cookie: cookie) : name
        case .invalid: return nil
        case .unknown: return fallbackName(kind, cookie: cookie)
        }
    }

    /// Send the probe request: a network failure counts as "uncertain" (the login page just opened, so it's most likely a local proxy / network issue)
    static func probe(_ kind: AccountKind, cookie: String, _ request: HTTPRequest,
                      interpret: (HTTPResponse) -> Probe) async -> String? {
        guard looksLoggedIn(kind, cookie: cookie) else { return nil }
        guard let r = try? await HTTPClient.shared.send(request) else {
            return conclude(.unknown, kind: kind, cookie: cookie)
        }
        return conclude(interpret(r), kind: kind, cookie: cookie)
    }
}
