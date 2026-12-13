// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
#if DEBUG
import CloudnKit
import Foundation
import Network
import SwiftUI
import UIKit

/// Screenshot mode (Debug builds only): active only when launched with `-CloudnScreenshot <screen>`, for CI automated screenshots (see .github/workflows/screenshots.yml).
///
/// When active:
/// - The data folder becomes a temp folder wiped and rebuilt on every launch, preloaded with a fixed set of demo data (recents, bookmarks, downloads, parse results, preview files);
///   "first use" screens (resolve-empty etc.) get nothing preloaded;
/// - Preferences are written only to the volatile argument domain (clipboard prompts, auto update checks, Live Activities, notifications etc. turned off);
/// - "Downloading" tasks connect to a rate-limited service on the loopback address, with real progress and speed, without going online;
/// - Drive shares, My Drive, saving to drive and video parsing are replaced with local demo data (the share page's various error states come from here too);
/// - Demo accounts (simulator only) are written to the keychain only at the moment the account store reads them and deleted right after, never left in the keychain.
///
/// When launched without this argument `screen` is nil and none of this code runs; Release builds don't contain this file's contents
enum ScreenshotMode {
    enum Screen: String, CaseIterable {
        // Resolve
        case resolve
        /// First open: no history at all
        case resolveEmpty = "resolve-empty"
        /// A link on the clipboard
        case clipboard
        /// The input box recognized a drive share and access code
        case detect
        /// A single post resolving
        case resolving
        /// Fetching an author's profile page by page
        case collecting
        /// Resolve failed: offers web sniffing / sign in
        case resolveFailed = "resolve-failed"
        // Post detail
        case video
        /// Just added to downloads: row end becomes progress, toast at the bottom
        case videoAdded = "video-added"
        /// Multiple qualities + separate tracks + subtitles + expired login
        case videoBili = "video-bili"
        /// Author profile / collection selection
        case collection
        case batch
        // Drive shares
        case share
        case shareSelect = "share-select"
        case sharePassword = "share-password"
        case shareExpired = "share-expired"
        case shareGuest = "share-guest"
        /// Save to drive: choose the destination folder
        case save
        // Web sniffer
        case sniffer
        case snifferList = "sniffer-list"
        case snifferRecord = "sniffer-record"
        // Downloads
        case downloads
        case downloadsEmpty = "downloads-empty"
        /// Only one expanded share group: shows the group's failed task with an expired (refreshable) direct link
        case downloadsGroup = "downloads-group"
        case previewImage = "preview-image"
        case previewText = "preview-text"
        // Me
        case me
        case meEmpty = "me-empty"
        case accountList = "account-list"
        case drive
        case settings
        /// Real network: a GitHub repository (same as the normal flow after pasting a link)
        case github

        var tab: AppTab {
            switch self {
            case .downloads, .downloadsEmpty, .downloadsGroup, .previewImage, .previewText: return .downloads
            case .me, .meEmpty, .accountList, .drive, .settings: return .me
            default: return .resolve
            }
        }

        /// First use: no records, downloads or accounts preloaded
        var isFresh: Bool { [Screen.resolveEmpty, .clipboard, .downloadsEmpty, .meEmpty].contains(self) }

        var isShare: Bool { [Screen.share, .shareSelect, .sharePassword, .shareExpired, .shareGuest, .save].contains(self) }
    }

    static let argument = "-CloudnScreenshot"

    /// The screen given by the launch argument; nil without the argument (normal launch)
    static let screen: Screen? = {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: ScreenshotMode.argument), i + 1 < args.count else { return nil }
        return Screen(rawValue: args[i + 1])
    }()

    static var isActive: Bool { screen != nil }

    /// `-CloudnAccent RRGGBB`: take screenshots with the given accent color (to check each accent's contrast); nil without it (default terracotta)
    static let accentHex: String? = {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-CloudnAccent"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }()

    struct Directories {
        let support: URL
        let documents: URL
    }

    /// Demo parse result (video + gallery + live photo)
    @MainActor private(set) static var demoResult: VideoParseResult?
    /// Bilibili: multiple qualities, separate tracks, subtitles
    @MainActor private(set) static var biliResult: VideoParseResult?
    /// Author profile (collection selection)
    @MainActor private(set) static var collectionResult: VideoParseResult?
    /// Local file opened by the preview page
    @MainActor private(set) static var previewImageURL: URL?
    @MainActor private(set) static var previewTextURL: URL?

    @MainActor private static let server = DemoDownloadServer()
    @MainActor private static var seededKeychainKeys: [String] = []

    // MARK: Launch setup

    /// Called first during AppModel init: in screenshot mode prepares the temp folder and demo data and returns the folder; on normal launch returns nil and does nothing
    @MainActor
    static func prepare() -> Directories? {
        guard let screen else { return nil }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("CloudnScreenshot", isDirectory: true)
        try? fm.removeItem(at: root)
        let support = root.appendingPathComponent("support", isDirectory: true)
        let documents = root.appendingPathComponent("documents", isDirectory: true)
        let media = root.appendingPathComponent("media", isDirectory: true)
        for dir in [support, documents, media] { try? fm.createDirectory(at: dir, withIntermediateDirectories: true) }

        applyDefaults(screen)
        let port: UInt16 = server.start() ? server.port : 0
        let images = writeMedia(media: media, documents: documents)
        if !screen.isFresh {
            writeBookmarks(support: support)
            writeDownloads(support: support, port: port)
            seedAccounts()
        }
        if screen == .clipboard {
            // What the app wrote itself doesn't count as "handled": the Resolve page prompts as usual
            UIPasteboard.general.string = "7.94 Copy and open Douyin to see [Hillside Walks's posts] West Lake after the rain https://v.douyin.com/iRNBho6/ 07/12 Gbq:/"
        }
        demoResult = makeResult(images: images, port: port)
        biliResult = makeBiliResult(images: images, port: port)
        collectionResult = makeCollection(images: images)
        return Directories(support: support, documents: documents)
    }

    /// The account store has read the demo accounts into memory: delete them from the keychain (only the ones written this time)
    @MainActor
    static func accountsLoaded() {
        for key in seededKeychainKeys { Keychain.delete(key) }
        seededKeychainKeys = []
    }

    /// Preferences go into the argument domain (highest priority, not persisted, gone on exit)
    private static func applyDefaults(_ screen: Screen) {
        // Bilibili's login has expired (red dot on the "Me" tab, re-sign-in hint on the post page); the rest are valid
        let health: [String: AccountStore.HealthRecord] = Dictionary(uniqueKeysWithValues: demoAccounts.map {
            ($0.kind.rawValue, AccountStore.HealthRecord(expired: $0.kind == .bilibili, checkedAt: Date()))
        })
        var overrides: [String: Any] = [
            "acceptedNotice": true,
            "clipboardHint": screen == .clipboard,
            "autoCheckUpdates": false,
            "lastUpdateCheck": Date(),
            "liveActivity": false,
            "notifyOnFinish": false,
            "autoSaveToPhotos": false,
            "maxConcurrentTasks": 2,
            "retryCount": 3,
            "speedLimitKB": 0,
            "appearance": Appearance.system.rawValue,
            "accentHex": accentHex ?? "",
            "platformIconStyle": PlatformIconStyle.line.rawValue,
            "hiddenDrives": [String](),
            "proxyEnabled": false,
            "multiAccountDownload": false,
        ]
        if let data = try? JSONEncoder().encode(health) { overrides["accountHealth"] = data }
        if !screen.isFresh {
            // Capacity on the "Me" tab drive cards (last cached value)
            let tb: Int64 = 1 << 40
            let quotas = [
                "quark": CachedQuota(used: tb * 138 / 100, total: tb * 6, owner: "Cloud Chen"),
                "baidu": CachedQuota(used: tb * 162 / 100, total: tb * 205 / 100, owner: "Zhou Chen"),
                "pan123": CachedQuota(used: tb * 31 / 100, total: tb * 2, owner: "chenzhou"),
            ]
            if let data = try? JSONEncoder().encode(quotas) { overrides["accounts.quotaCache"] = data }
        }
        let defaults = UserDefaults.standard
        var domain = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        domain.merge(overrides) { $1 }
        defaults.setVolatileDomain(domain, forName: UserDefaults.argumentDomain)
    }

    // MARK: Demo accounts

    private static let demoAccounts: [(kind: AccountKind, names: [String])] = [
        (.quark, ["Cloud Chen", "Chen (work)"]),
        (.baidu, ["Zhou Chen"]),
        (.pan123, ["chenzhou"]),
        (.bilibili, ["Chen, no cilantro"]),
        (.xiaohongshu, ["Hillside Walks"]),
    ]

    /// Written only on the simulator and only when the platform has no account on this device; deleted by accountsLoaded right after AppModel builds the account store
    @MainActor
    private static func seedAccounts() {
        #if targetEnvironment(simulator)
        let encoder = JSONEncoder()
        for (kind, names) in demoAccounts {
            guard Keychain.read(kind.rawValue) == nil, Keychain.read(kind.rawValue + ".extra") == nil else { continue }
            let accounts = names.enumerated().map { index, name in
                Account(cookie: "cloudn-screenshot-demo-\(kind.rawValue)-\(index)", nickname: name,
                        updatedAt: Date().addingTimeInterval(-86_400 * Double(index + 2)))
            }
            guard let primary = try? encoder.encode(accounts[0]), Keychain.write(kind.rawValue, primary) else { continue }
            seededKeychainKeys.append(kind.rawValue)
            if accounts.count > 1, let extra = try? encoder.encode(Array(accounts.dropFirst())),
               Keychain.write(kind.rawValue + ".extra", extra) {
                seededKeychainKeys.append(kind.rawValue + ".extra")
            }
        }
        #endif
    }

    // MARK: Demo links

    static let designShareURL = "https://pan.quark.cn/s/7f3a9c2e1b4d"

    /// The link each screen opens
    static var demoLink: String {
        switch screen {
        case .detect: return "Link: https://pan.baidu.com/s/1Xa9kLmN2bQ7rTcV Access code: 8k2m Copy this and open the Baidu Netdisk app for easier access"
        case .resolving, .resolveFailed: return "https://www.bilibili.com/video/BV1xK4y1Z7aB"
        case .github: return "https://github.com/mengangs/Cloudn"
        case .collecting: return "https://www.douyin.com/user/MS4wLjABAAAAv7iSuuXDJGDvJkmH_vz1qkDZYo1apxgzaxdBSeIuPi2tKj"
        case .sharePassword: return "https://pan.baidu.com/s/1AbCdEfGh2jKmN3p"
        case .shareExpired: return "https://pan.quark.cn/s/0d9e8f7a6b5c"
        case .shareGuest: return "https://pan.xunlei.com/s/VNa1b2c3d4e5f6g7h8"
        default: return designShareURL
        }
    }

    // MARK: Bookmarks and recents

    private static func writeBookmarks(support: URL) {
        let now = Date()
        let bookmarks = [
            Bookmark(title: "Weekly Wallpapers", text: "https://pan.quark.cn/s/2b8e4f6a9c1d", source: "Quark Drive", createdAt: now.addingTimeInterval(-86_400 * 3)),
            Bookmark(title: "Documentary Collection", text: "https://pan.xunlei.com/s/VNa1b2c3d4e5f6g7h8", source: "Xunlei Drive", createdAt: now.addingTimeInterval(-86_400 * 5)),
            Bookmark(title: "Cloudn", text: "https://github.com/mengangs/Cloudn", source: "GitHub", createdAt: now.addingTimeInterval(-86_400 * 6)),
            Bookmark(title: "Handy Tools", text: "https://wwi.lanzoux.com/b0f1a2b3c", source: "Lanzou Cloud", createdAt: now.addingTimeInterval(-86_400 * 9)),
        ]
        let history = [
            Bookmark(title: "Design Assets", text: designShareURL, source: "Quark Drive", createdAt: now.addingTimeInterval(-12 * 60)),
            Bookmark(title: "West Lake after the rain, along Su Causeway to Broken Bridge", text: "https://www.xiaohongshu.com/explore/66f1a2b3000000001e03c4d5",
                     source: "Xiaohongshu", createdAt: now.addingTimeInterval(-35 * 60)),
            Bookmark(title: "Final Exam Notes", text: "https://pan.baidu.com/s/1Xa9kLmN2bQ7rTcV?pwd=8k2m", source: "Baidu Netdisk",
                     createdAt: now.addingTimeInterval(-2 * 3600)),
            Bookmark(title: "City Night Timelapse", text: "https://www.bilibili.com/video/BV1xK4y1Z7aB", source: "Bilibili",
                     createdAt: now.addingTimeInterval(-5 * 3600)),
            Bookmark(title: "SwiftUI in Practice", text: "https://www.123pan.com/s/aBcD-Ef9Gh", source: "123Pan",
                     createdAt: now.addingTimeInterval(-26 * 3600)),
            Bookmark(title: "mengangs/Cloudn", text: "https://github.com/mengangs/Cloudn", source: "GitHub",
                     createdAt: now.addingTimeInterval(-50 * 3600)),
        ]
        let encoder = JSONEncoder()
        if let data = try? encoder.encode(bookmarks) { try? data.write(to: support.appendingPathComponent("bookmarks.json")) }
        if let data = try? encoder.encode(history) { try? data.write(to: support.appendingPathComponent("history.json")) }
    }

    // MARK: Download tasks

    /// Writes the download engine's task table (downloads.json) directly; the engine reads it at startup as usual.
    /// The two "downloading" tasks are written as queued, with finished segments and a preallocated data file; once the engine is in the foreground it resumes from the local rate-limited service
    private static func writeDownloads(support: URL, port: UInt16) {
        let fm = FileManager.default
        let now = Date()
        var list: [[String: Any]] = []

        func add(_ name: String, source: String, total: Int64, status: DownloadStatus, received: Int64 = 0, ago: TimeInterval,
                 finishedAgo: TimeInterval? = nil, error: String? = nil, folder: String = "", group: DownloadGroup? = nil,
                 origin: ShareOrigin? = nil, rate: Int64? = nil) {
            let id = UUID()
            var status = status
            var url = "https://cloudn.invalid/demo/\(id.uuidString.prefix(8))"
            var chunks: [[String: Any]] = received > 0 ? [["start": 0, "end": total - 1, "received": received]] : []
            if let rate {
                if port > 0 {
                    url = "http://127.0.0.1:\(port)/\(id.uuidString.prefix(8)).bin?size=\(total)&rate=\(rate)"
                    // Data file for resuming: preallocated to the full length (sparse file, takes no real space)
                    let dir = support.appendingPathComponent("work/\(id.uuidString)", isDirectory: true)
                    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                    let file = dir.appendingPathComponent("data")
                    fm.createFile(atPath: file.path, contents: nil)
                    if let handle = try? FileHandle(forWritingTo: file) {
                        try? handle.truncate(atOffset: UInt64(total))
                        try? handle.close()
                    }
                    status = .queued
                } else {
                    status = .paused
                }
                chunks = [["start": 0, "end": total - 1, "received": received]]
            }
            let request = DownloadRequest(url: url, fileName: name, folder: folder, expectedSize: total, source: source,
                                          origin: origin, group: group)
            guard let data = try? JSONEncoder().encode(request), let requestObject = try? JSONSerialization.jsonObject(with: data) else { return }
            var item: [String: Any] = [
                "id": id.uuidString,
                "request": requestObject,
                "status": status.rawValue,
                "totalBytes": total,
                "receivedBytes": status == .completed ? total : received,
                "createdAt": now.addingTimeInterval(-ago).timeIntervalSinceReferenceDate,
                "chunks": chunks,
                "phase": 0,
                "segmentsDone": 0,
                "segmentsTotal": 0,
            ]
            if let finishedAgo { item["finishedAt"] = now.addingTimeInterval(-finishedAgo).timeIntervalSinceReferenceDate }
            if status == .completed { item["outputPath"] = folder.isEmpty ? name : folder + "/" + name }
            if let error { item["errorMessage"] = error }
            list.append(item)
        }

        let mb: Int64 = 1024 * 1024
        let groupOnly = screen == .downloadsGroup
        // The newest queued task at the top waits for the two downloading tasks (concurrent download limit 2)
        if !groupOnly {
            add("Final Exam Notes.zip", source: "Baidu Netdisk", total: 128 * mb, status: .queued, ago: 40)
            add("West Lake after the rain_1080P.mp4", source: "Xiaohongshu", total: 86 * mb + 412_000, status: .running, received: 49 * mb,
                ago: 90, rate: 3_400_000)
            add("Hexi Corridor Ep 3.mkv", source: "Quark Drive", total: 1_502 * mb, status: .running, received: 583 * mb,
                ago: 240, rate: 5_900_000)
            add("SwiftUI in Practice Lesson 12.mp4", source: "123Pan", total: 642 * mb, status: .paused, received: 251 * mb, ago: 2 * 3600)
        }
        // A failed task with no source info that can't fetch a new link: retry still uses the original URL (contrast with the refreshable one in the group)
        add("Live Concert 4K.mp4", source: "Baidu Netdisk", total: 2_150 * mb, status: .failed, received: 304 * mb, ago: 3 * 3600,
            error: "HTTP 403: the direct link expired or was refused; resolve again and download")

        // A set of files from one drive share (matches the share in "Recent"; the Resolve page shows 3/5)
        let design = DownloadGroup(title: "Design Assets")
        func origin(_ fid: String, _ name: String, _ size: Int64) -> ShareOrigin {
            ShareOrigin(platform: .quark, shareURL: designShareURL, pwd: "",
                        file: ShareFile(fid: fid, name: name, size: size, isDirectory: false, parentId: "0"))
        }
        for (index, file) in DemoShareService.designFiles.enumerated() {
            add(file.name, source: "Quark Drive", total: file.size, status: file.status, received: file.received, ago: 4 * 3600 + Double(index),
                finishedAgo: file.status == .completed ? 4 * 3600 - 300 : nil, error: file.error, folder: "Design Assets",
                group: design, origin: origin(file.fid, file.name, file.size))
        }

        guard !groupOnly else {
            if let data = try? JSONSerialization.data(withJSONObject: list) { try? data.write(to: support.appendingPathComponent("downloads.json")) }
            return
        }
        add("City Night Timelapse_4K.mp4", source: "Bilibili", total: 237 * mb, status: .completed, ago: 5 * 3600, finishedAgo: 5 * 3600 - 600)

        let album = DownloadGroup(title: "West Lake after the rain")
        let sizes: [Int64] = [2_811_000, 3_402_000, 2_190_000, 4_018_000, 2_655_000, 3_120_000]
        for (index, size) in sizes.enumerated() {
            add("West Lake after the rain_\(index + 1).jpg", source: "Xiaohongshu", total: size, status: .completed, ago: 26 * 3600 + Double(index),
                finishedAgo: 26 * 3600 - 60, folder: "West Lake after the rain", group: album)
        }
        add("Lake at Dusk.png", source: "Quark Drive", total: 8 * mb + 620_000, status: .completed, ago: 50 * 3600, finishedAgo: 50 * 3600 - 30)
        add("Cloudn-1.4.0.ipa", source: "GitHub", total: 18 * mb + 300_000, status: .completed, ago: 72 * 3600, finishedAgo: 72 * 3600 - 20)

        if let data = try? JSONSerialization.data(withJSONObject: list) {
            try? data.write(to: support.appendingPathComponent("downloads.json"))
        }
    }

    // MARK: Parse results

    private struct MediaFiles {
        var cover = ""
        var avatar = ""
        var photos: [String] = []
        var biliCover = ""
        var thumbs: [String] = []
    }

    /// URL on the local rate-limited service (really downloadable, with progress); a nonexistent URL if the service didn't start
    private static func demoURL(_ port: UInt16, _ name: String, size: Int64, rate: Int64 = 2_600_000) -> String {
        port > 0 ? "http://127.0.0.1:\(port)/\(name)?size=\(size)&rate=\(rate)" : "https://cloudn.invalid/\(name)"
    }

    @MainActor
    private static func makeResult(images: MediaFiles, port: UInt16) -> VideoParseResult {
        let title = "West Lake after the rain, along Su Causeway to Broken Bridge"
        var medias = [
            VideoMedia(url: demoURL(port, "video_1080.mp4", size: 90_596_966), kind: .video, fileName: "West Lake after the rain_1080P.mp4",
                       size: 90_596_966, quality: "1080P", variantGroup: "main"),
            VideoMedia(url: demoURL(port, "video_720.mp4", size: 43_201_331), kind: .video, fileName: "West Lake after the rain_720P.mp4",
                       size: 43_201_331, quality: "720P", variantGroup: "main"),
            VideoMedia(url: demoURL(port, "video_540.mp4", size: 23_907_123), kind: .video, fileName: "West Lake after the rain_540P.mp4",
                       size: 23_907_123, quality: "540P", variantGroup: "main"),
        ]
        for (index, url) in images.photos.enumerated() {
            medias.append(VideoMedia(url: url, kind: .image, fileName: "West Lake after the rain_\(index + 1).jpg", size: 2_400_000 + Int64(index) * 310_000))
        }
        // Image 2 is a live photo: the same-named video with _live hangs off the image
        medias.append(VideoMedia(url: demoURL(port, "live_2.mp4", size: 3_280_000), kind: .video, fileName: "West Lake after the rain_2_live.mp4",
                                 size: 3_280_000))
        return VideoParseResult(
            platform: .xiaohongshu, title: title, author: "Hillside Walks", avatar: images.avatar, cover: images.cover,
            text: "It rained all night, and early morning mist rose over West Lake. I walked slowly from the south end of Su Causeway to Broken Bridge, willow branches still dripping, the lake as still as a mirror.\n\n#WestLake #Hangzhou #RainyDay #citywalk",
            timestamp: 1_792_312_920, url: "https://www.xiaohongshu.com/explore/66f1a2b3000000001e03c4d5",
            medias: medias, authorID: "shanye", fileBase: "West Lake after the rain")
    }

    /// Bilibili: four quality tiers (separate audio/video tracks), two subtitles
    @MainActor
    private static func makeBiliResult(images: MediaFiles, port: UInt16) -> VideoParseResult {
        let mb: Int64 = 1024 * 1024
        let audio = demoURL(port, "bili_audio.m4s", size: 21 * mb)
        let levels: [(String, Int64)] = [("4K", 1_146 * mb), ("1080P 60fps", 486 * mb), ("1080P", 312 * mb), ("720P", 156 * mb)]
        let medias = levels.enumerated().map { index, level in
            VideoMedia(url: demoURL(port, "bili_\(index).m4s", size: level.1), kind: .video, fileName: "City Night Timelapse_\(level.0).mp4",
                       size: level.1, quality: level.0, audioURL: audio, variantGroup: "main")
        }
        let subtitles = [
            SubtitleTrack(name: "Chinese (auto-generated)", language: "ai-zh", url: "https://cloudn.invalid/sub_zh.json", format: .biliJSON, automatic: true),
            SubtitleTrack(name: "English", language: "en", url: "https://cloudn.invalid/sub_en.json", format: .biliJSON),
        ]
        return VideoParseResult(
            platform: .bilibili, title: "City Night Timelapse | 24 Hours from the Bund to Lujiazui", author: "Light Traveler", avatar: images.avatar,
            cover: images.biliCover,
            text: "A timelapse shot over three nights from 4,000+ frames. Gear and editing workflow are in the description. Questions welcome!",
            timestamp: 1_791_964_800, url: "https://www.bilibili.com/video/BV1xK4y1Z7aB", medias: medias, subtitles: subtitles,
            fileBase: "City Night Timelapse")
    }

    /// Author profile: a list of posts, all selected by default
    @MainActor
    private static func makeCollection(images: MediaFiles) -> VideoParseResult {
        let titles: [(String, Double)] = [
            ("West Lake after the rain, along Su Causeway to Broken Bridge", 48), ("Morning in Longjing Village, mist over the tea fields", 63), ("The path by Lingyin Temple, autumn is here", 37),
            ("Full hike of Nine Creeks and Eighteen Gullies", 512), ("Southern Song Imperial Street night market, ate the whole street", 214), ("Osmanthus is blooming in Manjuelong", 29),
            ("Boating in Xixi Wetland, water like a mirror", 95), ("Plane trees on Beishan Street, 4 p.m. light", 41), ("Sunrise at Jingshan Temple", 128),
            ("West Lake at night from Chenghuang Pavilion", 57), ("A bike loop around Yanggong Causeway", 302), ("Sunset from Baoshi Hill, more people than clouds", 76),
        ]
        let entries = titles.enumerated().map { index, item in
            VideoEntry(title: item.0, url: "https://www.xiaohongshu.com/explore/66f1a2b3000000001e03c4\(String(format: "%02d", index))",
                       duration: item.1, cover: images.thumbs.isEmpty ? "" : images.thumbs[index % images.thumbs.count])
        }
        return VideoParseResult(platform: .xiaohongshu, title: "Hillside Walks's posts", author: "Hillside Walks", avatar: images.avatar,
                                url: "https://www.xiaohongshu.com/user/profile/5f1a2b3c000000000101d4e5", entries: entries)
    }

    /// The resolve entry point (ResolveView) asks here first: the resolving / resolve-failed screens return a demo result or an error; other screens return nil and resolve as usual
    @MainActor
    static func parse(_ link: DetectedVideoLink) async throws -> VideoParseResult? {
        switch screen {
        case .resolving:
            try await Task.sleep(for: .seconds(3600))
        case .collecting:
            // Paged parsing: the fetched count climbs page by page, then stays fetching
            for fetched in stride(from: 18, through: 54, by: 18) {
                CollectionProgress.report(fetched: fetched, total: 128)
                try await Task.sleep(for: .milliseconds(500))
            }
            try await Task.sleep(for: .seconds(3600))
        case .resolveFailed:
            try await Task.sleep(for: .milliseconds(600))
            throw CloudnError("This video requires signing in to watch")
        default:
            return nil
        }
        return nil
    }

    /// In screenshot mode drive shares, saving and My Drive all use local demo data; returns nil on normal launch
    @MainActor
    static func shareService(for platform: SharePlatform) -> DemoShareService? {
        guard let screen else { return nil }
        return DemoShareService(platform: platform, screen: screen, port: server.port)
    }

    // MARK: Images and preview files (generated at runtime, no network needed)

    @MainActor
    private static func writeMedia(media: URL, documents: URL) -> MediaFiles {
        var files = MediaFiles()
        func save(_ image: UIImage, _ url: URL) -> String {
            guard let data = image.pngData(), (try? data.write(to: url)) != nil else { return "" }
            return url.absoluteString
        }
        files.cover = save(Artwork.render(CGSize(width: 960, height: 600), palette: .lake), media.appendingPathComponent("cover.png"))
        files.biliCover = save(Artwork.render(CGSize(width: 960, height: 600), palette: .dusk, seed: 3), media.appendingPathComponent("bili.png"))
        files.avatar = save(Artwork.render(CGSize(width: 160, height: 160), palette: .dawn), media.appendingPathComponent("avatar.png"))
        let palettes: [Artwork.Palette] = [.lake, .dawn, .forest, .dusk]
        files.photos = palettes.enumerated().map { index, palette in
            save(Artwork.render(CGSize(width: 600, height: 800), palette: palette, seed: CGFloat(index)),
                 media.appendingPathComponent("photo_\(index + 1).png"))
        }
        files.thumbs = palettes.enumerated().map { index, palette in
            save(Artwork.render(CGSize(width: 192, height: 120), palette: palette, seed: CGFloat(index) + 5),
                 media.appendingPathComponent("thumb_\(index + 1).png"))
        }

        let imageURL = documents.appendingPathComponent("Lake at Dusk.png")
        if !save(Artwork.render(CGSize(width: 1200, height: 1600), palette: .dusk, seed: 2), imageURL).isEmpty {
            previewImageURL = imageURL
        }
        let textURL = documents.appendingPathComponent("Download Guide.txt")
        if (try? Data(previewText.utf8).write(to: textURL)) != nil { previewTextURL = textURL }
        return files
    }

    private static let previewText = """
        Cloudn Download Guide

        1. Supported links
        · Drive shares: Quark, UC, Baidu, Xunlei, 115, 123, 139, GuangYa, Lanzou Cloud, Lanzou Cloud Plus
        · Short videos and galleries: Douyin, Xiaohongshu, Bilibili, Weibo, Kuaishou, X, Instagram, TikTok and more
        · GitHub repositories, Releases and user profiles; magnet links and torrent files

        2. Downloading
        1. Paste a link on the "Resolve" tab to open the share or post.
        2. Tap the download button next to a file, or select several and tap "Download Selected".
        3. On the Downloads tab you can pause, resume and refresh direct links; regular files keep downloading in the background.

        3. Where files go
        Finished files are in the Files app → On My iPhone → Cloudn.
        You can also pick a folder in Settings (like iCloud Drive) and finished files move there automatically.

        4. FAQ
        · Expired direct link (HTTP 403 / 404): long-press the task and choose "Refresh Direct Link and Resume".
        · Without signing in, Quark only allows files up to about 50MB; signed in there's no size limit.
        · m3u8 and separate-track videos are merged into MP4 automatically after downloading.

        Sign-in credentials are stored only in this device's keychain and sent only to the matching platform.
        """

    // MARK: Batch and sniffing

    /// Batch job: the first few added to downloads, one failed, one resolving, the rest waiting
    @MainActor
    static func makeBatch() -> BatchJob {
        let titles = ["City Night Timelapse", "Morning in Longjing Village", "Nine Creeks Full Hike", "Imperial Street Night Market", "Osmanthus in Manjuelong",
                      "Boating in Xixi Wetland", "Sunrise at Jingshan Temple", "Sunset from Baoshi Hill"]
        let job = BatchJob(title: "Batch download of \(titles.count)", entries: titles.enumerated().map { index, title in
            (title: title, url: "https://www.bilibili.com/video/BV1xK4y1Z7a\(index)")
        })
        job.setDemoStates([.added(1), .added(3), .added(1), .failed("The post was deleted or is visible only to the author"), .parsing], running: true)
        return job
    }

    /// Web sniffer: a demo video page on the local service, with the detected results already in place
    @MainActor
    static func makeSniffer() -> SnifferBrowser {
        let port = server.port
        let base = "http://127.0.0.1:\(port)"
        let browser = SnifferBrowser(url: port > 0 ? base + "/watch" : "about:blank")
        let mb: Int64 = 1024 * 1024
        if screen == .snifferRecord {
            browser.loadDemo([], mse: ["sb1": #"video/mp4; codecs="avc1.640028""#, "sb2": #"audio/mp4; codecs="mp4a.40.2""#])
        } else {
            browser.loadDemo([
                (url: base + "/hls/master.m3u8", kind: .hls, info: MediaProbeResult(size: 812 * mb, estimated: true, duration: 1_504, height: 1080)),
                (url: base + "/media/trailer_720.mp4", kind: .video, info: MediaProbeResult(size: 18 * mb + 420_000, duration: 62, height: 720)),
                (url: base + "/ads/preroll_360.mp4", kind: .video, info: MediaProbeResult(size: 1_240_000, duration: 15, height: 360)),
            ])
        }
        return browser
    }
}

// MARK: - Demo drive

/// Demo data for drive shares / saving / My Drive. The share page's error states depend on the screenshot screen
struct DemoShareService: ShareResolver, ShareSaver, DriveManager {
    let platform: SharePlatform
    let screen: ScreenshotMode.Screen
    let port: UInt16

    struct DesignFile {
        let fid: String
        let name: String
        let size: Int64
        /// This file's status on the Downloads page (the share page's row end shows downloaded / paused / failed from it)
        let status: DownloadStatus
        var received: Int64 = 0
        var error: String?
    }

    private static let mb: Int64 = 1024 * 1024

    /// Files in the "Design Assets" root that were already downloaded
    static let designFiles: [DesignFile] = [
        DesignFile(fid: "f1", name: "Icon Set v3.zip", size: 48 * mb, status: .completed),
        DesignFile(fid: "f2", name: "Brand Guidelines.pdf", size: 12 * mb + 400_000, status: .completed),
        DesignFile(fid: "f3", name: "Poster Template.psd", size: 286 * mb, status: .completed),
        DesignFile(fid: "f4", name: "Mockups.zip", size: 412 * mb, status: .paused, received: 120 * mb),
        DesignFile(fid: "f5", name: "Fonts.zip", size: 96 * mb, status: .failed, error: "HTTP 404: the file doesn't exist or the direct link expired"),
    ]

    private static func stamp(_ daysAgo: Double) -> String {
        String(Int((Date().timeIntervalSince1970 - daysAgo * 86_400) * 1000))
    }

    var supportsGuestDownload: Bool { platform != .xunlei }

    func openSession(_ share: ParsedShare, pwd: String?) async throws -> ShareSession {
        try await Task.sleep(for: .milliseconds(500))
        switch screen {
        case .sharePassword where (pwd ?? "").isEmpty:
            throw CloudnError("This \(platform.displayName) share needs an access code; enter it and resolve again")
        case .shareExpired:
            throw CloudnError("The \(platform.displayName) share has expired or was cancelled by the sharer")
        default:
            break
        }
        let title = switch screen {
        case .sharePassword: "Final Exam Notes"
        case .shareGuest: "Documentary Collection"
        default: "Design Assets"
        }
        return ShareSession(platform: platform, shareId: share.shareId, stoken: "demo", title: title)
    }

    func list(_ session: ShareSession, dirId: String) async throws -> [ShareFile] {
        try await Task.sleep(for: .milliseconds(300))
        let mb = Self.mb
        switch session.title {
        case "Documentary Collection":
            return [
                ShareFile(fid: "d1", name: "Hexi Corridor", size: 0, isDirectory: true, modified: Self.stamp(12)),
                ShareFile(fid: "d2", name: "Aerial China Season 4", size: 0, isDirectory: true, modified: Self.stamp(30)),
                ShareFile(fid: "v1", name: "If Treasures Could Talk Ep 1.mp4", size: 412 * mb, isDirectory: false, modified: Self.stamp(40)),
                ShareFile(fid: "v2", name: "If Treasures Could Talk Ep 2.mp4", size: 398 * mb, isDirectory: false, modified: Self.stamp(40)),
                ShareFile(fid: "v3", name: "Subtitles.zip", size: 3 * mb, isDirectory: false, modified: Self.stamp(41)),
            ]
        case "Final Exam Notes":
            return [
                ShareFile(fid: "p1", name: "Calculus Key Points.pdf", size: 18 * mb, isDirectory: false, modified: Self.stamp(3)),
                ShareFile(fid: "p2", name: "Linear Algebra Answers.pdf", size: 9 * mb, isDirectory: false, modified: Self.stamp(3)),
            ]
        default:
            return [
                ShareFile(fid: "d1", name: "Source Files", size: 0, isDirectory: true, modified: Self.stamp(6)),
                ShareFile(fid: "d2", name: "Inspiration", size: 0, isDirectory: true, modified: Self.stamp(8)),
            ] + Self.designFiles.map {
                ShareFile(fid: $0.fid, name: $0.name, size: $0.size, isDirectory: false, parentId: "0", modified: Self.stamp(6))
            } + [
                ShareFile(fid: "f6", name: "Cover Preview.jpg", size: 2 * mb + 310_000, isDirectory: false, modified: Self.stamp(6)),
                ShareFile(fid: "f7", name: "Readme.txt", size: 4_200, isDirectory: false, modified: Self.stamp(6)),
                ShareFile(fid: "f8", name: "Brand Film.mp4", size: 1_240 * mb, isDirectory: false, modified: Self.stamp(7)),
            ]
        }
    }

    func downloadLink(_ session: ShareSession, file: ShareFile) async throws -> DownloadLink {
        try await Task.sleep(for: .milliseconds(300))
        let url = port > 0 ? "http://127.0.0.1:\(port)/\(file.fid).bin?size=\(max(1, file.size))&rate=4000000" : "https://cloudn.invalid/\(file.fid)"
        return DownloadLink(fileName: file.name, url: url, size: file.size, headers: [:])
    }

    // MARK: Save to drive

    var rootFolderId: String { "0" }

    func listFolders(_ parentId: String) async throws -> [ShareFile] {
        try await Task.sleep(for: .milliseconds(300))
        guard parentId == rootFolderId else { return [] }
        return ["From Shares", "Work", "Study", "Photo Backup", "Movies"].enumerated().map {
            ShareFile(fid: "m\($0.offset)", name: $0.element, size: 0, isDirectory: true, parentId: parentId)
        }
    }

    func save(_ session: ShareSession, files: [ShareFile], to folderId: String) async throws {
        try await Task.sleep(for: .seconds(1))
    }

    // MARK: My Drive

    var driveRootId: String { "0" }

    func listDrive(_ folderId: String) async throws -> [ShareFile] {
        try await Task.sleep(for: .milliseconds(300))
        guard folderId == driveRootId else { return [] }
        let mb = Self.mb
        return [
            ShareFile(fid: "m0", name: "From Shares", size: 0, isDirectory: true, modified: Self.stamp(0.2)),
            ShareFile(fid: "m1", name: "Work", size: 0, isDirectory: true, modified: Self.stamp(2)),
            ShareFile(fid: "m2", name: "Study", size: 0, isDirectory: true, modified: Self.stamp(9)),
            ShareFile(fid: "m3", name: "Photo Backup", size: 0, isDirectory: true, modified: Self.stamp(15)),
            ShareFile(fid: "m4", name: "Movies", size: 0, isDirectory: true, modified: Self.stamp(40)),
            ShareFile(fid: "x1", name: "Year in Review.key", size: 64 * mb, isDirectory: false, modified: Self.stamp(1)),
            ShareFile(fid: "x2", name: "Family Photo.heic", size: 3 * mb + 200_000, isDirectory: false, modified: Self.stamp(4)),
            ShareFile(fid: "x3", name: "Cloudn-1.4.0.ipa", size: 18 * mb + 300_000, isDirectory: false, modified: Self.stamp(6)),
            ShareFile(fid: "x4", name: "Travel vlog rough cut.mov", size: 2_840 * mb, isDirectory: false, modified: Self.stamp(20)),
        ]
    }

    func driveDownloadLink(_ file: ShareFile) async throws -> DownloadLink {
        DownloadLink(fileName: file.name, url: "https://cloudn.invalid/\(file.fid)", size: file.size, headers: [:])
    }

    func quota() async -> DriveQuota? {
        let tb: Int64 = 1 << 40
        return DriveQuota(used: tb * 138 / 100, total: tb * 6)
    }
}

// MARK: - Root view

/// Root view in screenshot mode: the same three tabs as RootView, landing directly on the given screen; no first-run notice or update prompt
struct ScreenshotRootView: View {
    let screen: ScreenshotMode.Screen
    @Environment(AppModel.self) private var model
    @State private var previewing: Bool
    @State private var shareModel: ShareBrowserModel?
    @State private var saving: SaveItems?
    @State private var batch: BatchJob?
    @State private var sniffer: SnifferBrowser?
    @State private var listKind: AccountKind?

    init(screen: ScreenshotMode.Screen) {
        self.screen = screen
        _previewing = State(initialValue: screen == .previewImage || screen == .previewText)
    }

    var body: some View {
        AppTabView { resolveTab } me: { meTab }
        .background(Color.paper)
        .background(WindowSceneReader { ToastWindowPresenter.shared.install(in: $0, model: model) })
        .background(WindowTint(color: model.settings.accentUIColor))
        .onAppear(perform: setUp)
        .fullScreenCover(isPresented: $previewing) {
            if let url = previewURL { FilePreviewView(url: url) }
        }
        .fullScreenCover(isPresented: Binding(get: { sniffer != nil }, set: { if !$0 { sniffer = nil } })) {
            if let sniffer { SnifferView(browser: sniffer) }
        }
        .sheet(item: $batch) { BatchView(job: $0) }
        .sheet(item: $saving) { items in
            if let shareModel { SaveToDriveView(model: shareModel, files: items.files) }
        }
        .sheet(item: $listKind) { AccountListView(kind: $0) { _ in } }
    }

    private var previewURL: URL? {
        switch screen {
        case .previewImage: return ScreenshotMode.previewImageURL
        case .previewText: return ScreenshotMode.previewTextURL
        default: return nil
        }
    }

    @ViewBuilder
    private var resolveTab: some View {
        switch screen {
        case .video, .videoAdded:
            if let result = ScreenshotMode.demoResult { PushedStack(rootTitle: "Resolve") { VideoResultView(result: result) } }
        case .videoBili:
            if let result = ScreenshotMode.biliResult { PushedStack(rootTitle: "Resolve") { VideoResultView(result: result) } }
        case .collection:
            if let result = ScreenshotMode.collectionResult { PushedStack(rootTitle: "Resolve") { VideoResultView(result: result) } }
        case .detect:
            ResolveView(demoInput: ScreenshotMode.demoLink)
        default:
            if screen.isShare, let shareModel {
                PushedStack(rootTitle: "Resolve") { ShareBrowserView(model: shareModel) }
            } else {
                ResolveView()
            }
        }
    }

    @ViewBuilder
    private var meTab: some View {
        switch screen {
        case .settings:
            PushedStack(rootTitle: "Me") { SettingsView() }
        case .drive:
            let service = ScreenshotMode.shareService(for: .quark)
            PushedStack(rootTitle: "Me") {
                if let service {
                    DriveFolderView(platform: .quark, manager: service, folderId: service.driveRootId, title: SharePlatform.quark.displayName,
                                    quota: DriveQuota(used: (1 << 40) * 138 / 100, total: (1 << 40) * 6))
                }
            }
        default:
            AccountsView()
        }
    }

    /// What to do after landing on the screen: open a link, show a panel, enter multi-select etc.
    private func setUp() {
        model.selectedTab = screen.tab
        if screen.isShare, shareModel == nil, let share = ShareLinkParser.parse(ScreenshotMode.demoLink) {
            shareModel = ShareBrowserModel(app: model, share: share, pwd: share.pwd, sourceText: ScreenshotMode.demoLink)
        }
        switch screen {
        case .resolving, .collecting, .resolveFailed, .github:
            model.pendingInput = ScreenshotMode.demoLink
        case .batch:
            let job = ScreenshotMode.makeBatch()
            model.batchJobs.append(job)
            batch = job
        case .accountList:
            listKind = .quark
        case .shareSelect, .save:
            guard let shareModel else { return }
            Task {
                await shareModel.open()
                // The page's own .task also opens the share: wait for the list before entering multi-select / showing save-to-drive
                for _ in 0..<50 where shareModel.files.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
                if screen == .shareSelect {
                    shareModel.selecting = true
                    shareModel.selection = ["d1", "f6", "f7", "f8"]
                } else {
                    try? await Task.sleep(for: .milliseconds(600))
                    saving = SaveItems(files: shareModel.files.filter { ["d1", "f8"].contains($0.fid) })
                }
            }
        case .sniffer, .snifferList, .snifferRecord:
            let browser = ScreenshotMode.makeSniffer()
            sniffer = browser
            guard screen != .sniffer else { return }
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                if screen == .snifferList { browser.showingList = true } else { browser.showingRecorder = true }
            }
        case .videoAdded:
            // Same as tapping the row-end download button: add to downloads, the row end becomes a progress ring, a toast appears at the bottom
            guard let result = ScreenshotMode.demoResult, let media = result.medias.first else { return }
            Task {
                try? await Task.sleep(for: .seconds(2.5))
                model.downloads.enqueue(media: media, result: result)
                model.show("Added to downloads")
            }
        default:
            break
        }
    }
}

/// A navigation stack already one level deep: the page has a back button, same as when tapped from the previous page
private struct PushedStack<Destination: View>: View {
    let rootTitle: String
    @ViewBuilder let destination: () -> Destination
    @State private var path = [0]

    var body: some View {
        NavigationStack(path: $path) {
            Color.paper
                .ignoresSafeArea()
                .navigationTitle(rootTitle)
                .navigationDestination(for: Int.self) { _ in destination() }
        }
    }
}

// MARK: - Generated artwork

/// Artwork for screenshots: gradient sky, sun, layers of hills and water, generated from a palette with no network or asset files
private enum Artwork {
    struct Palette {
        let skyTop: UInt32
        let skyBottom: UInt32
        let sun: UInt32
        let hills: [UInt32]
        let water: UInt32
        let sunX: CGFloat

        static let lake = Palette(skyTop: 0x9DB8C9, skyBottom: 0xE4ECEE, sun: 0xF7F4EA, hills: [0xA9BAC0, 0x6F8A8A, 0x45605A],
                                  water: 0x86A3AE, sunX: 0.7)
        static let dawn = Palette(skyTop: 0xF2C6A6, skyBottom: 0xFAEDE0, sun: 0xFFF7EC, hills: [0xCDB5A3, 0x9E887C, 0x6C5F5A],
                                  water: 0xC4B3AA, sunX: 0.32)
        static let forest = Palette(skyTop: 0xC5DCC4, skyBottom: 0xF1F1E3, sun: 0xFFFFF6, hills: [0x9CB898, 0x678C6B, 0x3E5C46],
                                    water: 0x95B3A3, sunX: 0.62)
        static let dusk = Palette(skyTop: 0x34345A, skyBottom: 0xE8977A, sun: 0xFFD8A6, hills: [0x6A4F72, 0x443756, 0x272139],
                                  water: 0x4D4468, sunX: 0.42)
    }

    static func color(_ hex: UInt32, alpha: CGFloat = 1) -> UIColor {
        UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    static func render(_ size: CGSize, palette p: Palette, seed: CGFloat = 0) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            let cg = context.cgContext
            let w = size.width, h = size.height
            let space = CGColorSpaceCreateDeviceRGB()
            let horizon = h * 0.74

            // Sky
            if let sky = CGGradient(colorsSpace: space, colors: [color(p.skyTop).cgColor, color(p.skyBottom).cgColor] as CFArray,
                                    locations: [0, 1]) {
                cg.drawLinearGradient(sky, start: .zero, end: CGPoint(x: 0, y: horizon), options: [.drawsAfterEndLocation])
            }
            // Sun with a soft glow
            let r = min(w, h) * 0.085
            let center = CGPoint(x: w * p.sunX, y: h * 0.3)
            if let glow = CGGradient(colorsSpace: space, colors: [color(p.sun, alpha: 0.55).cgColor, color(p.sun, alpha: 0).cgColor] as CFArray,
                                     locations: [0, 1]) {
                cg.drawRadialGradient(glow, startCenter: center, startRadius: r, endCenter: center, endRadius: r * 3.2, options: [])
            }
            cg.setFillColor(color(p.sun).cgColor)
            cg.fillEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))

            // Layers of hills, far to near
            for (i, hex) in p.hills.enumerated() {
                let layer = CGFloat(i)
                let base = h * (0.5 + 0.075 * layer)
                let amp = h * (0.11 - 0.025 * layer)
                let path = UIBezierPath()
                path.move(to: CGPoint(x: 0, y: horizon))
                var x: CGFloat = 0
                let step = max(2, w / 160)
                while x <= w + step {
                    let t: CGFloat = x / w * CGFloat.pi
                    let a: CGFloat = sin(t * (1.6 + layer * 0.9) + seed * 1.3 + layer * 2.1)
                    let b: CGFloat = sin(t * (4.2 + layer) + seed + layer)
                    let c: CGFloat = sin(t * 11 + layer * 3)
                    let wave: CGFloat = 0.55 * a + 0.3 * b + 0.15 * c
                    path.addLine(to: CGPoint(x: min(x, w), y: base - amp * wave))
                    x += step
                }
                path.addLine(to: CGPoint(x: w, y: horizon))
                path.close()
                color(hex).setFill()
                path.fill()
            }

            // Water: reflection color deepening, a few light ripples
            if let water = CGGradient(colorsSpace: space, colors: [color(p.water).cgColor, color(p.hills.last ?? p.water).cgColor] as CFArray,
                                      locations: [0, 1]) {
                cg.saveGState()
                cg.clip(to: CGRect(x: 0, y: horizon, width: w, height: h - horizon))
                cg.drawLinearGradient(water, start: CGPoint(x: 0, y: horizon), end: CGPoint(x: 0, y: h * 1.25), options: [])
                cg.restoreGState()
            }
            cg.setFillColor(color(p.sun, alpha: 0.35).cgColor)
            for i in 0..<7 {
                let y = horizon + (h - horizon) * (0.12 + CGFloat(i) * 0.12)
                let width: CGFloat = w * (0.22 - CGFloat(i) * 0.02)
                let drift: CGFloat = sin(CGFloat(i) * 1.7 + seed) * w * 0.04
                let x: CGFloat = center.x - width / 2 + drift
                cg.fill(CGRect(x: x, y: y, width: width, height: max(1.5, h * 0.004)))
            }
        }
    }
}

// MARK: - Local rate-limited download service

/// Minimal HTTP service listening only on 127.0.0.1: `/<anything>?size=total bytes&rate=bytes per second`, supports Range, slowly returns zero bytes at the rate.
/// Makes the Downloads page's "downloading" tasks really run (progress, speed and the speed graph are all real) without going online
final class DemoDownloadServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Cloudn.ScreenshotMode.server")
    private var listener: NWListener?
    /// Port after listening succeeds; 0 means it didn't start
    private(set) var port: UInt16 = 0

    /// Wait synchronously until listening is ready (up to 3 seconds), returning whether it succeeded
    func start() -> Bool {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        guard let listener = try? NWListener(using: parameters) else { return false }
        self.listener = listener
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.port = listener.port?.rawValue ?? 0
                ready.signal()
            case .failed, .cancelled:
                ready.signal()
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 3)
        return port != 0
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        readRequest(connection, buffer: Data())
    }

    private func readRequest(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                self.respond(connection, head: String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self))
            } else if error != nil || isComplete || buffer.count > 64 * 1024 {
                connection.cancel()
            } else {
                self.readRequest(connection, buffer: buffer)
            }
        }
    }

    private func respond(_ connection: NWConnection, head: String) {
        let lines = head.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        let target = parts.count > 1 ? String(parts[1]) : "/"
        let query = URLComponents(string: "http://127.0.0.1" + target)?.queryItems ?? []
        func number(_ name: String) -> Int64? { query.first { $0.name == name }?.value.flatMap { Int64($0) } }
        if target.hasPrefix("/watch") {
            // Demo page for the web sniffer
            let body = Data(Self.watchPage.utf8)
            let header = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(header.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        guard let size = number("size"), size > 0 else {
            let header = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        let rate = max(64 * 1024, number("rate") ?? 1024 * 1024)
        var start: Int64 = 0
        var end = size - 1
        var partial = false
        if let line = lines.dropFirst().first(where: { $0.lowercased().hasPrefix("range:") }),
           let eq = line.firstIndex(of: "=") {
            let bounds = line[line.index(after: eq)...].split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            if let first = bounds.first, let a = Int64(first.trimmingCharacters(in: .whitespaces)), a < size {
                start = a
                if bounds.count > 1, let b = Int64(bounds[1].trimmingCharacters(in: .whitespaces)) { end = min(b, size - 1) }
                partial = end >= start
                if !partial { start = 0; end = size - 1 }
            }
        }
        let length = end - start + 1
        var header = partial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
        header += "Content-Type: application/octet-stream\r\nAccept-Ranges: bytes\r\nContent-Length: \(length)\r\nConnection: close\r\n"
        if partial { header += "Content-Range: bytes \(start)-\(end)/\(size)\r\n" }
        header += "\r\n"
        connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else { connection.cancel(); return }
            self.pump(connection, remaining: length, rate: rate, tick: 0)
        })
    }

    /// Video page for web sniffer screenshots: only visuals and text, no real media (the sniff results are put in directly by screenshot mode)
    private static let watchPage = """
        <!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <title>Mountain Mist · 4K Timelapse - Reels</title>
        <style>
        body{margin:0;font-family:-apple-system,"PingFang SC",sans-serif;background:#111;color:#eee}
        header{display:flex;align-items:center;gap:10px;padding:12px 16px;background:#1b1b1f}
        header b{font-size:18px;color:#ff6a3d}header span{margin-left:auto;font-size:13px;color:#999}
        .player{position:relative;aspect-ratio:16/9;background:linear-gradient(180deg,#34345a,#e8977a 70%,#443756)}
        .player:after{content:"";position:absolute;left:50%;top:50%;width:64px;height:64px;margin:-32px;border-radius:50%;
        background:rgba(0,0,0,.45) url("data:image/svg+xml;utf8,<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24'><path d='M9 7l8 5-8 5z' fill='white'/></svg>") center/34px no-repeat}
        .bar{position:absolute;left:0;right:0;bottom:0;height:4px;background:rgba(255,255,255,.25)}
        .bar i{display:block;width:38%;height:100%;background:#ff6a3d}
        main{padding:14px 16px}h1{font-size:19px;margin:0 0 6px}p{margin:0;color:#999;font-size:13px}
        .tags{margin:12px 0;display:flex;gap:8px}.tags em{font-style:normal;font-size:12px;padding:4px 10px;border-radius:12px;background:#26262b;color:#bbb}
        .rel{display:flex;gap:10px;margin-top:14px}.rel div{width:120px;aspect-ratio:16/9;border-radius:6px;background:linear-gradient(135deg,#45605a,#a9bac0)}
        .rel p{flex:1;color:#ddd;font-size:14px}
        </style></head><body>
        <header><b>Reels</b><span>Sign In</span></header>
        <div class="player"><div class="bar"><i></i></div></div>
        <main><h1>Mountain Mist · 4K Timelapse</h1><p>128K views · 3 days ago</p>
        <div class="tags"><em>Timelapse</em><em>Landscape</em><em>4K</em></div>
        <div class="rel"><div></div><p>Sunrise over a sea of clouds: Huangshan Bright Summit</p></div>
        <div class="rel"><div></div><p>City Night Timelapse</p></div>
        </main></body></html>
        """

    /// Sends a small chunk every 0.1 seconds; speed fluctuates a little so the speed graph isn't a flat line
    private func pump(_ connection: NWConnection, remaining: Int64, rate: Int64, tick: Int) {
        guard remaining > 0 else {
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        let t = Double(tick)
        let wave = 0.85 + 0.2 * sin(t / 7) + 0.08 * sin(t / 1.9)
        let piece = min(remaining, max(4096, Int64(Double(rate) / 10 * wave)))
        connection.send(content: Data(count: Int(piece)), completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else { connection.cancel(); return }
            self.queue.asyncAfter(deadline: .now() + 0.1) {
                self.pump(connection, remaining: remaining - piece, rate: rate, tick: tick + 1)
            }
        })
    }
}
#endif
