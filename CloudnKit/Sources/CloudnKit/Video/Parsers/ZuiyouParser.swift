// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on ParseHub's (MIT, z-mio/ParseHub) zuiyou parser.
import Foundation

/// Zuiyou: `POST share.xiaochuankeji.cn/planck/share/post/detail_h5 {"pid": n}` → data.post.
/// Each imgs[] item's urls is "spec → {urls:[...]}"; take the last URL of the last spec (same as the reference implementation, which depends on key order,
/// so it's parsed with the order-preserving JSLiteral); when img.video is true the video is at post.videos[img.id].url.
struct ZuiyouParser: VideoParser {
    let platform = VideoPlatform.zuiyou

    private var headers: [String: String] { ["User-Agent": VideoHTTP.uaChrome] }

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        guard let pid = Int(link.id) else { throw VideoParseError(.unsupported, "Couldn't get the Zuiyou post pid from the link") }
        let r = try await VideoHTTP.send(.postJSON("https://share.xiaochuankeji.cn/planck/share/post/detail_h5", ["pid": pid],
                                                   headers: headers.sortedPairs))
        try VideoHTTP.requireSuccess(r, "Zuiyou post")
        guard let root = JSLiteral.parse(r.text), let post = root["data"]?["post"], case .object = post else {
            let msg = r.json?["msg"].string ?? ""
            throw VideoParseError(.notFound, msg.isEmpty ? "The Zuiyou post doesn't exist or was deleted" : "Zuiyou: \(msg)")
        }
        let content = post["content"]?.stringValue ?? ""
        let base = FileNames.base(String(content.prefix(40)), fallback: "zuiyou_\(link.id)")
        var medias: [VideoMedia] = []
        var imageIndex = 0
        var videoIndex = 0
        var cover = ""
        for m in Self.medias(post) {
            if cover.isEmpty { cover = m.thumb }
            if m.isVideo {
                videoIndex += 1
                medias.append(VideoMedia(url: m.url, kind: .video, fileName: "\(base)_v\(videoIndex).mp4", headers: headers))
            } else {
                imageIndex += 1
                medias.append(VideoMedia(url: m.url, kind: .image, fileName: "\(base)_\(imageIndex).\(DomesticHTML.imageExtension(m.url))",
                                         headers: headers))
            }
        }
        guard !medias.isEmpty else { throw VideoParseError(.unsupported, "This content has no downloadable images or videos") }
        let member = post["member"]?.json ?? JSON(nil)
        return VideoParseResult(platform: platform, title: String(content.prefix(40)), author: member["name"].string,
                                cover: cover, text: content, timestamp: post["ct"]?.json.int64 ?? 0,
                                url: "https://share.xiaochuankeji.cn/hybrid/share/post?pid=\(link.id)", medias: medias)
    }

    // MARK: Pure logic

    struct Item: Equatable {
        let url: String
        let thumb: String
        let isVideo: Bool
    }

    static func medias(_ post: JSLiteral) -> [Item] {
        let videos = post["videos"]
        var result: [Item] = []
        for img in post["imgs"]?.items ?? [] {
            let lastSpec = img["urls"]?.orderedValues.last
            let imgURL = lastSpec?["urls"]?.items.last?.stringValue ?? ""
            let id = img["id"]?.stringValue ?? ""
            let isVideo = img["video"]?.json.bool ?? false
            if isVideo {
                let videoURL = videos?[id]?["url"]?.stringValue ?? ""
                if !videoURL.isEmpty { result.append(Item(url: videoURL, thumb: imgURL, isVideo: true)) }
                continue
            }
            if !imgURL.isEmpty { result.append(Item(url: imgURL, thumb: imgURL, isVideo: false)) }
        }
        return result
    }
}
