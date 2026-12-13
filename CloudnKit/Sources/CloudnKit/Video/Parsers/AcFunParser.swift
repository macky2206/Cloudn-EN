// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on YunX's (AGPL-3.0) AcFunParser.
import Foundation

/// AcFun: with ajaxpipe=1 the post page embeds window.videoInfo; ksPlayJson holds the m3u8 for each quality.
struct AcFunParser: VideoParser {
    let platform = VideoPlatform.acfun
    static let referer = "https://www.acfun.cn/"

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        var headers = ["User-Agent": VideoHTTP.uaChrome, "Referer": Self.referer]
        if !cookie.isEmpty { headers["Cookie"] = cookie }
        let html = try await VideoHTTP.getText("https://www.acfun.cn/v/ac\(link.id)?quickViewId=videoInfo_new&ajaxpipe=1",
                                               headers: headers, what: "AcFun video")
        guard let raw = VideoHTTP.extractInlineJSON(html, key: "window.videoInfo") else {
            throw VideoParseError(.notFound, "No videoInfo in the AcFun page (it may have been deleted)")
        }
        guard let info = Self.decodeVideoInfo(raw) else { throw VideoParseError(.unknown, "Failed to parse AcFun video info") }
        let variants = Self.variants(info)
        guard !variants.isEmpty else { throw VideoParseError(.unknown, "AcFun returned no video stream URL") }
        let title = info["title"].string
        return VideoParseResult(
            platform: platform, title: title, author: info["user"]["name"].string, cover: info["coverUrl"].string,
            text: info["description"].string, url: link.url,
            medias: DomesticVariant.medias(variants, base: FileNames.base(title, fallback: "acfun_\(link.id)"), headers: headers))
    }

    /// The embedded JSON returned by ajaxpipe is escaped one extra level: parse as-is first, then restore quotes if that fails
    static func decodeVideoInfo(_ raw: String) -> JSON? {
        if let j = JSON(text: raw), j.isObject { return j }
        let unescaped = raw.replacingOccurrences(of: "\\\\\"", with: "\\\"")
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\\\/", with: "/")
        if let j = JSON(text: unescaped), j.isObject { return j }
        return nil
    }

    /// Take the highest quality (representation is in descending order 4K → 360P)
    static func pickM3U8(_ info: JSON) -> (url: String, quality: String)? {
        variants(info).first.map { (url: $0.url, quality: $0.label) }
    }

    /// m3u8 for each quality (one sub-playlist each, in representation's original order 4K → 360P); the first is the default
    static func variants(_ info: JSON) -> [DomesticVariant] {
        let current = info["currentVideoInfo"]
        let ks = current["ksPlayJson"].isObject ? current["ksPlayJson"] : (JSON(text: current["ksPlayJson"].string) ?? JSON(nil))
        let reps = ks["adaptationSet"][0]["representation"].array.filter { !$0["url"].string.isEmpty }
        return DomesticVariant.normalized(reps.map {
            DomesticVariant(url: $0["url"].string, label: $0.string("qualityLabel", "qualityType"), isHLS: true)
        })
    }
}
