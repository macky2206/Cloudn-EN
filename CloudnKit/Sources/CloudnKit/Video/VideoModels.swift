// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

public enum VideoPlatform: String, Codable, CaseIterable, Sendable, Identifiable {
    case douyin, xiaohongshu, kuaishou, weibo, acfun, bilibili, pixiv
    case toutiao, tieba, weixin, douban, coolapk, pipix, zuiyou, zhihu
    case twitter, tiktok, instagram, threads
    case ixigua, haokan, weishi, kge, huoshan, lishipin, lvzhou, meipai, pipigaoxiao, xinpianchang, huya, cctv
    case reddit, pinterest, tumblr, imgur, bluesky, snapchat, vimeo, dailymotion, twitch, soundcloud, medium, bangumi
    case youtube, facebook, xiaoheihe, wxchannels

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .douyin: return "Douyin"
        case .xiaohongshu: return "Xiaohongshu"
        case .pixiv: return "Pixiv"
        case .kuaishou: return "Kuaishou"
        case .weibo: return "Weibo"
        case .acfun: return "AcFun"
        case .bilibili: return "Bilibili"
        case .toutiao: return "Toutiao"
        case .tieba: return "Baidu Tieba"
        case .weixin: return "WeChat Official Accounts"
        case .douban: return "Douban"
        case .coolapk: return "Coolapk"
        case .pipix: return "Pipixia"
        case .zuiyou: return "Zuiyou"
        case .zhihu: return "Zhihu"
        case .twitter: return "X (Twitter)"
        case .tiktok: return "TikTok"
        case .instagram: return "Instagram"
        case .threads: return "Threads"
        case .ixigua: return "Xigua Video"
        case .haokan: return "Haokan Video"
        case .weishi: return "Weishi"
        case .kge: return "WeSing"
        case .huoshan: return "Douyin Huoshan"
        case .lishipin: return "Pear Video"
        case .lvzhou: return "Oasis"
        case .meipai: return "Meipai"
        case .pipigaoxiao: return "Pipi Gaoxiao"
        case .xinpianchang: return "Xinpianchang"
        case .huya: return "Huya"
        case .cctv: return "CCTV"
        case .reddit: return "Reddit"
        case .pinterest: return "Pinterest"
        case .tumblr: return "Tumblr"
        case .imgur: return "Imgur"
        case .bluesky: return "Bluesky"
        case .snapchat: return "Snapchat"
        case .vimeo: return "Vimeo"
        case .dailymotion: return "Dailymotion"
        case .twitch: return "Twitch"
        case .soundcloud: return "SoundCloud"
        case .medium: return "Medium"
        case .bangumi: return "Bangumi"
        case .youtube: return "YouTube"
        case .facebook: return "Facebook"
        case .xiaoheihe: return "Xiaoheihe"
        case .wxchannels: return "WeChat Channels"
        }
    }

    /// Account type for platforms that do more when signed in
    public var accountKind: AccountKind? {
        switch self {
        case .douyin: return .douyin
        case .bilibili: return .bilibili
        case .xiaohongshu: return .xiaohongshu
        case .pixiv: return .pixiv
        case .zhihu: return .zhihu
        case .wxchannels: return .yuanbao
        case .twitter: return .twitter
        case .instagram: return .instagram
        case .tiktok: return .tiktok
        case .reddit: return .reddit
        case .facebook: return .facebook
        case .threads: return .threads
        default: return nil
        }
    }
}

public enum MediaKind: String, Codable, Sendable { case video, image, audio }

/// A downloadable media item, carrying the request headers its direct link really needs
public struct VideoMedia: Hashable, Identifiable, Sendable {
    public let id: UUID
    public let url: String
    public let kind: MediaKind
    public let fileName: String
    public let size: Int64
    /// m3u8 stream: downloaded via HLS segment merging
    public let isHLS: Bool
    public let headers: [String: String]
    /// Quality/spec, display only
    public let quality: String
    /// Separate audio track (Bilibili DASH); when non-empty, it must be muxed with the video after download
    public let audioURL: String
    /// Different qualities of the same video share a group name (empty string means a standalone media item). The first in a group is the default (highest quality);
    /// the UI merges them into one row to choose from, "Download All" only downloads the selected one per group; each quality's file name must differ
    public let variantGroup: String

    public init(url: String, kind: MediaKind, fileName: String, size: Int64 = -1, isHLS: Bool = false,
                headers: [String: String] = [:], quality: String = "", audioURL: String = "", variantGroup: String = "") {
        self.id = UUID()
        self.url = url
        self.kind = kind
        self.fileName = fileName
        self.size = size
        self.isHLS = isHLS
        self.headers = headers
        self.quality = quality
        self.audioURL = audioURL
        self.variantGroup = variantGroup
    }

    func withSecureURLs() -> VideoMedia {
        VideoMedia(url: VideoHTTP.secureURL(url), kind: kind, fileName: fileName, size: size, isHLS: isHLS,
                   headers: headers, quality: quality, audioURL: VideoHTTP.secureURL(audioURL), variantGroup: variantGroup)
    }
}

/// One item in a collection / playlist / multi-part video: only the post link is recorded, parsed item by item when downloading
public struct VideoEntry: Hashable, Sendable, Identifiable {
    public let id: UUID
    public let title: String
    /// Post link recognizable by VideoLinkParser
    public let url: String
    /// Seconds; nil if unknown
    public let duration: Double?
    public let cover: String

    public init(title: String, url: String, duration: Double? = nil, cover: String = "") {
        self.id = UUID()
        self.title = title
        self.url = url
        self.duration = duration
        self.cover = cover
    }
}

/// Subtitle track: fetched when downloading and converted to SRT (see SubtitleConverter)
public struct SubtitleTrack: Hashable, Sendable, Identifiable {
    public enum Format: String, Sendable { case srt, vtt, biliJSON, youtubeJSON3 }

    public let id: UUID
    /// Display name, e.g. "Chinese (auto-generated)"
    public let name: String
    /// Language code, used in the file name, e.g. zh-Hans
    public let language: String
    public let url: String
    public let format: Format
    public let headers: [String: String]
    /// Machine auto-generated subtitles
    public let automatic: Bool

    public init(name: String, language: String, url: String, format: Format, headers: [String: String] = [:], automatic: Bool = false) {
        self.id = UUID()
        self.name = name
        self.language = language
        self.url = url
        self.format = format
        self.headers = headers
        self.automatic = automatic
    }
}

/// The result of one parse: one post (video / gallery)
public struct VideoParseResult: Sendable, Identifiable {
    public let id = UUID()
    public let platform: VideoPlatform
    public let title: String
    public let author: String
    public let avatar: String
    public let cover: String
    public let text: String
    public let timestamp: Int64
    public let url: String
    public let medias: [VideoMedia]
    /// Extra note for the user (e.g. some images are only available as watermarked platform images); empty string means none
    public let notice: String
    /// Collection / playlist / multi-part: the individual posts (when non-empty, the UI shows a collection with multi-select batch download)
    public let entries: [VideoEntry]
    /// Downloadable subtitles
    public let subtitles: [SubtitleTrack]
    /// The author's account on the platform (e.g. Douyin ID); empty if unavailable
    public let authorID: String
    /// Stem used for media file names (all file names start with it); replaced when renaming to "author_account_publish time"; empty means renaming isn't supported
    public let fileBase: String

    public init(platform: VideoPlatform, title: String, author: String = "", avatar: String = "", cover: String = "",
                text: String = "", timestamp: Int64 = 0, url: String = "", medias: [VideoMedia] = [], notice: String = "",
                entries: [VideoEntry] = [], subtitles: [SubtitleTrack] = [], authorID: String = "", fileBase: String = "") {
        self.authorID = authorID
        self.fileBase = fileBase
        self.platform = platform
        self.title = title
        self.author = author
        self.avatar = avatar
        self.cover = cover
        self.text = text
        self.timestamp = timestamp
        self.url = url
        self.medias = medias
        self.notice = notice
        self.entries = entries
        self.subtitles = subtitles
    }

    /// Default target of "Download All": only the first (highest quality) of each quality group, plus all other media (standalone videos, images)
    public var defaultDownloads: [VideoMedia] {
        var seen = Set<String>()
        return medias.filter { media in
            guard !media.variantGroup.isEmpty else { return true }
            return seen.insert(media.variantGroup).inserted
        }
    }

    public var videoCount: Int { medias.filter { $0.kind == .video }.count }
    public var imageCount: Int { medias.filter { $0.kind == .image }.count }

    /// Live photos: image id → paired video (same name as the image plus a `_live` suffix, e.g. `post_1.jpg` + `post_1_live.mp4`).
    /// Paired videos hang on their image in the UI and aren't listed as separate videos
    public var livePairs: [UUID: VideoMedia] { Self.livePairs(medias) }

    /// Rewrite file names as "author_account_publish time" (only the leading fileBase is replaced; quality / index / _live suffixes are kept);
    /// returned as-is when the author or publish time is missing, or the file name doesn't start with fileBase
    public func authorStyledName(_ fileName: String) -> String {
        guard !fileBase.isEmpty, fileName.hasPrefix(fileBase), !author.isEmpty, timestamp > 0 else { return fileName }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let date = formatter.string(from: Date(timeIntervalSince1970: TimeInterval(timestamp)))
        let base = FileNames.base([author, authorID, date].filter { !$0.isEmpty }.joined(separator: "_"), fallback: fileBase)
        return base + fileName.dropFirst(fileBase.count)
    }

    static func livePairs(_ medias: [VideoMedia]) -> [UUID: VideoMedia] {
        let suffix = "_live"
        var images: [String: UUID] = [:]
        for media in medias where media.kind == .image {
            let stem = (media.fileName as NSString).deletingPathExtension
            if images[stem] == nil { images[stem] = media.id }
        }
        var pairs: [UUID: VideoMedia] = [:]
        for media in medias where media.kind == .video {
            let stem = (media.fileName as NSString).deletingPathExtension
            guard stem.hasSuffix(suffix), let image = images[String(stem.dropLast(suffix.count))], pairs[image] == nil else { continue }
            pairs[image] = media
        }
        return pairs
    }
}

extension VideoParseResult: Hashable {
    public static func == (lhs: VideoParseResult, rhs: VideoParseResult) -> Bool { lhs.id == rhs.id }
    public func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

public enum VideoParseErrorKind: Sendable { case blocked, notFound, network, unsupported, unknown }

public struct VideoParseError: Error, LocalizedError, Sendable {
    public let kind: VideoParseErrorKind
    public let detail: String
    /// URL suggested for opening in web sniffing (e.g. the final URL after short-link expansion); nil means use the original link
    public let sniffURL: String?

    public init(_ kind: VideoParseErrorKind, _ detail: String, sniffURL: String? = nil) {
        self.kind = kind
        self.detail = detail
        self.sniffURL = sniffURL
    }

    /// One line for the user (details stay in detail)
    public var errorDescription: String? {
        switch kind {
        case .blocked: return "The platform's risk control blocked this request; try again later"
        case .notFound: return "The content doesn't exist, was deleted or isn't visible"
        case .network: return "Network request failed; check your network and retry"
        case .unsupported, .unknown: return detail.isEmpty ? "Parse failed; try again later" : detail
        }
    }
}

/// Detection result: platform + resource type + id; short links have an empty id and must be expanded first
public struct DetectedVideoLink: Sendable, Equatable {
    public let platform: VideoPlatform
    public let kind: String
    public let id: String
    public let url: String

    public var isShortLink: Bool { kind == "short" }

    public init(platform: VideoPlatform, kind: String, id: String, url: String) {
        self.platform = platform
        self.kind = kind
        self.id = id
        self.url = url
    }
}

/// The ability to "run the page in a real browser engine, then extract data" (Douyin needs it).
/// Implemented on iOS by a hidden WKWebView; not provided in unit tests/Linux.
public protocol WebPageExtractor: Sendable {
    /// Open url, poll readyScript until it returns true, then run extractScript and return its JSON text.
    /// cookie (`a=1; b=2` form, may be empty) is written for the site before the page loads, for content only visible after login
    func extract(url: String, userAgent: String, cookie: String, documentStartScripts: [String],
                 readyScript: String, extractScript: String, timeout: TimeInterval) async -> String?
    /// Same as above, for batch paging: progressScript also runs on each poll, and its return value goes to `CollectionProgress.report(scriptValue:)`;
    /// when the user asks to stop early (`CollectionProgress.isStopRequested`), don't wait for readyScript; run extractScript right away to get what's there
    func extract(url: String, userAgent: String, cookie: String, documentStartScripts: [String],
                 readyScript: String, progressScript: String, extractScript: String, timeout: TimeInterval) async -> String?
}

public extension WebPageExtractor {
    /// By default no progress reporting and no early stop
    func extract(url: String, userAgent: String, cookie: String, documentStartScripts: [String],
                 readyScript: String, progressScript: String, extractScript: String, timeout: TimeInterval) async -> String? {
        await extract(url: url, userAgent: userAgent, cookie: cookie, documentStartScripts: documentStartScripts,
                      readyScript: readyScript, extractScript: extractScript, timeout: timeout)
    }
}
