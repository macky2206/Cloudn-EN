// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

protocol VideoParser: Sendable {
    var platform: VideoPlatform { get }
    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult
}

/// Detect → expand short link → get the platform's cookie → hand to the matching parser
public final class VideoParseService: Sendable {
    private let credentials: CredentialStore
    private let parsers: [VideoPlatform: VideoParser]

    public init(credentials: CredentialStore, webExtractor: WebPageExtractor?) {
        self.credentials = credentials
        let list: [VideoParser] = [
            DouyinParser(extractor: webExtractor),
            XiaohongshuParser(),
            PixivParser(),
            KuaishouParser(extractor: webExtractor),
            WeiboParser(),
            AcFunParser(),
            BilibiliParser(),
            ZhihuParser(),
            TwitterParser(),
            TikTokParser(),
            InstagramParser(),
            ThreadsParser(),
            ToutiaoParser(),
            TiebaParser(),
            WeixinParser(),
            DoubanParser(),
            CoolapkParser(),
            PipixParser(),
            ZuiyouParser(),
            IxiguaParser(),
            HaokanParser(),
            WeishiParser(),
            KgeParser(),
            HuoshanParser(),
            LishipinParser(),
            LvzhouParser(),
            MeipaiParser(),
            PipigaoxiaoParser(),
            XinpianchangParser(),
            HuyaParser(),
            CctvParser(),
            VimeoParser(),
            DailymotionParser(),
            TwitchParser(),
            SoundCloudParser(),
            MediumParser(),
            BangumiParser(),
            RedditParser(),
            PinterestParser(),
            TumblrParser(),
            ImgurParser(),
            BlueskyParser(),
            SnapchatParser(),
            WxChannelsParser(),
            YouTubeParser(),
            FacebookParser(extractor: webExtractor),
            XiaoheiheParser(extractor: webExtractor)
        ]
        parsers = Dictionary(uniqueKeysWithValues: list.map { ($0.platform, $0) })
    }

    public func parse(_ link: DetectedVideoLink) async throws -> VideoParseResult {
        // Each step's time goes into the diagnostic log (only platform and seconds, no links): on a real device you can see at a glance which step is slow
        var steps = ParseSteps(platform: link.platform.displayName)
        do {
            let result = try await parse(link, steps: &steps)
            Log.info(steps.summary(outcome: "finished"))
            return result
        } catch {
            Log.info(steps.summary(outcome: error is CancellationError ? "cancelled" : "failed"))
            throw error
        }
    }

    private func parse(_ link: DetectedVideoLink, steps: inout ParseSteps) async throws -> VideoParseResult {
        let resolved = link.isShortLink ? try await steps.measure("expand short link") { try await expand(link) } : link
        guard let parser = parsers[resolved.platform] else {
            throw VideoParseError(.unsupported, "Resolving \(resolved.platform.displayName) isn't supported yet")
        }
        if let error = Self.unexpandedError(original: link, resolved: resolved) { throw error }
        var cookie = ""
        if let kind = resolved.platform.accountKind { cookie = await credentials.cookie(for: kind) ?? "" }
        let result: VideoParseResult
        do {
            result = try await steps.measure("parse") { try await parser.parse(resolved, cookie: cookie) }
        } catch let error as VideoParseError {
            throw Self.attachExpandedSniffURL(error, original: link, resolved: resolved)
        }
        // Results with only one multi-quality m3u8 are split into selectable qualities
        let medias = await steps.measure("split qualities") { await HLSVariants.expand(result.medias.map { $0.withSecureURLs() }) }
        return VideoParseResult(platform: result.platform, title: result.title, author: result.author, avatar: result.avatar,
                                cover: VideoHTTP.secureURL(result.cover), text: result.text, timestamp: result.timestamp,
                                url: result.url, medias: medias, notice: result.notice,
                                entries: result.entries, subtitles: result.subtitles, authorID: result.authorID,
                                fileBase: result.fileBase)
    }

    /// Still a short link after expansion (except Kuaishou, whose parser expands its own short links):
    /// final URL changed but unrecognized → points to an unsupported page (live room, event page…), attach the final URL for web sniffing; final URL unchanged → expansion failed
    static func unexpandedError(original: DetectedVideoLink, resolved: DetectedVideoLink) -> VideoParseError? {
        guard resolved.isShortLink, resolved.platform != .kuaishou else { return nil }
        if resolved.url != original.url {
            return VideoParseError(.unsupported, "This kind of link isn't supported yet: the short link points to a page that isn't a resolvable \(resolved.platform.displayName) post; try web sniffing",
                                   sniffURL: resolved.url)
        }
        return VideoParseError(.unsupported, "Failed to expand the short link; copy the full link and retry")
    }

    /// After a short link expands to a final URL, if the specific parser's error has no sniffURL, add the expanded URL so web sniffing doesn't jump back to the short link's landing page
    static func attachExpandedSniffURL(_ error: VideoParseError, original: DetectedVideoLink, resolved: DetectedVideoLink) -> VideoParseError {
        guard error.sniffURL == nil, resolved.url != original.url else { return error }
        return VideoParseError(error.kind, error.detail, sniffURL: resolved.url)
    }

    /// Expand a short link (up to 5 hops); use the new detection result if the final URL can be recognized again
    private func expand(_ link: DetectedVideoLink) async throws -> DetectedVideoLink {
        var current = link
        let ua: String
        switch link.platform {
        case .douyin, .kuaishou: ua = VideoHTTP.uaIPhone
        // t.co returns 200 + meta refresh to browser UAs instead of 301; same for Threads share links
        case .twitter, .threads: ua = "curl/8.5.0"
        default: ua = VideoHTTP.uaChrome
        }
        for _ in 0..<5 {
            guard let next = try await VideoHTTP.expandRedirect(current.url, headers: ["User-Agent": ua]) else { return current }
            guard let again = VideoLinkParser.parse(next) else {
                return DetectedVideoLink(platform: current.platform, kind: current.kind, id: current.id, url: next)
            }
            if !again.isShortLink { return again }
            current = again
        }
        return current
    }
}

/// Time taken by each step of one parse
struct ParseSteps {
    let platform: String
    private let start = Date()
    private(set) var parts: [(name: String, seconds: Double)] = []

    init(platform: String) {
        self.platform = platform
    }

    mutating func measure<T>(_ name: String, _ work: () async throws -> T) async rethrows -> T {
        let begin = Date()
        defer { parts.append((name, Date().timeIntervalSince(begin))) }
        return try await work()
    }

    /// "Parse Douyin finished: expand short link 0.3 s, parse 2.1 s, total 2.4 s"
    func summary(outcome: String) -> String {
        let format = { (seconds: Double) in String(format: "%.1f s", seconds) }
        let detail = parts.map { "\($0.name) \(format($0.seconds))" } + ["total \(format(Date().timeIntervalSince(start)))"]
        return "Parse \(platform) \(outcome): " + detail.joined(separator: ", ")
    }
}

/// Account cookie validation (called before saving login state), returns the nickname; nil if invalid
public enum AccountValidator {
    /// Storage form of unified credentials: 123 stores a bare JWT, Xunlei stores serialized credential JSON, the rest are cookie strings
    public static func normalize(_ kind: AccountKind, _ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch kind {
        case .pan123: return Pan123Resolver.normalizeToken(trimmed)
        case .xunlei: return XunleiCredential.parse(trimmed)?.serialized ?? trimmed
        case .guangya: return GuangYaCredential.parse(trimmed)?.serialized ?? trimmed
        case .aliyun: return AliyunCredential.parse(trimmed)?.serialized ?? trimmed
        case .onedrive, .gdrive: return OAuthCredential.parse(trimmed)?.serialized ?? trimmed
        case .pikpak: return PikPakResolver.normalizeCredential(trimmed)
        case .cloud189: return Cloud189Resolver.normalizeCredential(trimmed)
        case .dropbox: return DropboxResolver.normalizeCredential(trimmed)
        case .webdav: return WebDAVResolver.normalizeCredential(trimmed)
        case .instagram, .threads:
            if (CookieUtil.value(of: "ds_user_id", in: trimmed) ?? "").isEmpty,
               let uid = OverseasAccount.igUserID(cookie: trimmed) {
                return CookieUtil.setting("ds_user_id", uid, in: trimmed)
            }
            return trimmed
        default: return trimmed
        }
    }

    public static func validate(_ kind: AccountKind, cookie: String) async -> String? {
        switch kind {
        case .quark:
            return await QuarkFamilyResolver(config: .quark, credentials: NoCredentials()).fetchNickname(cookie: cookie)
        case .uc:
            return await QuarkFamilyResolver(config: .uc, credentials: NoCredentials()).fetchNickname(cookie: cookie)
        case .douyin:
            return await DouyinParser.validate(cookie: cookie)
        case .bilibili:
            return await BilibiliParser.nickname(cookie: cookie)
        case .xiaohongshu:
            return await XiaohongshuParser.validate(cookie: cookie)
        case .pixiv:
            return await PixivParser.validate(cookie: cookie)
        case .zhihu:
            return await ZhihuParser.validate(cookie: cookie)
        case .yuanbao:
            return await WxChannelsParser.validate(cookie: cookie)
        case .twitter:
            return await TwitterParser.validate(cookie: cookie)
        case .instagram:
            return await InstagramParser.validate(cookie: cookie)
        case .tiktok:
            return await TikTokParser.validate(cookie: cookie)
        case .reddit:
            return await RedditParser.validate(cookie: cookie)
        case .facebook:
            return await FacebookParser.validate(cookie: cookie)
        case .threads:
            return await ThreadsParser.validate(cookie: cookie)
        case .baidu:
            guard BaiduResolver.isValidCookie(cookie) else { return nil }
            return await BaiduResolver(credentials: NoCredentials()).fetchNickname(cookie: cookie)
        case .pan115:
            guard Pan115Resolver.isValidCookie(cookie) else { return nil }
            return await Pan115Resolver(credentials: NoCredentials()).fetchNickname(cookie: cookie)
        case .pan123:
            let token = Pan123Resolver.normalizeToken(cookie)
            guard !token.isEmpty else { return nil }
            return await Pan123Resolver(credentials: NoCredentials()).fetchNickname(token: token)
        case .c139:
            // 139 has no lightweight account info API: considered valid if login fields are complete and a phone number can be decoded (the server validates again when fetching links)
            guard C139Resolver.isValidCookie(cookie), C139Resolver.account(in: cookie) != nil else { return nil }
            return C139Resolver.displayAccount(in: cookie) ?? "139 Cloud user"
        case .xunlei:
            guard let cred = XunleiCredential.parse(cookie),
                  await XunleiResolver(credentials: NoCredentials()).validate(cred) else { return nil }
            // The token includes a user ID: use its last four digits to tell multiple accounts apart (same names would be overwritten as one account)
            let sub = XunleiCredential.jwtClaim(cred.accessToken, "sub").string
            if sub.count >= 4 {
                return "Xunlei user · \(sub.suffix(4))"
            }
            return "Xunlei Drive user"
        case .guangya:
            guard let cred = GuangYaCredential.parse(cookie) else { return nil }
            if let name = await GuangYaLogin.nickname(cred, client: .shared) { return name }
            // Access token expired but refresh_token still valid: considered valid if renewal succeeds (the parser renews again when fetching links and writes back)
            guard let renewed = await GuangYaLogin.refresh(cred, client: .shared) else { return nil }
            // The app then saves the old credentials: record the new ones, and the parser swaps them in when it reads the old ones
            await CredentialRenewal.shared.recordValidated(.guangya, consumedRefreshToken: cred.refreshToken, renewed: renewed.serialized)
            return await GuangYaLogin.nickname(renewed, client: .shared) ?? "GuangYa Drive user"
        case .ilanzou:
            guard let cred = ILanzouCredential.parse(cookie) else { return nil }
            return await ILanzouResolver.accountInfo(appToken: cred.appToken, uuid: cred.uuid, client: .shared)?.nickname
        case .lanzou:
            guard let params = await LanzouAccount.loginParams(cookie: cookie) else { return nil }
            return "Lanzou Cloud user \(params.uid)"
        case .onedrive:
            guard let cred = OAuthCredential.parse(cookie) else { return nil }
            return await OneDriveResolver.accountName(cred)
        case .gdrive:
            guard let cred = OAuthCredential.parse(cookie) else { return nil }
            return await GoogleDriveResolver.accountName(cred)
        case .pikpak: return await PikPakResolver.validate(cookie: cookie)
        case .cloud189: return await Cloud189Resolver.validate(cookie: cookie)
        case .dropbox: return await DropboxResolver.validate(cookie: cookie)
        case .webdav: return await WebDAVResolver.validate(cookie: cookie)
        case .aliyun:
            guard let cred = AliyunCredential.parse(cookie) else { return nil }
            return await AliyunCredential.nickname(cred, client: .shared)
        }
    }
}

extension AccountValidator {
    /// Whether the network reaches the platform: any HTTP response counts (to tell "login expired" from "no network / blocked")
    public static func reachable(_ url: String) async -> Bool {
        (try? await HTTPClient.shared.send(HTTPRequest(url: url, method: "HEAD", timeout: 10))) != nil
    }
}

/// Credential source that provides no accounts (for validation and tests)
public struct NoCredentials: CredentialStore {
    public init() {}
    public func cookie(for kind: AccountKind) async -> String? { nil }
    public func updateCookie(_ new: String, replacing old: String, for kind: AccountKind) async {}
}
