// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on ParseHub's (MIT, z-mio/ParseHub) instagram parser.
import Foundation

/// Instagram: get the home page for csrftoken first, then POST GraphQL (doc_id query by shortcode).
/// Request anonymously first; if restricted (login wall / age restriction) and a cookie is available, retry with the cookie.
struct InstagramParser: VideoParser {
    let platform = VideoPlatform.instagram

    static let graphqlURL = "https://www.instagram.com/graphql/query"
    static let homeURL = "https://www.instagram.com/"
    static let rulingURL = "https://www.instagram.com/api/v1/web/get_ruling_for_content/"
    static let appID = "936619743392459"
    static let shortcodeDocID = "27128499623469141"
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"

    struct Media: Equatable {
        let kind: MediaKind
        let url: String
        var quality: String = ""
        /// The same video's other qualities (those in video_versions besides the first, high to low)
        var alternatives: [OverseasVariants.Option] = []

        /// video_versions → video (the first is the default); nil when no usable link
        static func video(_ versions: [JSON]) -> Media? {
            guard !versions.isEmpty, !versions[0]["url"].string.isEmpty else { return nil }
            let options = OverseasVariants.metaVideoVersions(versions)
            guard let first = options.first else { return nil }
            return Media(kind: .video, url: first.url, quality: first.quality, alternatives: Array(options.dropFirst()))
        }
    }

    struct Post {
        var code = ""
        var caption = ""
        var title = ""
        var author = ""
        var avatar = ""
        var timestamp: Int64 = 0
        var medias: [Media] = []
    }

    /// Restricted (login required): only worth retrying with a cookie when anonymous fails
    struct Restricted: Error { let message: String }

    /// Guest request rate limited (HTTP 429): retry with login state when a cookie is available
    struct RateLimited: Error {}

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        let code = link.id.isEmpty ? (Self.shortcode(from: link.url) ?? "") : link.id
        guard !code.isEmpty else { throw VideoParseError(.unsupported, "Invalid Instagram post link") }
        let post: Post
        do {
            post = try await fetch(code, cookie: "")
        } catch let r as Restricted {
            guard !cookie.isEmpty else { throw OverseasHTTP.loginRequired("Instagram", reason: r.message) }
            post = try await fetchLoggedIn(code, cookie: cookie)
        } catch is RateLimited {
            guard !cookie.isEmpty else {
                throw VideoParseError(.blocked, "Too many Instagram guest requests (HTTP 429); try again later. Sign in to Instagram on the \"Me\" tab to avoid the guest limit")
            }
            post = try await fetchLoggedIn(code, cookie: cookie)
        }
        return build(link, code: code, post: post)
    }

    /// Fetch again with the login cookie: going anonymous first uses fewer account requests, lowering the chance of the account being flagged
    private func fetchLoggedIn(_ code: String, cookie: String) async throws -> Post {
        do {
            return try await fetch(code, cookie: cookie)
        } catch let again as Restricted {
            throw VideoParseError(.unknown, "\(again.message) (login may have expired; sign in to Instagram again on the \"Me\" tab)")
        } catch is RateLimited {
            throw VideoParseError(.blocked, "Too many requests to Instagram (HTTP 429); try again later")
        }
    }

    private func fetch(_ code: String, cookie: String) async throws -> Post {
        var jar = CookieUtil.join("ig_pr=1; ig_vw=1920", cookie)
        var csrf = CookieUtil.value(of: "csrftoken", in: jar) ?? ""
        if csrf.isEmpty {
            let home = try await OverseasHTTP.send(.get(Self.homeURL, headers: baseHeaders(jar: jar, csrf: "")), site: "Instagram")
            jar = OverseasHTTP.merge(jar, home.cookies)
            csrf = CookieUtil.value(of: "csrftoken", in: jar) ?? ""
        }
        guard !csrf.isEmpty else { throw VideoParseError(.blocked, "Couldn't get the Instagram csrftoken; possibly blocked by risk control; try again later") }

        let variables = #"{"shortcode":"\#(code)","__relay_internal__pv__PolarisAIGMMediaWebLabelEnabledrelayprovider":false}"#
        let form = [("variables", variables), ("doc_id", Self.shortcodeDocID), ("server_timestamps", "true")]
        let r = try await OverseasHTTP.send(.postForm(Self.graphqlURL, form, headers: baseHeaders(jar: jar, csrf: csrf), followRedirects: false),
                                            site: "Instagram")
        if (300..<400).contains(r.status) || r.status == 401 {
            throw Restricted(message: "Instagram requires login")
        }
        if r.status == 429 { throw RateLimited() }
        guard r.status == 200 else { throw VideoParseError(.unknown, "Instagram GraphQL request failed (HTTP \(r.status))") }
        guard let payload = r.json, payload.isObject else {
            throw Restricted(message: "Instagram returned a non-JSON response (most likely the login page)")
        }
        let status = payload["status"].string
        if !status.isEmpty && status != "ok" {
            throw VideoParseError(.unknown, "Unexpected Instagram GraphQL status: \(payload["message"].string)")
        }
        if payload["data"].isNull && !payload["errors"].isNull {
            try await checkRuling(code, jar: jar, csrf: csrf)
        }
        return try Self.extractPost(payload)
    }

    /// When GraphQL errors, ask the content verdict API for the reason; return silently if nothing found
    private func checkRuling(_ code: String, jar: String, csrf: String) async throws {
        guard let id = MetaShortcode.decimal(code, truncate: true) else { return }
        var headers = baseHeaders(jar: jar, csrf: csrf)
        headers.append(("X-IG-App-ID", Self.appID))
        let url = Self.rulingURL + "?content_type=MEDIA&target_id=\(id)"
        guard let r = try? await HTTPClient.shared.send(.get(url, headers: headers)), let body = r.json, body.isObject else { return }
        if body["message"].string == "Media cannot be found" {
            throw VideoParseError(.notFound, "The post doesn't exist or was deleted")
        }
        let title = body["title"].string
        if !title.isEmpty {
            let desc = body["description"].string
            throw Restricted(message: desc.isEmpty ? title : "\(title): \(desc)")
        }
    }

    private func baseHeaders(jar: String, csrf: String) -> [(String, String)] {
        var h: [(String, String)] = [
            ("Accept", "*/*"), ("Accept-Language", "en-US,en;q=0.8"),
            ("Referer", "https://www.instagram.com/"), ("User-Agent", Self.userAgent)
        ]
        if !csrf.isEmpty { h.append(("x-csrftoken", csrf)) }
        if !jar.isEmpty { h.append(("Cookie", jar)) }
        return h
    }

    func build(_ link: DetectedVideoLink, code: String, post: Post) -> VideoParseResult {
        let headers = ["User-Agent": Self.userAgent, "Referer": "https://www.instagram.com/"]
        let title = post.title.isEmpty ? String(post.caption.prefix(40)) : post.title
        let base = FileNames.base(title, fallback: "instagram_\(code)")
        let single = post.medias.count == 1
        var medias: [VideoMedia] = []
        for (i, m) in post.medias.enumerated() {
            let ext = m.kind == .video ? "mp4" : "jpg"
            let stem = single ? base : "\(base)_\(i + 1)"
            if m.kind == .video {
                let options = [OverseasVariants.Option(url: m.url, quality: m.quality)] + m.alternatives
                medias += OverseasVariants.medias(options, stem: stem, ext: ext, group: "video\(i + 1)", headers: headers)
                continue
            }
            medias.append(VideoMedia(url: m.url, kind: m.kind, fileName: "\(stem).\(ext)", headers: headers))
        }
        let cover = post.medias.first(where: { $0.kind == .image })?.url ?? ""
        return VideoParseResult(platform: platform, title: title.isEmpty ? "Instagram \(code)" : title, author: post.author,
                                avatar: post.avatar, cover: cover, text: post.caption, timestamp: post.timestamp,
                                url: "https://www.instagram.com/p/\(code)/", medias: medias)
    }

    // MARK: Account validation

    /// Current-user API used by the web "Edit profile" page: when not logged in, 302 to the login page or returns login_required
    static let currentUserURL = "https://www.instagram.com/api/v1/accounts/current_user/?edit=true"

    static func validate(cookie: String) async -> String? {
        var headers: [(String, String)] = [
            ("Accept", "*/*"), ("User-Agent", userAgent), ("Referer", homeURL),
            ("X-IG-App-ID", appID), ("X-Requested-With", "XMLHttpRequest"), ("Cookie", cookie)
        ]
        if let csrf = CookieUtil.value(of: "csrftoken", in: cookie), !csrf.isEmpty { headers.append(("X-CSRFToken", csrf)) }
        let request = HTTPRequest.get(currentUserURL, headers: headers, followRedirects: false)
        return await OverseasAccount.probe(.instagram, cookie: cookie, request) { r in
            Self.probeResult(status: r.status, location: r.header("Location") ?? "", json: r.json)
        }
    }

    static func probeResult(status: Int, location: String = "", json: JSON?) -> OverseasAccount.Probe {
        if (300..<400).contains(status) {
            // Only a redirect back to the login page counts as clearly invalid; redirects to non-login pages like onetap / challenge are unknown, left to the cookie fallback
            if !location.isEmpty && !location.lowercased().contains("login") { return .unknown }
            return .invalid
        }
        if status == 401 { return .invalid }
        let message = json?["message"].string ?? ""
        // checkpoint_required: the account needs verification in the official app; login state is unusable for now
        if message == "login_required" || message == "checkpoint_required" { return .invalid }
        guard (200..<300).contains(status), let json, json.isObject else { return .unknown }
        let name = json["user"]["username"].string
        return name.isEmpty ? .unknown : .valid(name)
    }

    // MARK: Pure logic

    static func shortcode(from url: String) -> String? {
        Rx(#"/(?:p|reels?|tv)/([A-Za-z0-9_\-]+)"#).first(in: url)
    }

    /// GraphQL response → post: supports both the old xdt_shortcode_media and the new web_info.items (v1 structure)
    static func extractPost(_ payload: JSON) throws -> Post {
        let data = payload["data"]
        guard data.isObject else {
            let msg = payload["errors"][0]["message"].string
            throw VideoParseError(.unknown, msg.isEmpty ? "The Instagram response is missing data" : "Instagram returned an error: \(msg)")
        }
        if data["xdt_shortcode_media"].isObject { return try graphPost(data["xdt_shortcode_media"]) }
        if data.has("xdt_shortcode_media") {
            throw Restricted(message: "Restricted content can't be resolved anonymously (may require being 18+ or the post is private)")
        }
        let webInfo = data["xdt_api__v1__media__shortcode__web_info"]
        guard webInfo.isObject else { throw VideoParseError(.unknown, "The Instagram response is missing post data (the API may have changed)") }
        guard let item = webInfo["items"].array.first, item.isObject else {
            throw Restricted(message: "Restricted content can't be resolved anonymously (may require being 18+ or the post is private)")
        }
        return try v1Post(item)
    }

    /// Old GraphQL nodes (GraphImage / GraphVideo / GraphSidecar, possibly with an XDT prefix)
    static func graphPost(_ node: JSON) throws -> Post {
        var post = Post()
        post.code = node.string("shortcode", "code")
        post.title = node["title"].string
        let edges = node["edge_media_to_caption"]["edges"].array
        post.caption = edges.isEmpty ? node["caption"].string : edges[0]["node"]["text"].string
        post.author = node["owner"]["username"].string
        post.avatar = node["owner"]["profile_pic_url"].string
        post.timestamp = node["taken_at_timestamp"].int64
        let typename = node["__typename"].string
        if typename.hasSuffix("GraphSidecar") {
            for edge in node["edge_sidecar_to_children"]["edges"].array {
                if let m = graphMedia(edge["node"]) { post.medias.append(m) }
            }
        } else if let m = graphMedia(node) {
            post.medias.append(m)
        }
        if post.medias.isEmpty { throw VideoParseError(.unsupported, "This content has no downloadable images or videos") }
        return post
    }

    private static func graphMedia(_ node: JSON) -> Media? {
        let video = node["video_url"].string
        if node["is_video"].bool && !video.isEmpty { return Media(kind: .video, url: video) }
        let image = node.string("display_url", "display_src")
        return image.isEmpty ? nil : Media(kind: .image, url: image)
    }

    /// New v1 structure: media_type 1 image / 2 video / 8 carousel
    static func v1Post(_ item: JSON) throws -> Post {
        var post = Post()
        post.code = item["code"].string
        post.title = item["title"].string
        let caption = item["caption"]
        post.caption = caption.isObject ? caption["text"].string : caption.string
        post.author = item["user"]["username"].string
        post.avatar = item["user"]["profile_pic_url"].string
        post.timestamp = item["taken_at"].int64
        let carousel = item["carousel_media"].array
        if item["media_type"].int == 8 || !carousel.isEmpty {
            for child in carousel {
                if let m = v1Media(child) { post.medias.append(m) }
            }
        } else if let m = v1Media(item) {
            post.medias.append(m)
        }
        if post.medias.isEmpty { throw VideoParseError(.unsupported, "This content has no downloadable images or videos") }
        return post
    }

    private static func v1Media(_ item: JSON) -> Media? {
        if item["media_type"].int == 2, let video = Media.video(item["video_versions"].array) { return video }
        let image = item["image_versions2"]["candidates"][0]["url"].string
        return image.isEmpty ? nil : Media(kind: .image, url: image)
    }
}

/// Shortcode ↔ numeric ID shared by Instagram / Threads (base64 alphabet `A-Za-z0-9-_`).
/// The result may exceed Int64, so it's computed digit by digit as a big decimal number.
enum MetaShortcode {
    static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")

    /// truncate: for private Instagram post shortcodes over 28 characters, take only the prefix without the last 28
    static func decimal(_ code: String, truncate: Bool = false) -> String? {
        var chars = Array(code)
        if truncate && chars.count > 28 { chars = Array(chars.dropLast(28)) }
        guard !chars.isEmpty else { return nil }
        // Decimal digits stored little-endian
        var digits: [Int] = [0]
        for ch in chars {
            guard let v = alphabet.firstIndex(of: ch) else { return nil }
            var carry = v
            for i in 0..<digits.count {
                let x = digits[i] * 64 + carry
                digits[i] = x % 10
                carry = x / 10
            }
            while carry > 0 {
                digits.append(carry % 10)
                carry /= 10
            }
        }
        while digits.count > 1 && digits.last == 0 { digits.removeLast() }
        return digits.reversed().map { String($0) }.joined()
    }
}
