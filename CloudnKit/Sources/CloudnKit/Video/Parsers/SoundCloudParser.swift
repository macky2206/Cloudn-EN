// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on yt-dlp's (Unlicense) soundcloud parser.
import Foundation

/// SoundCloud: single tracks; playlists / albums (sets) list track entries, each parsed separately.
/// 1. client_id: directly in the home page's embedded `__sc_hydration` (apiClient); otherwise download site JS one by one and regex out `client_id:"…"`;
/// 2. `api-v2.soundcloud.com/resolve?url=` resolves the page URL into a track;
/// 3. In media.transcodings prefer progressive mp3, then HLS (aac → mp3 → opus); request its url for the real address.
/// Tracks with only a 30-second preview (snipped, Go+ exclusive) error out. Short share links `on.soundcloud.com/xxx` use the shared short-link expansion.
struct SoundCloudParser: VideoParser {
    let platform = VideoPlatform.soundcloud

    static let apiBase = "https://api-v2.soundcloud.com/"

    struct Transcoding: Equatable {
        let url: String
        let preset: String
        let protocolName: String
        let mimeType: String
        let snipped: Bool

        var isHLS: Bool { protocolName != "progressive" }
    }

    private var headers: [String: String] {
        ["User-Agent": VideoHTTP.uaChrome, "Referer": "https://soundcloud.com/", "Origin": "https://soundcloud.com",
         "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8"]
    }

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        var clientID = try await Self.clientIDCache.get(refresh: false) { try await self.loadClientID() }
        let apiURL = Self.infoURL(kind: link.kind, id: link.id)
        guard !apiURL.isEmpty else { throw VideoParseError(.unsupported, "Couldn't recognize the SoundCloud link") }

        // Refresh once when the client_id expires (401/403)
        var r = try await api(apiURL, clientID: clientID, extra: [])
        if r.status == 401 || r.status == 403 {
            clientID = try await Self.clientIDCache.get(refresh: true) { try await self.loadClientID() }
            r = try await api(apiURL, clientID: clientID, extra: [])
        }
        try Self.check(r, what: "SoundCloud track")
        guard let info = r.json, info.isObject else { throw VideoParseError(.unknown, "The SoundCloud API didn't return valid JSON") }

        let kind = info["kind"].string
        if kind == "playlist" || kind == "system-playlist" {
            return try await parseSet(info, clientID: clientID)
        }
        if kind == "user" { throw VideoParseError(.unsupported, "This is a SoundCloud user page; copy a track link") }
        guard kind == "track" || kind.isEmpty else { throw VideoParseError(.unsupported, "This type of SoundCloud link isn't supported yet") }

        let transcoding = try Self.pickTranscoding(info)
        var extra: [(String, String)] = []
        let auth = info["track_authorization"].string
        if !auth.isEmpty { extra.append(("track_authorization", auth)) }
        let secret = info["secret_token"].string.nilIfBlank ?? Self.secretToken(in: link.id)
        if !secret.isEmpty { extra.append(("secret_token", secret)) }
        let streamResponse = try await api(transcoding.url, clientID: clientID, extra: extra)
        try Self.check(streamResponse, what: "SoundCloud audio URL")
        let streamURL = streamResponse.json?["url"].string ?? ""
        guard !streamURL.isEmpty else { throw VideoParseError(.unknown, "SoundCloud returned no audio URL") }

        let title = info["title"].string
        let trackID = info["id"].string
        let base = FileNames.base(title, fallback: "soundcloud_\(trackID)")
        let ext = Self.fileExtension(transcoding)
        let mediaHeaders = ["User-Agent": VideoHTTP.uaChrome, "Referer": "https://soundcloud.com/"]
        let media = VideoMedia(url: streamURL, kind: .audio, fileName: "\(base).\(ext)", isHLS: transcoding.isHLS,
                               headers: mediaHeaders, quality: Self.qualityLabel(transcoding))
        let user = info["user"]
        return VideoParseResult(platform: platform, title: title, author: user["username"].string,
                                avatar: user["avatar_url"].string, cover: Self.artwork(info),
                                text: info["description"].string, timestamp: Self.parseTime(info["created_at"].string),
                                url: info["permalink_url"].string, medias: [media])
    }

    /// Playlists / albums: only the first few tracks in the response are complete, the rest only have ids; fill them in batches of 50 via `/tracks?ids=`
    private func parseSet(_ info: JSON, clientID: String) async throws -> VideoParseResult {
        let missing = Self.stubTrackIDs(info)
        let playlistID = info["id"].string
        let secret = info["secret_token"].string
        var fetched: [String: JSON] = [:]
        // Progress by track: complete in the response + filled in / total tracks in the playlist
        let total = info["tracks"].array.count
        let complete = total - missing.count
        CollectionProgress.report(fetched: complete, total: total)
        var stopped = false
        for batch in Self.batches(missing, size: 50) {
            if CollectionProgress.isStopRequested {
                stopped = true
                break
            }
            var extra: [(String, String)] = [("ids", batch.joined(separator: ","))]
            if !playlistID.isEmpty { extra.append(("playlistId", playlistID)) }
            if !secret.isEmpty { extra.append(("playlistSecretToken", secret)) }
            guard let r = try? await api(Self.apiBase + "tracks", clientID: clientID, extra: extra), r.isSuccess,
                  let json = r.json else { continue }
            for t in json.array {
                let id = t["id"].string
                if !id.isEmpty { fetched[id] = t }
            }
            CollectionProgress.report(fetched: complete + fetched.count, total: total)
        }
        let entries = Self.setEntries(info, fetched: fetched, resolvedOnly: stopped)
        guard !entries.isEmpty else { throw VideoParseError(.unsupported, "This SoundCloud playlist/album has no tracks") }
        let title = info["title"].string
        let user = info["user"]
        return VideoParseResult(platform: platform, title: title.isEmpty ? "SoundCloud playlist \(playlistID)" : title,
                                author: user["username"].string, avatar: user["avatar_url"].string,
                                cover: Self.artwork(info), text: info["description"].string,
                                timestamp: Self.parseTime(info["created_at"].string), url: info["permalink_url"].string,
                                notice: stopped ? "Loading stopped; listed the \(entries.count) tracks fetched so far" : "", entries: entries)
    }

    private func api(_ url: String, clientID: String, extra: [(String, String)]) async throws -> HTTPResponse {
        var query = [("client_id", clientID)] + extra
        query = query.filter { !$0.1.isEmpty }
        let joined = query.map { "\($0.0)=\($0.1.urlQueryEncoded)" }.joined(separator: "&")
        let sep = url.contains("?") ? "&" : "?"
        return try await OverseasHTTP.send(.get(url + sep + joined, headers: headers.sortedPairs), site: "SoundCloud")
    }

    /// Home page hydration → site JS (reversed; client_id is usually in the last few bundles)
    private func loadClientID() async throws -> String {
        let home = try await OverseasHTTP.send(.get("https://soundcloud.com/", headers: headers.sortedPairs), site: "SoundCloud")
        try Self.check(home, what: "SoundCloud home page")
        let html = home.text
        if let id = Self.clientID(inHydration: html) { return id }
        for src in Self.scriptURLs(in: html).reversed() {
            guard let r = try? await OverseasHTTP.send(.get(src, headers: headers.sortedPairs), site: "SoundCloud"),
                  r.isSuccess else { continue }
            if let id = Self.clientID(inScript: r.text) { return id }
        }
        throw VideoParseError(.unknown, "Couldn't get SoundCloud's client_id; try again later")
    }

    // MARK: client_id cache

    final class ClientIDCache: @unchecked Sendable {
        private let lock = NSLock()
        private var value = ""

        func get(refresh: Bool, loader: @Sendable () async throws -> String) async throws -> String {
            if !refresh, let cached = current(), !cached.isEmpty { return cached }
            let fresh = try await loader()
            store(fresh)
            return fresh
        }

        private func current() -> String? {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        private func store(_ v: String) {
            lock.lock()
            value = v
            lock.unlock()
        }
    }

    static let clientIDCache = ClientIDCache()

    // MARK: Pure logic

    /// Track API URL: page paths go through resolve, api links use the track ID directly
    static func infoURL(kind: String, id: String) -> String {
        guard !id.isEmpty else { return "" }
        if kind == "api" {
            return apiBase + "tracks/" + id
        }
        return apiBase + "resolve?url=" + ("https://soundcloud.com/" + id).urlQueryEncoded
    }

    /// The `s-xxxx` segment in private track share links
    static func secretToken(in path: String) -> String {
        Rx(#"(?:^|/)(s-[A-Za-z0-9]+)$"#).first(in: path) ?? ""
    }

    /// Ids of playlist tracks missing permalink_url / title (id-only placeholders)
    static func stubTrackIDs(_ info: JSON) -> [String] {
        info["tracks"].array.filter { $0["permalink_url"].string.isEmpty || $0["title"].string.isEmpty }
            .map { $0["id"].string }.filter { !$0.isEmpty }
    }

    static func batches(_ ids: [String], size: Int) -> [[String]] {
        guard size > 0 else { return [ids] }
        var out: [[String]] = []
        var i = 0
        while i < ids.count {
            out.append(Array(ids[i..<min(i + size, ids.count)]))
            i += size
        }
        return out
    }

    /// Playlist tracks → entries (filled-in ones preferred); without a page URL use the api-v2 track URL (the link rule kind "api" recognizes it).
    /// resolvedOnly: when the user stops early, only list tracks with complete info
    static func setEntries(_ info: JSON, fetched: [String: JSON], resolvedOnly: Bool = false) -> [VideoEntry] {
        let secret = info["secret_token"].string
        var out: [VideoEntry] = []
        for stub in info["tracks"].array {
            let id = stub["id"].string
            let track = fetched[id] ?? stub
            if resolvedOnly && fetched[id] == nil && (stub["permalink_url"].string.isEmpty || stub["title"].string.isEmpty) { continue }
            var url = track["permalink_url"].string
            if url.isEmpty {
                guard !id.isEmpty else { continue }
                url = apiBase + "tracks/" + id
                if !secret.isEmpty { url += "?secret_token=" + secret }
            }
            let title = track["title"].string.nilIfBlank ?? "SoundCloud \(id)"
            let ms = track["duration"].double
            let hasArt = !track["artwork_url"].string.isEmpty || !track["user"]["avatar_url"].string.isEmpty
            out.append(VideoEntry(title: title, url: url, duration: ms > 0 ? ms / 1000 : nil,
                                  cover: hasArt ? artwork(track) : ""))
        }
        return out
    }

    static func clientID(inHydration html: String) -> String? {
        Rx(#""hydratable"\s*:\s*"apiClient"\s*,\s*"data"\s*:\s*\{\s*"id"\s*:\s*"([0-9a-zA-Z]{32})""#).first(in: html)
    }

    static func clientID(inScript js: String) -> String? {
        Rx(#"client_id\s*:\s*"([0-9a-zA-Z]{32})""#).first(in: js)
            ?? Rx(#"client_id=([0-9a-zA-Z]{32})"#).first(in: js)
    }

    /// `<script src="…">` in the page, only those on SoundCloud's own CDN (sndcdn.com)
    static func scriptURLs(in html: String) -> [String] {
        Rx(#"<script[^>]+src="([^"]+)""#).allMatches(in: html).map { $0[1] }
            .map { VideoHTTP.absolutize(base: "https://soundcloud.com/", $0) }
            .filter { url in
                guard let host = URL(string: url)?.host?.lowercased() else { return false }
                return host == "sndcdn.com" || host.hasSuffix(".sndcdn.com") || host.hasSuffix("soundcloud.com")
            }
    }

    static func transcodings(_ info: JSON) -> [Transcoding] {
        info["media"]["transcodings"].array.compactMap { (t: JSON) -> Transcoding? in
            let url = t["url"].string
            let preset = t["preset"].string
            guard !url.isEmpty, !preset.isEmpty else { return nil }
            var proto = t["format"]["protocol"].string
            if proto.isEmpty { proto = "progressive" }
            let isDRM = proto.hasPrefix("ctr-") || proto.hasPrefix("cbc-")
            if !isDRM && proto != "hls" && url.contains("/hls") { proto = "hls" }
            let snipped = t["snipped"].bool || url.contains("/preview/")
            return Transcoding(url: url, preset: preset, protocolName: proto, mimeType: t["format"]["mime_type"].string,
                               snipped: snipped)
        }
    }

    /// Progressive mp3 first; otherwise HLS (aac → mp3 → opus); skip DRM (ctr-/cbc-), broken abr and 30-second previews
    static func pickTranscoding(_ info: JSON) throws -> Transcoding {
        let all = transcodings(info)
        let usable = all.filter { t in
            let base = t.preset.substringBefore("_")
            let drm = t.protocolName.hasPrefix("ctr-") || t.protocolName.hasPrefix("cbc-") || t.protocolName == "encrypted-hls"
            return !drm && base != "abr" && (t.protocolName == "progressive" || t.protocolName == "hls")
        }
        let full = usable.filter { !$0.snipped }
        let order: [(String, String)] = [
            ("progressive", "mp3"), ("progressive", "aac"), ("hls", "aac"), ("hls", "mp3"), ("progressive", "opus"), ("hls", "opus")
        ]
        for (proto, codec) in order {
            if let t = full.first(where: { $0.protocolName == proto && $0.preset.substringBefore("_") == codec }) { return t }
        }
        if let any = full.first { return any }

        let policy = info["policy"].string
        if !usable.isEmpty || policy == "SNIP" {
            throw VideoParseError(.unsupported, "This track only has a 30-second preview (SoundCloud Go+ exclusive); the full audio can't be downloaded")
        }
        if policy == "BLOCK" {
            throw VideoParseError(.unsupported, "This SoundCloud track isn't available in your region")
        }
        if all.contains(where: { $0.protocolName.hasPrefix("ctr-") || $0.protocolName.hasPrefix("cbc-") }) {
            throw VideoParseError(.unsupported, "This SoundCloud track only offers encrypted (DRM) audio and can't be downloaded")
        }
        throw VideoParseError(.unsupported, "This SoundCloud track has no downloadable audio")
    }

    static func fileExtension(_ t: Transcoding) -> String {
        let codec = t.preset.substringBefore("_")
        switch codec {
        case "mp3": return "mp3"
        case "aac": return "m4a"
        case "opus": return t.isHLS ? "opus" : "ogg"
        default:
            if t.mimeType.contains("mpeg") { return "mp3" }
            if t.mimeType.contains("mp4") { return "m4a" }
            return "mp3"
        }
    }

    /// `mp3_1_0` / `aac_160k` / `opus_0_0` → "MP3", "AAC 160k"…
    static func qualityLabel(_ t: Transcoding) -> String {
        let parts = t.preset.split(separator: "_").map(String.init)
        let codec = (parts.first ?? "").uppercased()
        let rate = parts.first(where: { $0.hasSuffix("k") && Int($0.dropLast()) != nil }) ?? ""
        var label = rate.isEmpty ? codec : "\(codec) \(rate)"
        if t.isHLS { label += " (HLS)" }
        return label
    }

    /// Cover: artwork_url (avatar if missing) swapped for the t500x500 large image
    static func artwork(_ info: JSON) -> String {
        let raw = info["artwork_url"].string.nilIfBlank ?? info["user"]["avatar_url"].string
        guard !raw.isEmpty else { return "" }
        return Rx(#"-(?:large|t\d+x\d+|crop|small|badge|tiny|mini)\.(jpg|png)"#).replacing(in: raw, with: "-t500x500.$1")
    }

    static func parseTime(_ s: String) -> Int64 {
        guard !s.isEmpty else { return 0 }
        let f = ISO8601DateFormatter()
        if let d = f.date(from: s) { return Int64(d.timeIntervalSince1970) }
        let g = DateFormatter()
        g.locale = Locale(identifier: "en_US_POSIX")
        g.dateFormat = "yyyy/MM/dd HH:mm:ss Z"
        return g.date(from: s).map { Int64($0.timeIntervalSince1970) } ?? 0
    }

    static func check(_ r: HTTPResponse, what: String) throws {
        if r.isSuccess { return }
        switch r.status {
        case 404, 410: throw VideoParseError(.notFound, "\(what) doesn't exist or was deleted (HTTP \(r.status))")
        case 401, 403: throw VideoParseError(.unknown, "\(what) access denied (HTTP \(r.status)); possibly a private track or region restriction")
        case 429: throw VideoParseError(.blocked, "Too many requests to SoundCloud (HTTP 429); try again later")
        default: throw VideoParseError(.unknown, "\(what) request failed (HTTP \(r.status))")
        }
    }
}
