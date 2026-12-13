// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on YunX's (AGPL-3.0) WeiboParser; the weibo.com/ajax fallback and live/animated/mixed media are based on ParseHub's (MIT, z-mio/ParseHub) weibo parser.
import Foundation

/// One media item in a Weibo post (intermediate form before converting to VideoMedia)
struct WeiboMediaRef: Equatable, Sendable {
    let url: String
    let kind: MediaKind
    let ext: String
    let quality: String
    /// The video part of a live photo: same number as the previous image
    var isLive: Bool = false
    /// The same video's other qualities (this one is the default, highest); merged with this one into a quality group when converting
    var variants: [DomesticVariant] = []
    /// Byte count; -1 when unknown
    var size: Int64 = -1
}

/// Weibo: status (mobile site JSON, falling back to weibo.com/ajax on failure or no media) / fid (video component API) / tv (mid → id, then by status)
struct WeiboParser: VideoParser {
    let platform = VideoPlatform.weibo

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        switch link.kind {
        case "status": return try await parseStatusWithFallback(link, id: link.id, cookie: cookie)
        case "tv": return try await parseStatusWithFallback(link, id: Self.mid2id(link.id), cookie: cookie)
        case "fid": return try await parseFid(link, cookie: cookie)
        default: throw VideoParseError(.unsupported, "Unsupported Weibo link format")
        }
    }

    private func mediaHeaders(_ cookie: String) -> [String: String] {
        var h = ["User-Agent": VideoHTTP.uaChrome, "Referer": "https://weibo.com/"]
        if !cookie.isEmpty { h["Cookie"] = cookie }
        return h
    }

    private func parseStatus(_ link: DetectedVideoLink, id: String, cookie: String) async throws -> VideoParseResult {
        var headers: [(String, String)] = [
            ("Accept", "application/json, text/plain, */*"), ("Referer", "https://m.weibo.cn/detail/\(id)"),
            ("Origin", "https://m.weibo.cn"), ("X-Requested-With", "XMLHttpRequest"), ("MWeibo-Pwa", "1"),
            ("User-Agent", VideoHTTP.uaChrome)
        ]
        if !cookie.isEmpty { headers.append(("Cookie", cookie)) }
        // Don't follow redirects: following gets 302 to the login/verification page
        let url = "https://m.weibo.cn/statuses/show?id=\(id)&_=\(Int(Date().timeIntervalSince1970 * 1000))"
        let r = try await VideoHTTP.send(.get(url, headers: headers, followRedirects: false))
        guard r.status == 200 else {
            switch r.status {
            case 403, 418, 429: throw VideoParseError(.blocked, "Weibo blocked by risk control (HTTP \(r.status))")
            case 404, 410: throw VideoParseError(.notFound, "The Weibo content doesn't exist or was deleted")
            default: throw VideoParseError(.blocked, "Failed to get Weibo data (HTTP \(r.status)); try again later")
            }
        }
        guard (r.header("Content-Type") ?? "").contains("json"), let json = r.json else {
            throw VideoParseError(.blocked, "The Weibo API didn't return JSON; most likely blocked by risk control")
        }
        let data = json["data"]
        guard data.isObject else { throw VideoParseError(.notFound, "The Weibo content doesn't exist or was deleted") }
        return build(link, data: data, cookie: cookie, allowRetweet: true)
    }

    private func build(_ link: DetectedVideoLink, data: JSON, cookie: String, allowRetweet: Bool) -> VideoParseResult {
        let headers = mediaHeaders(cookie)
        let pageInfo = data["page_info"]
        let text = Self.clean(data["text"].string.replacingOccurrences(of: "<br />", with: "\n"))
        let title = pageInfo["title"].string.isEmpty ? String(text.prefix(40)) : pageInfo["title"].string
        let base = FileNames.base(title, fallback: "weibo_\(link.id)")
        let refs = Self.mobileMedias(data)
        if refs.isEmpty && allowRetweet && data["retweeted_status"].isObject {
            return build(link, data: data["retweeted_status"], cookie: cookie, allowRetweet: false)
        }
        let user = data["user"]
        let bid = data["bid"].string
        let uid = user["id"].string
        return VideoParseResult(platform: platform, title: title, author: user["screen_name"].string,
                                avatar: user["profile_image_url"].string, cover: pageInfo["page_pic"]["url"].string, text: text,
                                timestamp: Self.parseTime(data["created_at"].string),
                                url: (!uid.isEmpty && !bid.isEmpty) ? "https://weibo.com/\(uid)/\(bid)" : link.url,
                                medias: Self.medias(refs, base: base, headers: headers))
    }

    // MARK: weibo.com/ajax fallback

    /// Guest SUB (same as the reference implementation): weibo.com/ajax can get public posts without a login cookie
    static let visitorSUB = "SUB=_2AkMR47Mlf8NxqwFRmfocxG_lbox2wg7EieKnv0L-JRMxHRl-yT9yqhFdtRB6OmOdyoia9pKPkqoHRRmSBA_WNPaHuybH"

    /// Mobile site first; on failure or no media, try weibo.com/ajax/statuses/show (more complete fields: live, animated, mixed, largest size)
    private func parseStatusWithFallback(_ link: DetectedVideoLink, id: String, cookie: String) async throws -> VideoParseResult {
        do {
            let result = try await parseStatus(link, id: id, cookie: cookie)
            if !result.medias.isEmpty { return result }
            if let alt = try? await parseAjax(link, id: id, cookie: cookie), !alt.medias.isEmpty { return alt }
            return result
        } catch {
            if let alt = try? await parseAjax(link, id: id, cookie: cookie), !alt.medias.isEmpty { return alt }
            throw error
        }
    }

    private func parseAjax(_ link: DetectedVideoLink, id: String, cookie: String) async throws -> VideoParseResult {
        let headers: [(String, String)] = [
            ("Accept", "application/json, text/plain, */*"), ("Referer", "https://weibo.com/"),
            ("User-Agent", VideoHTTP.uaChrome), ("Cookie", cookie.isEmpty ? Self.visitorSUB : cookie)
        ]
        let url = "https://weibo.com/ajax/statuses/show?id=\(id)&isGetLongText=true"
        let r = try await VideoHTTP.send(.get(url, headers: headers, followRedirects: false))
        try VideoHTTP.requireSuccess(r, "Weibo")
        guard let data = r.json, data.isObject, !data.string("idstr", "mblogid").isEmpty else {
            throw VideoParseError(.notFound, "The Weibo content doesn't exist or was deleted")
        }
        var refs = Self.ajaxMedias(data)
        if refs.isEmpty && data["retweeted_status"].isObject { refs = Self.ajaxMedias(data["retweeted_status"]) }
        let text = data["text_raw"].string.isEmpty ? Self.clean(data["text"].string) : data["text_raw"].string.trimmed
        let pageInfo = data["page_info"]
        let pageTitle = pageInfo["title"].string
        let title = pageTitle.isEmpty ? String(text.prefix(40)) : pageTitle
        let base = FileNames.base(title, fallback: "weibo_\(link.id)")
        let user = data["user"]
        let uid = user.string("idstr", "id")
        let bid = data["mblogid"].string
        let cover = pageInfo["page_pic"].isObject ? pageInfo["page_pic"]["url"].string : pageInfo["page_pic"].string
        return VideoParseResult(platform: platform, title: title, author: user["screen_name"].string,
                                avatar: user.string("avatar_large", "profile_image_url"), cover: Self.https(cover), text: text,
                                timestamp: Self.parseTime(data["created_at"].string),
                                url: (!uid.isEmpty && !bid.isEmpty) ? "https://weibo.com/\(uid)/\(bid)" : link.url,
                                medias: Self.medias(refs, base: base, headers: mediaHeaders(cookie)))
    }

    // MARK: Media mapping (pure functions, for testing)

    /// Mobile site status: page_info video + pics (live: original + mov; animated: videoSrc mp4) + mixed
    static func mobileMedias(_ data: JSON) -> [WeiboMediaRef] {
        var refs: [WeiboMediaRef] = []
        let pageInfo = data["page_info"]
        if let video = mobileVideoRef(pageInfo) { refs.append(video) }
        for pic in data["pics"].array {
            let still = https(pic["large"]["url"].string.isEmpty ? pic["url"].string : pic["large"]["url"].string)
            let type = pic["type"].string.lowercased()
            let videoSrc = https(pic["videoSrc"].string)
            if type.contains("gif") && !videoSrc.isEmpty {
                refs.append(WeiboMediaRef(url: videoSrc, kind: .video, ext: "mp4", quality: "Animated"))
                continue
            }
            guard !still.isEmpty else { continue }
            refs.append(WeiboMediaRef(url: still, kind: .image, ext: imageExt(still), quality: "Original"))
            if type == "livephoto" && !videoSrc.isEmpty {
                refs.append(WeiboMediaRef(url: videoSrc, kind: .video, ext: "mov", quality: "Live", isLive: true))
            }
        }
        if data["pics"].array.isEmpty { refs += mixMedias(data["mix_media_info"]) }
        return refs
    }

    /// Mobile site page_info.urls: 1080P → 720P → HD → SD; the highest is the default, the rest selectable qualities
    static let mobileQualityKeys = [("mp4_1080p_mp4", "1080P"), ("mp4_720p_mp4", "720P"), ("mp4_hd_mp4", "HD"), ("mp4_ld_mp4", "SD")]

    static func mobileVideoRef(_ pageInfo: JSON) -> WeiboMediaRef? {
        let urls = pageInfo["urls"]
        var list: [DomesticVariant] = []
        for (key, label) in mobileQualityKeys {
            let url = urls[key].string
            if !url.isEmpty { list.append(DomesticVariant(url: https(url), label: label)) }
        }
        list = DomesticVariant.normalized(list)
        guard let first = list.first else {
            let stream = pageInfo["media_info"]["stream_url_hd"].string
            return stream.isEmpty ? nil : WeiboMediaRef(url: https(stream), kind: .video, ext: "mp4", quality: "")
        }
        let rest = Array(list.dropFirst())
        return WeiboMediaRef(url: first.url, kind: .video, ext: "mp4", quality: rest.isEmpty ? "" : first.label, variants: rest)
    }

    /// weibo.com/ajax status: pic_infos (ordered by pic_ids) → mixed mix_media_info → page_info video
    static func ajaxMedias(_ data: JSON) -> [WeiboMediaRef] {
        let infos = data["pic_infos"]
        var ids = data["pic_ids"].array.map { $0.string }.filter { infos[$0].isObject }
        if ids.isEmpty { ids = infos.keys.sorted() }
        var refs: [WeiboMediaRef] = []
        for id in ids { refs += picMedias(infos[id]) }
        if refs.isEmpty { refs = mixMedias(data["mix_media_info"]) }
        if refs.isEmpty && data["page_info"]["object_type"].string == "video", let video = pageVideoRef(data["page_info"]) {
            refs.append(video)
        }
        return refs
    }

    static func mixMedias(_ mix: JSON) -> [WeiboMediaRef] {
        var refs: [WeiboMediaRef] = []
        for item in mix["items"].array {
            switch item["type"].string {
            case "pic":
                refs += picMedias(item["data"])
            case "video":
                if let video = pageVideoRef(item["data"]) { refs.append(video) }
            default:
                continue
            }
        }
        return refs
    }

    /// One item in pic_infos: pic takes the largest size; livephoto takes original + mov; gif takes the video (or the original gif)
    static func picMedias(_ info: JSON) -> [WeiboMediaRef] {
        let still = largestURL(info)
        let video = https(info["video"].string)
        switch info["type"].string {
        case "gif":
            if !video.isEmpty { return [WeiboMediaRef(url: video, kind: .video, ext: "mp4", quality: "Animated")] }
            return still.isEmpty ? [] : [WeiboMediaRef(url: still, kind: .image, ext: imageExt(still), quality: "Animated")]
        case "livephoto":
            var refs: [WeiboMediaRef] = []
            if !still.isEmpty { refs.append(WeiboMediaRef(url: still, kind: .image, ext: imageExt(still), quality: "Original")) }
            if !video.isEmpty { refs.append(WeiboMediaRef(url: video, kind: .video, ext: "mov", quality: "Live", isLive: !still.isEmpty)) }
            return refs
        default:
            return still.isEmpty ? [] : [WeiboMediaRef(url: still, kind: .image, ext: imageExt(still), quality: "Original")]
        }
    }

    static func largestURL(_ info: JSON) -> String {
        for key in ["largest", "original", "mw2000", "large", "bmiddle"] {
            let url = info[key]["url"].string
            if !url.isEmpty { return https(url) }
        }
        return ""
    }

    /// Video page_info: the highest resolution in playback_list, falling back to mp4_* direct links
    static func pageVideoURL(_ pageInfo: JSON) -> String {
        pageVideoRef(pageInfo)?.url ?? ""
    }

    /// Video page_info → default quality (highest resolution in playback_list, falling back to mp4_* direct links) + other selectable qualities
    static func pageVideoRef(_ pageInfo: JSON) -> WeiboMediaRef? {
        let mediaInfo = pageInfo["media_info"]
        struct Entry {
            let variant: DomesticVariant
            let pixels: Int
            let hevc: Bool
            let order: Int
            let isVideoFile: Bool
        }
        var entries: [Entry] = []
        for (i, playback) in mediaInfo["playback_list"].array.enumerated() {
            let info = playback["play_info"]
            let url = info["url"].string
            guard !url.isEmpty else { continue }
            let meta = playback["meta"]
            let w = info["width"].int
            let h = info["height"].int
            let hevc = DomesticVariant.isHEVC(info["video_codecs"].string + " " + meta["video_codecs"].string)
            let label = DomesticVariant.label(width: w, height: h, hevc: hevc,
                                              fallback: meta.string("quality_label", "quality_desc", "label"))
            let isVideoFile = w * h > 0 && !info["mime"].string.lowercased().hasPrefix("audio") && !url.contains(".m3u8")
            entries.append(Entry(variant: DomesticVariant(url: https(url), label: label, size: info["size"].int64),
                                 pixels: w * h, hevc: hevc, order: i, isVideoFile: isVideoFile))
        }
        // Default quality same as before: the first with the largest resolution
        var best: Entry?
        for e in entries where e.pixels > (best?.pixels ?? -1) { best = e }
        if let best {
            let rest = entries.filter { $0.order != best.order && $0.isVideoFile }.sorted { a, b in
                if a.pixels != b.pixels { return a.pixels > b.pixels }
                if a.hevc != b.hevc { return !a.hevc }
                return a.order < b.order
            }
            let list = DomesticVariant.normalized([best.variant] + rest.map(\.variant))
            let alts = Array(list.dropFirst())
            return WeiboMediaRef(url: best.variant.url, kind: .video, ext: "mp4", quality: alts.isEmpty ? "" : best.variant.label,
                                 variants: alts, size: best.variant.size)
        }
        let fallback = mediaInfo.string("mp4_720p_mp4", "mp4_hd_url", "mp4_sd_url", "stream_url_hd", "stream_url")
        guard !fallback.isEmpty else { return nil }
        let keyed = [("mp4_720p_mp4", "720P"), ("mp4_hd_url", "HD"), ("mp4_sd_url", "SD")]
        let others = keyed.compactMap { pair -> DomesticVariant? in
            let u = mediaInfo[pair.0].string
            return u.isEmpty ? nil : DomesticVariant(url: https(u), label: pair.1)
        }
        let defaultLabel = keyed.first(where: { mediaInfo[$0.0].string == fallback })?.1 ?? ""
        let list = DomesticVariant.normalized([DomesticVariant(url: https(fallback), label: defaultLabel)] + others)
        let alts = Array(list.dropFirst())
        return WeiboMediaRef(url: https(fallback), kind: .video, ext: "mp4", quality: alts.isEmpty ? "" : defaultLabel, variants: alts)
    }

    /// Intermediate form → VideoMedia: no numbering for a single media item; live videos share the previous image's number (_live suffix);
    /// videos with other qualities expand into a quality group (default first, others with a quality suffix in the file name)
    static func medias(_ refs: [WeiboMediaRef], base: String, headers: [String: String]) -> [VideoMedia] {
        var out: [VideoMedia] = []
        var index = 0
        for (position, ref) in refs.enumerated() {
            let stem: String
            if refs.count == 1 {
                stem = base
            } else if ref.isLive && index > 0 {
                stem = "\(base)_\(index)_live"
            } else {
                index += 1
                stem = "\(base)_\(index)"
            }
            if ref.variants.isEmpty {
                out.append(VideoMedia(url: ref.url, kind: ref.kind, fileName: "\(stem).\(ref.ext)", headers: headers, quality: ref.quality))
            } else {
                let list = [DomesticVariant(url: ref.url, label: ref.quality, size: ref.size)] + ref.variants
                out += DomesticVariant.medias(list, base: stem, ext: ref.ext, group: "video\(position + 1)", kind: ref.kind, headers: headers)
            }
        }
        return out
    }

    static func imageExt(_ url: String) -> String {
        let last = url.substringBefore("?").substringAfterLast("/")
        let e = last.contains(".") ? last.substringAfterLast(".").lowercased() : ""
        return ["jpg", "jpeg", "png", "gif", "webp"].contains(e) ? e : "jpg"
    }

    private func parseFid(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        var headers: [(String, String)] = [("Referer", "https://h5.video.weibo.com/show/\(link.id)"), ("User-Agent", VideoHTTP.uaChrome)]
        if !cookie.isEmpty { headers.append(("Cookie", cookie)) }
        let form = [("data", #"{"Component_Play_Playinfo":{"oid":"\#(link.id)"}}"#)]
        let r = try await VideoHTTP.send(.postForm("https://h5.video.weibo.com/api/component?page=/show/\(link.id)", form, headers: headers))
        try VideoHTTP.requireSuccess(r, "Weibo video")
        let data = r.json?["data"]["Component_Play_Playinfo"] ?? JSON(nil)
        guard data.isObject else { throw VideoParseError(.notFound, "Weibo video data is empty (the post may have been deleted)") }
        let title = data["title"].string
        let base = FileNames.base(title, fallback: "weibo_\(link.id)")
        var medias: [VideoMedia] = []
        let variants = Self.fidVariants(data)
        if !variants.isEmpty {
            medias = DomesticVariant.medias(variants, base: base, headers: mediaHeaders(cookie))
        }
        return VideoParseResult(platform: platform, title: title, author: data["reward"]["user"]["name"].string, avatar: data["reward"]["user"]["profile_image_url"].string,
                                cover: Self.https(data["cover_image"].string), text: Self.clean(data["text"].string),
                                url: link.url, medias: medias)
    }

    /// Video component API: urls is "quality → direct link"; the largest number is the default (same as before), the rest by quality descending; stream_url when missing
    static func fidVariants(_ data: JSON) -> [DomesticVariant] {
        let urls = data["urls"]
        let keys = urls.keys.filter { !urls[$0].string.isEmpty }
        guard let bestKey = keys.max(by: { resolutionRank($0) < resolutionRank($1) }) else {
            let stream = data["stream_url"].string
            return stream.isEmpty ? [] : [DomesticVariant(url: https(stream), label: "")]
        }
        func label(_ key: String) -> String {
            let rank = resolutionRank(key)
            return key.unicodeScalars.contains(where: { $0.value > 127 }) || rank == 0 ? key : "\(rank)P"
        }
        let rest = keys.filter { $0 != bestKey }.sorted { a, b in
            let ra = resolutionRank(a)
            let rb = resolutionRank(b)
            return ra != rb ? ra > rb : a < b
        }
        return DomesticVariant.normalized(([bestKey] + rest).map { DomesticVariant(url: https(urls[$0].string), label: label($0)) })
    }

    static func resolutionRank(_ key: String) -> Int {
        Int(Rx(#"(\d{3,4})"#).first(in: key) ?? "") ?? 0
    }

    static func clean(_ html: String) -> String {
        Rx("<[^>]*>").replacing(in: html, with: "").trimmed
    }

    static func https(_ v: String) -> String {
        if v.isEmpty || v.hasPrefix("http") { return v }
        return v.hasPrefix("//") ? "https:" + v : "https://" + v
    }

    /// `Thu Oct 02 14:39:33 +0800 2025` → seconds
    static func parseTime(_ s: String) -> Int64 {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEE MMM dd HH:mm:ss Z yyyy"
        return f.date(from: s).map { Int64($0.timeIntervalSince1970) } ?? 0
    }

    /// Weibo mid → id: reversed, split into 7-digit groups, each reversed again, base62 encoded (non-final groups padded to 4), groups reversed and joined
    static func mid2id(_ mid: String) -> String {
        let alphabet = Array("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
        func base62(_ n: Int64) -> String {
            if n == 0 { return "0" }
            var v = n
            var s = ""
            while v > 0 { s = String(alphabet[Int(v % 62)]) + s; v /= 62 }
            return s
        }
        let reversed = Array(mid.reversed())
        guard !reversed.isEmpty else { return "" }
        let size = (reversed.count + 6) / 7
        var chunks: [String] = []
        for i in 0..<size {
            let piece = String(reversed[(i * 7)..<min((i + 1) * 7, reversed.count)].reversed())
            var enc = base62(Int64(piece) ?? 0)
            if i < size - 1 && enc.count < 4 { enc = String(repeating: "0", count: 4 - enc.count) + enc }
            chunks.append(enc)
        }
        return chunks.reversed().joined()
    }
}
