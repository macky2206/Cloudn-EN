// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on ParseHub's (MIT, z-mio/ParseHub) weixin parser.
import Foundation

/// WeChat Official Accounts: `window.cgiDataNew` embedded in the article page (a JS object literal, not JSON).
/// - item_show_type 0 (article): images from `<img data-src>` in the body content_noencode (switched to /0 original size);
/// - item_show_type 8 (image message): picture_page_info_list[].watermark_info.cdn_url (original), falling back to cdn_url;
/// - any form: Official Account videos in the page (largest from mp_video_trans_info, otherwise search the page for mpvideo.qpic.cn direct links).
struct WeixinParser: VideoParser {
    let platform = VideoPlatform.weixin

    static let payloadName = "cgiDataNew"
    static let blockMarkers = ["环境异常", "secitptpage", "wappoc_appmsgcaptcha", "verify.html"]
    static let goneMarkers = ["该内容已被发布者删除", "此内容因违规无法查看", "此内容被投诉且经审核涉嫌侵权", "该公众号已迁移", "内容已删除"]

    private var mediaHeaders: [String: String] { ["User-Agent": VideoHTTP.uaChrome, "Referer": "https://mp.weixin.qq.com/"] }

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        // The /s/<token> form rebuilds the URL from the token; the /s?__biz=... form (kind = "params") is requested as-is
        let pageURL = link.kind == "article" && !link.id.isEmpty ? "https://mp.weixin.qq.com/s/\(link.id)" : link.url
        let html = try await VideoHTTP.getText(pageURL, headers: ["User-Agent": VideoHTTP.uaChrome], what: "Official Account article")
        let data = Self.payload(html)
        if data == nil {
            if Self.goneMarkers.contains(where: { html.contains($0) }) {
                throw VideoParseError(.notFound, "The Official Account article was deleted or can't be viewed")
            }
            if Self.blockMarkers.contains(where: { html.contains($0) }) {
                throw VideoParseError(.blocked, "WeChat requires environment verification; try again later")
            }
        }
        let json = data ?? JSON(nil)
        let showType = json["item_show_type"].int
        let fallbackTitle = Self.htmlTitle(html)
        let title = json["title"].string.nilIfBlank ?? fallbackTitle
        let base = FileNames.base(title, fallback: "weixin_\(link.id)")

        var images: [String] = []
        var text = ""
        if data == nil {
            // Old pages have no cgiDataNew: take images from #js_content directly
            let content = Self.jsContent(html)
            images = Self.articleImages(content)
            text = DomesticHTML.text(content)
        } else if showType == 8 {
            images = Self.photos(json)
            text = DomesticHTML.text(json["content_noencode"].string)
        } else if showType == 10 {
            text = DomesticHTML.text(json["text_page_info"]["content_noencode"].string)
        } else {
            let content = json["content_noencode"].string
            images = Self.articleImages(content)
            text = DomesticHTML.text(content)
        }

        var medias: [VideoMedia] = []
        let videos = Self.videoVariants(json, html: html)
        for (i, list) in videos.enumerated() {
            let stem = videos.count == 1 ? base : "\(base)_v\(i + 1)"
            medias += DomesticVariant.medias(list, base: stem, group: "video\(i + 1)", headers: mediaHeaders)
        }
        for (i, url) in images.enumerated() {
            medias.append(VideoMedia(url: url, kind: .image, fileName: "\(base)_\(i + 1).\(Self.imageExtension(url))",
                                     headers: mediaHeaders, quality: "Original"))
        }
        guard !medias.isEmpty else { throw VideoParseError(.unsupported, "This content has no downloadable images or videos") }
        let timestamp = json["ori_create_time"].int64 > 0 ? json["ori_create_time"].int64 : json["create_time"].int64
        return VideoParseResult(platform: platform, title: title, author: json.string("nick_name", "author"),
                                avatar: json.string("round_head_img", "hd_head_img"),
                                cover: json.string("msg_cdn_url", "cdn_url_1_1", "cdn_url").nilIfBlank ?? (images.first ?? ""),
                                text: text, timestamp: timestamp, url: pageURL, medias: medias)
    }

    // MARK: Pure logic

    /// Extract `cgiDataNew = {...}` and parse it as a lenient JS literal
    static func payload(_ html: String) -> JSON? {
        guard let r = html.range(of: payloadName) else { return nil }
        let after = html[r.upperBound...]
        guard let brace = after.firstIndex(of: "{") else { return nil }
        guard let lit = JSLiteral.parse(String(after[brace...])) else { return nil }
        let json = lit.json
        return json.isObject ? json : nil
    }

    static func htmlTitle(_ html: String) -> String {
        if let og = Rx(#"<meta\s+property="og:title"\s+content="([^"]*)""#, ignoreCase: true).first(in: html), !og.isEmpty {
            return DomesticHTML.unescape(og)
        }
        return ""
    }

    static func jsContent(_ html: String) -> String {
        guard let r = html.range(of: "id=\"js_content\"") else { return "" }
        return String(html[r.upperBound...])
    }

    /// Body images: `<img ... data-src="...">`, switched to /0 original size
    static func articleImages(_ html: String) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        let rx = Rx(#"<img[^>]*?\bdata-src\s*=\s*["']([^"']+)["']"#, ignoreCase: true)
        for m in rx.allMatches(in: html) {
            let url = originalImage(DomesticHTML.absolute(DomesticHTML.unescape(m[1])))
            if seen.insert(url).inserted { result.append(url) }
        }
        return result
    }

    /// Image message: prefer watermark_info.cdn_url (original), otherwise cdn_url
    static func photos(_ data: JSON) -> [String] {
        data["picture_page_info_list"].array.map { (entry: JSON) -> String in
            let raw = entry["watermark_info"]["cdn_url"].string.nilIfBlank ?? entry["cdn_url"].string
            return DomesticHTML.unescape(raw)
        }.filter { !$0.isEmpty }
    }

    /// The last path segment of mmbiz.qpic.cn is the width (/640, /300); /0 means original size
    static func originalImage(_ url: String) -> String {
        guard let m = Rx(#"^(https?://mmbiz\.qpic\.cn/[^?#]*/)\d+((?:[?#].*)?)$"#).firstMatch(in: url) else { return url }
        return m[1] + "0" + m[2]
    }

    /// Extension from the wx_fmt parameter, jpg by default
    static func imageExtension(_ url: String) -> String {
        let fmt = (Rx(#"[?&]wx_fmt=([A-Za-z0-9]+)"#).first(in: url) ?? "").lowercased()
        switch fmt {
        case "jpeg", "jpg": return "jpg"
        case "png", "gif", "webp", "bmp": return fmt
        default: return DomesticHTML.imageExtension(url)
        }
    }

    /// Official Account videos: one stream per node containing mp_video_trans_info (the largest file); otherwise search the page for mpvideo direct links
    static func videos(_ data: JSON, html: String) -> [String] {
        videoVariants(data, html: html).compactMap { $0.first?.url }
    }

    /// Qualities of each video: the default is the largest file (same as videos), the rest by file size descending; the page fallback direct link has only one
    static func videoVariants(_ data: JSON, html: String) -> [[DomesticVariant]] {
        var result: [[DomesticVariant]] = []
        var seen = Set<String>()
        var nodes: [JSON] = []
        collectVideoNodes(data, into: &nodes, depth: 0)
        for node in nodes {
            let entries = node["mp_video_trans_info"].array.filter { !$0["url"].string.isEmpty }
            let best = entries.max { a, b in
                let sa = a["filesize"].int64
                let sb = b["filesize"].int64
                if sa != sb { return sa < sb }
                return a["width"].int * a["height"].int < b["width"].int * b["height"].int
            }
            guard let best else { continue }
            let url = DomesticHTML.unescape(best["url"].string)
            guard seen.insert(url).inserted else { continue }
            let rest = entries.sorted { a, b in
                let sa = a["filesize"].int64
                let sb = b["filesize"].int64
                if sa != sb { return sa > sb }
                return a["width"].int * a["height"].int > b["width"].int * b["height"].int
            }
            let list = [best] + rest
            result.append(DomesticVariant.normalized(list.map { e in
                let resolution = DomesticVariant.label(width: e["width"].int, height: e["height"].int)
                let label = [e["video_quality_wording"].string, resolution].filter { !$0.isEmpty }.joined(separator: " ")
                return DomesticVariant(url: DomesticHTML.unescape(e["url"].string), label: label, size: e["filesize"].int64)
            }))
        }
        if !result.isEmpty { return result }
        return pageVideoURLs(html).map { [DomesticVariant(url: $0, label: "")] }
    }

    private static func collectVideoNodes(_ node: JSON, into nodes: inout [JSON], depth: Int) {
        guard depth < 12 else { return }
        if node.isObject {
            if node["mp_video_trans_info"].isArray { nodes.append(node) }
            for k in node.keys.sorted() where k != "content_noencode" {
                collectVideoNodes(node[k], into: &nodes, depth: depth + 1)
            }
        } else if node.isArray {
            for item in node.array { collectVideoNodes(item, into: &nodes, depth: depth + 1) }
        }
    }

    /// mpvideo.qpic.cn direct links in the page (often written as \x26amp; in JS strings), deduped by video id
    static func pageVideoURLs(_ html: String) -> [String] {
        let rx = Rx(#"https?:(?:\\?/){2}mpvideo\.qpic\.cn\\?/[^'"\s<>]+"#)
        var seenIDs = Set<String>()
        var result: [String] = []
        for m in rx.allMatches(in: html) {
            var url = m[0].replacingOccurrences(of: "\\/", with: "/")
                .replacingOccurrences(of: "\\x26", with: "&")
                .replacingOccurrences(of: "\\u0026", with: "&")
            url = DomesticHTML.unescape(DomesticHTML.unescape(url))
            let id = Rx(#"mpvideo\.qpic\.cn/([^/?.]+)"#).first(in: url) ?? url
            if seenIDs.insert(id).inserted { result.append(url) }
        }
        return result
    }
}
