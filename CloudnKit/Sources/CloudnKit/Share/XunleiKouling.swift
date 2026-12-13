// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on YunX's (AGPL-3.0) XunleiKouling / XunleiApi.parseKouling.
import Foundation

/// Xunlei Chinese text passcode (e.g. "张三丰资源") → share link with access code.
///
/// A passcode is a packaged "share link + access code": request Xunlei search's redirect API with the passcode as the keyword;
/// when `ext.kouling_type == "share_page"`, `location` is the share page URL with pwd (plaintext);
/// when the passcode has no matching resource, only a search page URL is returned. No login needed.
public enum XunleiKouling {
    static let jumpAPI = "https://api-shoulei-ssl.xunlei.com/xlppc.searcher.api/jump"
    /// Needs a UA with the Xunlei client identifier; an ordinary browser UA is sent to the search page instead of the share page
    static let userAgent = "Mozilla/5.0 (Windows NT 10.0; WOW64) AppleWebKit/537.36 (KHTML, like Gecko) " +
        "Chrome/108.0.5359.215 Safari/537.36 TBC/1.3.3.999 Thunder/12.4.4.3740"
    static let origin = "https://sl-m-ssl.xunlei.com"
    static let maxLength = 64
    /// Decorative symbols commonly around passcodes
    static let decorations = Set("「」『』【】《》〈〉“”‘’\"'`()（）[]{}<>.,，。;；:：!！?？、| \t\n\r")
    static let shareRx = Rx(#"pan\.xunlei\.com/s/([A-Za-z0-9_-]+)"#, ignoreCase: true)
    static let pwdRx = Rx(#"[?&]pwd=([A-Za-z0-9]+)"#)

    /// Strip surrounding whitespace and decorative symbols
    public static func normalize(_ text: String) -> String {
        var s = Substring(text)
        while let c = s.first, decorations.contains(c) { s.removeFirst() }
        while let c = s.last, decorations.contains(c) { s.removeLast() }
        return String(s)
    }

    /// Whether it's worth resolving as a passcode: non-empty, not too long, only letters / digits with at least one Chinese character.
    /// Ones with spaces or punctuation are most likely whole messages, and pure English / digits aren't Chinese passcodes. The caller must first confirm it isn't a link.
    public static func looksLikeKouling(_ text: String) -> Bool {
        let t = normalize(text)
        guard !t.isEmpty, t.count <= maxLength, t.allSatisfy({ $0.isLetter || $0.isNumber }) else { return false }
        return t.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
    }

    /// Percent-encode the passcode as UTF-8 (keeping only ASCII alphanumerics; CharacterSet.alphanumerics treats Chinese characters as valid)
    static func jumpURL(_ keyword: String) -> String {
        let ascii = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let wd = keyword.addingPercentEncoding(withAllowedCharacters: ascii) ?? keyword
        return "\(jumpAPI)?noredirect=1&t=20&wd=\(wd)&tn=15007414_5_dg&src=lm&ls=sm3016480&lm_extend=ctype:31"
    }

    /// Take a clean share link from location, dropping channel parameters; nil if it isn't a Xunlei share page
    public static func shareURL(fromLocation location: String) -> String? {
        guard let id = shareRx.first(in: location), !id.isEmpty else { return nil }
        if let pwd = pwdRx.first(in: location), !pwd.isEmpty { return "https://pan.xunlei.com/s/\(id)?pwd=\(pwd)" }
        return "https://pan.xunlei.com/s/\(id)"
    }

    /// Passcode → share link
    public static func resolve(_ text: String, client: HTTPClient = .shared) async throws -> String {
        let keyword = normalize(text)
        let r = try await client.send(.get(jumpURL(keyword), headers: [
            ("User-Agent", userAgent), ("Accept", "*/*"), ("Origin", origin), ("Referer", origin + "/"), ("Accept-Language", "zh-CN")
        ]))
        guard r.isSuccess else { throw CloudnError("Failed to resolve passcode (HTTP \(r.status))") }
        guard let json = r.json, json.isObject else { throw CloudnError("Failed to resolve passcode: unexpected response format") }
        guard json["ext"]["kouling_type"].string == "share_page", let url = shareURL(fromLocation: json["location"].string) else {
            throw CloudnError("No Xunlei share matches the passcode \"\(keyword)\"")
        }
        return url
    }
}
