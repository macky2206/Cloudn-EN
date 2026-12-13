import Foundation

/// What the in-app browser's address bar typed means: a URL to open, or words to search for
public enum BrowserAddress {
    public static let home = "https://duckduckgo.com/"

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
        return components.url
    }
}
