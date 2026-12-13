// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on ParseHub's (MIT, z-mio/ParseHub) douban parser.
import Foundation

/// Douban group topics: the mobile internal API `m.douban.com/rexxar/api/v2/group/topic/{id}` (UA required, otherwise 418).
/// Video from video_info.video_url; images from photos[].image.large (falling back to normal), animated images take the equivalent mp4.
/// The image host has hotlink protection: downloads must carry Referer `https://www.douban.com/`.
/// Short share links douc.cc / doubanapp/dispatch are expanded inside the parser (kind = "share").
struct DoubanParser: VideoParser {
    let platform = VideoPlatform.douban

    static let apiUA = VideoHTTP.uaIPhone
    static let imageReferer = "https://www.douban.com/"

    private var mediaHeaders: [String: String] { ["User-Agent": VideoHTTP.uaChrome, "Referer": Self.imageReferer] }

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        var id = link.id
        if link.kind == "share" {
            // douc.cc short code: rebuild from the captured code (links in share messages are often followed directly by Chinese text)
            let start = (link.url.contains("douc.cc") && !link.id.isEmpty) ? "https://douc.cc/\(link.id)" : link.url
            id = try await resolveShare(start)
        }

        var headers: [(String, String)] = [("User-Agent", Self.apiUA), ("Referer", "https://m.douban.com/")]
        if !cookie.isEmpty { headers.append(("Cookie", cookie)) }
        let r = try await VideoHTTP.send(.get("https://m.douban.com/rexxar/api/v2/group/topic/\(id)", headers: headers))
        guard r.status == 200 else { throw Self.apiError(status: r.status, body: r.json) }
        guard let data = r.json, data.isObject else { throw VideoParseError(.unknown, "The Douban topic didn't return valid JSON") }
        return try build(data, id: id)
    }

    private func build(_ data: JSON, id: String) throws -> VideoParseResult {
        let title = data["title"].string
        let base = FileNames.base(title, fallback: "douban_\(id)")
        var medias: [VideoMedia] = []
        let video = data["video_info"]["video_url"].string
        if !video.isEmpty {
            medias.append(VideoMedia(url: video, kind: .video, fileName: "\(base).mp4", headers: mediaHeaders))
        }
        for (i, photo) in Self.photos(data).enumerated() {
            let name = "\(base)_\(i + 1).\(photo.ext)"
            medias.append(VideoMedia(url: photo.url, kind: photo.animated ? .video : .image, fileName: name,
                                     headers: mediaHeaders, quality: photo.animated ? "Animated" : "Large"))
        }
        guard !medias.isEmpty else { throw VideoParseError(.unsupported, "This content has no downloadable images or videos") }
        let author = data["author"]
        let cover = data["video_info"]["cover_url"].string.nilIfBlank ?? (medias.first(where: { $0.kind == .image })?.url ?? "")
        return VideoParseResult(platform: platform, title: title, author: author["name"].string, avatar: author["avatar"].string,
                                cover: cover, text: DomesticHTML.text(data["content"].string),
                                url: "https://www.douban.com/group/topic/\(id)/", medias: medias)
    }

    private func resolveShare(_ url: String) async throws -> String {
        var current = url
        for _ in 0..<5 {
            if let id = Self.topicID(in: current) { return id }
            guard let next = try await VideoHTTP.expandRedirect(current, headers: ["User-Agent": Self.apiUA]) else { break }
            current = next
        }
        if let id = Self.topicID(in: current) { return id }
        throw VideoParseError(.unsupported, "This Douban link isn't supported yet; only group topics are supported")
    }

    // MARK: Pure logic

    /// /group/topic/<id> and /topic/<id> share the same IDs; dispatch links may also carry it directly in the uri parameter
    static func topicID(in url: String) -> String? {
        if let id = Rx(#"douban\.com/(?:group/)?topic/(\d+)"#, ignoreCase: true).first(in: url) { return id }
        let decoded = url.removingPercentEncoding ?? url
        return Rx(#"[?&]uri=/?(?:group/)?topic/(\d+)"#, ignoreCase: true).first(in: decoded)
    }

    static func apiError(status: Int, body: JSON?) -> VideoParseError {
        let localized = body?["localized_message"].string ?? ""
        let msg = body?["msg"].string ?? ""
        let detail: String
        if !localized.isEmpty {
            detail = "Douban: \(localized)"
        } else if !msg.isEmpty {
            detail = "Failed to get Douban topic: \(msg)"
        } else {
            detail = "Failed to get Douban topic (HTTP \(status))"
        }
        switch status {
        case 404, 410: return VideoParseError(.notFound, detail)
        case 418, 429: return VideoParseError(.blocked, detail)
        default: return VideoParseError(.unsupported, detail)
        }
    }

    struct Photo: Equatable {
        let url: String
        let ext: String
        let animated: Bool
    }

    /// An animated image's large is a huge original GIF, so take the mp4 Douban also provides
    static func photos(_ data: JSON) -> [Photo] {
        var result: [Photo] = []
        for photo in data["photos"].array {
            let image = photo["image"]
            let animatedURL = image["video"]["url"].string
            if image["is_animated"].bool && !animatedURL.isEmpty {
                result.append(Photo(url: animatedURL, ext: "mp4", animated: true))
                continue
            }
            let url = image["large"]["url"].string.nilIfBlank ?? image["normal"]["url"].string
            guard !url.isEmpty else { continue }
            result.append(Photo(url: url, ext: DomesticHTML.imageExtension(url), animated: false))
        }
        return result
    }
}
