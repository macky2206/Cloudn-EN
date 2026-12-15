// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import Foundation
import Observation

/// Download status of one share
struct ShareDownloadProgress: Equatable {
    var done: Int
    var total: Int
}

/// UI-side mirror of the download engine.
/// The engine pushes the full list every 0.5 seconds; only views that really need progress read `items` / `shareFiles`,
/// while badges and the Resolve page's recent history read derived values that only update when counts change, so they don't redraw with progress
@MainActor
@Observable
final class DownloadStore {
    private(set) var items: [DownloadItem] = []
    /// Number of tasks in progress (tab badge)
    private(set) var activeCount = 0
    /// "platform|share ID" → done / total (Resolve page recent history)
    private(set) var shareProgress: [String: ShareDownloadProgress] = [:]
    /// Share link → file ID → that file's latest download task (row status on the share page)
    private(set) var shareFiles: [String: [String: DownloadItem]] = [:]
    /// Tasks indexed by URL (video results / web sniffing look up download status per row in O(1))
    private(set) var itemsByURL: [String: DownloadItem] = [:]
    /// Tasks indexed by group ID (Downloads page group header cards get members in O(1))
    private(set) var itemsByGroup: [UUID: [DownloadItem]] = [:]
    /// Cache of share link → share ID (link parsing is a series of regexes; can't run it on every progress refresh)
    @ObservationIgnored private var shareIdCache: [String: String] = [:]
    /// A list has been received from the engine
    @ObservationIgnored private var received = false
    @ObservationIgnored let engine: DownloadEngine
    @ObservationIgnored private let resolvers: ShareResolvers
    @ObservationIgnored private let videoService: VideoParseService
    @ObservationIgnored private let background: BackgroundTransfers
    @ObservationIgnored private let activity = DownloadActivity()
    /// Locations of files moved to an external folder (provided by AppModel; depends on the folder bookmark in Settings)
    @ObservationIgnored var exportedURL: ((DownloadItem) -> URL?)?

    init(engine: DownloadEngine, resolvers: ShareResolvers, videoService: VideoParseService, background: BackgroundTransfers) {
        self.engine = engine
        self.resolvers = resolvers
        self.videoService = videoService
        self.background = background
        Task { [weak self] in
            for await list in await engine.updates() {
                self?.apply(list)
            }
        }
    }

    /// Update the Live Activity text when going to the background
    func enterBackground() { activity.enterBackground(items) }

    private func apply(_ list: [DownloadItem]) {
        // The engine also pushes unchanged lists while scheduling queues and saving: skip assignment when content is the same, so list pages don't redraw for nothing.
        // The first time is always processed (Live Activities left by the previous process are ended based on it)
        guard list != items || !received else { return }
        received = true
        items = list
        activity.update(with: list)

        let active = list.reduce(0) { $0 + ($1.status.isActive ? 1 : 0) }
        if active != activeCount { activeCount = active }

        var progress: [String: ShareDownloadProgress] = [:]
        var files: [String: [String: DownloadItem]] = [:]
        var byURL: [String: DownloadItem] = [:]
        var byGroup: [UUID: [DownloadItem]] = [:]
        byURL.reserveCapacity(list.count)
        for item in list {
            byURL[item.request.url] = item
            if let gid = item.request.group?.id { byGroup[gid, default: []].append(item) }
            guard let origin = item.request.origin else { continue }
            if let key = shareKey(platform: origin.platform, shareURL: origin.shareURL) {
                var p = progress[key] ?? ShareDownloadProgress(done: 0, total: 0)
                p.total += 1
                if item.status == .completed { p.done += 1 }
                progress[key] = p
            }
            // When the same file was downloaded several times: a completed one isn't overridden by a later failed one
            if let old = files[origin.shareURL]?[origin.fileId], old.status == .completed, item.status == .failed { continue }
            files[origin.shareURL, default: [:]][origin.fileId] = item
        }
        if byURL != itemsByURL { itemsByURL = byURL }
        if byGroup != itemsByGroup { itemsByGroup = byGroup }
        if progress != shareProgress { shareProgress = progress }
        // Refreshed every 0.5 seconds: skip assignment when unchanged, so share pages reading it don't redraw entirely
        if files != shareFiles { shareFiles = files }
    }

    /// "platform|share ID": different forms of the same share (with or without extraction code, short-link parameters) grouped together
    func shareKey(platform: SharePlatform, shareURL: String) -> String? {
        if let id = shareIdCache[shareURL] { return platform.rawValue + "|" + id }
        guard let id = ShareLinkParser.parse(shareURL)?.shareId else { return nil }
        shareIdCache[shareURL] = id
        return platform.rawValue + "|" + id
    }

    /// New downloads whose file is already in the list unfinished: the user picks between updating that task's link and downloading a second copy
    private(set) var duplicates: [(existing: DownloadItem, request: DownloadRequest)] = []

    /// false when the request is held for the "Already in Downloads" prompt instead of being added
    @discardableResult
    func enqueue(_ request: DownloadRequest) -> Bool {
        if let existing = items.first(where: { $0.isUnfinishedCopy(of: request) }) {
            duplicates.append((existing, request))
            return false
        }
        add(request)
        return true
    }

    /// Answer for all pending duplicates at once (a batch can raise several): update links, download again, or drop them (both false)
    func resolveDuplicates(updateLink: Bool, downloadAgain: Bool = false) {
        let pending = duplicates
        duplicates = []
        for (existing, request) in pending {
            if updateLink {
                background.cancel(itemId: existing.id)
                Task { await engine.replaceLink(existing.id, url: request.url, headers: request.headers, kind: request.kind) }
            } else if downloadAgain {
                add(request)
            }
        }
    }

    private func add(_ request: DownloadRequest) {
        // Only request notification permission when "Download complete notifications" is on (the permission prompt also briefly makes the app inactive)
        if UserDefaults.standard.bool(forKey: "notifyOnFinish") { Notifier.requestAuthorizationIfNeeded() }
        Task { await engine.enqueue(request) }
    }

    func enqueueBrowserStream(_ request: DownloadRequest) async -> DownloadEngine.StreamAction {
        if UserDefaults.standard.bool(forKey: "notifyOnFinish") { Notifier.requestAuthorizationIfNeeded() }
        return await engine.enqueueBrowserStream(request)
    }

    func enqueue(link: DownloadLink, platform: SharePlatform, folder: String, origin: ShareOrigin?, group: DownloadGroup? = nil, slot: Int = 0,
                 mirrors: [DownloadLink] = [], refresh: RefreshSource? = nil) {
        let kind: DownloadKind = link.url.contains(".m3u8") ? .hls : .file
        enqueue(DownloadRequest(
            url: link.url, headers: link.headers, fileName: link.fileName, folder: folder, kind: kind,
            expectedSize: link.size, source: platform.displayName,
            cleanup: link.cleanupToken.map { CleanupToken(platform: platform.rawValue, token: $0, slot: slot == 0 ? nil : slot) },
            origin: origin, group: group,
            mirrors: mirrors.isEmpty ? nil : mirrors.map { DownloadSource(url: $0.url, headers: $0.headers) },
            refresh: refresh))
    }

    func enqueue(media: VideoMedia, result: VideoParseResult, folder: String = "", group: DownloadGroup? = nil) {
        let kind: DownloadKind = !media.audioURL.isEmpty ? .dash(audioURL: media.audioURL) : (media.isHLS ? .hls : .file)
        // Remember the post page and which media this is: re-parse the post page for new links after direct links expire
        let index = result.medias.firstIndex { $0.id == media.id } ?? 0
        let refresh: RefreshSource? = result.url.isEmpty ? nil : .video(pageURL: result.url, fileName: media.fileName, index: index)
        // Douyin can optionally name files "nickname_DouyinID_publish time" (also used when saving to Photos); re-fetching links still finds the media by the original file name
        let fileName = result.platform == .douyin && UserDefaults.standard.bool(forKey: AppSettings.authorStyledNamesKey) ? result.authorStyledName(media.fileName) : media.fileName
        enqueue(DownloadRequest(url: media.url, headers: media.headers, fileName: fileName, folder: folder, kind: kind,
                                expectedSize: media.size, source: result.platform.displayName, group: group, refresh: refresh))
    }

    /// Add a local file generated in the app (such as a stream recorded from a web page) to the list as a completed download; the file is moved into the downloads folder.
    /// page is recorded as the task's address ("Copy Address" in the list gives the source web page)
    @discardableResult
    func importLocalFile(_ url: URL, name: String, source: String, page: String = "") async throws -> DownloadItem {
        let request = DownloadRequest(url: page, fileName: name, kind: .file, source: source)
        return try await engine.importFinishedFile(url, request: request)
    }

    // Segments handed to the background session must be withdrawn too, or they keep using data after the task is paused / deleted
    func pause(_ item: DownloadItem) {
        background.cancel(itemId: item.id)
        Task { await engine.pause(item.id) }
    }
    func resume(_ item: DownloadItem) { Task { await engine.resume(item.id) } }
    func remove(_ item: DownloadItem, deleteFile: Bool) {
        remove([item], deleteFile: deleteFile)
    }
    func pauseAll() {
        for item in items where item.backgrounded { background.cancel(itemId: item.id) }
        Task { await engine.pauseAll() }
    }

    /// Batch operation: the engine saves and publishes only once
    func pause(_ batch: [DownloadItem]) {
        for item in batch where item.backgrounded { background.cancel(itemId: item.id) }
        let ids = batch.map(\.id)
        Task { await engine.pause(ids) }
    }
    func resume(_ batch: [DownloadItem]) {
        let ids = batch.map(\.id)
        Task { await engine.resume(ids) }
    }
    func remove(_ batch: [DownloadItem], deleteFile: Bool) {
        for item in batch where item.backgrounded { background.cancel(itemId: item.id) }
        // Files moved to an external folder aren't in the downloads folder and the engine can't delete them, so delete here
        if deleteFile {
            for item in batch where item.exportedTo != nil {
                if let url = exportedURL?(item) { try? FileManager.default.removeItem(at: url) }
            }
        }
        let ids = batch.map(\.id)
        Task { await engine.remove(ids, deleteFile: deleteFile) }
    }
    func resumeAll() { Task { await engine.resumeAll() } }
    func clearFinished() { Task { await engine.clearFinished() } }
    /// Downloaded file: in the downloads folder, or moved to an external folder
    func fileURL(_ item: DownloadItem) -> URL? { engine.fileURL(for: item) ?? exportedURL?(item) }

    /// Direct link expired: re-fetch the link from the source (share link / My Drive / post page), keeping the downloaded part to continue
    func refreshLink(_ item: DownloadItem) async throws {
        if let origin = item.request.origin {
            guard let resolver = resolvers.resolver(for: origin.platform), let share = ShareLinkParser.parse(origin.shareURL) else {
                throw CloudnError("This task has no source to re-resolve; go back to the Resolve page and download again")
            }
            let session = try await resolver.openSession(share, pwd: origin.pwd)
            let link = try await resolver.downloadLink(session, file: origin.file)
            background.cancel(itemId: item.id)
            await engine.replaceLink(item.id, url: link.url, headers: link.headers)
            return
        }
        switch item.request.refresh {
        case .drive(let platform, let file):
            guard let manager = resolvers.manager(for: platform) else {
                throw CloudnError("\(platform.displayName) doesn't support re-fetching links yet; download again from \"My Drive\"")
            }
            let link = try await manager.driveDownloadLink(file.file)
            background.cancel(itemId: item.id)
            await engine.replaceLink(item.id, url: link.url, headers: link.headers)
        case .video(let pageURL, let fileName, let index):
            guard let detected = VideoLinkParser.parse(pageURL) else { throw CloudnError("The post link can't be recognized; go back to the Resolve page and resolve again") }
            let result = try await videoService.parse(detected)
            // Match by file name first; if the file name changed (title edited), by index
            guard let media = result.medias.first(where: { $0.fileName == fileName })
                    ?? (index < result.medias.count ? result.medias[index] : nil) else {
                throw CloudnError("This file can no longer be found in the post; it may have been deleted")
            }
            let kind: DownloadKind = !media.audioURL.isEmpty ? .dash(audioURL: media.audioURL) : (media.isHLS ? .hls : .file)
            background.cancel(itemId: item.id)
            await engine.replaceLink(item.id, url: media.url, headers: media.headers, kind: kind)
        case nil:
            throw CloudnError("This task has no source to re-resolve; go back to the Resolve page and download again")
        }
    }
}
