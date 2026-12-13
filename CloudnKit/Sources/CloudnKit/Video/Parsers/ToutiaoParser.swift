// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on ParseHub's (MIT, z-mio/ParseHub) toutiao parser.
import Foundation

/// Toutiao: the mobile info API (`m.toutiao.com/i{id}/info/v2/`) comes in three forms:
/// - micro posts (data.thread): thread_base.large_image_list originals;
/// - videos (play_auth_token_v2): base64-decode the token to get GetPlayInfoToken, fetch the play list from ByteDance VOD (vod.bytedanceapi.com), pick the highest quality;
/// - articles: `<img src>` in the body HTML and `div.tt-video-box[data-token]` videos.
/// Short share links `toutiao.com/is/xxx` are expanded inside the parser (kind = "share").
struct ToutiaoParser: VideoParser {
    let platform = VideoPlatform.toutiao

    static let idRx = Rx(#"toutiao\.com/(?:(?:article|video|w|group|item)/|a|i)(\d+)"#, ignoreCase: true)

    private var headers: [String: String] { ["User-Agent": VideoHTTP.uaChrome] }
    private var mediaHeaders: [String: String] { ["User-Agent": VideoHTTP.uaChrome, "Referer": "https://www.toutiao.com/"] }

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        var id = link.id
        if link.kind == "share" {
            // Links in share messages are often followed directly by Chinese text: rebuild the short link from the captured code
            let start = link.id.isEmpty ? link.url : "https://m.toutiao.com/is/\(link.id)/"
            id = try await resolveShare(start)
        }
        guard !id.isEmpty else { throw VideoParseError(.unsupported, "Unrecognized Toutiao link") }

        let info = try await VideoHTTP.getJSON("https://m.toutiao.com/i\(id)/info/v2/", headers: headers, what: "Toutiao content")
        let data = info["data"]
        guard data.isObject else { throw VideoParseError(.notFound, "The Toutiao content doesn't exist or was deleted") }

        let author = data["media_user"]["screen_name"].string.nilIfBlank ?? data["source"].string
        let avatar = data["media_user"]["avatar_url"].string
        let pageURL = "https://www.toutiao.com/article/\(id)/"

        if data["thread"].isObject {
            let base = data["thread"]["thread_base"]
            let text = base["content"].string.trimmed
            let fileBase = FileNames.base(String(text.prefix(40)), fallback: "toutiao_\(id)")
            let images = Self.microPostImages(data["thread"])
            var medias: [VideoMedia] = []
            for (i, url) in images.enumerated() {
                medias.append(VideoMedia(url: url, kind: .image, fileName: "\(fileBase)_\(i + 1).\(DomesticHTML.imageExtension(url))",
                                         headers: mediaHeaders, quality: "Original"))
            }
            guard !medias.isEmpty else { throw VideoParseError(.unsupported, "This content has no downloadable images or videos") }
            return VideoParseResult(platform: platform, title: String(text.prefix(40)), author: author, avatar: avatar,
                                    cover: images.first ?? "", text: text, url: "https://www.toutiao.com/w/\(id)/", medias: medias)
        }

        let title = data["title"].string
        let fileBase = FileNames.base(title, fallback: "toutiao_\(id)")
        let token = data["play_auth_token_v2"].string
        if data["biz_tag"].string != "图文" && !token.isEmpty {
            let variants = try await fetchVideo(token: token)
            return VideoParseResult(platform: platform, title: title, author: author, avatar: avatar,
                                    cover: data["poster_url"].string, url: "https://www.toutiao.com/video/\(id)/",
                                    medias: DomesticVariant.medias(variants, base: fileBase, headers: mediaHeaders))
        }

        // Article
        let content = data["content"].string
        var medias: [VideoMedia] = []
        let images = Self.articleImages(content)
        for (i, url) in images.enumerated() {
            medias.append(VideoMedia(url: url, kind: .image, fileName: "\(fileBase)_\(i + 1).\(DomesticHTML.imageExtension(url))",
                                     headers: mediaHeaders))
        }
        let tokens = Self.articleVideoTokens(content)
        for (i, t) in tokens.enumerated() {
            guard let variants = try? await fetchVideo(token: t) else { continue }
            let name = tokens.count == 1 ? fileBase : "\(fileBase)_v\(i + 1)"
            medias += DomesticVariant.medias(variants, base: name, group: "video\(i + 1)", headers: mediaHeaders)
        }
        guard !medias.isEmpty else { throw VideoParseError(.unsupported, "This content has no downloadable images or videos") }
        return VideoParseResult(platform: platform, title: title, author: author, avatar: avatar, cover: images.first ?? "",
                                text: DomesticHTML.text(content), url: pageURL, medias: medias)
    }

    /// Expand short share links hop by hop until landing on an address with a post id
    private func resolveShare(_ url: String) async throws -> String {
        var current = url
        for _ in 0..<5 {
            if let id = Self.idRx.first(in: current) { return id }
            guard let next = try await VideoHTTP.expandRedirect(current, headers: headers) else { break }
            current = next
        }
        if let id = Self.idRx.first(in: current) { return id }
        throw VideoParseError(.unsupported, "Failed to expand the Toutiao share link; copy the full link and try again")
    }

    /// Video qualities (highest first)
    private func fetchVideo(token: String) async throws -> [DomesticVariant] {
        guard let query = Self.playInfoQuery(token: token) else {
            throw VideoParseError(.unknown, "Failed to parse the Toutiao video token")
        }
        let payload = try await VideoHTTP.getJSON("https://vod.bytedanceapi.com/?\(query)", headers: headers, what: "Toutiao video")
        let error = payload["ResponseMetadata"]["Error"]
        if !error.isNull {
            let message = error.isObject ? error.string("Message", "message", "ErrorMessage") : error.string
            throw VideoParseError(.unknown, "Failed to get the Toutiao video URL: \(message.isEmpty ? "unknown error" : message)")
        }
        let variants = Self.playVariants(payload["Result"]["Data"]["PlayInfoList"].array)
        guard !variants.isEmpty else {
            throw VideoParseError(.unknown, "The Toutiao video has no usable playback URL")
        }
        return variants
    }

    // MARK: Pure logic

    /// play_auth_token_v2 / data-token: base64url-encoded JSON; take its GetPlayInfoToken (already a full query string)
    static func playInfoQuery(token: String) -> String? {
        guard let data = Crypto.base64Decode(token), let json = JSON(data: data) else { return nil }
        let query = json["GetPlayInfoToken"].string
        return query.isEmpty ? nil : query
    }

    /// Take the largest by (Height, Size)
    static func bestPlayInfo(_ list: [JSON]) -> (url: String, quality: String)? {
        let usable = list.filter { !$0["MainPlayUrl"].string.isEmpty }
        let best = usable.max { a, b in
            let ha = a["Height"].int
            let hb = b["Height"].int
            if ha != hb { return ha < hb }
            return a["Size"].int64 < b["Size"].int64
        }
        guard let best else { return nil }
        let height = best["Height"].int
        let definition = best["Definition"].string
        let quality = height > 0 ? "\(height)p" : definition
        return (best["MainPlayUrl"].string, quality)
    }

    /// PlayInfoList → qualities: the default matches bestPlayInfo (largest height, size), the rest by resolution descending, H.264 first at the same resolution
    static func playVariants(_ list: [JSON]) -> [DomesticVariant] {
        guard let best = bestPlayInfo(list) else { return [] }
        func variant(_ item: JSON) -> DomesticVariant {
            DomesticVariant(url: item["MainPlayUrl"].string,
                            label: DomesticVariant.label(width: item["Width"].int, height: item["Height"].int,
                                                         hevc: DomesticVariant.isHEVC(item["Codec"].string), fallback: item["Definition"].string),
                            size: item["Size"].int64)
        }
        let usable = list.filter { !$0["MainPlayUrl"].string.isEmpty }
        let first = usable.first(where: { $0["MainPlayUrl"].string == best.url }).map(variant)
            ?? DomesticVariant(url: best.url, label: best.quality)
        var entries: [(item: JSON, side: Int, hevc: Bool)] = []
        for item in usable where item["Height"].int > 0 && item["FileType"].string.lowercased() != "audio" {
            let w = item["Width"].int
            let h = item["Height"].int
            entries.append((item: item, side: w > 0 ? min(w, h) : h, hevc: DomesticVariant.isHEVC(item["Codec"].string)))
        }
        entries.sort { a, b in
            if a.side != b.side { return a.side > b.side }
            if a.hevc != b.hevc { return !a.hevc }
            return a.item["Size"].int64 > b.item["Size"].int64
        }
        return DomesticVariant.normalized([first] + entries.map { variant($0.item) })
    }

    static func microPostImages(_ thread: JSON) -> [String] {
        thread["thread_base"]["large_image_list"].array.map { $0["url"].string }.filter { !$0.isEmpty }
    }

    static func articleImages(_ html: String) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for tag in DomesticHTML.openTags("img", in: html) {
            guard let src = DomesticHTML.attribute("src", in: tag), !src.isEmpty else { continue }
            let url = DomesticHTML.absolute(src)
            if seen.insert(url).inserted { result.append(url) }
        }
        return result
    }

    static func articleVideoTokens(_ html: String) -> [String] {
        DomesticHTML.openTags("div", in: html)
            .filter { ($0.range(of: "tt-video-box") != nil) }
            .compactMap { DomesticHTML.attribute("data-token", in: $0) }
            .filter { !$0.isEmpty }
    }
}
