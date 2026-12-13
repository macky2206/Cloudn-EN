// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on yt-dlp's (Unlicense) reddit parser.
import Foundation

/// Reddit: post JSON (`/comments/<id>/.json`); when not signed in, get a guest cookie (loid) from old.reddit first, same as yt-dlp.
/// - v.redd.it videos: download HLS directly when the master list has muxed audio/video; newer videos' HLS splits audio into a separate rendition
///   (the download engine only takes the video variant and would have no sound), so use the whole-file mp4 video + audio tracks from DASHPlaylist.mpd and mux them;
///   if neither is available, fall back to fallback_url (no audio).
/// - Galleries: gallery_data sets the order, media_metadata gives i.redd.it originals; images embedded in text posts in body order.
/// - Direct image links / imgur gifv; imgur albums and posts go to ImgurParser.
struct RedditParser: VideoParser {
    let platform = VideoPlatform.reddit

    static let postRx = Rx(#"reddit(?:media)?\.com/(?:(?:r|u|user)/[^/\s?#]+/)?comments/([A-Za-z0-9]+)"#, ignoreCase: true)
    static let shortRx = Rx(#"(?<![A-Za-z0-9.\-])redd\.it/([A-Za-z0-9]+)"#, ignoreCase: true)
    static let vreddRx = Rx(#"v\.redd\.it/([A-Za-z0-9]+)"#, ignoreCase: true)
    static let referer = "https://www.reddit.com/"
    /// Switch to open "gated communities" (same as yt-dlp: _options={"pref_gated_sr_optin": true})
    static let optionsCookie = "%7B%22pref_gated_sr_optin%22%3A%20true%7D"

    /// One media item in a post (plain data, for offline tests)
    struct Item: Equatable {
        enum Kind: Equatable { case image, video, redditVideo }
        let kind: Kind
        /// Direct link of an image / regular video; fallback_url (video only) for v.redd.it videos
        let url: String
        var hls: String = ""
        var dash: String = ""
        var height: Int = 0
        /// nil means the API didn't say
        var hasAudio: Bool?
    }

    /// The download method finally chosen for a v.redd.it video
    struct ResolvedVideo: Equatable {
        let url: String
        var isHLS = false
        var audioURL = ""
        var quality = ""
        /// Only video without an audio track was obtained
        var silent = false
        /// The same video's other qualities (DASH resolutions, high to low, excluding url itself)
        var alternatives: [OverseasVariants.Option] = []

        /// Default quality + others
        var options: [OverseasVariants.Option] {
            [OverseasVariants.Option(url: url, quality: quality, audioURL: audioURL, isHLS: isHLS)] + alternatives
        }
    }

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        var id = link.kind == "share" ? "" : link.id
        var vredd = ""
        if id.isEmpty {
            id = Self.postID(from: link.url) ?? ""
        }
        if id.isEmpty {
            vredd = Self.vreddRx.first(in: link.url) ?? ""
            let target = try await OverseasHTTP.expandShareLink(link.url, until: Self.postRx, site: "Reddit")
            id = Self.postID(from: target) ?? ""
        }
        if id.isEmpty && !vredd.isEmpty {
            // v.redd.it didn't redirect to a post: get the stream by video ID directly
            return try await buildBareVideo(vredd, link: link)
        }
        guard !id.isEmpty else { throw VideoParseError(.unsupported, "Couldn't recognize a Reddit post ID in the link") }

        let post = try await fetchPost(id: id, cookie: cookie)
        let items = Self.items(post)
        if items.isEmpty {
            if let delegated = try await delegateImgur(post) { return delegated }
            if !post["removed_by_category"].string.isEmpty {
                throw VideoParseError(.notFound, "The post was deleted or removed")
            }
            throw VideoParseError(.unsupported, "This content has no downloadable images or videos")
        }
        return try await build(post: post, id: id, items: items)
    }

    // MARK: Requests

    private func fetchPost(id: String, cookie: String) async throws -> JSON {
        var jar = cookie
        if CookieUtil.value(of: "over18", in: jar) == nil { jar = CookieUtil.setting("over18", "1", in: jar) }
        if CookieUtil.value(of: "_options", in: jar) == nil { jar = CookieUtil.setting("_options", Self.optionsCookie, in: jar) }
        let api = "https://www.reddit.com/comments/\(id)/.json?raw_json=1"
        var r = try await OverseasHTTP.send(.get(api, headers: headers(jar: jar)), site: "Reddit")
        if r.json == nil && CookieUtil.value(of: "reddit_session", in: jar) == nil {
            // Blocked when not signed in: get the loid guest cookie from old.reddit first and retry once
            let home = try? await OverseasHTTP.send(.get("https://old.reddit.com/", headers: headers(jar: jar)), site: "Reddit")
            if let home { jar = OverseasHTTP.merge(jar, home.cookies) }
            r = try await OverseasHTTP.send(.get(api, headers: headers(jar: jar)), site: "Reddit")
        }
        guard let json = r.json else {
            switch r.status {
            case 404, 410: throw VideoParseError(.notFound, "The post doesn't exist (HTTP \(r.status))")
            case 403, 429:
                if Self.hasLoginCookie(cookie) {
                    throw VideoParseError(.blocked, "Reddit refused the request (HTTP \(r.status)); try again later. If it keeps failing, sign in to Reddit again on the \"Me\" tab")
                }
                throw VideoParseError(.blocked, "Reddit refused the anonymous request (HTTP \(r.status)); try again later or switch networks. Sign in to Reddit on the \"Me\" tab to avoid guest limits")
            default: throw VideoParseError(.unknown, "Reddit API request failed (HTTP \(r.status))")
            }
        }
        return try Self.postData(json)
    }

    // MARK: Account validation

    static let meURL = "https://www.reddit.com/api/me.json"

    static func hasLoginCookie(_ cookie: String) -> Bool {
        OverseasAccount.looksLoggedIn(.reddit, cookie: cookie)
    }

    static func validate(cookie: String) async -> String? {
        let headers: [(String, String)] = [
            ("Accept", "application/json"), ("Accept-Language", "en-US,en;q=0.9"),
            ("User-Agent", VideoHTTP.uaChrome), ("Cookie", cookie)
        ]
        let request = HTTPRequest.get(meURL, headers: headers)
        return await OverseasAccount.probe(.reddit, cookie: cookie, request) { r in
            Self.probeResult(status: r.status, json: r.json)
        }
    }

    /// When signed in, `{"kind":"t2","data":{"name":…}}`; when not, an empty object `{}`
    static func probeResult(status: Int, json: JSON?) -> OverseasAccount.Probe {
        if status == 401 { return .invalid }
        guard (200..<300).contains(status), let json, json.isObject else { return .unknown }
        let name = json["data"]["name"].string
        if !name.isEmpty { return .valid("u/" + name) }
        let empty = json.dictionary?.isEmpty ?? false
        return empty ? .invalid : .unknown
    }

    private func headers(jar: String) -> [(String, String)] {
        [("Accept", "application/json, text/html;q=0.9, */*;q=0.8"), ("Accept-Language", "en-US,en;q=0.9"),
         ("Cookie", jar), ("User-Agent", VideoHTTP.uaChrome)]
    }

    private var mediaHeaders: [String: String] {
        ["User-Agent": VideoHTTP.uaChrome, "Referer": Self.referer, "Accept": "*/*"]
    }

    private func fetchText(_ url: String) async -> String? {
        let request = HTTPRequest.get(url, headers: mediaHeaders.sortedPairs)
        guard let r = try? await OverseasHTTP.send(request, site: "Reddit"), r.isSuccess else { return nil }
        let text = r.text
        return text.isEmpty ? nil : text
    }

    /// v.redd.it: muxed HLS → DASH whole-file mp4 + audio → fallback_url (silent)
    private func resolve(_ item: Item) async -> ResolvedVideo? {
        let heightLabel = item.height > 0 ? "\(item.height)P" : ""
        if item.hasAudio == false && !item.url.isEmpty {
            return ResolvedVideo(url: item.url, quality: heightLabel)
        }
        var hlsReachable = false
        if !item.hls.isEmpty, let master = await fetchText(item.hls) {
            hlsReachable = true
            if !Self.hlsHasSeparateAudio(master) {
                return ResolvedVideo(url: item.hls, isHLS: true, quality: "HLS")
            }
        }
        if !item.dash.isEmpty, let mpd = await fetchText(item.dash) {
            let tracks = Self.dashTracks(mpd, baseURL: item.dash)
            if !tracks.video.isEmpty {
                let label = tracks.height > 0 ? "\(tracks.height)P" : heightLabel
                let silent = tracks.audio.isEmpty && item.hasAudio == true
                let alternatives = Self.dashVideos(mpd, baseURL: item.dash).filter { $0.url != tracks.video && $0.height > 0 }.map {
                    OverseasVariants.Option(url: $0.url, quality: "\($0.height)P", audioURL: tracks.audio)
                }
                return ResolvedVideo(url: tracks.video, audioURL: tracks.audio, quality: label, silent: silent, alternatives: alternatives)
            }
        }
        if !item.url.isEmpty {
            return ResolvedVideo(url: item.url, quality: heightLabel, silent: item.hasAudio != false)
        }
        if hlsReachable {
            return ResolvedVideo(url: item.hls, isHLS: true, quality: "HLS", silent: true)
        }
        return nil
    }

    /// The post link is an imgur album / post page: handed to the Imgur parser, still shown as Imgur
    private func delegateImgur(_ post: JSON) async throws -> VideoParseResult? {
        let url = Self.unescape(post["url"].string)
        guard let target = ImgurParser.detect(url) else { return nil }
        let link = DetectedVideoLink(platform: .imgur, kind: target.kind, id: target.id, url: url)
        return try await ImgurParser().parse(link, cookie: "")
    }

    // MARK: Assembly

    private func build(post: JSON, id: String, items: [Item]) async throws -> VideoParseResult {
        let title = post["title"].string
        let base = FileNames.base(title, fallback: "reddit_\(id)")
        let single = items.count == 1
        var medias: [VideoMedia] = []
        var silentCount = 0
        for (i, item) in items.enumerated() {
            let stem = single ? base : "\(base)_\(i + 1)"
            switch item.kind {
            case .image:
                let ext = DomesticHTML.imageExtension(item.url)
                medias.append(VideoMedia(url: item.url, kind: .image, fileName: "\(stem).\(ext)", headers: mediaHeaders))
            case .video:
                medias.append(VideoMedia(url: item.url, kind: .video, fileName: "\(stem).mp4", headers: mediaHeaders))
            case .redditVideo:
                guard let v = await resolve(item) else { continue }
                if v.silent { silentCount += 1 }
                medias += OverseasVariants.medias(v.options, stem: stem, group: "video\(i + 1)", headers: mediaHeaders)
            }
        }
        if medias.isEmpty { throw VideoParseError(.unknown, "The video is still processing or its playback URL can't be obtained; try again later") }
        let notice = silentCount > 0 ? "Couldn't get the Reddit video's audio track; the downloaded video may have no sound" : ""
        let permalink = post["permalink"].string
        let url = permalink.isEmpty ? "https://www.reddit.com/comments/\(id)/" : "https://www.reddit.com" + permalink
        let author = post["author"].string
        return VideoParseResult(platform: platform, title: title.isEmpty ? "Reddit \(id)" : title,
                                author: author == "[deleted]" ? "" : author, cover: Self.cover(post),
                                text: post["selftext"].string, timestamp: Int64(saturating: post["created_utc"].double), url: url,
                                medias: medias, notice: notice)
    }

    private func buildBareVideo(_ videoID: String, link: DetectedVideoLink) async throws -> VideoParseResult {
        var item = Item(kind: .redditVideo, url: "")
        item.hls = "https://v.redd.it/\(videoID)/HLSPlaylist.m3u8"
        item.dash = "https://v.redd.it/\(videoID)/DASHPlaylist.mpd"
        guard let v = await resolve(item) else {
            throw VideoParseError(.notFound, "Couldn't get this v.redd.it video; copy the post link and retry")
        }
        let medias = OverseasVariants.medias(v.options, stem: "reddit_\(videoID)", group: "video", headers: mediaHeaders)
        let notice = v.silent ? "Couldn't get the Reddit video's audio track; the downloaded video may have no sound" : ""
        return VideoParseResult(platform: platform, title: "Reddit video \(videoID)", url: link.url, medias: medias, notice: notice)
    }

    // MARK: Pure logic

    static func postID(from url: String) -> String? {
        if let id = postRx.first(in: url) { return id }
        return shortRx.first(in: url)
    }

    /// `.json` response → post data; 403 reasons mapped to readable messages
    static func postData(_ json: JSON) throws -> JSON {
        if json["error"].int == 403 || json["reason"].string.isEmpty == false {
            switch json["reason"].string {
            case "quarantined": throw VideoParseError(.unknown, "This community is quarantined; a Reddit account that has opted in is required to view it. Sign in to Reddit on the \"Me\" tab")
            case "private": throw VideoParseError(.unknown, "This community is private; a Reddit account approved to join is required to view it. Sign in to Reddit on the \"Me\" tab")
            case "banned": throw VideoParseError(.notFound, "This community has been banned")
            default: throw VideoParseError(.blocked, "Reddit denied access (\(json["reason"].string))")
            }
        }
        if json["error"].int == 404 { throw VideoParseError(.notFound, "The post doesn't exist") }
        let post = json[0]["data"]["children"][0]["data"]
        guard post.isObject else { throw VideoParseError(.notFound, "The post doesn't exist or isn't visible") }
        return post
    }

    /// Post → media; if it has none, look at the crossposted original
    static func items(_ post: JSON) -> [Item] {
        let own = ownItems(post)
        if !own.isEmpty { return own }
        for parent in post["crosspost_parent_list"].array {
            let inner = ownItems(parent)
            if !inner.isEmpty { return inner }
        }
        return []
    }

    static func ownItems(_ post: JSON) -> [Item] {
        for key in ["secure_media", "media"] {
            let video = post[key]["reddit_video"]
            if video.isObject, let item = videoItem(video) { return [item] }
        }
        let gallery = galleryItems(post)
        if !gallery.isEmpty { return gallery }
        if let direct = directItem(post["url"].string) { return [direct] }
        let inline = inlineItems(post)
        if !inline.isEmpty { return inline }
        let preview = post["preview"]["reddit_video_preview"]
        if preview.isObject, let item = videoItem(preview) { return [item] }
        if post["post_hint"].string == "image" {
            let src = unescape(post["preview"]["images"][0]["source"]["url"].string)
            if !src.isEmpty { return [Item(kind: .image, url: src)] }
        }
        return []
    }

    /// reddit_video / reddit_video_preview → v.redd.it video item (missing playlists filled in by video ID)
    static func videoItem(_ v: JSON) -> Item? {
        let fallback = unescape(v["fallback_url"].string)
        let hls = unescape(v["hls_url"].string)
        let dash = unescape(v["dash_url"].string)
        if fallback.isEmpty && hls.isEmpty && dash.isEmpty { return nil }
        let videoID = vreddRx.first(in: fallback) ?? ""
        var item = Item(kind: .redditVideo, url: fallback)
        item.hls = hls
        item.dash = dash
        if item.hls.isEmpty && !videoID.isEmpty { item.hls = "https://v.redd.it/\(videoID)/HLSPlaylist.m3u8" }
        if item.dash.isEmpty && !videoID.isEmpty { item.dash = "https://v.redd.it/\(videoID)/DASHPlaylist.mpd" }
        item.height = v["height"].int
        if v["is_gif"].bool {
            item.hasAudio = false
        } else if v.has("has_audio") {
            item.hasAudio = v["has_audio"].bool
        }
        return item
    }

    /// Galleries: gallery_data.items sets the order
    static func galleryItems(_ post: JSON) -> [Item] {
        let meta = post["media_metadata"]
        guard meta.isObject else { return [] }
        var out: [Item] = []
        for entry in post["gallery_data"]["items"].array {
            let mediaID = entry["media_id"].string
            guard !mediaID.isEmpty, let item = metadataItem(meta[mediaID]) else { continue }
            out.append(item)
        }
        return out
    }

    /// Images/videos embedded in a text post body: sorted by order of appearance in the body
    static func inlineItems(_ post: JSON) -> [Item] {
        let meta = post["media_metadata"]
        guard meta.isObject else { return [] }
        let text = (post["selftext"].string + "\n" + post["selftext_html"].string) as NSString
        var keyed: [(pos: Int, key: String)] = []
        for key in meta.keys {
            let r = text.range(of: key)
            let pos = r.location == NSNotFound ? Int.max : r.location
            keyed.append((pos, key))
        }
        keyed.sort { a, b in a.pos == b.pos ? a.key < b.key : a.pos < b.pos }
        var out: [Item] = []
        for entry in keyed {
            if let item = metadataItem(meta[entry.key]) { out.append(item) }
        }
        return out
    }

    /// One media_metadata item: Image → i.redd.it original; AnimatedImage → mp4 (or gif); RedditVideo → playlists
    static func metadataItem(_ m: JSON) -> Item? {
        let status = m["status"].string
        if !status.isEmpty && status != "valid" { return nil }
        let mediaID = m["id"].string
        switch m["e"].string {
        case "Image":
            let ext = mimeExtension(m["m"].string)
            if !mediaID.isEmpty && !ext.isEmpty { return Item(kind: .image, url: "https://i.redd.it/\(mediaID).\(ext)") }
            let source = unescape(m["s"]["u"].string)
            return source.isEmpty ? nil : Item(kind: .image, url: source)
        case "AnimatedImage":
            let mp4 = unescape(m["s"]["mp4"].string)
            if !mp4.isEmpty {
                var item = Item(kind: .video, url: mp4)
                item.hasAudio = false
                return item
            }
            let gif = unescape(m["s"]["gif"].string)
            return gif.isEmpty ? nil : Item(kind: .image, url: gif)
        case "RedditVideo":
            let hls = unescape(m["hlsUrl"].string)
            let dash = unescape(m["dashUrl"].string)
            if hls.isEmpty && dash.isEmpty { return nil }
            var item = Item(kind: .redditVideo, url: "")
            item.hls = hls
            item.dash = dash
            item.height = m["y"].int
            return item
        default:
            return nil
        }
    }

    /// The post link itself is a direct image / imgur gifv / mp4 link
    static func directItem(_ raw: String) -> Item? {
        let url = unescape(raw)
        guard let host = URL(string: url)?.host?.lowercased() else { return nil }
        let path = (URL(string: url)?.path ?? "").lowercased()
        if host.hasSuffix("imgur.com") && path.hasSuffix(".gifv") {
            let mp4 = Rx(#"\.gifv(?=$|[?#])"#, ignoreCase: true).replacing(in: url, with: ".mp4")
            return Item(kind: .video, url: mp4)
        }
        if host.hasSuffix("imgur.com") && path.hasSuffix(".mp4") { return Item(kind: .video, url: url) }
        let imageExts = [".jpg", ".jpeg", ".png", ".gif", ".webp"]
        if imageExts.contains(where: { path.hasSuffix($0) }) { return Item(kind: .image, url: url) }
        return nil
    }

    static func mimeExtension(_ mime: String) -> String {
        switch mime.lowercased() {
        case "image/jpg", "image/jpeg": return "jpg"
        case "image/png": return "png"
        case "image/webp": return "webp"
        case "image/gif": return "gif"
        default: return ""
        }
    }

    /// The HLS master list has an audio rendition with a URI: the audio track is separate
    static func hlsHasSeparateAudio(_ master: String) -> Bool {
        for raw in master.components(separatedBy: .newlines) {
            let line = raw.trimmed
            if line.hasPrefix("#EXT-X-MEDIA:") && line.contains("TYPE=AUDIO") && line.contains("URI=") { return true }
        }
        return false
    }

    /// DASH manifest → the highest-quality video BaseURL (whole mp4) and the highest-bitrate audio BaseURL
    static func dashTracks(_ mpd: String, baseURL: String) -> (video: String, height: Int, audio: String) {
        var video = ""
        var videoHeight = -1
        var videoRate = -1
        var audio = ""
        var audioRate = -1
        let repRx = Rx(#"<Representation\b([^>]*)>(.*?)</Representation>"#, dotAll: true)
        let baseRx = Rx(#"<BaseURL>\s*([^<]+?)\s*</BaseURL>"#)
        for chunk in mpd.components(separatedBy: "<AdaptationSet").dropFirst() {
            let header = chunk.substringBefore(">")
            let setIsAudio = header.contains("contentType=\"audio\"") || header.contains("mimeType=\"audio")
            for rep in repRx.allMatches(in: chunk) {
                let attrs = rep[1]
                guard let base = baseRx.first(in: rep[2]) else { continue }
                let url = VideoHTTP.absolutize(base: baseURL, DomesticHTML.unescape(base))
                let rate = Int(Rx(#"\bbandwidth="(\d+)""#).first(in: attrs) ?? "") ?? 0
                let isAudio = setIsAudio || attrs.contains("mimeType=\"audio")
                if isAudio {
                    if rate > audioRate {
                        audioRate = rate
                        audio = url
                    }
                } else {
                    let height = Int(Rx(#"\bheight="(\d+)""#).first(in: attrs) ?? "") ?? 0
                    if height > videoHeight || (height == videoHeight && rate > videoRate) {
                        videoHeight = height
                        videoRate = rate
                        video = url
                    }
                }
            }
        }
        return (video, max(videoHeight, 0), audio)
    }

    /// Video streams in the DASH manifest (whole mp4), the highest bitrate per height, by height high to low
    static func dashVideos(_ mpd: String, baseURL: String) -> [(url: String, height: Int)] {
        var best: [Int: (url: String, rate: Int)] = [:]
        let repRx = Rx(#"<Representation\b([^>]*)>(.*?)</Representation>"#, dotAll: true)
        let baseRx = Rx(#"<BaseURL>\s*([^<]+?)\s*</BaseURL>"#)
        for chunk in mpd.components(separatedBy: "<AdaptationSet").dropFirst() {
            let header = chunk.substringBefore(">")
            if header.contains("contentType=\"audio\"") || header.contains("mimeType=\"audio") { continue }
            for rep in repRx.allMatches(in: chunk) where !rep[1].contains("mimeType=\"audio") {
                guard let base = baseRx.first(in: rep[2]) else { continue }
                let url = VideoHTTP.absolutize(base: baseURL, DomesticHTML.unescape(base))
                let rate = Int(Rx(#"\bbandwidth="(\d+)""#).first(in: rep[1]) ?? "") ?? 0
                let height = Int(Rx(#"\bheight="(\d+)""#).first(in: rep[1]) ?? "") ?? 0
                if let current = best[height], current.rate >= rate { continue }
                best[height] = (url, rate)
            }
        }
        return best.keys.sorted(by: >).compactMap { h in best[h].map { (url: $0.url, height: h) } }
    }

    static func cover(_ post: JSON) -> String {
        let source = unescape(post["preview"]["images"][0]["source"]["url"].string)
        if !source.isEmpty { return source }
        let thumb = post["thumbnail"].string
        return thumb.hasPrefix("http") ? thumb : ""
    }

    /// Without raw_json, URLs in the API are HTML-escaped (&amp;)
    static func unescape(_ s: String) -> String {
        s.contains("&") ? DomesticHTML.unescape(s) : s
    }
}

extension OverseasHTTP {
    /// Expand share short links hop by hop (without downloading the final page) until the URL matches `target` or stops redirecting; returns the last URL reached.
    /// There are often unknown intermediate domains (like api.pinterest.com), so this doesn't use VideoParseService's shared short-link flow.
    static func expandShareLink(_ url: String, until target: Rx, site: String,
                                userAgent: String = VideoHTTP.uaChrome) async throws -> String {
        var current = url
        for _ in 0..<6 {
            if target.matches(current) { return current }
            let request = HTTPRequest.get(current, headers: [("User-Agent", userAgent)], followRedirects: false)
            let r = try await send(request, site: site)
            guard (300..<400).contains(r.status), let location = r.header("Location"), !location.isEmpty else { return current }
            current = VideoHTTP.absolutize(base: current, location)
        }
        return current
    }

    /// The value of `<meta property|name="key" content="...">` in HTML (attribute order doesn't matter)
    static func metaContent(_ key: String, in html: String) -> [String] {
        var out: [String] = []
        for tag in DomesticHTML.openTags("meta", in: html) {
            let name = DomesticHTML.attribute("property", in: tag) ?? DomesticHTML.attribute("name", in: tag) ?? ""
            guard name.lowercased() == key.lowercased(), let content = DomesticHTML.attribute("content", in: tag),
                  !content.isEmpty, !out.contains(content) else { continue }
            out.append(content)
        }
        return out
    }
}
