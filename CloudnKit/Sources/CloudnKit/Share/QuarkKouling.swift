// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on YunX's (AGPL-3.0) StarSeaApi / StarSeaConstants.
import Foundation

/// Quark / UC Chinese passcodes (like 「绝对有效 咐置松君杂货铺叩苓」) → share link.
///
/// Quark / UC passcodes are issued by the official service and only the Quark / UC apps can decode them; there's no public API and they can't be decoded locally.
/// Here we ask the third-party "StarSea" passcode service once for the share ID (pwdId), then build `pan.quark.cn/s/<pwdId>` /
/// `drive.uc.cn/s/<pwdId>`; after that, the access code, login state, listing and link fetching all use the existing local Quark / UC flow.
///
/// ★ Only `step=parse` is used: only the pwdId is fetched; no stoken is requested and no account credentials are sent.
/// ★ Privacy: the passcode text is sent to a third party (not Quark / UC's own servers), so the caller must get the user's consent first;
///   the passcode content is also deliberately not logged here.
///
/// Indistinguishable from Xunlei passcodes by text (both are strings of Chinese), so the suggested order is:
/// text with a Quark / UC marker (`mentionsQuarkOrUC`) asks here directly;
/// otherwise anything that can be treated as a Xunlei passcode (`XunleiKouling.looksLikeKouling`) asks Xunlei first (the platform's own API, no authorization),
/// and if Xunlei has no matching share, or it has spaces and punctuation unlike a Xunlei passcode, ask here with the user's consent.
public enum QuarkKouling {
    /// Third-party service name, for the UI's consent prompt
    public static let serviceName = "StarSea"
    static let resolveURL = "https://starsea-api.qwq.pics/api/resolve"
    /// The server rate limits by IP (60 / minute); the repo is open source and the key is public anyway; update here when the server rotates it
    static let apiKey = "8bfbe163c670ae500aca5f3b2f060ecc8463e1eb1691ba8d"
    /// Passcodes are short; anything longer is most likely a whole paragraph and shouldn't be sent to a third party
    static let maxLength = 120
    /// Fail fast: the UI may still fall back to asking Xunlei
    static let timeout: TimeInterval = 15
    /// Strip the outer pair when the whole text is wrapped in paired symbols
    static let wrappers: [(Character, Character)] = [("「", "」"), ("『", "』"), ("【", "】"), ("“", "”"), ("\"", "\""), ("《", "》")]
    /// Common markers in Quark / UC passcodes: app names in the prompt text, passcode codes like `/~xxxx~:/`
    static let markerRx = Rx(#"夸克|UC\s*(?:浏览器|网盘|APP)|/~[A-Za-z0-9]+~:/"#, ignoreCase: true)
    /// pwdId only accepts letters and digits: the server's response is external data and must be validated before building the link (also ensures ShareLinkParser recognizes it)
    static let pwdIdRx = Rx(#"^[A-Za-z0-9]{4,64}$"#)

    /// When the text looks like a Quark / UC passcode, returns it with surrounding whitespace and outer brackets removed, otherwise nil.
    ///
    /// Criteria: non-empty, at most `maxLength`, contains no link itself (a link means local detection missed it, so asking won't help),
    /// and has at least one Chinese character or a Quark / UC marker (casual pure alphanumeric input shouldn't be sent to a third party).
    /// Prompt text in the passcode like "打开夸克APP…" is **not removed**: the server relies on these marker words to tell Quark from UC.
    /// The caller must first confirm `DetectedInput.detect` found no link.
    public static func extract(_ text: String) -> String? {
        var t = text.trimmed
        for (open, close) in wrappers where t.count >= 2 && t.first == open && t.last == close {
            let inner = String(t.dropFirst().dropLast())
            // Only strip the outer pair if it really wraps the whole thing (the same bracket type doesn't appear inside)
            if !inner.contains(open) && !inner.contains(close) { t = inner.trimmed }
            break
        }
        guard !t.isEmpty, t.count <= maxLength else { return nil }
        let lower = t.lowercased()
        guard !lower.contains("http://"), !lower.contains("https://") else { return nil }
        let hasHan = t.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
        guard hasHan || mentionsQuarkOrUC(t) else { return nil }
        return t
    }

    /// The text has a Quark / UC marker (app name or `/~xxxx~:/` passcode code): can skip Xunlei and ask here directly
    public static func mentionsQuarkOrUC(_ text: String) -> Bool {
        markerRx.first(in: text, group: 0) != nil
    }

    /// Platform marker + share ID → share link (unknown platforms fall back to Quark)
    public static func shareURL(platform: String, pwdId: String) -> String {
        platform.lowercased() == "uc" ? "https://drive.uc.cn/s/\(pwdId)" : "https://pan.quark.cn/s/\(pwdId)"
    }

    /// Parse request: `platform=auto` lets the server decide Quark or UC by machine code / marker words
    static func request(for kouling: String) -> HTTPRequest {
        let body = OrderedJSON.object([("clipboard", .string(kouling)), ("platform", .string("auto")), ("step", .string("parse"))])
        return HTTPRequest(url: resolveURL, method: "POST", headers: [
            ("X-API-Key", apiKey), ("Accept", "application/json"), ("Content-Type", "application/json")
        ], body: Data(body.text.utf8), timeout: timeout)
    }

    /// Parse response → share link. Business failure is separate from the HTTP status: non-2xx may also carry a readable reason, so check the body first
    static func shareURL(status: Int, body: Data) throws -> String {
        let json = JSON(data: body) ?? JSON(nil)
        guard json["success"].bool else {
            throw CloudnError(failureMessage(status: status, server: json["msg"].string))
        }
        let data = json["data"]
        guard data.isObject else { throw CloudnError("Passcode lookup failed: response is missing data") }
        let pwdId = data["pwdId"].string.trimmed
        guard !pwdId.isEmpty else { throw CloudnError("Passcode lookup failed: no share ID returned") }
        guard pwdIdRx.first(in: pwdId, group: 0) != nil else { throw CloudnError("Passcode lookup failed: invalid share ID format") }
        return shareURL(platform: data["platform"].string, pwdId: pwdId)
    }

    static func failureMessage(status: Int, server: String) -> String {
        if !server.trimmed.isEmpty { return server.trimmed }
        switch status {
        case 400: return "The passcode is empty or malformed"
        case 401, 403: return "Passcode service authentication failed; update the app"
        case 404: return "The passcode service is temporarily unavailable"
        case 413: return "The passcode is too long"
        case 429: return "The passcode service is busy; try again later"
        case 200..<300: return "Couldn't recognize this passcode"
        default: return "Passcode lookup failed (HTTP \(status))"
        }
    }

    /// Passcode → share link (Quark `pan.quark.cn` / UC `drive.uc.cn`, without the access code, which is still entered on the share page).
    /// Throws `CloudnError` on failure, with a message ready to display. **Sends the passcode text to a third party; get the user's consent before calling.**
    public static func resolve(_ kouling: String, client: HTTPClient = .shared) async throws -> String {
        guard let text = extract(kouling) else { throw CloudnError("Doesn't look like a Quark / UC passcode") }
        let r = try await client.send(request(for: text))
        return try shareURL(status: r.status, body: r.body)
    }
}
