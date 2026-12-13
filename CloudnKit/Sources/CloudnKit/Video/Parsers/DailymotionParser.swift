// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on yt-dlp's (Unlicense) dailymotion parser.
import Foundation

/// Dailymotion: the player metadata API `www.dailymotion.com/player/metadata/video/{xid}`;
/// take the HLS master playlist (application/x-mpegURL) from qualities and let the HLS engine pick the highest bitrate.
/// Short share links `dai.ly/{xid}` are the video ID itself, no expansion needed.
struct DailymotionParser: VideoParser {
    let platform = VideoPlatform.dailymotion

    private var headers: [String: String] {
        ["User-Agent": VideoHTTP.uaChrome, "Referer": "https://www.dailymotion.com/", "Origin": "https://www.dailymotion.com",
         "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8"]
    }

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        let xid = link.id.isEmpty ? (Self.videoID(from: link.url) ?? "") : link.id
        guard !xid.isEmpty else { throw VideoParseError(.unsupported, "Couldn't recognize a Dailymotion video ID in the link") }

        let url = "https://www.dailymotion.com/player/metadata/video/\(xid)?app=com.dailymotion.neon"
        let r = try await OverseasHTTP.send(.get(url, headers: headers.sortedPairs), site: "Dailymotion")
        guard let metadata = r.json, metadata.isObject else {
            switch r.status {
            case 404, 410: throw VideoParseError(.notFound, "The Dailymotion video doesn't exist or was deleted")
            case 403, 429: throw VideoParseError(.blocked, "Dailymotion rejected the request (HTTP \(r.status)); try again later")
            default: throw VideoParseError(.unknown, "Failed to get Dailymotion metadata (HTTP \(r.status))")
            }
        }
        try Self.checkError(metadata)
        let streams = Self.streams(metadata)
        guard !streams.isEmpty else {
            throw VideoParseError(.unsupported, "This Dailymotion video has no downloadable playback URL")
        }

        let title = metadata["title"].string
        let base = FileNames.base(title, fallback: "dailymotion_\(xid)")
        // Per the reference implementation: Dailymotion's m3u8 403s based on request header fingerprints; adding a few random meaningless headers gets around it
        var mediaHeaders = headers
        for (k, v) in Self.randomHeaders() { mediaHeaders[k] = v }
        let options = streams.map { OverseasVariants.Option(url: $0.url, quality: $0.quality, isHLS: $0.isHLS) }
        let medias = OverseasVariants.medias(options, stem: base, group: "video", headers: mediaHeaders)
        let owner = metadata["owner"]
        return VideoParseResult(platform: platform, title: title, author: owner.string("screenname", "username"),
                                avatar: owner.string("avatar_url", "avatar_190_url"), cover: Self.poster(metadata),
                                timestamp: metadata["created_time"].int64, url: "https://www.dailymotion.com/video/\(xid)",
                                medias: medias)
    }

    // MARK: Pure logic

    static func videoID(from url: String) -> String? {
        if let id = Rx(#"dai\.ly/([A-Za-z0-9]+)"#, ignoreCase: true).first(in: url) { return id }
        if let id = Rx(#"dailymotion\.[a-z]{2,3}/(?:(?:embed|crawler|swf)/)?video/([A-Za-z0-9]+)"#, ignoreCase: true).first(in: url) {
            return id
        }
        return Rx(#"dailymotion\.[a-z]{2,3}/player[^\s?]*\?[^\s]*?\bvideo=([A-Za-z0-9]+)"#, ignoreCase: true).first(in: url)
    }

    /// The API reports access restrictions in error (DM007 geo-restriction, private, deleted, etc.)
    static func checkError(_ metadata: JSON) throws {
        let error = metadata["error"]
        guard error.isObject else { return }
        let title = error.string("title", "raw_message", "message")
        let code = error["code"].string
        if code == "DM007" {
            throw VideoParseError(.unsupported, "Dailymotion: this video can't be watched in your region (\(title))")
        }
        let detail = title.isEmpty ? "Video unavailable (\(code))" : title
        throw VideoParseError(.unknown, "Dailymotion: \(detail)")
    }

    /// qualities: prefer the HLS master playlist; without HLS, take the highest-resolution direct mp4
    static func bestStream(_ metadata: JSON) -> (url: String, isHLS: Bool, quality: String)? {
        streams(metadata).first
    }

    /// Selectable qualities: with an HLS master playlist, only that (qualities are split by HLS); otherwise list each direct mp4, highest resolution first
    static func streams(_ metadata: JSON) -> [(url: String, isHLS: Bool, quality: String)] {
        let qualities = metadata["qualities"]
        var hls = ""
        var mp4: [(index: Int, height: Int, url: String)] = []
        for key in qualities.keys.sorted() {
            for item in qualities[key].array {
                let url = item["url"].string.substringBefore("#")
                let type = item["type"].string
                if url.isEmpty || type == "application/vnd.lumberjack.manifest" { continue }
                if type == "application/x-mpegURL" || url.contains(".m3u8") {
                    if hls.isEmpty || key == "auto" { hls = url }
                    continue
                }
                let height = Int(Rx(#"/H264-\d+x(\d+)"#).first(in: url) ?? "") ?? (Int(key) ?? 0)
                mp4.append((mp4.count, height, url))
            }
        }
        if !hls.isEmpty { return [(url: hls, isHLS: true, quality: "HLS")] }
        mp4.sort { $0.height != $1.height ? $0.height > $1.height : $0.index < $1.index }
        return mp4.map { (url: $0.url, isHLS: false, quality: $0.height > 0 ? "\($0.height)P" : "") }
    }

    /// posters / thumbnails map "height → URL"; take the largest
    static func poster(_ metadata: JSON) -> String {
        for field in ["posters", "thumbnails"] {
            let dict = metadata[field]
            var bestKey = -1
            var bestURL = ""
            for key in dict.keys {
                let url = dict[key].string
                let size = Int(key) ?? 0
                if !url.isEmpty && size > bestKey {
                    bestKey = size
                    bestURL = url
                }
            }
            if !bestURL.isEmpty { return bestURL }
        }
        return ""
    }

    /// The reference implementation's blockbuster headers: 2–8 headers of random consonants (won't collide with real header names)
    static func randomHeaders() -> [String: String] {
        let letters = Array("bcdfghjklmnpqrstvwxz")
        func word(_ minLength: Int, _ maxLength: Int) -> String {
            let count = Int.random(in: minLength...maxLength)
            return String((0..<count).map { _ in letters[Int.random(in: 0..<letters.count)] })
        }
        var result: [String: String] = [:]
        for _ in 0..<Int.random(in: 2...8) { result[word(8, 24)] = word(16, 32) }
        return result
    }
}
