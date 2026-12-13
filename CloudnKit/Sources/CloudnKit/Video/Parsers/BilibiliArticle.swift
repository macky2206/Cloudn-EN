// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

// MARK: Full text of articles / long image-text opus posts
//
// The dynamic detail API (x/polymer/web-dynamic/v1/detail) only gives opus.summary (truncated, ending with "…") for articles and long posts,
// plus the first one or two images; the full content has to be fetched separately:
// - opus detail x/polymer/web-dynamic/v1/opus/detail?id=<opus/dynamic id>: in modules,
//   MODULE_TYPE_TITLE (title), MODULE_TYPE_AUTHOR (author), MODULE_TYPE_TOP (top gallery of image posts),
//   MODULE_TYPE_CONTENT (module_content.paragraphs: para_type 1 text / 2 image / 3 divider / 4 quote /
//   5 list / 6 link card / 7 code / 8 heading)
// - article x/article/view?id=<cvid>: dyn_id_str points to the matching opus; without it use opus.content.paragraphs,
//   failing that content (HTML in the old version; the new editor uses a {"ops":[…]} Quill delta) + origin_image_urls

/// Organized full image-text post
struct BiliOpusArticle: Equatable, Sendable {
    var title = ""
    var author = ""
    var face = ""
    var timestamp: Int64 = 0
    var text = ""
    var pics: [BiliDynamicPic] = []

    var isEmpty: Bool { text.isEmpty && pics.isEmpty }
}

extension BilibiliParser {
    static let opusDetailURL = "https://api.bilibili.com/x/polymer/web-dynamic/v1/opus/detail"
    static let articleViewURL = "https://api.bilibili.com/x/article/view"
    static let opusFeatures = "onlyfansVote,onlyfansAssetsV2,decorationCard,htmlNewStyle,ugcDelete,editable,opusPrivateVisible,tribeeEdit,avatarAutoTheme,avatarTypeOpus"

    /// Request headers with the buvid fingerprint (anonymous access without it hits -352 risk control)
    static func fingerprintedHeaders(_ cookie: String, referer: String) async -> [String: String] {
        var requestCookie = cookie
        if let ids = await buvid() {
            requestCookie = CookieUtil.setting("buvid3", ids.b3, in: requestCookie)
            if !ids.b4.isEmpty { requestCookie = CookieUtil.setting("buvid4", ids.b4, in: requestCookie) }
        }
        var headers = headers(requestCookie)
        headers["Referer"] = referer
        return headers
    }

    /// WBI-signed query string; unsigned if keys can't be obtained (the API mostly still works)
    static func signedQuery(_ params: [String: String], headers: [String: String]) async -> String {
        if let key = await BilibiliWbi.cache.mixinKey(headers: headers) {
            return BilibiliWbi.sign(params, mixinKey: key, timestamp: Int(Date().timeIntervalSince1970))
        }
        return params.keys.sorted().map { "\($0)=\(BilibiliWbi.encode(params[$0] ?? ""))" }.joined(separator: "&")
    }

    /// opus detail → full post; nil on failure (caller falls back to the dynamic summary)
    static func fetchOpusArticle(id: String, headers: [String: String]) async -> BiliOpusArticle? {
        let params = ["id": id, "timezone_offset": "-480", "features": opusFeatures]
        let query = await signedQuery(params, headers: headers)
        guard let json = try? await VideoHTTP.getJSON("\(opusDetailURL)?\(query)", headers: headers, what: "Bilibili post detail"),
              json["code"].int == 0 else { return nil }
        let article = opusArticle(json["data"]["item"])
        return article.isEmpty ? nil : article
    }

    /// Article cv number → full post
    static func fetchCVArticle(cvid: String, headers: [String: String]) async throws -> BiliOpusArticle {
        let params = ["id": cvid, "gaia_source": "main_web", "web_location": "333.976"]
        let query = await signedQuery(params, headers: headers)
        let json = try await VideoHTTP.getJSON("\(articleViewURL)?\(query)", headers: headers, what: "Bilibili article")
        guard json["code"].int == 0, json["data"].isObject else {
            throw articleError(code: json["code"].int, message: json["message"].string)
        }
        let data = json["data"]
        // For articles migrated to opus, the opus detail has the most complete paragraph structure
        let dynID = data["dyn_id_str"].string
        if !dynID.isEmpty, dynID != "0", var full = await fetchOpusArticle(id: dynID, headers: headers) {
            if full.title.isEmpty { full.title = data["title"].string }
            return full
        }
        return cvArticle(data)
    }

    static func articleError(code: Int, message: String) -> VideoParseError {
        switch code {
        case -352: return VideoParseError(.blocked, "The Bilibili article API triggered risk control (-352); try again later")
        case -404, 404: return VideoParseError(.notFound, "The Bilibili article doesn't exist or was deleted")
        default: return VideoParseError(.unknown, "The Bilibili article API returned code=\(code) \(message)")
        }
    }

    /// bilibili.com/read/cvNNN (and read/mobile?id=, read/native?id=)
    func parseArticle(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        let cvid = link.id.isEmpty ? (Rx(#"cv(\d+)"#, ignoreCase: true).first(in: link.url) ?? "") : link.id
        guard !cvid.isEmpty else { throw VideoParseError(.unsupported, "Couldn't recognize a Bilibili article ID") }
        let headers = await Self.fingerprintedHeaders(cookie, referer: "https://www.bilibili.com/read/cv\(cvid)")
        let article: BiliOpusArticle
        do {
            article = try await Self.fetchCVArticle(cvid: cvid, headers: headers)
        } catch {
            // Article pages now mostly 302 to /opus/<id>: when the API fails, follow the redirect to get the opus id
            guard let next = try? await VideoHTTP.expandRedirect("https://www.bilibili.com/read/cv\(cvid)",
                                                                 headers: ["User-Agent": VideoHTTP.uaChrome]),
                  let opusID = Rx(#"/opus/(\d{10,20})"#).first(in: next),
                  let full = await Self.fetchOpusArticle(id: opusID, headers: headers) else { throw error }
            article = full
        }
        return try Self.articleResult(article, id: "cv\(cvid)", url: "https://www.bilibili.com/read/cv\(cvid)", cookie: cookie)
    }

    static func articleResult(_ article: BiliOpusArticle, id: String, url: String, cookie: String) throws -> VideoParseResult {
        guard !article.pics.isEmpty else { throw VideoParseError(.unsupported, "This content has no downloadable images or videos") }
        let title = article.title.isEmpty ? String(article.text.prefix(40)) : article.title
        let base = FileNames.base(title, fallback: "bilibili_\(id)")
        let medias = dynamicMedias(article.pics, base: base, headers: headers(cookie))
        return VideoParseResult(platform: .bilibili, title: title, author: article.author, avatar: secureImage(article.face),
                                cover: article.pics[0].url, text: article.text, timestamp: article.timestamp,
                                url: url, medias: medias)
    }

    // MARK: Parsing (pure functions, for testing)

    /// opus detail data.item → full post
    static func opusArticle(_ item: JSON) -> BiliOpusArticle {
        var article = BiliOpusArticle()
        var top: [BiliDynamicPic] = []
        var paragraphs: [JSON] = []
        for module in item["modules"].array {
            switch module["module_type"].string {
            case "MODULE_TYPE_TITLE":
                article.title = module["module_title"]["text"].string.trimmed
            case "MODULE_TYPE_AUTHOR":
                let author = module["module_author"]
                article.author = author["name"].string
                article.face = author["face"].string
                article.timestamp = author["pub_ts"].int64
            case "MODULE_TYPE_TOP":
                top += module["module_top"]["display"]["album"]["pics"].array.map(pic)
            case "MODULE_TYPE_CONTENT":
                paragraphs += module["module_content"]["paragraphs"].array
            default:
                break
            }
        }
        let body = renderParagraphs(paragraphs)
        article.text = body.text
        article.pics = dedupePics(top + body.pics)
        if article.title.isEmpty { article.title = item["basic"]["title"].string.trimmed }
        return article
    }

    /// x/article/view data (when no usable opus) → full post
    static func cvArticle(_ data: JSON) -> BiliOpusArticle {
        var article = BiliOpusArticle()
        article.title = data["title"].string.trimmed
        article.author = data["author"]["name"].string.nilIfBlank ?? data["author_name"].string
        article.face = data["author"]["face"].string
        article.timestamp = data["publish_time"].int64 > 0 ? data["publish_time"].int64 : data["ctime"].int64
        var pics: [BiliDynamicPic] = []
        let paragraphs = data["opus"]["content"]["paragraphs"].array
        if !paragraphs.isEmpty {
            let body = renderParagraphs(paragraphs)
            article.text = body.text
            pics = body.pics
        } else {
            let content = data["content"].string
            if content.trimmed.hasPrefix("{"), let delta = JSON(text: content), delta["ops"].isArray {
                let body = renderDelta(delta["ops"].array)
                article.text = body.text
                pics = body.pics
            } else {
                let body = renderHTML(content)
                article.text = body.text
                pics = body.pics
            }
        }
        if pics.isEmpty {
            let urls = data["origin_image_urls"].array.map(\.string).filter { !$0.isEmpty }
            pics = (urls.isEmpty ? data["image_urls"].array.map(\.string) : urls).map { BiliDynamicPic(url: $0, liveURL: "") }
        }
        if pics.isEmpty, !data["banner_url"].string.isEmpty { pics = [BiliDynamicPic(url: data["banner_url"].string, liveURL: "")] }
        article.pics = dedupePics(pics)
        if article.text.isEmpty { article.text = data["summary"].string.trimmed }
        return article
    }

    /// opus paragraphs → text (newline between paragraphs) + images in order of appearance
    static func renderParagraphs(_ paragraphs: [JSON]) -> (text: String, pics: [BiliDynamicPic]) {
        var lines: [String] = []
        var pics: [BiliDynamicPic] = []
        for para in paragraphs {
            switch para["para_type"].int {
            case 2:
                pics += para["pic"]["pics"].array.map(pic)
            case 3:
                lines.append("————")
            case 4:
                let quote = nodesText(para["text"]["nodes"])
                if !quote.trimmed.isEmpty {
                    lines.append(quote.split(separator: "\n", omittingEmptySubsequences: false).map { "> " + $0 }.joined(separator: "\n"))
                }
            case 5:
                let ordered = para["list"]["style"].int == 1
                var index = 0
                for item in para["list"]["items"].array {
                    let text = nodesText(item["nodes"])
                    guard !text.trimmed.isEmpty else { continue }
                    index += 1
                    let indent = String(repeating: "  ", count: max(0, item["level"].int - 1))
                    let order = item["order"].int > 0 ? item["order"].int : index
                    lines.append(indent + (ordered ? "\(order). " : "• ") + text)
                }
            case 6:
                let card = para["link_card"]["card"]
                let title = linkCardTitle(card)
                if !title.isEmpty { lines.append("[\(title)]") }
            case 7:
                let code = para["code"]["content"].string
                if !code.trimmed.isEmpty { lines.append(code) }
            default:
                // 1 body, 8 heading, and future paragraph types with text
                let nodes = para["text"]["nodes"].isArray ? para["text"]["nodes"] : para["heading"]["nodes"]
                let text = nodesText(nodes)
                if !text.trimmed.isEmpty { lines.append(text) }
                pics += para["pic"]["pics"].array.map(pic)
            }
        }
        return (normalizeText(lines.joined(separator: "\n")), pics)
    }

    static func nodesText(_ nodes: JSON) -> String {
        nodes.array.map { node -> String in
            if node["word"].isObject { return node["word"]["words"].string }
            if node["rich"].isObject {
                let rich = node["rich"]
                return rich["text"].string.nilIfBlank ?? rich["orig_text"].string
            }
            if node["formula"].isObject { return node["formula"]["latex_content"].string }
            return node["text"].string
        }.joined()
    }

    static func linkCardTitle(_ card: JSON) -> String {
        for key in card.keys.sorted() where card[key].isObject {
            let title = card[key]["title"].string.trimmed
            if !title.isEmpty { return title }
        }
        return ""
    }

    /// The new article editor's Quill delta: string inserts are text, native-image / image are images
    static func renderDelta(_ ops: [JSON]) -> (text: String, pics: [BiliDynamicPic]) {
        var text = ""
        var pics: [BiliDynamicPic] = []
        for op in ops {
            let insert = op["insert"]
            if let s = insert.raw as? String {
                text += s
            } else if insert.isObject {
                let url = insert["native-image"]["url"].string.nilIfBlank ?? insert["image"]["url"].string.nilIfBlank
                    ?? (insert["image"].raw as? String) ?? ""
                if !url.isEmpty { pics.append(BiliDynamicPic(url: url, liveURL: "")) }
                if !text.hasSuffix("\n") && !text.isEmpty { text += "\n" }
            }
        }
        return (normalizeText(text), pics)
    }

    /// Old article HTML body: block tags become newlines, tags stripped; images from data-src / src
    static func renderHTML(_ html: String) -> (text: String, pics: [BiliDynamicPic]) {
        var pics: [BiliDynamicPic] = []
        for m in Rx(#"<img\b[^>]*>"#, ignoreCase: true).allMatches(in: html) {
            let tag = m[0]
            let url = Rx(#"\bdata-src\s*=\s*["']([^"']+)["']"#, ignoreCase: true).first(in: tag)
                ?? Rx(#"\bsrc\s*=\s*["']([^"']+)["']"#, ignoreCase: true).first(in: tag) ?? ""
            // Small icons like emoji and dividers don't count as body images
            if !url.isEmpty, !url.contains("/bfs/emote/"), !tag.contains("cut-off") { pics.append(BiliDynamicPic(url: url, liveURL: "")) }
        }
        var s = Rx(#"<(script|style)\b.*?</\1>"#, ignoreCase: true, dotAll: true).replacing(in: html, with: "")
        s = Rx(#"<br\s*/?>"#, ignoreCase: true).replacing(in: s, with: "\n")
        s = Rx(#"</(p|h[1-6]|li|blockquote|figure|div|pre)>"#, ignoreCase: true).replacing(in: s, with: "\n")
        s = Rx(#"<[^>]+>"#).replacing(in: s, with: "")
        s = s.replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
        return (normalizeText(s), pics)
    }

    /// Trailing whitespace and blank lines removed (one newline between paragraphs, consistent with opus paragraph joining), trimmed at both ends
    static func normalizeText(_ s: String) -> String {
        let lines = s.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                var l = String(line)
                while let last = l.last, last == " " || last == "\t" || last == "\u{3000}" { l.removeLast() }
                return l
            }
        return lines.filter { !$0.trimmed.isEmpty }.joined(separator: "\n").trimmed
    }

    static func pic(_ json: JSON) -> BiliDynamicPic {
        BiliDynamicPic(url: json["url"].string.nilIfBlank ?? json["src"].string, liveURL: json["live_url"].string)
    }

    /// https, remove thumbnail suffixes like `@1256w_….webp` (get the original), dedupe by URL and drop empty URLs
    static func dedupePics(_ pics: [BiliDynamicPic]) -> [BiliDynamicPic] {
        var seen = Set<String>()
        var out: [BiliDynamicPic] = []
        for p in pics {
            let url = secureImage(p.url)
            guard !url.isEmpty, seen.insert(url).inserted else { continue }
            out.append(BiliDynamicPic(url: url, liveURL: secure(p.liveURL)))
        }
        return out
    }

    static func secureImage(_ url: String) -> String {
        var u = secure(url.trimmed)
        guard u.contains("hdslb.com/") || u.contains("biliimg.com/") else { return u }
        if let q = u.firstIndex(of: "?") { u = String(u[..<q]) }
        if let slash = u.lastIndex(of: "/"), let at = u[slash...].firstIndex(of: "@") { u = String(u[..<at]) }
        return u
    }
}
