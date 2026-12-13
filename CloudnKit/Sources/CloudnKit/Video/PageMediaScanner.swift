// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// Audio/video URLs written directly in a page's source: found in the page from one plain request, without opening a browser and waiting for playback.
/// Recognizes meta tags such as og:video / twitter:player:stream, src of <video> / <audio> / <source>, JSON-LD contentUrl,
/// and full URLs in page scripts ending in extensions like .m3u8 / .mp4 (including `\/` escaped in JSON).
/// Web sniffing scans the source with this when opening a page and lists what it finds first; if nothing is found, it waits for playback as before
public enum PageMediaScanner {
    public struct Scan: Equatable, Sendable {
        /// og:title, falling back to <title> (used as the file name when downloading)
        public let title: String
        public let urls: [String]
    }

    static let maxResults = 20
    static let mediaExtensions = ["m3u8", "mp4", "m4v", "mov", "webm", "mp3", "m4a", "aac", "flac", "ogg", "opus", "wav"]
    static let metaKeys: Set<String> = ["og:video", "og:video:url", "og:video:secure_url", "twitter:player:stream",
                                        "og:audio", "og:audio:url", "og:audio:secure_url"]

    public static func scan(html: String, baseURL: String) -> Scan {
        let text = unescape(html)
        var urls: [String] = []
        func add(_ raw: String) {
            let candidate = decodeEntities(raw).trimmed
            guard urls.count < maxResults, !candidate.isEmpty else { return }
            let url = VideoHTTP.absolutize(base: baseURL, candidate)
            guard url.hasPrefix("http://") || url.hasPrefix("https://"), !urls.contains(url) else { return }
            urls.append(url)
        }
        let tags = Rx(#"<(meta|video|audio|source)\b[^>]*>"#, ignoreCase: true).allMatches(in: text)
        // Meta tags: og:video may also be a player page (e.g. an embed), so only take ones with audio/video extensions
        for tag in tags where tag[1].lowercased() == "meta" {
            let key = (attribute("property", in: tag[0]) ?? attribute("name", in: tag[0]) ?? "").lowercased()
            if metaKeys.contains(key), let content = attribute("content", in: tag[0]), hasMediaExtension(content) { add(content) }
        }
        // Media tags: src itself is audio/video; <source> inside <picture> is an image, excluded by type
        for tag in tags where tag[1].lowercased() != "meta" {
            if (attribute("type", in: tag[0]) ?? "").lowercased().hasPrefix("image/") { continue }
            if let src = attribute("src", in: tag[0]) { add(src) }
        }
        for match in Rx(#""contentUrl"\s*:\s*"([^"]+)""#).allMatches(in: text) where hasMediaExtension(match[1]) {
            add(match[1])
        }
        let ext = mediaExtensions.joined(separator: "|")
        let bare = Rx(#"https?://[^\s"'<>()\\]+?\.(?:"# + ext + #")(?:\?[^\s"'<>()\\]*)?(?![A-Za-z0-9._-])"#, ignoreCase: true)
        for match in bare.allMatches(in: text) { add(match[0]) }
        return Scan(title: title(in: text), urls: urls)
    }

    static func title(in html: String) -> String {
        for tag in Rx(#"<meta\b[^>]*>"#, ignoreCase: true).allMatches(in: html).map({ $0[0] }) {
            let key = (attribute("property", in: tag) ?? attribute("name", in: tag) ?? "").lowercased()
            if key == "og:title", let content = attribute("content", in: tag)?.trimmed, !content.isEmpty { return decodeEntities(content) }
        }
        let raw = Rx(#"<title[^>]*>(.*?)</title>"#, ignoreCase: true, dotAll: true).first(in: html) ?? ""
        return decodeEntities(raw).trimmed
    }

    /// URL path ends with an audio/video extension (query string ignored)
    static func hasMediaExtension(_ url: String) -> Bool {
        let path = (URL(string: url)?.path ?? url.substringBefore("?")).lowercased()
        return mediaExtensions.contains { path.hasSuffix("." + $0) }
    }

    /// Value of an attribute in a tag: double-quoted, single-quoted or unquoted
    static func attribute(_ name: String, in tag: String) -> String? {
        guard let groups = Rx(#"\s"# + Rx.escape(name) + #"\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))"#, ignoreCase: true)
            .firstMatch(in: tag) else { return nil }
        return groups.dropFirst().first { !$0.isEmpty } ?? ""
    }

    /// Escaped slashes and & in scripts / JSON
    static func unescape(_ text: String) -> String {
        text.replacingOccurrences(of: #"\/"#, with: "/")
            .replacingOccurrences(of: #"\u002F"#, with: "/")
            .replacingOccurrences(of: #"\u002f"#, with: "/")
            .replacingOccurrences(of: #"\u0026"#, with: "&")
    }

    static func decodeEntities(_ text: String) -> String {
        text.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
    }
}
