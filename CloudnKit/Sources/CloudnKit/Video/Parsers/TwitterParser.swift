// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on ParseHub's (MIT, z-mio/ParseHub) twitter parser.
import Foundation

/// X (Twitter): GraphQL TweetResultByRestId.
/// When not signed in, uses a guest token (static Bearer + guest/activate); with ct0 + auth_token in the cookie, requests as logged in.
struct TwitterParser: VideoParser {
    let platform = VideoPlatform.twitter

    static let bearer = "Bearer AAAAAAAAAAAAAAAAAAAAANRILgAAAAAAnNwIzUejRCOuH5E6I8xnZz4puTs%3D1Zv7ttfk8LF81IUq16cHjhLTvJu4FA33AGWWjCpTnA"
    static let queryURL = "https://api.x.com/graphql/kPLTRmMnzbPTv70___D06w/TweetResultByRestId"
    static let features = #"{"creator_subscriptions_tweet_preview_api_enabled":true,"communities_web_enable_tweet_community_results_fetch":true,"c9s_tweet_anatomy_moderator_badge_enabled":true,"tweetypie_unmention_optimization_enabled":true,"responsive_web_edit_tweet_api_enabled":true,"graphql_is_translatable_rweb_tweet_is_translatable_enabled":true,"view_counts_everywhere_api_enabled":true,"longform_notetweets_consumption_enabled":true,"responsive_web_twitter_article_tweet_consumption_enabled":true,"tweet_awards_web_tipping_enabled":false,"creator_subscriptions_quote_tweet_preview_enabled":false,"freedom_of_speech_not_reach_fetch_enabled":true,"standardized_nudges_misinfo":true,"tweet_with_visibility_results_prefer_gql_limited_actions_policy_enabled":true,"tweet_with_visibility_results_prefer_gql_media_interstitial_enabled":false,"rweb_video_timestamps_enabled":true,"longform_notetweets_rich_text_read_enabled":true,"longform_notetweets_inline_media_enabled":true,"rweb_tipjar_consumption_enabled":true,"responsive_web_graphql_exclude_directive_enabled":true,"verified_phone_label_enabled":false,"responsive_web_graphql_skip_user_profile_image_extensions_enabled":false,"responsive_web_graphql_timeline_navigation_enabled":true,"responsive_web_enhance_cards_enabled":false}"#
    static let fieldToggles = #"{"withArticleRichContentState":true,"withArticlePlainText":false}"#

    /// One parsed media item (plain data, for offline tests)
    struct Media: Equatable {
        let kind: MediaKind
        let url: String
        let quality: String
        /// The same video's other qualities (bitrate high to low, excluding url itself)
        var alternatives: [OverseasVariants.Option] = []
    }

    struct Tweet {
        var id = ""
        var title = ""
        var text = ""
        var author = ""
        var avatar = ""
        var timestamp: Int64 = 0
        var medias: [Media] = []
    }

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        let id = link.id.isEmpty ? (Self.tweetID(from: link.url) ?? "") : link.id
        guard !id.isEmpty else { throw VideoParseError(.unsupported, "Couldn't recognize a post ID in the link") }
        let loggedIn = Self.hasLoginCookie(cookie)
        var headers = Self.apiHeaders(cookie: cookie)
        if !loggedIn, let guest = try await guestToken() {
            headers.append(("x-guest-token", guest))
        }
        let r = try await OverseasHTTP.send(.get(Self.requestURL(id: id), headers: headers), site: "X")
        switch r.status {
        case 200: break
        case 401, 403:
            if loggedIn { throw VideoParseError(.unknown, "X refused the request (HTTP \(r.status)); login may have expired; sign in to X again on the \"Me\" tab") }
            throw OverseasHTTP.loginRequired("X")
        case 404: throw VideoParseError(.notFound, "The post doesn't exist (HTTP 404)")
        case 429:
            if loggedIn { throw VideoParseError(.blocked, "Too many requests to the X API (HTTP 429); try again later") }
            throw VideoParseError(.blocked, "Too many X guest API requests (HTTP 429); try again later. Sign in to X on the \"Me\" tab to avoid the guest limit")
        default: throw VideoParseError(.unknown, "X API request failed (HTTP \(r.status))")
        }
        guard let json = r.json else { throw VideoParseError(.unknown, "The X API didn't return valid JSON") }
        let tweet = try Self.parseTweet(json, loggedIn: loggedIn)
        if tweet.medias.isEmpty { throw VideoParseError(.unsupported, "This content has no downloadable images or videos") }
        return build(link, id: id, tweet: tweet)
    }

    /// Guest token: not fatal if unavailable; per the reference implementation, request with just the Bearer
    private func guestToken() async throws -> String? {
        let request = HTTPRequest(url: "https://api.x.com/1.1/guest/activate.json", method: "POST",
                                  headers: [("authorization", Self.bearer), ("user-agent", VideoHTTP.uaChrome)])
        let r = try await OverseasHTTP.send(request, site: "X")
        guard r.isSuccess else { return nil }
        return r.json?["guest_token"].string.nilIfBlank
    }

    func build(_ link: DetectedVideoLink, id: String, tweet: Tweet) -> VideoParseResult {
        let headers = ["User-Agent": VideoHTTP.uaChrome, "Referer": "https://x.com/"]
        let title = tweet.title.isEmpty ? String(tweet.text.prefix(40)) : tweet.title
        let base = FileNames.base(title, fallback: "x_\(id)")
        let single = tweet.medias.count == 1
        var medias: [VideoMedia] = []
        for (i, m) in tweet.medias.enumerated() {
            let ext = m.kind == .video ? "mp4" : Self.imageExtension(m.url)
            let stem = single ? base : "\(base)_\(i + 1)"
            if m.kind == .video && !m.alternatives.isEmpty {
                let options = [OverseasVariants.Option(url: m.url, quality: m.quality)] + m.alternatives
                medias += OverseasVariants.medias(options, stem: stem, ext: ext, group: "video\(i + 1)", headers: headers)
                continue
            }
            medias.append(VideoMedia(url: m.url, kind: m.kind, fileName: "\(stem).\(ext)", headers: headers, quality: m.quality))
        }
        let cover = tweet.medias.first(where: { $0.kind == .image })?.url ?? ""
        let screen = tweet.author
        let url = screen.isEmpty ? "https://x.com/i/status/\(id)" : "https://x.com/\(screen)/status/\(id)"
        return VideoParseResult(platform: platform, title: title, author: screen, avatar: tweet.avatar, cover: cover,
                                text: tweet.text, timestamp: tweet.timestamp, url: url, medias: medias)
    }

    // MARK: Pure logic

    static func tweetID(from url: String) -> String? {
        Rx(#"status(?:es)?/(\d+)"#).first(in: url)
    }

    static func hasLoginCookie(_ cookie: String) -> Bool {
        let ct0 = csrfToken(cookie) ?? ""
        let auth = CookieUtil.value(of: "auth_token", in: cookie) ?? ""
        return !ct0.isEmpty && !auth.isEmpty
    }

    /// ct0 in the web cookie is the CSRF token; logged-in requests must put it as-is in x-csrf-token
    static func csrfToken(_ cookie: String) -> String? {
        guard let v = CookieUtil.value(of: "ct0", in: cookie)?.trimmingCharacters(in: CharacterSet(charactersIn: "\" ")),
              !v.isEmpty else { return nil }
        return v
    }

    /// API request headers: with a login cookie, as the web logged-in state (Cookie + x-csrf-token + OAuth2Session); otherwise only the public Bearer
    static func apiHeaders(cookie: String) -> [(String, String)] {
        var headers: [(String, String)] = [
            ("accept-language", "zh-CN,zh;q=0.9"), ("authorization", bearer), ("content-type", "application/json"),
            ("user-agent", VideoHTTP.uaChrome), ("x-twitter-active-user", "yes"), ("x-twitter-client-language", "zh-cn")
        ]
        if hasLoginCookie(cookie) {
            headers.append(("x-csrf-token", csrfToken(cookie) ?? ""))
            headers.append(("x-twitter-auth-type", "OAuth2Session"))
            headers.append(("Cookie", cookie))
        }
        return headers
    }

    // MARK: Account validation

    /// The account settings API the web client requests at startup, returns screen_name
    static let settingsURL = "https://api.x.com/1.1/account/settings.json"

    static func validate(cookie: String) async -> String? {
        guard hasLoginCookie(cookie) else { return nil }
        let request = HTTPRequest.get(settingsURL, headers: apiHeaders(cookie: cookie))
        return await OverseasAccount.probe(.twitter, cookie: cookie, request) { r in
            Self.probeResult(status: r.status, json: r.json)
        }
    }

    /// 401/403 (not logged in code 32/215, ct0 mismatch code 353) counts as invalid; others (429, 5xx) are uncertain
    static func probeResult(status: Int, json: JSON?) -> OverseasAccount.Probe {
        if status == 401 || status == 403 { return .invalid }
        guard (200..<300).contains(status), let json, json.isObject else { return .unknown }
        let screen = json["screen_name"].string
        return screen.isEmpty ? .unknown : .valid("@" + screen)
    }

    static func requestURL(id: String) -> String {
        let variables = #"{"tweetId":"\#(id)","withCommunity":false,"includePromotedContent":false,"withVoice":false}"#
        return queryURL + "?variables=" + variables.urlQueryEncoded + "&features=" + features.urlQueryEncoded
            + "&fieldToggles=" + fieldToggles.urlQueryEncoded
    }

    /// GraphQL response → post; errors mapped to readable messages per the reference implementation
    static func parseTweet(_ json: JSON, loggedIn: Bool = false) throws -> Tweet {
        let result = json["data"]["tweetResult"]["result"]
        if !result.isObject {
            if let first = json["errors"].array.first {
                throw VideoParseError(.unknown, "The X API returned an error: \(first["message"].string)")
            }
            throw VideoParseError(.notFound, "The post or user doesn't exist")
        }
        return try parseResult(result, loggedIn: loggedIn, allowQuote: true)
    }

    private static func parseResult(_ result: JSON, loggedIn: Bool, allowQuote: Bool) throws -> Tweet {
        // TweetWithVisibilityResults wraps the real post in tweet
        let node = result["tweet"].isObject ? result["tweet"] : result
        let legacy = node["legacy"]
        if !legacy.isObject {
            if result["__typename"].string == "TweetTombstone" {
                if loggedIn { throw VideoParseError(.notFound, "This post isn't visible (deleted or restricted)") }
                throw OverseasHTTP.loginRequired("X", reason: "This post is restricted and can't be viewed anonymously")
            }
            switch result["reason"].string {
            case "Suspended": throw VideoParseError(.notFound, "This post is from a suspended account")
            case "BounceDeleted": throw VideoParseError(.notFound, "This post violated the X Rules and is no longer visible")
            case "Protected":
                throw VideoParseError(.unknown, "This account is protected; only approved followers can see its posts")
            default:
                throw VideoParseError(.unknown, "Can't view this post: \(result["reason"].string)")
            }
        }

        var tweet = Tweet()
        tweet.id = node["rest_id"].string
        tweet.timestamp = parseTime(legacy["created_at"].string)
        let user = node["core"]["user_results"]["result"]
        let screen = user["core"]["screen_name"].string
        tweet.author = screen.isEmpty ? user["legacy"]["screen_name"].string : screen
        let avatar = user["avatar"]["image_url"].string
        tweet.avatar = avatar.isEmpty ? user["legacy"]["profile_image_url_https"].string : avatar

        let articleNode = node["article"].isObject ? node["article"] : result["article"]
        let article = articleNode["article_results"]["result"]
        if article.isObject {
            tweet.title = article["title"].string
            tweet.text = article["preview_text"].string
            tweet.medias = articleMedias(article)
            return tweet
        }

        let note = node["note_tweet"]["note_tweet_results"]["result"]["text"].string
        let fullText = note.isEmpty ? legacy["full_text"].string : note
        tweet.medias = legacyMedias(legacy)
        if !tweet.medias.isEmpty {
            tweet.text = Rx(#"\s*https://t\.co/[^\s,]+$"#).replacing(in: fullText, with: "")
        } else {
            tweet.text = fullText
        }
        // Promoted posts etc. put the video in a card (unified_card)
        if tweet.medias.isEmpty { tweet.medias = cardMedias(node["card"]) }
        // Quote posts without their own media: take the media from the quoted post
        let quoted = node["quoted_status_result"]["result"]
        if tweet.medias.isEmpty && allowQuote && quoted.isObject,
           let inner = try? parseResult(quoted, loggedIn: loggedIn, allowQuote: false) {
            tweet.medias = inner.medias
        }
        return tweet
    }

    /// legacy.extended_entities.media (falling back to entities.media when missing) → media list
    static func legacyMedias(_ legacy: JSON) -> [Media] {
        var list = legacy["extended_entities"]["media"].array
        if list.isEmpty { list = legacy["entities"]["media"].array }
        return mediaItems(list)
    }

    /// unified_card (JSON string) in the card → media_entities, same structure as post media
    static func cardMedias(_ card: JSON) -> [Media] {
        for binding in card["legacy"]["binding_values"].array where binding["key"].string == "unified_card" {
            guard let unified = JSON(text: binding["value"]["string_value"].string) else { continue }
            let entities = unified["media_entities"]
            let medias = mediaItems(entities.keys.sorted().map { entities[$0] })
            if !medias.isEmpty { return medias }
        }
        return []
    }

    static func mediaItems(_ list: [JSON]) -> [Media] {
        var out: [Media] = []
        for item in list {
            let type = item["type"].string
            if type == "photo" {
                let raw = item["media_url_https"].string
                guard !raw.isEmpty else { continue }
                out.append(Media(kind: .image, url: imageURL(raw, size: "orig"), quality: "Original"))
            } else if type == "video" || type == "animated_gif" {
                let variants = item["video_info"]["variants"].array
                let options = mp4Options(variants)
                let url = options.first?.url ?? variants.last?["url"].string ?? ""
                guard !url.isEmpty else { continue }
                if type == "animated_gif" {
                    out.append(Media(kind: .video, url: url, quality: "GIF"))
                } else {
                    out.append(Media(kind: .video, url: url, quality: options.first?.quality ?? "",
                                     alternatives: Array(options.dropFirst())))
                }
            }
        }
        return out
    }

    /// Long-form (Article): cover + images/videos embedded in the body
    static func articleMedias(_ article: JSON) -> [Media] {
        var out: [Media] = []
        let cover = article["cover_media"]["media_info"]["original_img_url"].string
        if !cover.isEmpty { out.append(Media(kind: .image, url: cover, quality: "Cover")) }
        for entity in article["media_entities"].array {
            let info = entity["media_info"]
            switch info["__typename"].string {
            case "ApiImage":
                let url = info["original_img_url"].string
                if !url.isEmpty && !out.contains(where: { $0.url == url }) {
                    out.append(Media(kind: .image, url: url, quality: "Original"))
                }
            case "ApiVideo", "ApiGif":
                let options = mp4Options(info["variants"].array)
                guard let best = options.first else { continue }
                if info["__typename"].string == "ApiGif" {
                    out.append(Media(kind: .video, url: best.url, quality: best.quality))
                } else {
                    out.append(Media(kind: .video, url: best.url, quality: best.quality, alternatives: Array(options.dropFirst())))
                }
            default: continue
            }
        }
        return out
    }

    /// The highest-bitrate mp4 variant (legacy uses bitrate, Article uses bit_rate)
    static func bestMP4(_ variants: [JSON]) -> String {
        mp4Options(variants).first?.url ?? ""
    }

    /// All mp4 variants, bitrate high to low (same bitrate keeps original order); label from the resolution in the direct link path, or bitrate if absent.
    /// HLS (m3u8) variants aren't included; only one per direct link
    static func mp4Options(_ variants: [JSON]) -> [OverseasVariants.Option] {
        var seen = Set<String>()
        var list: [(index: Int, rate: Int, url: String)] = []
        for (i, v) in variants.enumerated() where v["content_type"].string == "video/mp4" {
            let url = v["url"].string
            guard !url.isEmpty, seen.insert(url).inserted else { continue }
            list.append((i, v.has("bitrate") ? v["bitrate"].int : v["bit_rate"].int, url))
        }
        list.sort { $0.rate != $1.rate ? $0.rate > $1.rate : $0.index < $1.index }
        return list.map { item in
            let res = OverseasVariants.label(fromPath: item.url)
            return OverseasVariants.Option(url: item.url, quality: res.isEmpty ? OverseasVariants.label(bitrate: item.rate) : res)
        }
    }

    static func imageURL(_ url: String, size: String) -> String {
        let sep = url.contains("?") ? "&" : "?"
        return "\(url)\(sep)name=\(size)"
    }

    static func imageExtension(_ url: String) -> String {
        let path = url.substringBefore("?")
        let ext = (path as NSString).pathExtension.lowercased()
        if ["jpg", "jpeg", "png", "webp", "gif"].contains(ext) { return ext }
        if let fmt = Rx(#"[?&]format=(\w+)"#).first(in: url) { return fmt.lowercased() }
        return "jpg"
    }

    /// `Wed Oct 10 20:19:24 +0000 2018` → seconds
    static func parseTime(_ s: String) -> Int64 {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEE MMM dd HH:mm:ss Z yyyy"
        return f.date(from: s).map { Int64($0.timeIntervalSince1970) } ?? 0
    }
}

/// Shared by overseas platforms: network-layer failures mostly mean your network can't reach the site, so give an actionable hint; plus a manual cookie jar.
enum OverseasHTTP {
    static func send(_ request: HTTPRequest, site: String) async throws -> HTTPResponse {
        do {
            return try await HTTPClient.shared.send(request)
        } catch let error as CancellationError {
            throw error
        } catch {
            throw unreachable(site)
        }
    }

    static func unreachable(_ site: String) -> VideoParseError {
        VideoParseError(.unknown, "Your network can't reach \(site); you can configure a network proxy in Settings")
    }

    /// Overseas sites that support signing in on the "Me" tab (matching the displayName of OverseasAccount.kinds)
    static let accountSites: Set<String> = ["X", "Instagram", "TikTok", "Reddit", "Facebook"]

    static func loginRequired(_ site: String, reason: String = "") -> VideoParseError {
        let prefix = reason.isEmpty ? "" : reason + ". "
        let action = accountSites.contains(site) ? "; sign in to \(site) on the \"Me\" tab first" : ""
        return VideoParseError(.unknown, "\(prefix)This content requires signing in to \(site) to view\(action)")
    }

    /// Merge Set-Cookie from the response into the cookie string (empty values are mostly delete instructions, ignored)
    static func merge(_ jar: String, _ cookies: [(name: String, value: String)]) -> String {
        var result = jar
        for c in cookies where !c.value.isEmpty {
            result = CookieUtil.setting(c.name, c.value, in: result)
        }
        return result
    }
}
