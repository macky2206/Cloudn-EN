// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on yt-dlp's (Unlicense) youtube parser (subtitles from extractor/youtube/_video.py, playlists from _tab.py).
import Foundation

// MARK: Subtitles

extension YouTubeParser {
    /// Subtitle tracks in the player response: manual subtitles first, auto-generated (kind == "asr") after; always WebVTT.
    /// Tracks whose URL has the `exp=xpe` / `exp=xpv` experiment flag need a PO Token (same detection as yt-dlp) and are skipped when unavailable
    static func subtitles(_ pr: JSON) -> [SubtitleTrack] {
        let tracks = pr["captions"]["playerCaptionsTracklistRenderer"]["captionTracks"].array
        var manual: [SubtitleTrack] = []
        var automatic: [SubtitleTrack] = []
        var seen = Set<String>()
        for t in tracks {
            let base = t["baseUrl"].string
            guard !base.isEmpty, !captionRequiresPOToken(base) else { continue }
            let isAuto = t["kind"].string == "asr"
            let vss = t["vssId"].string
            var language = t["languageCode"].string
            if language.isEmpty {
                // vssId looks like ".en", "a.en", ".zh-Hans.xyz"
                let trimmed = vss.hasPrefix("a.") ? String(vss.dropFirst(2)) : (vss.hasPrefix(".") ? String(vss.dropFirst()) : vss)
                language = trimmed.substringBefore(".")
            }
            guard !language.isEmpty else { continue }
            let key = (isAuto ? "a|" : "m|") + (vss.isEmpty ? language : vss)
            if seen.contains(key) { continue }
            seen.insert(key)
            var name = text(t["name"]).trimmed
            if name.isEmpty { name = language }
            if isAuto && !name.lowercased().contains("auto") && !name.contains("自动") { name += " (auto-generated)" }
            let track = SubtitleTrack(name: name, language: language, url: captionURL(base), format: .vtt,
                                      headers: mediaHeaders, automatic: isAuto)
            if isAuto {
                automatic.append(track)
            } else {
                manual.append(track)
            }
        }
        return manual + automatic
    }

    /// Complete relative URLs; remove xosf (carries unneeded position info) and set fmt
    static func captionURL(_ base: String, format: String = "vtt") -> String {
        let absolute = base.hasPrefix("/") ? "https://www.youtube.com" + base : base
        let noFragment = absolute.substringBefore("#")
        guard let q = noFragment.firstIndex(of: "?") else { return noFragment + "?fmt=" + format }
        let path = String(noFragment[..<q])
        let query = String(noFragment[noFragment.index(after: q)...])
        var kept: [String] = []
        for pair in query.split(separator: "&") {
            let name = String(pair).substringBefore("=")
            if name == "fmt" || name == "xosf" || name.isEmpty { continue }
            kept.append(String(pair))
        }
        kept.append("fmt=" + format)
        return path + "?" + kept.joined(separator: "&")
    }

    /// yt-dlp: subtitles need a PO Token when the xpe / xpv experiment appears in the `exp` parameter
    static func captionRequiresPOToken(_ base: String) -> Bool {
        let values = Rx(#"[?&]exp=([^&#]*)"#).allMatches(in: base).map { $0[1] }
        return values.contains("xpe") || values.contains("xpv")
    }
}

// MARK: Playlists

extension YouTubeParser {
    static let browseAPI = "https://www.youtube.com/youtubei/v1/browse?prettyPrint=false"
    /// Same as yt-dlp INNERTUBE_CLIENTS["web"]
    static let webClientVersion = "2.20260708.00.00"
    /// Maximum entries listed
    static let playlistLimit = 500

    static func playlistID(from url: String) -> String? {
        Rx(#"[?&]list=([0-9A-Za-z_\-]+)"#).first(in: url)
    }

    /// Mixes (starting with RD) are generated dynamically from watch history and can't be fetched via browse
    static func isMixPlaylist(_ id: String) -> Bool {
        id.hasPrefix("RD") || id.hasPrefix("UL")
    }

    func parsePlaylist(_ link: DetectedVideoLink) async throws -> VideoParseResult {
        let id = link.id.nilIfBlank ?? Self.playlistID(from: link.url) ?? ""
        guard !id.isEmpty else { throw VideoParseError(.unsupported, "Couldn't recognize a YouTube playlist ID in the link") }
        if Self.isMixPlaylist(id) {
            throw VideoParseError(.unsupported, "YouTube Mixes are generated dynamically from watch history and can't be downloaded as a whole; copy the link of a single video in it")
        }

        let first = try await browse(["browseId": "VL" + id], visitorData: "")
        var visitor = first["responseContext"]["visitorData"].string
        let firstPage = Self.playlistPage(first)
        var entries: [VideoEntry] = []
        var seen = Set<String>()
        for e in firstPage.entries where !seen.contains(e.url) {
            seen.insert(e.url)
            entries.append(e)
        }
        if entries.isEmpty, let error = Self.alertError(first) { throw error }
        // The header's "N videos" includes hidden unavailable videos, so it's only a progress reference; anything over the limit counts as the limit
        let total = Self.playlistVideoCount(first).map { min($0, Self.playlistLimit) }
        CollectionProgress.report(fetched: entries.count, total: total)

        var token = firstPage.continuation
        var usedTokens = Set<String>()
        var incomplete = false
        var stopped = false
        while !token.isEmpty && entries.count < Self.playlistLimit && !usedTokens.contains(token) {
            if CollectionProgress.isStopRequested {
                stopped = true
                break
            }
            usedTokens.insert(token)
            let next: JSON
            do {
                next = try await browse(["continuation": token], visitorData: visitor)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                incomplete = true
                break
            }
            let v = next["responseContext"]["visitorData"].string
            if !v.isEmpty { visitor = v }
            let page = Self.playlistPage(next)
            for e in page.entries where !seen.contains(e.url) {
                seen.insert(e.url)
                entries.append(e)
            }
            CollectionProgress.report(fetched: min(entries.count, Self.playlistLimit), total: total)
            token = page.continuation
        }
        let truncated = entries.count >= Self.playlistLimit && (entries.count > Self.playlistLimit || !token.isEmpty)
        if entries.count > Self.playlistLimit { entries = Array(entries.prefix(Self.playlistLimit)) }
        guard !entries.isEmpty else { throw VideoParseError(.unsupported, "This YouTube playlist has no downloadable videos") }

        var notice = ""
        if stopped {
            notice = "Loading stopped; listed the \(entries.count) videos fetched so far"
        } else if truncated {
            notice = "The playlist is long; only the first \(Self.playlistLimit) videos are listed"
        } else if incomplete {
            notice = "The rest of the playlist failed to load; only \(entries.count) videos are listed"
        }
        let info = Self.playlistInfo(first)
        let title = info.title.isEmpty ? "YouTube playlist \(id)" : info.title
        return VideoParseResult(platform: platform, title: title, author: info.author,
                                cover: info.cover.isEmpty ? entries[0].cover : info.cover, text: info.description,
                                url: "https://www.youtube.com/playlist?list=\(id)", notice: notice, entries: entries)
    }

    private func browse(_ fields: [String: Any], visitorData: String) async throws -> JSON {
        let body = Self.browseRequestBody(fields)
        let headers = Self.browseHeaders(visitorData: visitorData)
        let r = try await OverseasHTTP.send(.postJSON(Self.browseAPI, body, headers: headers.sortedPairs), site: "YouTube")
        if r.isSuccess, let json = r.json { return json }
        switch r.status {
        case 429: throw VideoParseError(.blocked, "Too many requests to YouTube (HTTP 429)")
        case 400, 404:
            if let json = r.json, let error = Self.alertError(json) { throw error }
            throw VideoParseError(.notFound, "The YouTube playlist doesn't exist or isn't visible (HTTP \(r.status))")
        case 403: throw VideoParseError(.unknown, "YouTube refused the request (HTTP 403); your network's IP may be flagged; try a different proxy node and retry")
        default: throw VideoParseError(.unknown, "YouTube playlist API request failed (HTTP \(r.status))")
        }
    }

    static func browseRequestBody(_ fields: [String: Any]) -> [String: Any] {
        let client: [String: Any] = ["clientName": "WEB", "clientVersion": webClientVersion,
                                     "hl": "en", "timeZone": "UTC", "utcOffsetMinutes": 0]
        var body: [String: Any] = ["context": ["client": client]]
        for (k, v) in fields { body[k] = v }
        return body
    }

    static func browseHeaders(visitorData: String) -> [String: String] {
        var h = ["X-YouTube-Client-Name": "1", "X-YouTube-Client-Version": webClientVersion,
                 "Origin": "https://www.youtube.com", "Cookie": consentCookie, "User-Agent": VideoHTTP.uaChrome,
                 "Accept-Language": "en-US,en;q=0.9"]
        if !visitorData.isEmpty { h["X-Goog-Visitor-Id"] = visitorData }
        return h
    }

    // MARK: Pure logic: browse responses

    struct PlaylistPage {
        let entries: [VideoEntry]
        /// Next page's continuation token; empty string if none
        let continuation: String
    }

    struct PlaylistInfo {
        let title: String
        let author: String
        let description: String
        let cover: String
    }

    /// Recursively collect values of the given key (dictionaries traversed in key order, arrays in original order)
    static func collect(_ raw: Any?, keys: Set<String>, into out: inout [(String, JSON)]) {
        if let dict = raw as? [String: Any] {
            for k in dict.keys.sorted() {
                let v = dict[k]
                if keys.contains(k) {
                    out.append((k, JSON(v)))
                } else {
                    collect(v, keys: keys, into: &out)
                }
            }
        } else if let arr = raw as? [Any] {
            for v in arr { collect(v, keys: keys, into: &out) }
        }
    }

    /// First page / continuation response → video entries + next page token.
    /// Videos are in playlistVideoRenderer (the new layout may use lockupViewModel with a video contentType);
    /// the next page is in continuationItemRenderer's continuationCommand.token
    static func playlistPage(_ json: JSON) -> PlaylistPage {
        var found: [(String, JSON)] = []
        collect(json.raw, keys: ["playlistVideoRenderer", "playlistPanelVideoRenderer", "lockupViewModel"], into: &found)
        var entries: [VideoEntry] = []
        for (key, r) in found {
            let entry = key == "lockupViewModel" ? lockupEntry(r) : playlistVideoEntry(r)
            if let entry { entries.append(entry) }
        }
        return PlaylistPage(entries: entries, continuation: continuationToken(json))
    }

    static func continuationToken(_ json: JSON) -> String {
        var items: [(String, JSON)] = []
        collect(json.raw, keys: ["continuationItemRenderer", "continuationItemViewModel", "nextContinuationData"], into: &items)
        for (key, item) in items {
            if key == "nextContinuationData" {
                let c = item["continuation"].string
                if !c.isEmpty { return c }
                continue
            }
            var commands: [(String, JSON)] = []
            collect(item.raw, keys: ["continuationCommand"], into: &commands)
            for (_, command) in commands {
                let token = command["token"].string
                if !token.isEmpty { return token }
            }
        }
        return ""
    }

    static func playlistVideoEntry(_ r: JSON) -> VideoEntry? {
        let id = r["videoId"].string
        guard isVideoID(id) else { return nil }
        // Deleted / private videos: isPlayable == false
        if r.has("isPlayable") && !r["isPlayable"].bool { return nil }
        var title = text(r["title"]).trimmed
        if title.isEmpty { title = id }
        var duration: Double?
        let seconds = r["lengthSeconds"].int
        if seconds > 0 {
            duration = Double(seconds)
        } else {
            duration = parseClock(text(r["lengthText"]))
        }
        return VideoEntry(title: title, url: "https://www.youtube.com/watch?v=\(id)", duration: duration,
                          cover: largestImage(r["thumbnail"]["thumbnails"].array, fallbackID: id))
    }

    static func lockupEntry(_ vm: JSON) -> VideoEntry? {
        guard vm["contentType"].string == "LOCKUP_CONTENT_TYPE_VIDEO" else { return nil }
        let id = vm["contentId"].string
        guard isVideoID(id) else { return nil }
        var title = vm["metadata"]["lockupMetadataViewModel"]["title"]["content"].string.trimmed
        if title.isEmpty { title = id }
        let thumb = vm["contentImage"]["thumbnailViewModel"]
        var duration: Double?
        for overlay in thumb["overlays"].array {
            let badges = overlay["thumbnailOverlayBadgeViewModel"]["thumbnailBadges"].array
                + overlay["thumbnailBottomOverlayViewModel"]["badges"].array
            for b in badges {
                if let d = parseClock(b["thumbnailBadgeViewModel"]["text"].string) {
                    duration = d
                    break
                }
            }
            if duration != nil { break }
        }
        return VideoEntry(title: title, url: "https://www.youtube.com/watch?v=\(id)", duration: duration,
                          cover: largestImage(thumb["image"]["sources"].array, fallbackID: id))
    }

    static func largestImage(_ list: [JSON], fallbackID: String) -> String {
        var best = ""
        var bestWidth = -1
        for t in list {
            let url = t["url"].string
            if !url.isEmpty && t["width"].int > bestWidth {
                bestWidth = t["width"].int
                best = url
            }
        }
        return best.isEmpty ? "https://i.ytimg.com/vi/\(fallbackID)/hqdefault.jpg" : best
    }

    /// `1:02:03` / `4:05` → seconds; nil if not clock format
    static func parseClock(_ s: String) -> Double? {
        let t = s.trimmed
        guard !t.isEmpty else { return nil }
        let parts = t.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count >= 2 && parts.count <= 3 else { return nil }
        var total = 0
        for p in parts {
            guard let v = Int(p), v >= 0 else { return nil }
            total = total * 60 + v
        }
        return Double(total)
    }

    static func playlistInfo(_ json: JSON) -> PlaylistInfo {
        let meta = json["metadata"]["playlistMetadataRenderer"]
        let header = json["header"]["playlistHeaderRenderer"]
        let pageHeader = json["header"]["pageHeaderRenderer"]
        let micro = json["microformat"]["microformatDataRenderer"]

        var title = meta["title"].string.trimmed
        if title.isEmpty { title = text(header["title"]).trimmed }
        if title.isEmpty { title = pageHeader["pageTitle"].string.trimmed }
        if title.isEmpty { title = micro["title"].string.trimmed }

        var author = text(header["ownerText"]).trimmed
        if author.isEmpty {
            for item in json["sidebar"]["playlistSidebarRenderer"]["items"].array {
                let owner = text(item["playlistSidebarSecondaryInfoRenderer"]["videoOwner"]["videoOwnerRenderer"]["title"]).trimmed
                if !owner.isEmpty {
                    author = owner
                    break
                }
            }
        }
        if author.isEmpty {
            let rows = pageHeader["content"]["pageHeaderViewModel"]["metadata"]["contentMetadataViewModel"]["metadataRows"].array
            outer: for row in rows {
                for part in row["metadataParts"].array {
                    let content = part["text"]["content"].string.trimmed
                    if content.hasPrefix("by ") {
                        author = String(content.dropFirst(3)).trimmed
                        break outer
                    }
                }
            }
        }
        // "by X and 2 others"
        if let main = Rx(#"^(?:by )?(.+?) and \d+ others?$"#).first(in: author) { author = main }
        if author.hasPrefix("by ") { author = String(author.dropFirst(3)) }

        var description = meta["description"].string
        if description.isEmpty { description = micro["description"].string }
        let thumbs = micro["thumbnail"]["thumbnails"].array
        var cover = ""
        var width = -1
        for t in thumbs where !t["url"].string.isEmpty && t["width"].int > width {
            width = t["width"].int
            cover = t["url"].string
        }
        return PlaylistInfo(title: title, author: author, description: description, cover: cover)
    }

    /// Video count reported by the header (request has hl=en, like "1,234 videos"): old header numVideosText / stats, sidebar stats, new header metadata rows
    static func playlistVideoCount(_ json: JSON) -> Int? {
        let header = json["header"]["playlistHeaderRenderer"]
        var candidates = [text(header["numVideosText"])] + header["stats"].array.map { text($0) }
        for item in json["sidebar"]["playlistSidebarRenderer"]["items"].array {
            candidates += item["playlistSidebarPrimaryInfoRenderer"]["stats"].array.map { text($0) }
        }
        let rows = json["header"]["pageHeaderRenderer"]["content"]["pageHeaderViewModel"]["metadata"]["contentMetadataViewModel"]["metadataRows"].array
        for row in rows {
            candidates += row["metadataParts"].array.map { $0["text"]["content"].string }
        }
        let pattern = Rx(#"^([\d,]+)\s+videos?$"#, ignoreCase: true)
        for c in candidates {
            guard let digits = pattern.first(in: c.trimmed) else { continue }
            if let n = Int(digits.replacingOccurrences(of: ",", with: "")), n > 0 { return n }
        }
        return nil
    }

    /// ERROR in alerts (playlist doesn't exist / private)
    static func alertError(_ json: JSON) -> VideoParseError? {
        for alert in json["alerts"].array {
            for key in alert.keys.sorted() {
                let a = alert[key]
                guard a["type"].string.uppercased() == "ERROR" else { continue }
                let message = text(a["text"]).trimmed
                let suffix = message.isEmpty ? "" : " (\(message))"
                return VideoParseError(.notFound, "The YouTube playlist doesn't exist, was deleted or is private\(suffix)")
            }
        }
        return nil
    }
}
