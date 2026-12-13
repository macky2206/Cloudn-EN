// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on parse-video's (MIT, wujunwei928/parse-video) haokan parser.
import Foundation

/// Haokan Video: `haokan.baidu.com/v?_format=json&vid={vid}` returns the post JSON directly (data.apiData.curVideoMeta).
/// clarityUrl lists each quality; take the one with the highest rank, falling back to playurl.
struct HaokanParser: VideoParser {
    let platform = VideoPlatform.haokan

    private var headers: [String: String] { ["User-Agent": VideoHTTP.uaIPhone, "Referer": "https://haokan.baidu.com/"] }

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        let vid = link.id
        guard !vid.isEmpty else { throw VideoParseError(.unsupported, "Unrecognized Haokan Video link") }
        let payload = try await VideoHTTP.getJSON("https://haokan.baidu.com/v?_format=json&vid=\(vid)", headers: headers, what: "Haokan Video")
        if payload["errno"].int != 0 {
            let message = payload["error"].string
            throw VideoParseError(.notFound, "Haokan Video returned an error: \(message.isEmpty ? "unknown error" : message)")
        }
        let meta = payload["data"]["apiData"]["curVideoMeta"]
        let variants = meta.isObject ? Self.variants(meta) : []
        guard !variants.isEmpty else {
            throw VideoParseError(.notFound, "Haokan Video returned no playback URL for this post (it may have been deleted)")
        }
        let title = meta["title"].string
        let base = FileNames.base(title, fallback: "haokan_\(vid)")
        let mth = meta["mth"]
        return VideoParseResult(platform: platform, title: title, author: mth["author_name"].string, avatar: mth["author_photo"].string,
                                cover: meta["poster"].string, url: "https://haokan.baidu.com/v?vid=\(vid)",
                                medias: DomesticVariant.medias(variants, base: base, headers: headers))
    }

    // MARK: Pure logic

    /// Each quality: the default matches bestPlay; the rest are other qualities in clarityUrl (rank high to low)
    static func variants(_ meta: JSON) -> [DomesticVariant] {
        guard let best = bestPlay(meta) else { return [] }
        let rest = meta["clarityUrl"].array.enumerated()
            .filter { !$0.element["url"].string.isEmpty }
            .sorted { a, b in
                let ra = a.element["rank"].int
                let rb = b.element["rank"].int
                return ra != rb ? ra > rb : a.offset > b.offset
            }
            .map { DomesticVariant(url: $0.element["url"].string, label: $0.element["title"].string.nilIfBlank ?? $0.element["key"].string) }
        return DomesticVariant.normalized([DomesticVariant(url: best.url, label: best.quality)] + rest)
    }

    /// Take the clarityUrl entry with the highest rank (the later one on ties), otherwise use playurl
    static func bestPlay(_ meta: JSON) -> (url: String, quality: String)? {
        var best: JSON?
        for c in meta["clarityUrl"].array where !c["url"].string.isEmpty {
            if let b = best, c["rank"].int < b["rank"].int { continue }
            best = c
        }
        if let b = best {
            let quality = b["title"].string.nilIfBlank ?? b["key"].string
            return (url: b["url"].string, quality: quality)
        }
        let play = meta["playurl"].string
        if play.isEmpty { return nil }
        return (url: play, quality: "")
    }
}
