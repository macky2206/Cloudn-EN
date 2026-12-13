// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on YunX's (AGPL-3.0) BilibiliParser; the dynamics / opus part is based on ParseHub's (MIT, z-mio/ParseHub) bilibili parser.
import Foundation

/// Bilibili: when signed in, prefer DASH HD (separate audio/video tracks, muxed on iOS with AVFoundation after download),
/// otherwise fall back to the `fnval=1` single-file mp4 direct link (lower quality).
struct BilibiliParser: VideoParser {
    let platform = VideoPlatform.bilibili

    static let viewURL = "https://api.bilibili.com/x/web-interface/view"
    static let playURL = "https://api.bilibili.com/x/player/playurl"
    static let navURL = "https://api.bilibili.com/x/web-interface/nav"

    static func headers(_ cookie: String) -> [String: String] {
        var h = ["User-Agent": VideoHTTP.uaChrome, "Referer": "https://www.bilibili.com/"]
        if !cookie.isEmpty { h["Cookie"] = cookie }
        return h
    }

    static func nickname(cookie: String) async -> String? {
        guard !cookie.isEmpty, let json = try? await VideoHTTP.getJSON(navURL, headers: headers(cookie), what: "Bilibili login check"),
              json["data"]["isLogin"].bool else { return nil }
        let name = json["data"]["uname"].string
        return name.isEmpty ? "Bilibili user" : name
    }

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        if link.kind == "dynamic" { return try await parseDynamic(link, cookie: cookie) }
        if link.kind == "article" { return try await parseArticle(link, cookie: cookie) }
        return try await parseVideo(link, cookie: cookie)
    }

    private func parseVideo(_ link: DetectedVideoLink, cookie userCookie: String) async throws -> VideoParseResult {
        // Anonymous access (especially from overseas IPs) without buvid3 gets 412 from the view API directly: add an anonymous fingerprint, keeping the user's own cookie as-is
        var cookie = userCookie
        if (CookieUtil.value(of: "buvid3", in: cookie) ?? "").isEmpty, let ids = await Self.buvid() {
            cookie = CookieUtil.setting("buvid3", ids.b3, in: cookie)
            if !ids.b4.isEmpty && (CookieUtil.value(of: "buvid4", in: cookie) ?? "").isEmpty {
                cookie = CookieUtil.setting("buvid4", ids.b4, in: cookie)
            }
        }
        let requestCookie = cookie
        let query = link.id.lowercased().hasPrefix("bv") ? "bvid=\(link.id)" : "aid=\(link.id.dropFirst(2))"
        let view = try await VideoHTTP.getJSON("\(Self.viewURL)?\(query)", headers: Self.headers(requestCookie), what: "Bilibili video info")
        guard view["code"].int == 0 else {
            throw VideoParseError(.notFound, "The Bilibili video info API returned code=\(view["code"].int) \(view["message"].string)")
        }
        let data = view["data"]
        let bvid = data["bvid"].string
        // Multi-part videos: take the part given by ?p= in the link
        let explicitPage = Rx(#"[?&]p=(\d+)"#).first(in: link.url)
        let pageIndex = max(0, (Int(explicitPage ?? "1") ?? 1) - 1)
        let pages = data["pages"].array
        let page = pageIndex < pages.count ? pages[pageIndex] : pages.first ?? JSON(nil)
        let cid = page["cid"].int64 > 0 ? page["cid"].int64 : data["cid"].int64
        guard !bvid.isEmpty, cid > 0 else { throw VideoParseError(.unknown, "Bilibili video info is missing bvid/cid") }

        var title = data["title"].string
        if pages.count > 1 { title += " P\(pageIndex + 1) \(page["part"].string)" }
        let base = FileNames.base(title, fallback: "bilibili_\(bvid)")

        // The subtitle list (only after login) and video streams don't depend on each other: request at once instead of queuing subtitles after streams
        async let subtitleList = subtitleTracks(bvid: bvid, cid: cid, cookie: requestCookie)

        // DASH separate tracks: list each quality (highest first, as the default), merged after download; when not signed in the highest is usually only 480P / 720P
        var medias: [VideoMedia] = []
        if let choices = try? await dashChoices(bvid: bvid, cid: cid, cookie: requestCookie) {
            for (i, c) in choices.enumerated() {
                let label = Self.qualityLabel(c.quality) + (c.hevc ? " · HEVC" : "")
                let name = i == 0 ? "\(base).mp4" : "\(base)_\(FileNames.base(label, fallback: "\(c.quality)")).mp4"
                medias.append(VideoMedia(url: c.video, kind: .video, fileName: name, headers: Self.headers(requestCookie),
                                         quality: label, audioURL: c.audio, variantGroup: "video"))
            }
        }
        var media: VideoMedia?
        if medias.isEmpty {
            let play = try await VideoHTTP.getJSON(
                "\(Self.playURL)?bvid=\(bvid)&cid=\(cid)&qn=80&fnval=1&fnver=0&fourk=1&platform=html5&high_quality=1",
                headers: Self.headers(requestCookie), what: "Bilibili direct link")
            let first = play["data"]["durl"][0]
            let url = first["url"].string
            guard !url.isEmpty else {
                throw VideoParseError(.unsupported, "Bilibili returned no downloadable video stream (possibly anime/paid content)")
            }
            media = VideoMedia(url: url, kind: .video, fileName: "\(base).mp4", size: first["size"].int64 > 0 ? first["size"].int64 : -1,
                               headers: Self.headers(requestCookie), quality: Self.qualityLabel(play["data"]["quality"].int))
        }
        let owner = data["owner"]
        let collection = Self.collection(data, explicitPage: explicitPage != nil)
        let subtitles = await subtitleList
        return VideoParseResult(platform: platform, title: collection.title ?? title, author: owner["name"].string,
                                avatar: owner["face"].string, cover: data["pic"].string, text: data["desc"].string,
                                timestamp: data["pubdate"].int64, url: "https://www.bilibili.com/video/\(bvid)",
                                medias: medias.isEmpty ? (media.map { [$0] } ?? []) : medias, notice: collection.notice,
                                entries: collection.entries, subtitles: subtitles)
    }

    struct DashChoice: Equatable {
        let video: String
        let audio: String
        let quality: Int
        let hevc: Bool
    }

    /// fnval=4048 asks for HDR / 4K / Dolby Vision / 8K / AV1 all at once; qn=127 asks for the highest
    private func dashChoices(bvid: String, cid: Int64, cookie: String) async throws -> [DashChoice] {
        let json = try await VideoHTTP.getJSON("\(Self.playURL)?bvid=\(bvid)&cid=\(cid)&qn=127&fnval=4048&fnver=0&fourk=1",
                                               headers: Self.headers(cookie), what: "Bilibili DASH direct link")
        return Self.dashChoices(json["data"]["dash"])
    }

    /// One per quality: H.264 preferred at the same quality (codecid 7, best compatibility), HEVC only if not (codecid 12, often the only option for 4K / HDR).
    /// AV1 (codecid 13) isn't chosen: iOS muxing and playback only support it on newer devices. The audio track takes the highest-bitrate AAC
    static func dashChoices(_ dash: JSON) -> [DashChoice] {
        let audios = dash["audio"].array
        guard let audio = audios.max(by: { $0["bandwidth"].int < $1["bandwidth"].int }) else { return [] }
        let audioURL = audio.string("baseUrl", "base_url")
        guard !audioURL.isEmpty else { return [] }
        var best: [Int: (codec: Int, url: String, bandwidth: Int)] = [:]
        for v in dash["video"].array {
            let codec = v["codecid"].int
            guard codec == 7 || codec == 12 else { continue }
            let url = v.string("baseUrl", "base_url")
            guard !url.isEmpty else { continue }
            let id = v["id"].int
            let bandwidth = v["bandwidth"].int
            if let current = best[id] {
                // Same quality: H.264 first; higher bitrate for the same codec
                let better = (codec == 7 && current.codec != 7) || (codec == current.codec && bandwidth > current.bandwidth)
                if !better { continue }
            }
            best[id] = (codec, url, bandwidth)
        }
        return best.keys.sorted(by: >).compactMap { id in
            guard let v = best[id] else { return nil }
            return DashChoice(video: v.url, audio: audioURL, quality: id, hevc: v.codec == 12)
        }
    }

    static func qualityLabel(_ qn: Int) -> String {
        switch qn {
        case 6, 7: return "240P"
        case 16: return "360P"
        case 32: return "480P"
        case 64: return "720P"
        case 74: return "720P60"
        case 80: return "1080P"
        case 112: return "1080P+"
        case 116: return "1080P60"
        case 120: return "4K"
        case 125: return "HDR"
        case 126: return "Dolby Vision"
        case 127: return "8K"
        default: return qn > 0 ? "Quality \(qn)" : ""
        }
    }
}

// MARK: Dynamics / opus (t.bilibili.com, bilibili.com/opus, m.bilibili.com/dynamic)

/// One image in a dynamic; non-empty liveURL means a live photo (with a short video)
struct BiliDynamicPic: Equatable, Sendable {
    let url: String
    let liveURL: String
}

enum BiliDynamicContent: Equatable, Sendable {
    /// Video dynamic: handed to the video parser
    case video(String)
    case pictures([BiliDynamicPic])
    case nothing
}

extension BilibiliParser {
    static let spiURL = "https://api.bilibili.com/x/frontend/finger/spi"
    static let dynamicURL = "https://api.bilibili.com/x/polymer/web-dynamic/v1/detail"

    /// Anonymous fingerprints buvid3 / buvid4: stale values trigger -352 risk control, so fetch fresh each time
    static func buvid() async -> (b3: String, b4: String)? {
        guard let json = try? await VideoHTTP.getJSON(spiURL, headers: ["User-Agent": VideoHTTP.uaChrome], what: "Bilibili fingerprint") else { return nil }
        let b3 = json["data"]["b_3"].string
        let b4 = json["data"]["b_4"].string
        guard !b3.isEmpty else { return nil }
        return (b3: b3, b4: b4)
    }

    func parseDynamic(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        let id = link.id.isEmpty ? (Rx(#"(\d{16,20})"#).first(in: link.url) ?? "") : link.id
        guard !id.isEmpty else { throw VideoParseError(.unsupported, "Couldn't recognize a Bilibili dynamic ID") }
        let headers = await Self.fingerprintedHeaders(cookie, referer: "https://t.bilibili.com/\(id)")
        let url = "https://t.bilibili.com/\(id)"
        let json: JSON
        do {
            json = try await VideoHTTP.getJSON("\(Self.dynamicURL)?timezone_offset=-480&id=\(id)&features=itemOpusStyle",
                                               headers: headers, what: "Bilibili dynamic")
        } catch {
            // When the dynamic API fails, get the opus detail directly (works for both articles and image posts)
            if let full = await Self.fetchOpusArticle(id: id, headers: headers) {
                return try Self.articleResult(full, id: "dynamic_\(id)", url: url, cookie: cookie)
            }
            throw error
        }
        let item = json["data"]["item"]
        guard json["code"].int == 0, item.isObject else {
            if let full = await Self.fetchOpusArticle(id: id, headers: headers) {
                return try Self.articleResult(full, id: "dynamic_\(id)", url: url, cookie: cookie)
            }
            throw Self.dynamicError(code: json["code"].int, message: json["message"].string)
        }
        let content = Self.dynamicContent(item)
        if case .video(let bvid) = content {
            let videoLink = DetectedVideoLink(platform: .bilibili, kind: "video", id: bvid, url: "https://www.bilibili.com/video/\(bvid)")
            return try await parseVideo(videoLink, cookie: cookie)
        }
        // The dynamic API only gives a summary (articles / long posts truncated with "…") and the first few images: get the opus detail for the full text and all images
        let target = Self.contentItem(item)
        let opusID = target["id_str"].string.nilIfBlank ?? id
        var full = await Self.fetchOpusArticle(id: opusID, headers: headers)
        if full == nil, let cvid = Self.articleID(target) {
            full = try? await Self.fetchCVArticle(cvid: cvid, headers: headers)
        }
        var pics: [BiliDynamicPic] = []
        if case .pictures(let p) = content { pics = p }
        return try buildDynamic(item, id: id, pics: pics, full: full, cookie: cookie)
    }

    private func buildDynamic(_ item: JSON, id: String, pics: [BiliDynamicPic], full: BiliOpusArticle?, cookie: String) throws -> VideoParseResult {
        let summary = BiliOpusArticle(title: Self.dynamicTitle(item), author: item["modules"]["module_author"]["name"].string,
                                      face: item["modules"]["module_author"]["face"].string,
                                      timestamp: item["modules"]["module_author"]["pub_ts"].int64,
                                      text: Self.dynamicText(item), pics: Self.dedupePics(pics))
        return try Self.articleResult(Self.merge(summary: summary, full: full), id: "dynamic_\(id)",
                                      url: "https://t.bilibili.com/\(id)", cookie: cookie)
    }

    /// Merge the dynamic summary with the full post: use the full content where available, fill gaps from the summary
    static func merge(summary: BiliOpusArticle, full: BiliOpusArticle?) -> BiliOpusArticle {
        guard let full else { return summary }
        var out = summary
        if !full.title.isEmpty { out.title = full.title }
        if !full.author.isEmpty { out.author = full.author }
        if !full.face.isEmpty { out.face = full.face }
        if full.timestamp > 0 { out.timestamp = full.timestamp }
        if !full.text.isEmpty { out.text = full.text }
        if !full.pics.isEmpty { out.pics = full.pics }
        return out
    }

    /// The dynamic with the body: for reposts, the original dynamic being reposted
    static func contentItem(_ item: JSON) -> JSON {
        item["modules"]["module_dynamic"]["major"].isObject || !item["orig"].isObject ? item : item["orig"]
    }

    /// cv number of an article dynamic (basic.rid_str or major.article.id)
    static func articleID(_ item: JSON) -> String? {
        let major = item["modules"]["module_dynamic"]["major"]
        let fromMajor = major["article"]["id"].string
        if !fromMajor.isEmpty, fromMajor != "0" { return fromMajor }
        if item["type"].string == "DYNAMIC_TYPE_ARTICLE" {
            let rid = item["basic"]["rid_str"].string
            if !rid.isEmpty, rid != "0" { return rid }
        }
        if let cv = Rx(#"read/cv(\d+)"#).first(in: major["opus"]["jump_url"].string) { return cv }
        return nil
    }

    static func dynamicError(code: Int, message: String) -> VideoParseError {
        switch code {
        case -352: return VideoParseError(.blocked, "The Bilibili dynamic API triggered risk control (-352); try again later")
        case 4101152, 4101131, 4101105: return VideoParseError(.notFound, "The Bilibili dynamic doesn't exist or isn't visible (\(code))")
        case -101: return VideoParseError(.unsupported, "This dynamic requires login to view; sign in to Bilibili on the \"Me\" tab first")
        default: return VideoParseError(.unknown, "The Bilibili dynamic API returned code=\(code) \(message)")
        }
    }

    /// Dynamic item → content: image posts take opus.pics (old draw.items), videos take archive.bvid, reposts look at orig
    static func dynamicContent(_ item: JSON) -> BiliDynamicContent {
        let major = item["modules"]["module_dynamic"]["major"]
        guard major.isObject else {
            return item["orig"].isObject ? dynamicContent(item["orig"]) : .nothing
        }
        switch major["type"].string {
        case "MAJOR_TYPE_ARCHIVE":
            let archive = major["archive"]
            let bvid = archive["bvid"].string
            if !bvid.isEmpty { return .video(bvid) }
            let aid = archive["aid"].string
            return aid.isEmpty ? .nothing : .video("av\(aid)")
        case "MAJOR_TYPE_OPUS":
            let pics = major["opus"]["pics"].array.map { BiliDynamicPic(url: $0["url"].string, liveURL: $0["live_url"].string) }
            let valid = pics.filter { !$0.url.isEmpty }
            return valid.isEmpty ? .nothing : .pictures(valid)
        case "MAJOR_TYPE_ARTICLE":
            // Old-style article dynamic: only the cover here; the full text comes from the opus detail / article API
            let pics = major["article"]["covers"].array.map { BiliDynamicPic(url: $0.string, liveURL: "") }
            let valid = pics.filter { !$0.url.isEmpty }
            return valid.isEmpty ? .nothing : .pictures(valid)
        case "MAJOR_TYPE_DRAW":
            let pics = major["draw"]["items"].array.map { BiliDynamicPic(url: $0["src"].string, liveURL: "") }
            let valid = pics.filter { !$0.url.isEmpty }
            return valid.isEmpty ? .nothing : .pictures(valid)
        default:
            return .nothing
        }
    }

    static func dynamicTitle(_ item: JSON) -> String {
        let major = item["modules"]["module_dynamic"]["major"]
        let title = major["opus"]["title"].string.nilIfBlank ?? major["article"]["title"].string
        if title.isEmpty && item["orig"].isObject { return dynamicTitle(item["orig"]) }
        return title
    }

    static func dynamicText(_ item: JSON) -> String {
        let dynamic = item["modules"]["module_dynamic"]
        let summary = dynamic["major"]["opus"]["summary"]["text"].string.trimmed
        if !summary.isEmpty { return summary }
        let articleDesc = dynamic["major"]["article"]["desc"].string.trimmed
        if !articleDesc.isEmpty { return articleDesc }
        let desc = dynamic["desc"]["text"].string.trimmed
        if !desc.isEmpty { return desc }
        return item["orig"].isObject ? dynamicText(item["orig"]) : ""
    }

    /// Images numbered in order; a live photo is immediately followed by a video with the same number
    static func dynamicMedias(_ pics: [BiliDynamicPic], base: String, headers: [String: String]) -> [VideoMedia] {
        var medias: [VideoMedia] = []
        for (i, pic) in pics.enumerated() {
            let name = pics.count == 1 ? base : "\(base)_\(i + 1)"
            medias.append(VideoMedia(url: pic.url, kind: .image, fileName: "\(name).\(fileExt(pic.url, fallback: "jpg"))",
                                     headers: headers, quality: "Original"))
            if !pic.liveURL.isEmpty {
                medias.append(VideoMedia(url: pic.liveURL, kind: .video, fileName: "\(name)_live.\(fileExt(pic.liveURL, fallback: "mp4"))",
                                         headers: headers, quality: "Live"))
            }
        }
        return medias
    }

    static func fileExt(_ url: String, fallback: String) -> String {
        let last = url.substringBefore("?").substringAfterLast("/")
        let e = last.contains(".") ? last.substringAfterLast(".").lowercased() : ""
        return ["jpg", "jpeg", "png", "gif", "webp", "avif", "mp4", "mov"].contains(e) ? e : fallback
    }
}
