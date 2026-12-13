// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on parse-video's (MIT, wujunwei928/parse-video) lishipin and yt-dlp's (Unlicense) pearvideo parsers.
import Foundation

/// Pear Video:
/// - if the post page (www.pearvideo.com/video_{id}) directly contains variables like `srcUrl="..."`, use the highest one;
/// - otherwise request `videoStatus.jsp?contId={id}` (must carry the post page Referer); replacing systemTime in the returned srcUrl with `cont-{id}` gives the real URL.
struct LishipinParser: VideoParser {
    let platform = VideoPlatform.lishipin

    private static let order = ["ldflv", "ld", "sdflv", "sd", "hdflv", "hd", "src"]

    private var headers: [String: String] { ["User-Agent": VideoHTTP.uaChrome, "Referer": "https://www.pearvideo.com/"] }

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        let id = link.id
        guard !id.isEmpty else { throw VideoParseError(.unsupported, "Unrecognized Pear Video link") }
        let pageURL = "https://www.pearvideo.com/video_\(id)"
        let html = (try? await VideoHTTP.getText(pageURL, headers: headers, what: "Pear Video post page")) ?? ""

        var variants = Self.pageVariants(html)
        var videoURL = variants.first?.url ?? ""
        if videoURL.isEmpty {
            let api = "https://www.pearvideo.com/videoStatus.jsp?contId=\(id)&mrd=\(Double.random(in: 0..<1))"
            let apiHeaders = ["User-Agent": VideoHTTP.uaChrome, "Referer": "https://www.pearvideo.com/detail_\(id)"]
            let payload = try await VideoHTTP.getJSON(api, headers: apiHeaders, what: "Pear Video")
            videoURL = Self.statusVideoURL(payload, id: id) ?? ""
            if videoURL.isEmpty {
                let msg = payload["resultMsg"].string
                throw VideoParseError(.notFound, "Pear Video returned no playback URL\(msg.isEmpty ? " (the post may have been taken down)" : ": \(msg)")")
            }
            variants = [DomesticVariant(url: videoURL, label: "")]
        }
        let title = Self.title(html)
        let base = FileNames.base(title, fallback: "pearvideo_\(id)")
        return VideoParseResult(platform: platform, title: title.isEmpty ? "Pear Video \(id)" : title, cover: Self.cover(html),
                                text: Self.summary(html), url: pageURL,
                                medias: DomesticVariant.medias(variants, base: base, headers: headers))
    }

    // MARK: Pure logic

    /// Direct links in the page of the form `xxUrl="//..."`, taking the highest by quality order
    static func pageVideoURL(_ html: String) -> String? {
        let rx = Rx(#"([a-zA-Z]+)Url\s*=\s*(["'])((?:https?:)?//.+?)\2"#)
        var best: (rank: Int, url: String)?
        for m in rx.allMatches(in: html) {
            guard let rank = order.firstIndex(of: m[1]) else { continue }
            if let b = best, b.rank >= rank { continue }
            best = (rank: rank, url: DomesticHTML.absolute(m[3]))
        }
        return best?.url
    }

    static let qualityNames = ["src": "Original", "hd": "HD", "sd": "SD", "ld": "LD",
                               "hdflv": "HD FLV", "sdflv": "SD FLV", "ldflv": "LD FLV"]

    /// Qualities in the page: the default matches pageVideoURL (the highest); the rest are other mp4 qualities in the page (flv not listed)
    static func pageVariants(_ html: String) -> [DomesticVariant] {
        guard let best = pageVideoURL(html) else { return [] }
        let rx = Rx(#"([a-zA-Z]+)Url\s*=\s*(["'])((?:https?:)?//.+?)\2"#)
        var found: [(rank: Int, variant: DomesticVariant)] = []
        var seenKeys = Set<String>()
        var bestLabel = ""
        for m in rx.allMatches(in: html) {
            guard let rank = order.firstIndex(of: m[1]), seenKeys.insert(m[1]).inserted else { continue }
            let url = DomesticHTML.absolute(m[3])
            let label = qualityNames[m[1]] ?? m[1]
            if url == best && bestLabel.isEmpty { bestLabel = label }
            if m[1].hasSuffix("flv") || url.substringBefore("?").lowercased().hasSuffix(".flv") { continue }
            found.append((rank: rank, variant: DomesticVariant(url: url, label: label)))
        }
        let rest = found.sorted { $0.rank > $1.rank }.map { $0.variant }
        let list = DomesticVariant.normalized([DomesticVariant(url: best, label: bestLabel)] + rest)
        return list.count > 1 ? list : [DomesticVariant(url: best, label: "")]
    }

    /// videoStatus.jsp: replace the systemTime segment in srcUrl with cont-{id}
    static func statusVideoURL(_ payload: JSON, id: String) -> String? {
        let videos = payload["videoInfo"]["videos"]
        let src = videos["srcUrl"].string
        if !src.isEmpty {
            let time = payload["systemTime"].string
            return time.isEmpty ? src : src.replacingOccurrences(of: time, with: "cont-\(id)")
        }
        for key in ["hdUrl", "hdflvUrl", "sdUrl", "sdflvUrl", "ldUrl", "ldflvUrl"] {
            let u = videos[key].string
            if !u.isEmpty { return u }
        }
        return nil
    }

    static func title(_ html: String) -> String {
        let rx1 = Rx(#"<h1[^>]+\bclass=(["'])video-tt\1[^>]*>([^<]+)"#, ignoreCase: true)
        if let t = rx1.first(in: html, group: 2), !t.trimmed.isEmpty { return DomesticHTML.unescape(t.trimmed) }
        let rx2 = Rx(#"<[^>]+\bdata-title=(["'])((?:(?!\1).)+)\1"#, ignoreCase: true)
        if let t = rx2.first(in: html, group: 2) { return DomesticHTML.unescape(t.trimmed) }
        return ""
    }

    static func summary(_ html: String) -> String {
        let rx = Rx(#"<div[^>]+\bclass=(["'])summary\1[^>]*>([^<]+)"#, ignoreCase: true)
        guard let t = rx.first(in: html, group: 2) else { return "" }
        return DomesticHTML.unescape(t.trimmed)
    }

    static func cover(_ html: String) -> String {
        let rx = Rx(#"<div[^>]+\bclass=(["'])img\1[^>]*\bstyle=["'][^"']*url\(([^)]+)\)"#, ignoreCase: true)
        guard let u = rx.first(in: html, group: 2) else { return "" }
        return DomesticHTML.absolute(u.trimmingCharacters(in: CharacterSet(charactersIn: "\"' ")))
    }
}
