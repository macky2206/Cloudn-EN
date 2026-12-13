// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on parse-video's (MIT, wujunwei928/parse-video) cctv and yt-dlp's (Unlicense) cctv parsers.
import Foundation

/// CCTV: take the video GUID from the post page HTML (`var guid = "…"` and a few other forms),
/// then request `vdn.apps.cntv.cn/api/getHttpVideoInfo.do?pid={guid}` (status "001" means success):
/// download hls_url as HLS (the h5e/enc high-bitrate streams in the manifest are frame-scrambled and unusable); without hls_url fall back to the segmented mp4 in video.chapters.
struct CctvParser: VideoParser {
    let platform = VideoPlatform.cctv

    private static let guidPatterns: [Rx] = [
        Rx(#"var\s+guid\s*=\s*["']([\da-fA-F]+)"#),
        Rx(#"videoCenterId(?:["']\s*,|:)\s*["']([\da-fA-F]+)"#),
        Rx(#"changePlayer\s*\(\s*["']([\da-fA-F]+)"#),
        Rx(#"load[Vv]ideo\s*\(\s*["']([\da-fA-F]+)"#),
        Rx(#"var\s+initMyAray\s*=\s*["']([\da-fA-F]+)"#),
        Rx(#"var\s+ids\s*=\s*\[["']([\da-fA-F]+)"#)
    ]

    private var headers: [String: String] { ["User-Agent": VideoHTTP.uaChrome, "Referer": "https://tv.cctv.com/"] }

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        let html = try await VideoHTTP.getText(link.url, headers: headers, what: "CCTV page")
        var guid = Self.guid(fromHTML: html) ?? ""
        if guid.isEmpty, Rx(#"^[\da-fA-F]{32}$"#).matches(link.id) { guid = link.id }
        guard !guid.isEmpty else { throw VideoParseError(.unsupported, "No video found on this CCTV page") }

        let api = "https://vdn.apps.cntv.cn/api/getHttpVideoInfo.do?pid=\(guid)"
        let data = try await VideoHTTP.getJSON(api, headers: headers, what: "CCTV video")
        let status = data["status"].string
        guard status == "001" else {
            let msg = data["title"].string.nilIfBlank ?? status
            throw VideoParseError(.notFound, "CCTV video unavailable (\(msg))")
        }
        let title = data["title"].string
        let base = FileNames.base(title, fallback: "cctv_\(guid)")
        var medias: [VideoMedia] = []
        let hls = data["hls_url"].string
        if !hls.isEmpty {
            medias.append(VideoMedia(url: hls, kind: .video, fileName: "\(base).mp4", isHLS: true, headers: headers))
        } else {
            let parts = Self.chapterURLs(data["video"])
            for (i, url) in parts.enumerated() {
                let name = parts.count == 1 ? "\(base).mp4" : "\(base)_part\(i + 1).mp4"
                medias.append(VideoMedia(url: url, kind: .video, fileName: name, headers: headers))
            }
        }
        guard !medias.isEmpty else { throw VideoParseError(.unsupported, "This content has no downloadable images or videos") }
        let author = data["play_channel"].string.nilIfBlank ?? data["editer_name"].string
        return VideoParseResult(platform: platform, title: title, author: author, cover: data["image"].string,
                                url: link.url, medias: medias)
    }

    // MARK: Pure logic

    static func guid(fromHTML html: String) -> String? {
        for rx in guidPatterns {
            if let g = rx.first(in: html), !g.isEmpty { return g }
        }
        return nil
    }

    /// Segmented mp4 when there's no hls_url: take the highest-quality chapters group (chapters4 > chapters3 > chapters2 > chapters > lowChapters)
    static func chapterURLs(_ video: JSON) -> [String] {
        for key in ["chapters4", "chapters3", "chapters2", "chapters", "lowChapters"] {
            let urls = video[key].array.map { $0["url"].string }.filter { !$0.isEmpty }
            if !urls.isEmpty { return urls }
        }
        return []
    }
}
