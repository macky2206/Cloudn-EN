// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on ParseHub's (MIT, z-mio/ParseHub) coolapk parser.
import Foundation

/// Coolapk posts / articles: scrape the website's HTML directly.
/// - Articles (with .message-title): img.message-image inside the body .feed-article-message;
/// - Regular posts: .feed-message text + every img in .message-image-group.
/// The shareKey / s parameter in share links must be kept, or the website often returns no content; the website doesn't load Live Photos.
struct CoolapkParser: VideoParser {
    let platform = VideoPlatform.coolapk

    static let imageAccept = "text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,image/apng,*/*;q=0.8,application/signed-exchange;v=b3;q=0.7"

    private var mediaHeaders: [String: String] { ["User-Agent": VideoHTTP.uaChrome, "Accept": Self.imageAccept] }

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        let pageURL = Self.pageURL(link)
        let html = try await VideoHTTP.getText(pageURL, headers: ["User-Agent": VideoHTTP.uaChrome], what: "Coolapk post")
        guard let page = Self.extract(html) else {
            let hasKey = Self.keptQuery(link.url) != nil
            throw VideoParseError(.unsupported, hasKey ? "Failed to get Coolapk content (the post may have been deleted or be visible only when signed in)" : "Failed to get Coolapk content; keep the shareKey or s parameter when sharing")
        }
        let titleSeed = page.title.isEmpty ? String(page.text.prefix(40)) : page.title
        let base = FileNames.base(titleSeed, fallback: "coolapk_\(link.id)")
        var medias: [VideoMedia] = []
        for (i, url) in page.images.enumerated() {
            medias.append(VideoMedia(url: url, kind: .image, fileName: "\(base)_\(i + 1).\(DomesticHTML.imageExtension(url))",
                                     headers: mediaHeaders, quality: "Original"))
        }
        guard !medias.isEmpty else { throw VideoParseError(.unsupported, "This content has no downloadable images or videos") }
        return VideoParseResult(platform: platform, title: titleSeed, cover: page.images.first ?? "", text: page.text,
                                url: pageURL, medias: medias)
    }

    // MARK: Pure logic

    /// Normalize to www.coolapk.com, keeping only the shareKey / s parameter
    static func pageURL(_ link: DetectedVideoLink) -> String {
        let path = link.kind == "picture" ? "picture" : "feed"
        let base = "https://www.coolapk.com/\(path)/\(link.id)"
        guard let query = keptQuery(link.url) else { return base }
        return base + "?" + query
    }

    static func keptQuery(_ url: String) -> String? {
        // Extract with regex: links in share messages are often followed directly by Chinese text, which makes URLComponents fail to parse the whole thing
        let pairs = Rx(#"[?&](shareKey|s)=([A-Za-z0-9_\-]+)"#).allMatches(in: url).map { "\($0[1])=\($0[2])" }
        return pairs.isEmpty ? nil : pairs.joined(separator: "&")
    }

    struct Page: Equatable {
        let title: String
        let text: String
        let images: [String]
    }

    static func extract(_ html: String) -> Page? {
        if let titleHTML = DomesticHTML.element(class: "message-title", in: html) {
            let title = DomesticHTML.text(titleHTML)
            if !title.isEmpty {
                guard let content = DomesticHTML.element(class: "feed-article-message", in: html) else { return nil }
                let images = DomesticHTML.openTags("img", in: content)
                    .filter { Self.hasClass($0, "message-image") }
                    .compactMap { DomesticHTML.attribute("src", in: $0) }
                return Page(title: title, text: DomesticHTML.text(content), images: normalize(images))
            }
        }
        if let feed = DomesticHTML.element(class: "feed-message", in: html) {
            let text = DomesticHTML.text(feed)
            if !text.isEmpty {
                var images: [String] = []
                if let group = DomesticHTML.element(class: "message-image-group", in: html) {
                    images = DomesticHTML.openTags("img", in: group).compactMap { DomesticHTML.attribute("src", in: $0) }
                }
                return Page(title: "", text: text, images: normalize(images))
            }
        }
        return nil
    }

    static func hasClass(_ tag: String, _ cls: String) -> Bool {
        guard let value = DomesticHTML.attribute("class", in: tag) else { return false }
        return value.split(separator: " ").contains { $0 == cls }
    }

    /// Add https, strip thumbnail suffixes (`xxx.jpg.s.jpg` / `.m.jpg` / `.xs.jpg`) to get the original, dedupe
    static func normalize(_ srcs: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for src in srcs where !src.isEmpty {
            let url = originalImage(DomesticHTML.absolute(src))
            if seen.insert(url).inserted { result.append(url) }
        }
        return result
    }

    static func originalImage(_ url: String) -> String {
        guard let m = Rx(#"^(.*\.(?:jpe?g|png|gif|webp))\.(?:xs|s|m)\.jpg$"#, ignoreCase: true).firstMatch(in: url) else { return url }
        return m[1]
    }
}
