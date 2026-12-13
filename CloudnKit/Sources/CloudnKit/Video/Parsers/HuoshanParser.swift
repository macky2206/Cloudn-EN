// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on parse-video's (MIT, wujunwei928/parse-video) huoshan parser.
import Foundation

/// Douyin Huoshan: `share.huoshan.com/api/item/info?item_id={id}` → data.item_info.url / cover.
/// Short share links share.huoshan.com/hotsoon/s/xxx are expanded hop by hop inside the parser (kind = "share"), taking item_id from the landing page;
/// newer share links may land directly on a Douyin share page, which is then parsed as a Douyin share page (_ROUTER_DATA).
struct HuoshanParser: VideoParser {
    let platform = VideoPlatform.huoshan

    static let itemRx = Rx(#"[?&]item_id=(\d+)"#, ignoreCase: true)
    static let douyinRx = Rx(#"(?:iesdouyin|douyin)\.com/(?:share/)?video/(\d{10,})"#, ignoreCase: true)

    private var headers: [String: String] { ["User-Agent": VideoHTTP.uaIPhone, "Referer": "https://share.huoshan.com/"] }

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        var itemID = link.kind == "item" ? link.id : ""
        if link.kind == "share" {
            let start = link.id.isEmpty ? link.url : "https://share.huoshan.com/hotsoon/s/\(link.id)/"
            let landing = try await resolveShare(start)
            if let id = Self.itemRx.first(in: landing) {
                itemID = id
            } else if let awemeID = Self.douyinRx.first(in: landing) {
                return try await parseDouyin(awemeID, url: landing)
            }
        }
        guard !itemID.isEmpty else { throw VideoParseError(.unsupported, "Failed to expand the Douyin Huoshan share link; copy the full link and try again") }

        let payload = try await VideoHTTP.getJSON("https://share.huoshan.com/api/item/info?item_id=\(itemID)", headers: headers,
                                                  what: "Douyin Huoshan post")
        guard let info = Self.itemInfo(payload) else {
            throw VideoParseError(.notFound, "The Douyin Huoshan post doesn't exist or was deleted")
        }
        let media = VideoMedia(url: info.url, kind: .video, fileName: "huoshan_\(itemID).mp4", headers: headers)
        return VideoParseResult(platform: platform, title: "Huoshan video \(itemID)", cover: info.cover,
                                url: "https://share.huoshan.com/pages/item/index.html?item_id=\(itemID)", medias: [media])
    }

    private func resolveShare(_ url: String) async throws -> String {
        var current = url
        for _ in 0..<5 {
            if Self.itemRx.matches(current) || Self.douyinRx.matches(current) { return current }
            guard let next = try await VideoHTTP.expandRedirect(current, headers: headers) else { break }
            current = next
        }
        return current
    }

    /// Posts migrated to Douyin: go through the Douyin share page (the fallback route that doesn't need a browser engine), still recorded under Huoshan
    private func parseDouyin(_ awemeID: String, url: String) async throws -> VideoParseResult {
        let link = DetectedVideoLink(platform: .douyin, kind: "video", id: awemeID, url: "https://www.iesdouyin.com/share/video/\(awemeID)/")
        let r = try await DouyinParser(extractor: nil).parse(link, cookie: "")
        return VideoParseResult(platform: platform, title: r.title, author: r.author, avatar: r.avatar, cover: r.cover, text: r.text,
                                timestamp: r.timestamp, url: url, medias: r.medias, notice: r.notice)
    }

    // MARK: Pure logic

    static func itemInfo(_ payload: JSON) -> (url: String, cover: String)? {
        let info = payload["data"]["item_info"]
        let url = info["url"].string
        guard !url.isEmpty else { return nil }
        return (url: url, cover: info["cover"].string)
    }
}
