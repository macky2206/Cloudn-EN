// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on yt-dlp's (Unlicense) vimeo parser.
import Foundation

/// Vimeo: player config JSON (`player.vimeo.com/video/{id}/config`; if unavailable, extract `playerConfig = {...}` from the player page).
/// - With progressive mp4 (request.files.progressive), take the highest quality;
/// - Otherwise HLS: the default CDN's master playlist, with `/sep/video/` (separate audio/video) replaced by `/video/` (muxed), handed to the HLS engine.
/// Unlisted videos need the hash in the link (`vimeo.com/{id}/{hash}` or `?h=hash`).
struct VimeoParser: VideoParser {
    let platform = VideoPlatform.vimeo

    struct Stream: Equatable {
        let url: String
        let isHLS: Bool
        let quality: String
    }

    private var pageHeaders: [String: String] {
        ["User-Agent": VideoHTTP.uaChrome, "Referer": "https://vimeo.com/", "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8"]
    }

    private var mediaHeaders: [String: String] {
        ["User-Agent": VideoHTTP.uaChrome, "Referer": "https://player.vimeo.com/", "Origin": "https://player.vimeo.com"]
    }

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        let id = link.id.isEmpty ? (Self.videoID(from: link.url) ?? "") : link.id
        guard !id.isEmpty else { throw VideoParseError(.unsupported, "Couldn't recognize a Vimeo video ID in the link") }
        let hash = Self.unlistedHash(from: link.url)

        let config = try await fetchConfig(id: id, hash: hash)
        try Self.checkConfig(config)
        let streams = Self.streams(config)
        guard !streams.isEmpty else {
            throw VideoParseError(.unsupported, "This Vimeo video has no downloadable playback URL (it may be a live stream or paid content)")
        }

        let video = config["video"]
        let title = video["title"].string
        let base = FileNames.base(title, fallback: "vimeo_\(id)")
        let options = streams.map { OverseasVariants.Option(url: $0.url, quality: $0.quality, isHLS: $0.isHLS) }
        let medias = OverseasVariants.medias(options, stem: base, group: "video", headers: mediaHeaders)
        let pageURL = hash.isEmpty ? "https://vimeo.com/\(id)" : "https://vimeo.com/\(id)/\(hash)"
        return VideoParseResult(platform: platform, title: title, author: video["owner"]["name"].string,
                                avatar: video["owner"]["img"].string, cover: Self.thumbnail(video), url: pageURL,
                                medias: medias)
    }

    /// Request the JSON config endpoint first; on failure, get the player page and extract the config from the embedded script
    private func fetchConfig(id: String, hash: String) async throws -> JSON {
        let query = hash.isEmpty ? "" : "?h=\(hash)"
        let configURL = "https://player.vimeo.com/video/\(id)/config\(query)"
        let r = try await OverseasHTTP.send(.get(configURL, headers: pageHeaders.sortedPairs), site: "Vimeo")
        if r.isSuccess, let json = r.json, json["video"].isObject || json["view"].int != 0 {
            return json
        }
        if Self.isPrivacyBlocked(r.text) { throw Self.privacyError }

        let playerURL = "https://player.vimeo.com/video/\(id)\(query)"
        let page = try await OverseasHTTP.send(.get(playerURL, headers: pageHeaders.sortedPairs), site: "Vimeo")
        if Self.isPrivacyBlocked(page.text) { throw Self.privacyError }
        if page.isSuccess, let json = Self.playerConfig(in: page.text) {
            return json
        }
        switch max(r.status, page.status) {
        case 404, 410: throw VideoParseError(.notFound, "The Vimeo video doesn't exist or was deleted")
        case 401, 403:
            if hash.isEmpty {
                throw VideoParseError(.unknown, "Vimeo refused the request (HTTP \(max(r.status, page.status))): for an unlisted video, copy the full share link with its hash")
            }
            throw VideoParseError(.blocked, "Vimeo refused the request (HTTP \(max(r.status, page.status))); your network's IP may be restricted")
        case 429: throw VideoParseError(.blocked, "Too many requests to Vimeo (HTTP 429); try again later")
        default: throw VideoParseError(.unknown, "Failed to get the Vimeo player config (HTTP \(r.status))")
        }
    }

    static let privacyError = VideoParseError(.unsupported, "This Vimeo video has privacy restrictions and can only be embedded on sites the author chose; it can't be downloaded directly")

    // MARK: Pure logic

    /// Videos only embeddable on specific sites: can't be fetched without a whitelisted site as Referer
    static func isPrivacyBlocked(_ text: String) -> Bool {
        text.contains("Because of its privacy settings, this video cannot be played here")
            || text.contains("privacy settings, this video cannot be played")
    }

    /// Video ID in the link (vimeo.com/123, vimeo.com/channels/x/123, player.vimeo.com/video/123)
    static func videoID(from url: String) -> String? {
        if let id = Rx(#"player\.vimeo\.com/video/(\d+)"#, ignoreCase: true).first(in: url) { return id }
        // Videos in an album: the first number in the path is the album ID
        if let id = Rx(#"vimeo\.com/(?:showcase|album)/[^/\s?#]+/video/(\d+)"#, ignoreCase: true).first(in: url) { return id }
        return Rx(#"vimeo\.com/(?:[^\s?#]*?/)??(\d+)(?=[/?#]|$)"#, ignoreCase: true).first(in: url)
    }

    /// Unlisted video hash: `vimeo.com/{id}/{hash}` or the `h=` query parameter
    static func unlistedHash(from url: String) -> String {
        if let h = Rx(#"[?&]h=([0-9a-f]+)"#, ignoreCase: true).first(in: url) { return h }
        if let h = Rx(#"vimeo\.com/(?:[^\s?#]*?/)??\d+/([0-9a-f]{10})(?=[/?#]|$)"#, ignoreCase: true).first(in: url) { return h }
        return ""
    }

    /// `window.playerConfig = {...}` in the player page (older pages use `config = {...}`)
    static func playerConfig(in html: String) -> JSON? {
        guard let rx = try? NSRegularExpression(pattern: #"\b(?:playerC|c)onfig\s*=\s*\{"#) else { return nil }
        let ns = html as NSString
        for m in rx.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            let start = m.range.location + m.range.length - 1
            let rest = ns.substring(from: start)
            guard let literal = JSLiteral.parse(rest) else { continue }
            let json = literal.json
            if json["video"].isObject || json["request"].isObject { return json }
        }
        return nil
    }

    /// Error states in the config: view 4 = password required; others with a message are shown verbatim
    static func checkConfig(_ config: JSON) throws {
        switch config["view"].int {
        case 4: throw VideoParseError(.unsupported, "This Vimeo video is password-protected; not supported yet")
        default: break
        }
        if !config["video"].isObject {
            let message = config["message"].string
            if !message.isEmpty { throw VideoParseError(.unknown, "Vimeo: \(message)") }
            throw VideoParseError(.unknown, "The Vimeo player config has no video info")
        }
        let liveStatus = config["video"]["live_event"]["status"].string
        if liveStatus == "started" || liveStatus == "pending" || liveStatus == "active" {
            throw VideoParseError(.unsupported, "Downloading Vimeo live streams isn't supported yet")
        }
    }

    /// Available qualities: with progressive mp4, list all (highest first); otherwise only bestStream
    static func streams(_ config: JSON) -> [Stream] {
        let progressive = progressiveStreams(config)
        if !progressive.isEmpty { return progressive }
        return bestStream(config).map { [$0] } ?? []
    }

    /// Progressive mp4 qualities: by (height, bitrate) high to low, ties keep original order
    static func progressiveStreams(_ config: JSON) -> [Stream] {
        let files = config["request"]["files"].isObject ? config["request"]["files"] : config["video"]["files"]
        var list: [(index: Int, height: Int, bitrate: Int, file: JSON)] = []
        for (i, f) in files["progressive"].array.enumerated() where !f["url"].string.isEmpty {
            list.append((i, f["height"].int, f["bitrate"].int, f))
        }
        list.sort {
            if $0.height != $1.height { return $0.height > $1.height }
            if $0.bitrate != $1.bitrate { return $0.bitrate > $1.bitrate }
            return $0.index < $1.index
        }
        return list.map { item in
            let quality = item.height > 0 ? "\(item.height)P" : item.file["quality"].string.uppercased()
            return Stream(url: item.file["url"].string, isHLS: false, quality: quality)
        }
    }

    /// Take the highest progressive mp4; otherwise HLS (default CDN first, avc_url first: H.264 only, best compatibility)
    static func bestStream(_ config: JSON) -> Stream? {
        let files = config["request"]["files"].isObject ? config["request"]["files"] : config["video"]["files"]
        if let best = progressiveStreams(config).first { return best }

        let hls = files["hls"]
        let cdns = hls["cdns"]
        var candidates: [JSON] = []
        let defaultCDN = hls["default_cdn"].string
        if !defaultCDN.isEmpty && cdns[defaultCDN].isObject { candidates.append(cdns[defaultCDN]) }
        for key in cdns.keys.sorted() where key != defaultCDN { candidates.append(cdns[key]) }
        for cdn in candidates {
            let avc = cdn["avc_url"].string
            let raw = avc.isEmpty ? cdn["url"].string : avc
            guard !raw.isEmpty else { continue }
            return Stream(url: muxedManifest(raw), isHLS: true, quality: "HLS")
        }
        // Archived source file of an ended live stream
        let archive = config["video"]["live_event"]["archive"]
        if archive["status"].string == "done", !archive["source_url"].string.isEmpty {
            return Stream(url: archive["source_url"].string, isHLS: false, quality: "Source file")
        }
        return nil
    }

    /// `/sep/video/` is the separate audio/video manifest (the HLS engine only takes the video track); replace with `/video/` for the muxed manifest
    static func muxedManifest(_ url: String) -> String {
        url.replacingOccurrences(of: "/sep/video/", with: "/video/")
    }

    /// Cover: the largest in thumbs; otherwise base / thumbnail_url
    static func thumbnail(_ video: JSON) -> String {
        let thumbs = video["thumbs"]
        var bestKey = -1
        var bestURL = ""
        for key in thumbs.keys {
            guard let size = Int(key) else { continue }
            let url = thumbs[key].string
            if size > bestKey && !url.isEmpty {
                bestKey = size
                bestURL = url
            }
        }
        if !bestURL.isEmpty { return bestURL }
        return thumbs["base"].string.nilIfBlank ?? video.string("thumbnail_url", "thumbnail")
    }
}
