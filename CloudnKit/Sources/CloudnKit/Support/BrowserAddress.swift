import Foundation

/// What the in-app browser's address bar typed means: a URL to open, or words to search for
public enum BrowserAddress {
    public static let home = "https://duckduckgo.com/"

    /// Only a complete web address can be opened directly from a saved bookmark.
    /// Share messages can include access codes and must never become a search.
    public static func webURL(_ text: String) -> URL? {
        guard !text.contains(where: { $0.isWhitespace }),
              let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    /// "https://x.com/a" and "x.com/a" open the site; anything else (spaces, no dot, "localhost") becomes a DuckDuckGo search
    public static func url(for input: String) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let lower = text.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            if let url = URL(string: text), url.host != nil { return url }
        } else if !text.contains(" "), let host = text.split(separator: "/").first, host.contains("."),
                  !host.hasPrefix("."), !host.hasSuffix("."), let url = URL(string: "https://" + text), url.host != nil {
            return url
        }
        var components = URLComponents(string: home)!
        components.queryItems = [URLQueryItem(name: "q", value: text)]
        // Search forms interpret a literal plus as a space (for example, "C++").
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url
    }
}
