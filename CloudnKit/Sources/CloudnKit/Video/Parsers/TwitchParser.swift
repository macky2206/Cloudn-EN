// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on yt-dlp's (Unlicense) twitch parser.
import Foundation

/// Twitch: only clips and VODs are supported, not live streams.
/// - Clips: GQL (the website's public Client-ID) for videoQualities + playbackAccessToken; append sig/token to the direct mp4;
/// - VODs: GQL for videoPlaybackAccessToken, then request the HLS master playlist from usher.ttvnw.net (H.264 only, for best compatibility).
struct TwitchParser: VideoParser {
    let platform = VideoPlatform.twitch

    static let clientID = "kimne78kx3ncx6brgo4mv6wki5h1ko"
    static let gqlURL = "https://gql.twitch.tv/gql"
    static let clipQueryHash = "2db6a3b20eabf510bd3cf465ae2408834b59eb6b8af89ca73ab1486cacecfb63"
    static let playerParams = #"params: {platform: "web", playerBackend: "mediaplayer", playerType: "site"}"#

    struct ClipStream: Equatable {
        let url: String
        let quality: String
    }

    private var mediaHeaders: [String: String] {
        ["User-Agent": VideoHTTP.uaChrome, "Referer": "https://www.twitch.tv/", "Origin": "https://www.twitch.tv"]
    }

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        switch link.kind {
        case "clip": return try await parseClip(link.id)
        case "vod": return try await parseVOD(link.id)
        default: throw VideoParseError(.unsupported, "Twitch live streams and channel pages aren't supported yet; copy a clip or VOD (videos) link")
        }
    }

    // MARK: Clips

    private func parseClip(_ slug: String) async throws -> VideoParseResult {
        guard !slug.isEmpty else { throw VideoParseError(.unsupported, "Couldn't recognize a Twitch clip in the link") }
        // Try the reference implementation's persisted query first; fall back to the equivalent plain query when the hash is outdated
        let persistedQuery: [String: Any] = ["version": 1, "sha256Hash": Self.clipQueryHash]
        let variables: [String: Any] = ["slug": slug]
        let operation: [String: Any] = [
            "operationName": "ShareClipRenderStatus",
            "variables": variables,
            "extensions": ["persistedQuery": persistedQuery] as [String: Any]
        ]
        let persisted: [[String: Any]] = [operation]
        var clip = JSON(nil)
        if let json = try? await gql(persisted) {
            clip = json[0]["data"]["clip"]
        }
        if !clip.isObject || Self.bestClipStream(clip) == nil {
            let json = try await gql(["query": Self.clipQuery(slug: slug)])
            clip = json["data"]["clip"]
            if !clip.isObject {
                if let message = json["errors"][0]["message"].string.nilIfBlank {
                    throw VideoParseError(.unknown, "The Twitch API returned an error: \(message)")
                }
                throw VideoParseError(.notFound, "The Twitch clip doesn't exist or was deleted")
            }
        }
        let streams = Self.clipStreams(clip)
        guard !streams.isEmpty else {
            throw VideoParseError(.unsupported, "This Twitch clip has no downloadable playback URL")
        }

        let title = clip["title"].string
        let base = FileNames.base(title, fallback: "twitch_clip_\(slug)")
        let medias = OverseasVariants.medias(streams.map { OverseasVariants.Option(url: $0.url, quality: $0.quality) },
                                             stem: base, group: "video", headers: mediaHeaders)
        let asset = clip["assets"][0]
        let cover = asset["thumbnailURL"].string.nilIfBlank ?? clip["thumbnailURL"].string
        let broadcaster = clip["broadcaster"]
        return VideoParseResult(platform: platform, title: title, author: broadcaster.string("displayName", "login"),
                                avatar: broadcaster["profileImageURL"].string, cover: cover,
                                timestamp: Self.parseISO8601(clip["createdAt"].string),
                                url: "https://clips.twitch.tv/\(slug)", medias: medias)
    }

    // MARK: VODs

    private func parseVOD(_ id: String) async throws -> VideoParseResult {
        guard !id.isEmpty else { throw VideoParseError(.unsupported, "Couldn't recognize a Twitch VOD ID in the link") }
        let json = try await gql(["query": Self.vodQuery(id: id)])
        let token = json["data"]["videoPlaybackAccessToken"]
        let video = json["data"]["video"]
        guard token.isObject, !token["value"].string.isEmpty else {
            if json["data"].isObject && !video.isObject {
                throw VideoParseError(.notFound, "The Twitch VOD doesn't exist or was deleted")
            }
            if let message = json["errors"][0]["message"].string.nilIfBlank {
                throw VideoParseError(.unknown, "The Twitch API returned an error: \(message)")
            }
            throw VideoParseError(.unknown, "Failed to get the Twitch VOD playback token")
        }

        let playlist = Self.usherURL(id: id, token: token["value"].string, signature: token["signature"].string,
                                     random: Int.random(in: 1_000_000..<10_000_000))
        // Prefetch the master playlist once: restrictions like subscriber-only are reported here as 403 + JSON
        let r = try await OverseasHTTP.send(.get(playlist, headers: mediaHeaders.sortedPairs), site: "Twitch")
        if !r.isSuccess {
            throw Self.usherError(status: r.status, body: r.json ?? JSON(nil))
        }

        let title = video["title"].string
        let base = FileNames.base(title, fallback: "twitch_v\(id)")
        let media = VideoMedia(url: playlist, kind: .video, fileName: "\(base).mp4", isHLS: true, headers: mediaHeaders,
                               quality: "Source (HLS)")
        let owner = video["owner"]
        return VideoParseResult(platform: platform, title: title, author: owner.string("displayName", "login"),
                                avatar: owner["profileImageURL"].string, cover: Self.vodThumbnail(video),
                                timestamp: Self.parseISO8601(video["publishedAt"].string),
                                url: "https://www.twitch.tv/videos/\(id)", medias: [media])
    }

    private func gql(_ body: Any) async throws -> JSON {
        let request = HTTPRequest(url: Self.gqlURL, method: "POST",
                                  headers: [("Client-ID", Self.clientID), ("Content-Type", "text/plain;charset=UTF-8"),
                                            ("User-Agent", VideoHTTP.uaChrome), ("Origin", "https://www.twitch.tv"),
                                            ("Referer", "https://www.twitch.tv/")],
                                  body: JSON.serialize(body))
        let r = try await OverseasHTTP.send(request, site: "Twitch")
        switch r.status {
        case 200..<300: break
        case 429: throw VideoParseError(.blocked, "Too many requests to the Twitch API (HTTP 429); try again later")
        default: throw VideoParseError(.unknown, "Twitch API request failed (HTTP \(r.status))")
        }
        guard let json = r.json else { throw VideoParseError(.unknown, "The Twitch API didn't return valid JSON") }
        return json
    }

    // MARK: Pure logic

    static func clipQuery(slug: String) -> String {
        let s = gqlString(slug)
        return "{ clip(slug: \(s)) { id title createdAt thumbnailURL broadcaster { login displayName } "
            + "playbackAccessToken(\(playerParams)) { signature value } "
            + "videoQualities { quality frameRate sourceURL } } }"
    }

    static func vodQuery(id: String) -> String {
        let s = gqlString(id)
        return "{ video(id: \(s)) { id title publishedAt lengthSeconds previewThumbnailURL(width: 1280, height: 720) "
            + "owner { login displayName } } "
            + "videoPlaybackAccessToken(id: \(s), \(playerParams)) { value signature } }"
    }

    /// GQL string literal (escaping quotes and backslashes)
    static func gqlString(_ s: String) -> String {
        let escaped = s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "\"" + escaped + "\""
    }

    /// Clip: take the highest quality from assets[0] (original landscape ratio) or the older videoQualities, appending sig/token
    static func bestClipStream(_ clip: JSON) -> ClipStream? {
        clipStreams(clip).first
    }

    /// Clip qualities: by (resolution, frame rate) high to low (ties keep original order), each with sig/token appended
    static func clipStreams(_ clip: JSON) -> [ClipStream] {
        var qualities = clip["assets"][0]["videoQualities"].array
        if qualities.isEmpty { qualities = clip["videoQualities"].array }
        var list: [(index: Int, height: Int, fps: Double, item: JSON)] = []
        for (i, q) in qualities.enumerated() where !q["sourceURL"].string.isEmpty {
            list.append((i, Int(q["quality"].string) ?? 0, q["frameRate"].double, q))
        }
        list.sort {
            if $0.height != $1.height { return $0.height > $1.height }
            if $0.fps != $1.fps { return $0.fps > $1.fps }
            return $0.index < $1.index
        }
        let token = clip["playbackAccessToken"]
        let signature = token["signature"].string
        let value = token["value"].string
        return list.map { entry in
            var url = entry.item["sourceURL"].string
            if !signature.isEmpty && !value.isEmpty {
                let sep = url.contains("?") ? "&" : "?"
                url += "\(sep)sig=\(signature.urlQueryEncoded)&token=\(value.urlQueryEncoded)"
            }
            let quality = entry.item["quality"].string
            let fps = Int(saturating: entry.fps.rounded())
            let label = Int(quality) == nil ? quality : (fps > 30 ? "\(quality)P\(fps)" : "\(quality)P")
            return ClipStream(url: url, quality: label)
        }
    }

    static func usherURL(id: String, token: String, signature: String, random: Int) -> String {
        let pairs: [(String, String)] = [
            ("allow_source", "true"), ("allow_audio_only", "true"), ("allow_spectre", "true"), ("p", String(random)),
            ("platform", "web"), ("player", "twitchweb"), ("supported_codecs", "h264"),
            ("playlist_include_framerate", "true"), ("sig", signature), ("token", token)
        ]
        let query = pairs.map { "\($0.0)=\($0.1.urlQueryEncoded)" }.joined(separator: "&")
        return "https://usher.ttvnw.net/vod/\(id).m3u8?\(query)"
    }

    /// usher's error body: `[{"error":"...","error_code":"vod_manifest_restricted"}]`
    static func usherError(status: Int, body: JSON) -> VideoParseError {
        let info = body.isArray ? body[0] : body
        let code = info["error_code"].string
        if code == "vod_manifest_restricted" || code == "unauthorized_entitlements" {
            return VideoParseError(.unsupported, "This Twitch VOD is for channel subscribers only; downloading isn't supported yet")
        }
        let message = info["error"].string
        if status == 404 { return VideoParseError(.notFound, "The Twitch VOD doesn't exist or was deleted") }
        if !message.isEmpty { return VideoParseError(.unknown, "Twitch: \(message) (\(code))") }
        return VideoParseError(.unknown, "Failed to get the Twitch VOD playlist (HTTP \(status))")
    }

    /// VOD cover: skip the 404 placeholder used while processing
    static func vodThumbnail(_ video: JSON) -> String {
        let url = video["previewThumbnailURL"].string
        if url.contains("/404_processing_") { return "" }
        return url
    }

    static func parseISO8601(_ s: String) -> Int64 {
        guard !s.isEmpty else { return 0 }
        let f = ISO8601DateFormatter()
        if let d = f.date(from: s) { return Int64(d.timeIntervalSince1970) }
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return Int64(d.timeIntervalSince1970) }
        return 0
    }
}
