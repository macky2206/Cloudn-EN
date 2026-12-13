// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on yt-dlp's (Unlicense) ixigua and parse-video's (MIT, wujunwei928/parse-video) xigua parsers.
import Foundation

/// Xigua Video:
/// - Main route (yt-dlp): the PC post page `www.ixigua.com/{id}`'s `<script id="SSR_HYDRATED_DATA">`
///   → anyVideo.gidInformation.packerData.video.videoResource; main_url is base64.
///   Highest quality first: when the DASH tracks (dynamic_video) are higher than the whole mp4 (video_list), take the tracks and let the app mux them.
/// - Fallback (parse-video): window._ROUTER_DATA of `m.ixigua.com/douyin/share/video/{id}` (same shape as the Douyin share page), play_addr without watermark.
/// Short share links v.ixigua.com/xxx are expanded inside the parser (kind = "share").
struct IxiguaParser: VideoParser {
    let platform = VideoPlatform.ixigua

    static let idRx = Rx(#"(?:ixigua\.com/(?:video/|douyin/share/video/)?|douyin\.com/(?:share/)?video/)(\d{8,})"#, ignoreCase: true)

    /// Guest cookie sent with requests in parse-video (without cookies the PC page only returns a JS challenge page)
    static let visitorCookie = "MONITOR_WEB_ID=7892c49b-296e-4499-8704-e47c1b150c18; ixigua-a-s=1; ttcid=af99669b6304453480454f150701d5c226; BD_REF=1; __ac_nonce=060d88ff000a75e8d17eb; __ac_signature=_02B4Z6wo00f01kX9ZpgAAIDAKIBBQUIPYT5F2WIAAPG2ad; ttwid=1%7CcIsVF_3vqSIk4XErhPB0H2VaTxT0tdsTMRbMjrJOPN8%7C1624806049%7C08ce7dd6f7d20506a41ba0a331ef96a6505d96731e6ad9f6c8c709f53f227ab1"

    private var headers: [String: String] { ["User-Agent": VideoHTTP.uaChrome] }
    private var pageHeaders: [String: String] {
        ["User-Agent": VideoHTTP.uaChrome, "Cookie": Self.visitorCookie, "Referer": "https://www.ixigua.com/"]
    }
    private var mediaHeaders: [String: String] { ["User-Agent": VideoHTTP.uaChrome, "Referer": "https://www.ixigua.com/"] }

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        var id = link.id
        if link.kind == "share" {
            let start = link.id.isEmpty ? link.url : "https://v.ixigua.com/\(link.id)/"
            id = try await resolveShare(start)
        }
        guard !id.isEmpty else { throw VideoParseError(.unsupported, "Unrecognized Xigua Video link") }

        if let result = try? await parsePC(id) { return result }
        return try await parseShare(id)
    }

    private func resolveShare(_ url: String) async throws -> String {
        var current = url
        for _ in 0..<5 {
            guard let next = try await VideoHTTP.expandRedirect(current, headers: headers) else { break }
            current = next
            if let id = Self.idRx.first(in: current) { return id }
        }
        if let id = Self.idRx.first(in: current) { return id }
        throw VideoParseError(.unsupported, "Failed to expand the Xigua Video share link; copy the full link and try again")
    }

    private func parsePC(_ id: String) async throws -> VideoParseResult? {
        let html = try await VideoHTTP.getText("https://www.ixigua.com/\(id)", headers: pageHeaders, what: "Xigua Video post page")
        guard let video = Self.packerVideo(fromHTML: html) else { return nil }
        let variants = Self.variants(video["videoResource"])
        guard !variants.isEmpty else { return nil }
        let title = video["title"].string
        let base = FileNames.base(title, fallback: "ixigua_\(id)")
        let medias = DomesticVariant.medias(variants, base: base, headers: mediaHeaders)
        let user = video["user_info"]
        let cover = video.string("poster_url", "cover_url")
        return VideoParseResult(platform: platform, title: title, author: user["name"].string, avatar: user["avatar_url"].string,
                                cover: cover, text: video["video_abstract"].string, timestamp: video["video_publish_time"].int64,
                                url: "https://www.ixigua.com/\(id)", medias: medias)
    }

    private func parseShare(_ id: String) async throws -> VideoParseResult {
        let url = "https://m.ixigua.com/douyin/share/video/\(id)?aweme_type=107&schema_type=1&utm_source=copy&utm_campaign=client_share&utm_medium=android&app=aweme"
        let html = try await VideoHTTP.getText(url, headers: pageHeaders, what: "Xigua Video share page")
        guard let item = Self.routerItem(fromHTML: html) else {
            throw VideoParseError(.blocked, "Xigua Video blocked this request or the post was deleted; try again later")
        }
        guard let play = Self.routerPlayURL(item) else {
            throw VideoParseError(.unsupported, "This content has no downloadable images or videos")
        }
        let title = item["desc"].string
        let base = FileNames.base(title, fallback: "ixigua_\(id)")
        let author = item["author"]
        let media = VideoMedia(url: play, kind: .video, fileName: "\(base).mp4", headers: mediaHeaders)
        return VideoParseResult(platform: platform, title: title, author: author["nickname"].string,
                                avatar: author["avatar_thumb"]["url_list"][0].string,
                                cover: item["video"]["cover"]["url_list"][0].string, timestamp: item["create_time"].int64,
                                url: "https://www.ixigua.com/\(id)", medias: [media])
    }

    // MARK: Pure logic

    /// SSR_HYDRATED_DATA (JS literal, contains undefined) → packerData.video
    static func packerVideo(fromHTML html: String) -> JSON? {
        let rx = Rx(#"<script[^>]*\bid\s*=\s*["']SSR_HYDRATED_DATA["'][^>]*>(.*?)</script>"#, ignoreCase: true, dotAll: true)
        guard var text = rx.first(in: html)?.trimmed else { return nil }
        if let eq = text.range(of: "_SSR_HYDRATED_DATA") {
            text = String(text[eq.upperBound...]).trimmed
            if text.hasPrefix("=") { text.removeFirst() }
        }
        guard let literal = JSLiteral.parse(text) else { return nil }
        let video = literal.json["anyVideo"]["gidInformation"]["packerData"]["video"]
        return video.isObject ? video : nil
    }

    /// main_url is a base64-encoded direct link
    static func decodeMainURL(_ value: String) -> String {
        if value.hasPrefix("http://") || value.hasPrefix("https://") || value.hasPrefix("//") { return value }
        guard let data = Crypto.base64Decode(value) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    private struct Candidate {
        let url: String
        let height: Int
        let width: Int
        let size: Int64
        let bitrate: Int64
        let definition: String
        let hevc: Bool

        var shortSide: Int { width > 0 && height > 0 ? min(width, height) : height }
    }

    private static func candidate(_ m: JSON) -> Candidate? {
        let url = decodeMainURL(m["main_url"].string)
        guard !url.isEmpty else { return nil }
        let bitrate = m["real_bitrate"].int64 > 0 ? m["real_bitrate"].int64 : m["bitrate"].int64
        return Candidate(url: url, height: m["vheight"].int, width: m["vwidth"].int, size: m["size"].int64, bitrate: bitrate,
                         definition: m["definition"].string, hevc: DomesticVariant.isHEVC(m["codec_type"].string))
    }

    private static func better(_ a: Candidate, than b: Candidate) -> Bool {
        if a.height != b.height { return a.height > b.height }
        if a.bitrate != b.bitrate { return a.bitrate > b.bitrate }
        return a.size > b.size
    }

    private static func pickBest(_ list: [Candidate]) -> Candidate? {
        var best: Candidate?
        for c in list {
            if let b = best, !better(c, than: b) { continue }
            best = c
        }
        return best
    }

    /// Pick the highest quality from the whole mp4s and DASH tracks of each tier (normal / hdr …) under videoResource
    static func bestMedia(_ resource: JSON) -> (url: String, audioURL: String, quality: String)? {
        guard let pick = bestPick(collect(resource)) else { return nil }
        return (url: pick.video.url, audioURL: pick.audio?.url ?? "", quality: Self.quality(pick.video))
    }

    /// Each quality: the default matches bestMedia (highest); the rest are whole mp4s for each resolution / codec;
    /// resolutions missing from the whole mp4s are filled in with DASH tracks (with the highest-bitrate audio track, muxed by the app)
    static func variants(_ resource: JSON) -> [DomesticVariant] {
        let all = collect(resource)
        guard let pick = bestPick(all) else { return [] }
        func variant(_ c: Candidate, audio: String) -> DomesticVariant {
            DomesticVariant(url: c.url, label: DomesticVariant.label(width: c.width, height: c.height, hevc: c.hevc, fallback: c.definition),
                            size: audio.isEmpty && c.size > 0 ? c.size : -1, audioURL: audio)
        }
        struct Key: Hashable { let side: Int; let hevc: Bool }
        // Keep only one per (resolution, codec): whole mp4 first, the better one within the same type
        var chosen: [Key: (c: Candidate, dash: Bool)] = [:]
        for c in all.progressive {
            let k = Key(side: c.shortSide, hevc: c.hevc)
            if let old = chosen[k], !better(c, than: old.c) { continue }
            chosen[k] = (c, false)
        }
        if all.audio != nil {
            for c in all.dashVideos {
                let k = Key(side: c.shortSide, hevc: c.hevc)
                if let old = chosen[k], !old.dash || !better(c, than: old.c) { continue }
                chosen[k] = (c, true)
            }
        }
        let rest = chosen.values.sorted { a, b in
            if a.c.shortSide != b.c.shortSide { return a.c.shortSide > b.c.shortSide }
            if a.c.hevc != b.c.hevc { return !a.c.hevc }
            return a.c.bitrate > b.c.bitrate
        }
        let audioURL = all.audio?.url ?? ""
        let first = variant(pick.video, audio: pick.audio?.url ?? "")
        return DomesticVariant.normalized([first] + rest.map { variant($0.c, audio: $0.dash ? audioURL : "") })
    }

    private struct Collected {
        var progressive: [Candidate] = []
        var dashVideos: [Candidate] = []
        var audio: Candidate?
    }

    private static func collect(_ resource: JSON) -> Collected {
        var progressive: [Candidate] = []
        var dashVideos: [Candidate] = []
        var dashAudios: [Candidate] = []
        for key in resource.keys.sorted() {
            let group = resource[key]
            guard group.isObject else { continue }
            let list = group["video_list"]
            for k in list.keys.sorted() {
                if let c = candidate(list[k]) { progressive.append(c) }
            }
            for v in group["dynamic_video"]["dynamic_video_list"].array {
                if let c = candidate(v) { dashVideos.append(c) }
            }
            for a in group["dynamic_video"]["dynamic_audio_list"].array {
                if let c = candidate(a) { dashAudios.append(c) }
            }
        }
        var bestAudio: Candidate?
        for a in dashAudios {
            if let b = bestAudio, a.bitrate < b.bitrate || (a.bitrate == b.bitrate && a.size <= b.size) { continue }
            bestAudio = a
        }
        return Collected(progressive: progressive, dashVideos: dashVideos, audio: bestAudio)
    }

    /// The highest-quality one: take the DASH tracks when they're higher than the whole mp4 (and have audio)
    private static func bestPick(_ all: Collected) -> (video: Candidate, audio: Candidate?)? {
        let bestProgressive = pickBest(all.progressive)
        let bestDash = pickBest(all.dashVideos)
        if let dash = bestDash, let audio = all.audio {
            let progressiveHeight = bestProgressive?.height ?? 0
            if bestProgressive == nil || dash.height > progressiveHeight {
                return (dash, audio)
            }
        }
        guard let p = bestProgressive else { return nil }
        return (p, nil)
    }

    private static func quality(_ c: Candidate) -> String {
        if c.height > 0 { return "\(c.height)p" }
        return c.definition
    }

    /// _ROUTER_DATA of the Douyin-shaped share page on m.ixigua.com → item_list[0]
    static func routerItem(fromHTML html: String) -> JSON? {
        guard let text = VideoHTTP.extractInlineJSON(html, key: "window._ROUTER_DATA"), let router = JSON(text: text) else { return nil }
        let page = router["loaderData"]["video_(id)/page"]
        let item = page.object("videoInfoRes", "video_info_res").arrayValue("item_list", "itemList").first ?? JSON(nil)
        return item.isObject ? item : nil
    }

    /// First play_addr address, playwm → play to remove the watermark
    static func routerPlayURL(_ item: JSON) -> String? {
        let play = item["video"].object("play_addr", "playAddr")
        guard let url = play.arrayValue("url_list", "urlList").map({ $0.string }).first(where: { !$0.isEmpty }) else { return nil }
        return url.replacingOccurrences(of: "playwm", with: "play")
    }
}
