// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on yt-dlp's (Unlicense) huya (HuyaVideoIE) and parse-video's (MIT, wujunwei928/parse-video) huya parser.
import Foundation

/// Huya videos (VOD / clips, not live streams): `liveapi.huya.com/moment/getMomentContent?videoId={id}` → data.moment.videoInfo.
/// Each entry in definitions has an mp4 direct link (url) and m3u8: take the highest-quality mp4, using m3u8 when there's no mp4.
struct HuyaParser: VideoParser {
    let platform = VideoPlatform.huya

    private var headers: [String: String] { ["User-Agent": VideoHTTP.uaChrome, "Referer": "https://v.huya.com/"] }

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        let id = link.id
        guard !id.isEmpty else { throw VideoParseError(.unsupported, "Unrecognized Huya video link") }
        let payload = try await VideoHTTP.getJSON("https://liveapi.huya.com/moment/getMomentContent?videoId=\(id)",
                                                  headers: headers, what: "Huya video")
        let moment = payload["data"]["moment"]
        let info = moment["videoInfo"]
        guard info.isObject else {
            let msg = payload["message"].string
            throw VideoParseError(.notFound, "The Huya video doesn't exist or was deleted\(msg.isEmpty ? "" : ": \(msg)")")
        }
        let variants = Self.variants(info["definitions"].array)
        guard !variants.isEmpty else {
            throw VideoParseError(.unsupported, "This content has no downloadable images or videos")
        }
        let title = info["videoTitle"].string
        let base = FileNames.base(title, fallback: "huya_\(id)")
        let author = info["nickName"].string.nilIfBlank ?? info["actorNick"].string
        let cover = info["videoBigCover"].string.nilIfBlank ?? info["videoCover"].string
        return VideoParseResult(platform: platform, title: title, author: author, avatar: info["actorAvatarUrl"].string,
                                cover: cover, text: DomesticHTML.text(moment["content"].string), timestamp: moment["cTime"].int64,
                                url: "https://www.huya.com/video/play/\(id).html",
                                medias: DomesticVariant.medias(variants, base: base, headers: headers))
    }

    // MARK: Pure logic

    /// Prefer mp4, taking the largest by (height, size); when there's no mp4 at all, take the highest m3u8
    static func bestDefinition(_ list: [JSON]) -> (url: String, isHLS: Bool, quality: String)? {
        func pick(_ key: String) -> JSON? {
            var best: JSON?
            for d in list where !d[key].string.isEmpty {
                if let b = best {
                    let dh = d["height"].int
                    let bh = b["height"].int
                    if dh < bh { continue }
                    if dh == bh && d["size"].int64 <= b["size"].int64 { continue }
                }
                best = d
            }
            return best
        }
        if let d = pick("url") {
            let u = d["url"].string
            let hls = u.substringBefore("?").lowercased().hasSuffix(".m3u8")
            return (url: u, isHLS: hls, quality: Self.quality(d))
        }
        if let d = pick("m3u8") {
            return (url: d["m3u8"].string, isHLS: true, quality: Self.quality(d))
        }
        return nil
    }

    /// Each quality: the default matches bestDefinition; the rest are other qualities of the same type (only mp4 when there is mp4, otherwise m3u8), sorted by height then size, descending
    static func variants(_ list: [JSON]) -> [DomesticVariant] {
        guard let best = bestDefinition(list) else { return [] }
        let key = list.contains(where: { !$0["url"].string.isEmpty }) ? "url" : "m3u8"
        func label(_ d: JSON) -> String {
            let res = DomesticVariant.label(width: d["width"].int, height: d["height"].int)
            return [d["defName"].string, res].filter { !$0.isEmpty }.joined(separator: " ")
        }
        func variant(_ d: JSON) -> DomesticVariant {
            let u = d[key].string
            let hls = key == "m3u8" || u.substringBefore("?").lowercased().hasSuffix(".m3u8")
            return DomesticVariant(url: u, label: label(d), size: hls ? -1 : d["size"].int64, isHLS: hls)
        }
        let defs = list.filter { !$0[key].string.isEmpty }
        let first = defs.first(where: { $0[key].string == best.url }).map(variant)
            ?? DomesticVariant(url: best.url, label: best.quality, isHLS: best.isHLS)
        let rest = defs.sorted { a, b in
            let ha = a["height"].int
            let hb = b["height"].int
            return ha != hb ? ha > hb : a["size"].int64 > b["size"].int64
        }
        return DomesticVariant.normalized([first] + rest.map(variant))
    }

    private static func quality(_ d: JSON) -> String {
        let name = d["defName"].string
        if !name.isEmpty { return name }
        let h = d["height"].int
        return h > 0 ? "\(h)p" : ""
    }
}
