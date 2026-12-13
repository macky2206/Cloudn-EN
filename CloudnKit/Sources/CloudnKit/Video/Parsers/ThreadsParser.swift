// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on ParseHub's (MIT, z-mio/ParseHub) threads parser.
import Foundation

/// Threads: convert the post code to a postID with Instagram's alphabet, then POST GraphQL (BarcelonaPostPageDirectQuery).
/// Public posts work anonymously; content behind the login wall (private / restricted) needs cookies (the same login as Instagram).
struct ThreadsParser: VideoParser {
    let platform = VideoPlatform.threads

    static let graphqlURL = "https://www.threads.com/graphql/query"
    static let homeURL = "https://www.threads.com/"
    static let postDocID = "27419285281047858"
    static let appID = "238260118697367"

    /// Relay provider variables the query requires: all must be passed (all false), and they change with frontend updates
    static let relayProviders = [
        "BarcelonaHasPermalinkIndentation", "BarcelonaIsLoggedIn", "BarcelonaHasPostAuthorNotifControls",
        "BarcelonaShouldShowFediverseM1Features", "BarcelonaHasPermalinkPodcastCard", "BarcelonaHasDearAlgoConsumption",
        "BarcelonaHasEventBadge", "BarcelonaGenAIRepliesEnabled", "BarcelonaIsSearchDiscoveryEnabled",
        "BarcelonaHasCommunities", "BarcelonaHasGameScoreShare", "BarcelonaHasPublicViewCountCard",
        "BarcelonaHasCommunityEntityCard", "BarcelonaHasScorecardCommunity", "BarcelonaHasSportTeamAllegianceCard",
        "BarcelonaHasMusic", "BarcelonaHasNewspaperLinkStyle", "BarcelonaHasMessaging",
        "BarcelonaHasPodcastTextFragments", "BarcelonaShouldFulfillLightboxQuery", "BarcelonaHasViewerReplied",
        "BarcelonaHasPrivateRepliesDeprecation", "BarcelonaHasGhostPostEmojiActivation", "BarcelonaOptionalCookiesEnabled",
        "BarcelonaHasDearAlgoWebProduction", "BarcelonaHasWebFavicons", "BarcelonaIsCrawler",
        "BarcelonaHasCommunityTopContributors", "BarcelonaCanSeeSponsoredContent", "BarcelonaShouldShowFediverseM075Features",
        "BarcelonaIsInternalUser"
    ]

    struct Media: Equatable {
        let kind: MediaKind
        let url: String
        var quality: String = ""
        /// Other qualities of the same video (video_versions beyond the first, high to low)
        var alternatives: [OverseasVariants.Option] = []

        /// video_versions → video (the first is the default); nil when there's no usable link
        static func video(_ versions: [JSON]) -> Media? {
            guard !versions.isEmpty, !versions[0]["url"].string.isEmpty else { return nil }
            let options = OverseasVariants.metaVideoVersions(versions)
            guard let first = options.first else { return nil }
            return Media(kind: .video, url: first.url, quality: first.quality, alternatives: Array(options.dropFirst()))
        }
    }

    /// Login state: open the home page with cookies (not following redirects); being sent back to the login page means expired. Threads has no lightweight "current user" API,
    /// so when it opens, judge by the key cookies, and the display name includes the tail of the user ID
    static func validate(cookie: String) async -> String? {
        let request = HTTPRequest.get(homeURL, headers: [("User-Agent", VideoHTTP.uaChrome), ("Cookie", cookie)],
                                      followRedirects: false)
        return await OverseasAccount.probe(.threads, cookie: cookie, request) { r in
            probeResult(status: r.status, location: r.header("Location") ?? "")
        }
    }

    static func probeResult(status: Int, location: String) -> OverseasAccount.Probe {
        if (300..<400).contains(status) && location.contains("login") { return .invalid }
        if status == 401 { return .invalid }
        return .unknown
    }

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        let code = link.id.isEmpty ? (Self.postCode(from: link.url) ?? "") : link.id
        guard !code.isEmpty, let pk = MetaShortcode.decimal(code) else {
            throw VideoParseError(.unsupported, "Couldn't recognize a Threads post ID in the link")
        }
        var jar = cookie
        var csrf = CookieUtil.value(of: "csrftoken", in: jar) ?? ""
        if csrf.isEmpty {
            // Continue even without a csrftoken (the reference implementation also treats it as optional)
            let home = try await OverseasHTTP.send(.get(Self.homeURL, headers: headers(jar: jar, csrf: "")), site: "Threads")
            jar = OverseasHTTP.merge(jar, home.cookies)
            csrf = CookieUtil.value(of: "csrftoken", in: jar) ?? ""
        }
        let form = [("variables", Self.variables(pk: pk)), ("doc_id", Self.postDocID), ("server_timestamps", "true")]
        let r = try await OverseasHTTP.send(.postForm(Self.graphqlURL, form, headers: headers(jar: jar, csrf: csrf), followRedirects: false),
                                            site: "Threads")
        let loginWall = cookie.isEmpty
            ? OverseasHTTP.loginRequired("Threads", reason: "this post may be behind the login wall")
            : VideoParseError(.unknown, "Couldn't get the post content (it may be private or restricted, or the cookies have expired)")
        if r.status == 429 { throw VideoParseError(.blocked, "Too many requests to Threads (HTTP 429); try again later") }
        if (300..<400).contains(r.status) || r.status == 401 || r.status == 403 { throw loginWall }
        guard r.status == 200 else { throw VideoParseError(.unknown, "Threads GraphQL request failed (HTTP \(r.status))") }
        // When blocked for not being signed in, an HTML login page is returned
        guard let payload = r.json, payload.isObject else { throw loginWall }
        if !payload["errors"].array.isEmpty { throw loginWall }
        guard let post = Self.extractPost(payload, code: code) else { throw loginWall }
        if Self.medias(post).isEmpty { throw VideoParseError(.unsupported, "This content has no downloadable images or videos") }
        return build(link, code: code, post: post)
    }

    private func headers(jar: String, csrf: String) -> [(String, String)] {
        var h: [(String, String)] = [
            ("Accept", "*/*"), ("Referer", Self.homeURL), ("User-Agent", VideoHTTP.uaChrome), ("X-IG-App-ID", Self.appID)
        ]
        if !csrf.isEmpty { h.append(("x-csrftoken", csrf)) }
        if !jar.isEmpty { h.append(("Cookie", jar)) }
        return h
    }

    private func build(_ link: DetectedVideoLink, code: String, post: JSON) -> VideoParseResult {
        let list = Self.medias(post)
        let caption = post["caption"]
        let text = caption.isObject ? caption["text"].string : caption.string
        let user = post["user"]
        let username = user["username"].string
        let title = text.isEmpty ? "Threads \(code)" : String(text.prefix(40))
        let base = FileNames.base(title, fallback: "threads_\(code)")
        let headers = ["User-Agent": VideoHTTP.uaChrome, "Referer": Self.homeURL]
        let single = list.count == 1
        var medias: [VideoMedia] = []
        for (i, m) in list.enumerated() {
            let ext = m.kind == .video ? "mp4" : "jpg"
            let stem = single ? base : "\(base)_\(i + 1)"
            if m.kind == .video {
                let options = [OverseasVariants.Option(url: m.url, quality: m.quality)] + m.alternatives
                medias += OverseasVariants.medias(options, stem: stem, ext: ext, group: "video\(i + 1)", headers: headers)
                continue
            }
            medias.append(VideoMedia(url: m.url, kind: m.kind, fileName: "\(stem).\(ext)", headers: headers))
        }
        let cover = post["image_versions2"]["candidates"][0]["url"].string
        let url = username.isEmpty ? link.url : "https://www.threads.com/@\(username)/post/\(code)"
        return VideoParseResult(platform: platform, title: title, author: username, avatar: user["profile_pic_url"].string,
                                cover: cover, text: text, timestamp: post["taken_at"].int64, url: url, medias: medias)
    }

    // MARK: Pure logic

    static func postCode(from url: String) -> String? {
        Rx(#"/(?:post|t)/([A-Za-z0-9_\-]+)"#).first(in: url)
    }

    /// `{"postID":"<pk>","__relay_internal__pv__<name>relayprovider":false,...}` (key order same as the reference implementation)
    static func variables(pk: String) -> String {
        var pairs: [(String, OrderedJSON)] = [("postID", .string(pk))]
        for name in relayProviders {
            pairs.append(("__relay_internal__pv__\(name)relayprovider", .bool(false)))
        }
        return OrderedJSON.object(pairs).text
    }

    /// data.data.edges[].node.thread_items[].post: prefer an exact code match, otherwise the first
    static func extractPost(_ payload: JSON, code: String) -> JSON? {
        var fallback: JSON?
        for edge in payload["data"]["data"]["edges"].array {
            for item in edge["node"]["thread_items"].array {
                let post = item["post"]
                guard post.isObject else { continue }
                if fallback == nil { fallback = post }
                if post["code"].string == code { return post }
            }
        }
        return fallback
    }

    /// media_type: 1 image / 2 video / 8 carousel / 19 text post (take linked_inline_media)
    static func medias(_ post: JSON, depth: Int = 0) -> [Media] {
        switch post["media_type"].int {
        case 1:
            let url = post["image_versions2"]["candidates"][0]["url"].string
            return url.isEmpty ? [] : [Media(kind: .image, url: url)]
        case 2:
            return Media.video(post["video_versions"].array).map { [$0] } ?? []
        case 8:
            var out: [Media] = []
            for m in post["carousel_media"].array {
                if let video = Media.video(m["video_versions"].array) {
                    out.append(video)
                    continue
                }
                let image = m["image_versions2"]["candidates"][0]["url"].string
                if !image.isEmpty { out.append(Media(kind: .image, url: image)) }
            }
            return out
        case 19:
            let linked = post["text_post_app_info"]["linked_inline_media"]
            return (linked.isObject && depth < 2) ? medias(linked, depth: depth + 1) : []
        default:
            return []
        }
    }
}
