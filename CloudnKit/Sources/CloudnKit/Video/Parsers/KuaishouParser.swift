// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on YunX's (AGPL-3.0) KuaishouParser.
import Foundation

/// Kuaishou: the mobile post page's SSR window.INIT_STATE (post id → post data), video + gallery.
/// The UA must be iPhone + Referer v.kuaishou.com; a desktop UA gets the SPA page without INIT_STATE.
struct KuaishouParser: VideoParser {
    let platform = VideoPlatform.kuaishou
    /// Fallback route for profile batches (uses the page's own requests when direct GraphQL is asked to verify); not used for single posts
    let extractor: WebPageExtractor?

    init(extractor: WebPageExtractor? = nil) {
        self.extractor = extractor
    }

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        if link.kind == "profile" { return try await parseProfile(link.id, cookie: cookie) }
        var headers = ["User-Agent": VideoHTTP.uaIPhone, "Referer": "https://v.kuaishou.com/"]
        if !cookie.isEmpty { headers["Cookie"] = cookie }
        // Entry pages (short link / short-video / f/code) first follow one redirect to the real post page
        let first = (try? await VideoHTTP.expandRedirect(link.url, headers: headers)) ?? nil
        let pageURL = (first ?? link.url).replacingOccurrences(of: "/fw/long-video/", with: "/fw/photo/")
        // A profile was shared (the short link expands to /fw/user/ or /profile/)
        if let profileID = Self.profileID(in: pageURL) { return try await parseProfile(profileID, cookie: cookie) }
        let html = try await VideoHTTP.getText(pageURL, headers: headers, what: "Kuaishou post page")
        guard let initText = VideoHTTP.extractInlineJSON(html, key: "window.INIT_STATE"), let state = JSON(text: initText) else {
            throw VideoParseError(.unknown, "No post data in the Kuaishou page (the post may have been deleted or the page redesigned)")
        }
        guard let photo = Self.findPhoto(state) else { throw VideoParseError(.unknown, "No post data in the Kuaishou page") }

        let id = link.id.isEmpty ? (Rx(#"/photo/([A-Za-z\d]+)"#).first(in: pageURL) ?? "") : link.id
        let title = photo["caption"].string
        let base = FileNames.base(title, fallback: "kuaishou_\(id)")
        var medias: [VideoMedia] = []
        if let video = Self.firstURL(photo["mainMvUrls"].array) {
            medias += DomesticVariant.medias(Self.videoVariants(photo, main: video), base: base, headers: headers)
        }
        for (i, url) in Self.atlasImages(photo["ext_params"]["atlas"]).enumerated() {
            medias.append(VideoMedia(url: url, kind: .image, fileName: "\(base)_\(i + 1).jpg", headers: headers))
        }
        return VideoParseResult(
            platform: platform, title: title,
            author: photo["userName"].string.replacingOccurrences(of: "\u{3164}", with: "").trimmed,
            avatar: photo["headUrl"].string, cover: Self.firstURL(photo["coverUrls"].array) ?? "",
            timestamp: photo["timestamp"].int64 / 1000, url: link.url, medias: medias)
    }

    /// Take the first value containing photo (JSON objects are unordered, so prefer the one with video/gallery)
    static func findPhoto(_ state: JSON) -> JSON? {
        let photos = state.keys.sorted().map { state[$0]["photo"] }.filter { $0.isObject }
        return photos.first(where: { !$0["mainMvUrls"].array.isEmpty || $0["ext_params"]["atlas"].isObject }) ?? photos.first
    }

    static func firstURL(_ nodes: [JSON]) -> String? {
        nodes.map { $0["url"].string }.first(where: { !$0.isEmpty })
    }

    /// One quality from manifest / manifestH265 (adaptationSet[].representation[], same shape as AcFun's ksPlayJson)
    struct Rendition: Equatable {
        let url: String
        let label: String
        let shortSide: Int
        let hevc: Bool
        let bitrate: Int
        let size: Int64
    }

    /// Qualities in the post data: higher short side first; at the same resolution H.264 first, then higher bitrate first
    static func renditions(_ photo: JSON) -> [Rendition] {
        var out: [Rendition] = []
        for (key, hevc) in [("manifest", false), ("manifestH265", true)] {
            var manifest = photo[key]
            if !manifest.isObject, let parsed = JSON(text: manifest.string), parsed.isObject { manifest = parsed }
            for set in manifest["adaptationSet"].array {
                for rep in set["representation"].array {
                    let url = rep["url"].string
                    guard !url.isEmpty else { continue }
                    let w = rep["width"].int
                    let h = rep["height"].int
                    let label = DomesticVariant.label(width: w, height: h, hevc: hevc,
                                                      fallback: rep.string("qualityType", "qualityLabel").uppercased())
                    let bitrate = rep["avgBitrate"].int > 0 ? rep["avgBitrate"].int : rep["maxBitrate"].int
                    out.append(Rendition(url: url, label: label, shortSide: w > 0 && h > 0 ? min(w, h) : max(w, h, 0), hevc: hevc,
                                         bitrate: bitrate, size: rep["fileSize"].int64))
                }
            }
        }
        return out.sorted { a, b in
            if a.shortSide != b.shortSide { return a.shortSide > b.shortSide }
            if a.hevc != b.hevc { return !a.hevc }
            return a.bitrate > b.bitrate
        }
    }

    /// Video qualities: the default is still the first mainMvUrls address (as before), with the other manifest qualities after it;
    /// the same file with a different CDN domain or signature parameters also counts as a duplicate (compared by path)
    static func videoVariants(_ photo: JSON, main: String) -> [DomesticVariant] {
        let reps = renditions(photo)
        let mainKey = pathKey(main)
        let matched = reps.first(where: { $0.url == main || pathKey($0.url) == mainKey })
        var seen: Set<String> = [mainKey]
        var others: [DomesticVariant] = []
        for r in reps where seen.insert(pathKey(r.url)).inserted {
            others.append(DomesticVariant(url: r.url, label: r.label, size: r.size))
        }
        let defaultLabel = matched?.label ?? (others.isEmpty ? "" : "Default")
        return [DomesticVariant(url: main, label: defaultLabel, size: matched?.size ?? -1)] + others
    }

    static func pathKey(_ url: String) -> String {
        let path = URL(string: url)?.path ?? ""
        return path.isEmpty ? url.substringBefore("?") : path
    }

    static func atlasImages(_ atlas: JSON) -> [String] {
        let cdn = atlas["cdnList"][0]["cdn"].string
        guard !cdn.isEmpty else { return [] }
        return atlas["list"].array.map { $0.string }.filter { !$0.isEmpty }.map { "https://\(cdn)/\($0)" }
    }
}
