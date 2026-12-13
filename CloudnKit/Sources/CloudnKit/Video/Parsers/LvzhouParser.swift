// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on parse-video's (MIT, wujunwei928/parse-video) lvzhou parser.
import Foundation

/// Oasis: the H5 share page `m.oasis.weibo.cn/v1/h5/share?sid={sid}` is server-rendered HTML:
/// video from `<video src>`, title from div.status-title, author from div.nickname / a.avatar img, cover from div.video-cover's background image.
/// Without a video, fall back to Sina image-host images in the page (switched to large originals), excluding avatars.
struct LvzhouParser: VideoParser {
    let platform = VideoPlatform.lvzhou

    private var headers: [String: String] { ["User-Agent": VideoHTTP.uaIPhone, "Referer": "https://m.oasis.weibo.cn/"] }

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        let sid = link.id
        guard !sid.isEmpty else { throw VideoParseError(.unsupported, "Unrecognized Oasis link") }
        let pageURL = "https://m.oasis.weibo.cn/v1/h5/share?sid=\(sid)"
        let html = try await VideoHTTP.getText(pageURL, headers: headers, what: "Oasis share page")
        let page = Self.page(html)
        let base = FileNames.base(page.title, fallback: "oasis_\(sid)")
        var medias: [VideoMedia] = []
        if !page.video.isEmpty {
            medias.append(VideoMedia(url: page.video, kind: .video, fileName: "\(base).mp4", headers: headers))
        } else {
            for (i, url) in page.images.enumerated() {
                medias.append(VideoMedia(url: url, kind: .image, fileName: "\(base)_\(i + 1).\(DomesticHTML.imageExtension(url))",
                                         headers: headers, quality: "Original"))
            }
        }
        guard !medias.isEmpty else {
            throw VideoParseError(.unsupported, "This content has no downloadable images or videos (the Oasis post may have been deleted)")
        }
        let cover = page.cover.isEmpty ? (page.images.first ?? "") : page.cover
        return VideoParseResult(platform: platform, title: page.title, author: page.author, avatar: page.avatar, cover: cover,
                                text: page.title, url: pageURL, medias: medias)
    }

    // MARK: Pure logic

    struct Page {
        var title = ""
        var author = ""
        var avatar = ""
        var cover = ""
        var video = ""
        var images: [String] = []
    }

    static func page(_ html: String) -> Page {
        var p = Page()
        if let el = DomesticHTML.element(class: "status-title", in: html) { p.title = DomesticHTML.text(el) }
        if let el = DomesticHTML.element(class: "nickname", in: html) { p.author = DomesticHTML.text(el) }
        if let el = DomesticHTML.element(class: "avatar", in: html),
           let tag = DomesticHTML.openTags("img", in: el).first,
           let src = DomesticHTML.attribute("src", in: tag) {
            p.avatar = DomesticHTML.absolute(src)
        }
        for tag in DomesticHTML.openTags("video", in: html) + DomesticHTML.openTags("source", in: html) {
            if let src = DomesticHTML.attribute("src", in: tag), !src.isEmpty {
                p.video = DomesticHTML.absolute(src)
                break
            }
        }
        let coverRx = Rx(#"class\s*=\s*["'][^"']*\bvideo-cover\b[^"']*["'][^>]*?style\s*=\s*["'][^"']*background-image\s*:\s*url\(([^)]*)\)"#,
                         ignoreCase: true)
        if let u = coverRx.first(in: html) {
            p.cover = DomesticHTML.absolute(DomesticHTML.unescape(u).trimmingCharacters(in: CharacterSet(charactersIn: "\"' ")))
        }
        var seen = Set<String>()
        for tag in DomesticHTML.openTags("img", in: html) {
            guard let src = DomesticHTML.attribute("src", in: tag), src.contains("sinaimg.cn") else { continue }
            let url = largeImage(DomesticHTML.absolute(src))
            if url == largeImage(p.avatar) { continue }
            if seen.insert(url).inserted { p.images.append(url) }
        }
        return p
    }

    /// Sina image-host thumbnail → large original
    static func largeImage(_ url: String) -> String {
        Rx(#"(sinaimg\.cn/)(?:orj\d+|mw\d+|thumb\d+|thumbnail|bmiddle|small|square|crop[^/]*)/"#).replacing(in: url, with: "$1large/")
    }
}
