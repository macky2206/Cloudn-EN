// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on parse-video's (MIT, wujunwei928/parse-video) weishi parser.
import Foundation

/// Weishi: the H5 play page API `h5.weishi.qq.com/webapp/json/weishi/WSH5GetPlayPage?feedid={id}` → data.feeds[0].video_url.
/// Share pages isee.weishi.qq.com/...?id={feedid} take the id directly; video.weishi.qq.com short links go through the common short-link expansion.
struct WeishiParser: VideoParser {
    let platform = VideoPlatform.weishi

    private var headers: [String: String] { ["User-Agent": VideoHTTP.uaIPhone, "Referer": "https://isee.weishi.qq.com/"] }

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        let id = link.id
        guard !id.isEmpty else { throw VideoParseError(.unsupported, "Unrecognized Weishi link") }
        let payload = try await VideoHTTP.getJSON("https://h5.weishi.qq.com/webapp/json/weishi/WSH5GetPlayPage?feedid=\(id)",
                                                  headers: headers, what: "Weishi post")
        let feed = try Self.feed(payload)
        let title = feed["feed_desc_withat"].string.nilIfBlank ?? feed["feed_desc"].string
        let base = FileNames.base(title, fallback: "weishi_\(id)")
        let videoURL = feed["video_url"].string
        guard !videoURL.isEmpty else { throw VideoParseError(.unsupported, "This content has no downloadable images or videos") }
        let media = VideoMedia(url: videoURL, kind: .video, fileName: "\(base).mp4", headers: headers)
        let poster = feed["poster"]
        return VideoParseResult(platform: platform, title: title, author: poster["nick"].string, avatar: poster["avatar"].string,
                                cover: feed["images"][0]["url"].string, timestamp: feed["createtime"].int64,
                                url: "https://isee.weishi.qq.com/ws/app-pages/share/index.html?id=\(id)", medias: [media])
    }

    // MARK: Pure logic

    static func feed(_ payload: JSON) throws -> JSON {
        if payload["ret"].int != 0 {
            let msg = payload["msg"].string
            throw VideoParseError(.unknown, "Weishi returned an error: \(msg.isEmpty ? "unknown error" : msg)")
        }
        let errmsg = payload["data"]["errmsg"].string
        if !errmsg.isEmpty { throw VideoParseError(.notFound, "Weishi: \(errmsg)") }
        let feed = payload["data"]["feeds"][0]
        guard feed.isObject else { throw VideoParseError(.notFound, "The Weishi post doesn't exist or was deleted") }
        return feed
    }
}
