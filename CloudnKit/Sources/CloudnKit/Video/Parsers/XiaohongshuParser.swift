// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on YunX's (AGPL-3.0) XhsParser.
import Foundation

/// Xiaohongshu notes: request the share page and take data from the embedded `window.__INITIAL_STATE__`.
///
/// - The web note page blocks all logged-out sessions (302 to `/login` or `/website-login/captcha`), so a login cookie is needed;
/// - The share link's `xsec_token` must be carried as-is, or it also lands on the login wall;
/// - explore and discovery pages have different JSON structures; try explore (desktop UA) first, then discovery (iPhone UA).
struct XiaohongshuParser: VideoParser {
    let platform = VideoPlatform.xiaohongshu

    static let home = "https://www.xiaohongshu.com"
    /// Original image CDN: get the original by image ID without processing specs (no watermark, not compressed to webp)
    static let imageCDN = "https://sns-img-bd.xhscdn.com"
    static let accept = "text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,image/apng,*/*;q=0.8"
    /// Final URL matching these fragments = blocked by the login wall / risk control (not a deleted note)
    static let loginWallMarkers = ["/login", "website-login", "captcha"]
    /// Prefer watermark-free h265
    static let streamOrder = [("h265", "H.265"), ("h264", "H.264"), ("av1", "AV1"), ("h266", "H.266")]

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        do {
            return try await parseExplore(link, cookie: cookie)
        } catch let e as VideoParseError where e.kind == .unsupported {
            // The login wall applies to both paths; switching paths won't get through
            throw e
        } catch {
            return try await parseDiscovery(link, cookie: cookie)
        }
    }

    // MARK: Two kinds of pages

    private func parseExplore(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        let html = try await fetchPage("\(Self.home)/explore/\(link.id)\(Self.query(of: link.url))", headers: exploreHeaders(cookie))
        let state = try Self.initialState(html)
        let note = state["note"]["noteDetailMap"][link.id]["note"]
        guard note.isObject else { throw VideoParseError(.notFound, "The Xiaohongshu page has no data for this note") }
        return try await build(link, note: note, author: note["user"]["nickname"].string, coverCandidates: [], cookie: cookie)
    }

    private func parseDiscovery(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        let html = try await fetchPage("\(Self.home)/discovery/item/\(link.id)\(Self.query(of: link.url))", headers: discoveryHeaders(cookie))
        let root = try Self.initialState(html)["noteData"]
        // discovery nests one more level than explore: noteData.data.noteData
        let note = root["data"]["noteData"]
        guard note.isObject else { throw VideoParseError(.notFound, "The Xiaohongshu share link is invalid or the content was deleted") }
        let preload = root["normalNotePreloadData"]["imagesList"].array.map { $0.string("urlSizeLarge", "url") }.filter { !$0.isEmpty }
        // In the discovery form the nickname field is nickName with a capital N
        return try await build(link, note: note, author: note["user"]["nickName"].string, coverCandidates: preload, cookie: cookie)
    }

    private func build(_ link: DetectedVideoLink, note: JSON, author: String, coverCandidates: [String], cookie: String) async throws -> VideoParseResult {
        let headers = mediaHeaders(cookie)
        let title = note["title"].string
        let base = FileNames.base(title, fallback: "xiaohongshu_\(link.id)")
        let rawImages = note["imageList"].array.map(Self.rawImageURL).filter { !$0.isEmpty }
        var medias: [VideoMedia] = []
        var cover = ""
        var notice = ""
        if Self.pickVideo(note) != nil {
            cover = Self.watermarkFree((coverCandidates.isEmpty ? rawImages : coverCandidates).first ?? "")
            medias += DomesticVariant.medias(Self.videoVariants(note), base: base, headers: headers)
        } else if note["video"].isObject {
            // A video note without a direct link: report a clear error instead of returning the cover as the post's image
            throw VideoParseError(.unknown, "Couldn't get the video's direct link from the Xiaohongshu video note")
        } else {
            let resolved = await resolveImages(rawImages, headers: headers)
            let lives = note["imageList"].array.filter { !Self.rawImageURL($0).isEmpty }.map(Self.liveVideoURL)
            for (i, url) in resolved.urls.enumerated() {
                medias.append(VideoMedia(url: url, kind: .image, fileName: "\(base)_\(i + 1).jpg", headers: headers, quality: "Original"))
                // Live photo: immediately followed by the same-named video with _live, which the app pairs into a Live Photo
                if i < lives.count, !lives[i].isEmpty {
                    medias.append(VideoMedia(url: lives[i], kind: .video, fileName: "\(base)_\(i + 1)_live.mp4", headers: headers, quality: "Live"))
                }
            }
            if resolved.fallbacks > 0 { notice = "\(resolved.fallbacks) images have no usable watermark-free original; using the platform URL instead (may be watermarked)" }
            cover = resolved.urls.first ?? ""
        }
        guard !medias.isEmpty else { throw VideoParseError(.notFound, "The Xiaohongshu note has no downloadable content") }
        return VideoParseResult(platform: .xiaohongshu, title: title, author: author, avatar: note["user"]["avatar"].string,
                                cover: cover, text: note["desc"].string, timestamp: note["time"].int64 / 1000, url: link.url,
                                medias: medias, notice: notice)
    }

    // MARK: Requests

    /// Get the page, first detecting "blocked by the login wall": the page has no data then, and it mustn't be reported as "content doesn't exist"
    private func fetchPage(_ url: String, headers: [String: String]) async throws -> String {
        let r = try await VideoHTTP.send(.get(url, headers: headers.sortedPairs))
        if Self.isLoginWall(r.url) {
            throw VideoParseError(.unsupported, "Xiaohongshu requires login to view note content; sign in to Xiaohongshu on the \"Me\" tab first")
        }
        try VideoHTTP.requireSuccess(r, "Xiaohongshu note")
        return r.text
    }

    static func isLoginWall(_ url: String) -> Bool { loginWallMarkers.contains { url.contains($0) } }

    private func exploreHeaders(_ cookie: String) -> [String: String] {
        var h = ["User-Agent": VideoHTTP.uaChrome, "Accept": Self.accept, "Referer": Self.home + "/"]
        if !cookie.isEmpty { h["Cookie"] = cookie }
        return h
    }

    private func discoveryHeaders(_ cookie: String) -> [String: String] {
        var h = ["User-Agent": VideoHTTP.uaIPhone, "Accept": Self.accept, "Referer": Self.home + "/", "Origin": Self.home,
                 "X-Requested-With": "XMLHttpRequest", "Sec-Fetch-Site": "same-origin", "Sec-Fetch-Mode": "cors", "Sec-Fetch-Dest": "empty"]
        if !cookie.isEmpty { h["Cookie"] = cookie }
        return h
    }

    private func mediaHeaders(_ cookie: String) -> [String: String] {
        var h = ["User-Agent": VideoHTTP.uaChrome, "Referer": Self.home + "/"]
        if !cookie.isEmpty { h["Cookie"] = cookie }
        return h
    }

    /// Validate login state: request the home page with the cookie; logged-out sessions get 302 to the login page (guests also get web_session set, so the cookie name alone isn't enough)
    static func validate(cookie: String) async -> String? {
        guard !cookie.isEmpty,
              let r = try? await HTTPClient.shared.send(.get(home + "/explore", headers: [("User-Agent", VideoHTTP.uaChrome), ("Cookie", cookie)])),
              r.isSuccess, !isLoginWall(r.url) else { return nil }
        return "Xiaohongshu user"
    }

    // MARK: Parsing

    /// The original share link's query string (with xsec_token), carried as-is when rebuilding URLs
    static func query(of url: String) -> String {
        guard let i = url.firstIndex(of: "?") else { return "" }
        let q = String(url[url.index(after: i)...]).substringBefore("#")
        return q.isEmpty ? "" : "?" + q
    }

    /// `window.__INITIAL_STATE__`; the JSON contains bare `undefined`, replaced with null first
    static func initialState(_ html: String) throws -> JSON {
        guard let raw = VideoHTTP.extractInlineJSON(html, key: "window.__INITIAL_STATE__") else {
            throw VideoParseError(.unknown, "The Xiaohongshu page has no note data (possibly blocked by risk control or the page changed)")
        }
        let fixed = Rx(#"(?<=[:\[,])\s*undefined\s*(?=[,\]}])"#).replacing(in: raw, with: "null")
        guard let json = JSON(text: fixed), json.isObject else { throw VideoParseError(.unknown, "Failed to parse the Xiaohongshu page data") }
        return json
    }

    static func pickVideo(_ note: JSON) -> (url: String, quality: String)? {
        let stream = note["video"]["media"]["stream"]
        for (key, label) in streamOrder {
            let first = stream[key][0]
            let url = first.string("masterUrl", "master_url")
            if !url.isEmpty { return (url, label) }
        }
        return nil
    }

    /// Video qualities: the default is the same as pickVideo (H.265 first), the rest are streams per codec / resolution (only H.264 / H.265 listed,
    /// many devices can't play AV1 / H.266), by resolution descending, H.264 first at the same resolution
    static func videoVariants(_ note: JSON) -> [DomesticVariant] {
        guard let picked = pickVideo(note) else { return [] }
        let stream = note["video"]["media"]["stream"]
        struct Entry {
            let variant: DomesticVariant
            let side: Int
            let codecRank: Int
        }
        var entries: [Entry] = []
        var first: DomesticVariant?
        for (key, codec) in streamOrder {
            for item in stream[key].array {
                let url = item.string("masterUrl", "master_url")
                guard !url.isEmpty else { continue }
                let w = item["width"].int
                let h = item["height"].int
                let side = w > 0 && h > 0 ? min(w, h) : max(w, h, 0)
                let label = side > 0 ? (key == "h264" ? "\(side)P" : "\(side)P · \(codec)") : codec
                let v = DomesticVariant(url: url, label: label, size: item["size"].int64)
                if url == picked.url && first == nil { first = v }
                guard key == "h264" || key == "h265" else { continue }
                entries.append(Entry(variant: v, side: side, codecRank: key == "h264" ? 0 : 1))
            }
        }
        entries.sort { a, b in
            if a.side != b.side { return a.side > b.side }
            if a.codecRank != b.codecRank { return a.codecRank < b.codecRank }
            return a.variant.size > b.variant.size
        }
        let head = first ?? DomesticVariant(url: picked.url, label: picked.quality)
        return DomesticVariant.normalized([head] + entries.map(\.variant))
    }

    /// Original URL of an image in the gallery (url Default for explore, url for discovery), watermarked, only used as conversion input
    static func rawImageURL(_ item: JSON) -> String { item.string("urlDefault", "url") }

    /// Live photo video: the imageList item's stream (H.264 first, best compatibility); empty string if not a live photo
    static func liveVideoURL(_ item: JSON) -> String {
        let stream = item["stream"]
        for key in ["h264", "h265"] {
            for entry in stream[key].array {
                let url = entry.string("masterUrl", "master_url")
                if !url.isEmpty { return url }
            }
        }
        return ""
    }

    /// Convert to the watermark-free original: drop the first two path segments after the host (time bucket + hash), then cut the processing spec from "!"; returned as-is if no image ID
    static func watermarkFree(_ raw: String) -> String {
        guard let schemeEnd = raw.range(of: "://") else { return raw }
        let afterHost = raw[schemeEnd.upperBound...].drop(while: { $0 != "/" }).dropFirst()
        let id = afterHost.split(separator: "/", omittingEmptySubsequences: false).dropFirst(2).joined(separator: "/").substringBefore("!")
        return id.isEmpty ? raw : "\(imageCDN)/\(id)"
    }

    /// Convert each to the original and HEAD-probe concurrently: fall back to the original URL on 404 / 410 (better watermarked than undownloadable)
    private func resolveImages(_ raws: [String], headers: [String: String]) async -> (urls: [String], fallbacks: Int) {
        let results = await withTaskGroup(of: (Int, String, Bool).self) { group in
            for (i, raw) in raws.enumerated() {
                group.addTask {
                    let clean = Self.watermarkFree(raw)
                    guard clean != raw else { return (i, raw, false) }
                    let r = try? await HTTPClient.shared.send(HTTPRequest(url: clean, method: "HEAD", headers: headers.sortedPairs))
                    // Only 404 / 410 count: timeouts, 405 etc. don't mean the image is gone
                    if let status = r?.status, status == 404 || status == 410 { return (i, raw, true) }
                    return (i, clean, false)
                }
            }
            var out: [(Int, String, Bool)] = []
            for await r in group { out.append(r) }
            return out.sorted { $0.0 < $1.0 }
        }
        return (results.map(\.1), results.filter(\.2).count)
    }
}
