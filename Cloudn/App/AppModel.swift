// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import Foundation
import Observation
import SwiftUI
import UIKit

enum AppTab: Hashable { case resolve, downloads, me }

struct Toast: Identifiable, Equatable {
    let id = UUID()
    let message: String
    var isError = false
}

/// Global state and dependency assembly (singleton, manually injected into each page)
@MainActor
@Observable
final class AppModel {
    /// The system may launch the app in the background to deliver download events (no UI is created then), so AppDelegate and the UI share the same instance
    static let shared = AppModel()

    let settings: AppSettings
    let accounts: AccountStore
    let bookmarks: BookmarkStore
    var browserHistory: BrowserHistory
    let downloads: DownloadStore
    let uploads: UploadStore
    let torrents: TorrentFetchStore
    @ObservationIgnored let resolvers: ShareResolvers
    @ObservationIgnored let videoService: VideoParseService
    @ObservationIgnored let background: BackgroundTransfers

    var selectedTab: AppTab = .resolve
    var toast: Toast?
    /// Height of the current page's bottom floating action bar (registered per page, taking the tallest): toasts are raised above it so they don't cover the main button
    var toastLifts: [UUID: CGFloat] = [:]
    /// Text to resolve sent in from outside (URL scheme / share)
    var pendingInput: String?
    /// Torrent file opened / imported from outside (the Resolve page takes over)
    var pendingTorrent: TorrentTarget?
    /// New version found by the automatic check (shown in an alert)
    var availableUpdate: AppRelease?
    /// Batch parse-and-download job (collections / multiple links); continues after leaving the page
    var batchJobs: [BatchJob] = []

    @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    /// Timer that pauses foreground tasks before background time runs out
    @ObservationIgnored private var expiryWatch: Task<Void, Never>?
    /// Foreground tasks (m3u8 / separate tracks) paused before suspension, resumed on returning to the foreground
    @ObservationIgnored private var suspendedIds: [UUID] = []
    /// Tasks whose links were already re-fetched automatically (each task only once, to avoid repeated failures and re-fetches)
    @ObservationIgnored private var autoRefreshed = Set<UUID>()
    /// Live photo halves that finished while the other half is still downloading: wait for the other half, save together as a Live Photo, then move both to the external folder
    @ObservationIgnored private var heldLiveHalves: [UUID: DownloadItem] = [:]
    /// Pairs already saved as Live Photos (folder + image name): when both halves finish almost at once, both callbacks try to save, so save only once
    @ObservationIgnored private var savedLivePairs = Set<String>()

    init() {
        let fm = FileManager.default
        #if DEBUG
        // Screenshot mode (-CloudnScreenshot, Debug builds only): swap in a temp directory cleared on every launch with preset demo data; nil on normal launch. See ScreenshotMode.swift
        let demo = ScreenshotMode.prepare()
        #else
        let demo: (support: URL, documents: URL)? = nil
        #endif
        let support = demo?.support ?? fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Cloudn", isDirectory: true)
        let documents = demo?.documents ?? fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try? fm.createDirectory(at: support, withIntermediateDirectories: true)

        Log.configure(file: support.appendingPathComponent("logs/cloudn.log"))
        settings = AppSettings()
        accounts = AccountStore()
        #if DEBUG
        // Screenshot mode: demo accounts are already in memory, so delete them from the keychain (no-op on normal launch)
        if demo != nil { ScreenshotMode.accountsLoaded() }
        #endif
        bookmarks = BookmarkStore(directory: support)
        browserHistory = BrowserHistory(directory: support)
        resolvers = ShareResolvers(credentials: accounts.vault, options: settings.resolverOptions)
        uploads = UploadStore(resolvers: resolvers)
        videoService = VideoParseService(credentials: accounts.vault, webExtractor: HeadlessWebExtractor())

        let snapshot = settings.snapshot
        // When the system launches the app in the background (to deliver background download events), don't start foreground downloads: it'll be suspended soon, so queued single-file tasks go to the background session
        let launchedInBackground = UIApplication.shared.applicationState == .background
        let engine = DownloadEngine(baseDirectory: support, downloadsDirectory: documents,
                                    launchedInBackground: launchedInBackground) { snapshot.get() }
        background = BackgroundTransfers(engine: engine, staging: support.appendingPathComponent("background", isDirectory: true))
        let transfers = background
        Task { [transfers] in await engine.setBackgroundSubmitter { [weak transfers] jobs in transfers?.submit(jobs) } }
        // Fallback: when the system launched the app in the background and the user opens it later, the scene's .active doesn't always reach scenePhaseChanged,
        // so switch the engine back to the foreground as soon as the app becomes active (repeated calls are harmless)
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { transfers.cancel(itemIds: Set(await engine.enterForeground())) }
        }
        downloads = DownloadStore(engine: engine, resolvers: resolvers, videoService: videoService, background: background)
        torrents = TorrentFetchStore(cacheDirectory: engine.torrentCacheDirectory,
                                     extraTrackers: { [settings] in settings.useExtraTrackers ? TorrentDefaults.publicTrackers : [] })
        background.reconcile()

        let resolvers = self.resolvers
        let onFinished: @Sendable (DownloadItem) async -> Void = { [weak self] item in
            // Temporary folders from Quark fallback saves: deleted after the download finishes
            if let cleanup = item.request.cleanup, let platform = SharePlatform(rawValue: cleanup.platform) {
                await AccountSlot.$current.withValue(cleanup.slot ?? 0) {
                    await resolvers.resolver(for: platform)?.cleanup(token: cleanup.token)
                }
            }
            await self?.didFinish(item)
        }
        let onFailed: @Sendable (DownloadItem) async -> Void = { [weak self] item in
            await self?.didFail(item)
        }
        Task { await engine.configure(merger: MediaTools.merger, onFinished: onFinished, onFailed: onFailed) }
        let settings = self.settings
        downloads.exportedURL = { settings.exportedFileURL($0) }
        uploads.onMessage = { [weak self] message, isError in self?.show(message, error: isError) }
    }

    /// Download failed: if it looks like an expired direct link (403 / 404 / 410 / 412) and the link can be re-fetched, re-fetch automatically and continue once; only notify if it still fails
    private func didFail(_ item: DownloadItem) async {
        let message = item.errorMessage ?? ""
        let expired = ["HTTP 403", "HTTP 404", "HTTP 410", "HTTP 412"].contains { message.hasPrefix($0) }
        if expired, item.request.canRefresh, !autoRefreshed.contains(item.id) {
            autoRefreshed.insert(item.id)
            do {
                try await downloads.refreshLink(item)
                Log.info("Direct link expired; re-fetched the link automatically: \(item.displayName)")
                return
            } catch {
                Log.error("Automatic link re-fetch failed: \(item.displayName): \(error.localizedDescription)")
            }
        }
        if notifiesInBackground { Notifier.downloadFailed(item.displayName, message: message.isEmpty ? "Unknown error" : message) }
        // The other half of a live photo failed: stop waiting and save the finished half alone
        await releaseHeldLiveHalves()
    }

    /// Local notifications when the app isn't in the foreground (including when woken in the background without UI); completions / failures of multiple tasks are merged into one
    private var notifiesInBackground: Bool {
        UIApplication.shared.applicationState != .active && settings.notifyOnFinish
    }

    /// The other half of a live photo is still downloading (queued, downloading, paused): don't save yet; save together as a Live Photo when the other half finishes.
    /// Reads the engine's latest list (the UI mirror may not have received the just-finished state yet)
    private func partnerPending(_ item: DownloadItem) async -> Bool {
        let names = Set(LivePhoto.partnerNames(for: item.request.fileName))
        guard !names.isEmpty else { return false }
        return await downloads.engine.snapshot().contains {
            $0.id != item.id && $0.request.folder == item.request.folder && names.contains($0.request.fileName)
                && $0.status != .completed && $0.status != .failed
        }
    }

    private func didFinish(_ item: DownloadItem) async {
        if notifiesInBackground { Notifier.downloadFinished(item.displayName) }
        guard let url = downloads.engine.fileURL(for: item) else { return }
        let wantsPhotos = settings.autoSaveToPhotos && MediaTools.canSaveToPhotos(url)
        if wantsPhotos, await partnerPending(item) {
            // The other half isn't done: keep this half in the downloads folder for now (not moved to the external folder), or pairing can't find it
            heldLiveHalves[item.id] = item
            await releaseHeldLiveHalves()
            return
        }
        // Its other half was already waiting: save as one Live Photo, then move both halves
        let partners = heldLiveHalves.values.filter {
            $0.request.folder == item.request.folder && LivePhoto.isPartner($0.request.fileName, of: item.request.fileName)
        }
        for partner in partners { heldLiveHalves[partner.id] = nil }
        if wantsPhotos {
            // When the other half was waiting for it, that half's callback has already finished and won't save again
            await saveToPhotos(item, file: url, partnerMayFollow: partners.isEmpty)
        }
        await exportIfNeeded(item, file: url)
        for partner in partners {
            if let file = downloads.engine.fileURL(for: partner) { await exportIfNeeded(partner, file: file) }
        }
        await releaseHeldLiveHalves()
    }

    /// Live photos waiting for their other half: if the other half will never finish (download failed, deleted), save alone to Photos and move to the external folder
    private func releaseHeldLiveHalves() async {
        for (id, held) in heldLiveHalves {
            // May have been taken by the other half's completion callback in the meantime
            guard heldLiveHalves[id] != nil else { continue }
            if await partnerPending(held) { continue }
            // The other half just finished and its completion callback hasn't run yet: it'll save them together as a Live Photo
            let finishedAt = held.finishedAt ?? .distantPast
            let partnerJustDone = await downloads.engine.snapshot().contains {
                $0.status == .completed && $0.request.folder == held.request.folder
                    && LivePhoto.isPartner($0.request.fileName, of: held.request.fileName)
                    && ($0.finishedAt ?? .distantPast) >= finishedAt
            }
            if partnerJustDone || heldLiveHalves[id] == nil { continue }
            heldLiveHalves[id] = nil
            guard let url = downloads.engine.fileURL(for: held) else { continue }
            Log.info("The other half of the live photo didn't finish; saving alone: \(held.displayName)")
            await saveToPhotos(held, file: url, partnerMayFollow: false)
            await exportIfNeeded(held, file: url)
        }
    }

    /// Auto-save to Photos: the two halves of a live photo are saved once as a pair (skipped when the other half's callback comes).
    /// partnerMayFollow: the other half's completion callback may still come (both halves finished almost at once)
    private func saveToPhotos(_ item: DownloadItem, file: URL, partnerMayFollow: Bool) async {
        if let key = LivePhoto.pairKey(for: item.request.fileName).map({ item.request.folder + "/" + $0 }) {
            if savedLivePairs.remove(key) != nil {
                // The other half already saved this pair
                return
            }
            if partnerMayFollow, LivePhoto.pair(for: file) != nil { savedLivePairs.insert(key) }
        }
        do {
            try await MediaTools.saveToPhotosSmart(file)
        } catch {
            // Auto-save to Photos happens quietly in the background: the message says which step failed
            show("Auto-save to Photos failed: \(error.localizedDescription)", error: true)
        }
    }

    /// When "Move when done" is set, move the file (keeping subfolders) to the chosen folder
    /// The security-scoped permission is held by `AppSettings.resolveExportFolder()`; `start/stop` isn't repeated here, to avoid revoking the app-wide permission early
    private func exportIfNeeded(_ item: DownloadItem, file: URL) async {
        guard let folder = settings.exportFolder else { return }
        let sub = (item.outputPath as NSString?)?.deletingLastPathComponent ?? ""
        let dir = sub.isEmpty ? folder : folder.appendingPathComponent(sub, isDirectory: true)
        do {
            // Cross-volume copies of large files may take tens of seconds, so do it on a background thread without blocking the UI
            let target = try await Task.detached(priority: .utility) { () throws -> URL in
                let fm = FileManager.default
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                var target = dir.appendingPathComponent(file.lastPathComponent)
                var n = 1
                let base = (file.lastPathComponent as NSString).deletingPathExtension
                let ext = file.pathExtension
                while fm.fileExists(atPath: target.path) {
                    target = dir.appendingPathComponent(ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)")
                    n += 1
                }
                // Across volumes (like iCloud Drive) a direct move isn't possible: copy, then delete
                try fm.copyItem(at: file, to: target)
                try? fm.removeItem(at: file)
                return target
            }.value
            let location = folder.lastPathComponent + (sub.isEmpty ? "" : "/" + sub) + "/" + target.lastPathComponent
            await downloads.engine.markExported(item.id, to: location)
        } catch {
            show("Failed to move to the chosen folder: \(error.localizedDescription)", error: true)
        }
    }

    /// Drive update: open the drive share in the release notes and download the largest .ipa directly; if that's not possible (login, verification, no package), open the share page for the user to choose
    func startUpdateDownload(_ share: ParsedShare) async {
        do {
            guard let resolver = resolvers.resolver(for: share.platform) else { throw CloudnError("\(share.platform.displayName) isn't supported yet") }
            let session = try await resolver.openSession(share, pwd: share.pwd)
            guard let file = try await UpdatePackage.findPackage(resolver: resolver, session: session) else {
                throw CloudnError("No .ipa package found in the share")
            }
            let link = try await resolver.downloadLink(session, file: file)
            downloads.enqueue(link: link, platform: share.platform, folder: "",
                              origin: ShareOrigin(platform: share.platform, shareURL: share.url, pwd: share.pwd ?? "", file: file))
            selectedTab = .downloads
            show("Started downloading \(file.name)")
        } catch {
            var text = share.url
            if let pwd = share.pwd, !pwd.isEmpty, ShareLinkParser.parse(text)?.pwd != pwd { text += " Access code: \(pwd)" }
            pendingInput = text
            selectedTab = .resolve
            show("Automatic download failed; opened the share page: \(error.localizedDescription)", error: true)
        }
    }

    static var currentVersion: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0" }

    /// Automatic check at launch / on returning to the foreground: at most once a day, skipping versions the user ignored, failing silently
    func autoCheckForUpdates() {
        guard settings.autoCheckUpdates else { return }
        if let last = settings.lastUpdateCheck, Date().timeIntervalSince(last) < 86_400 { return }
        settings.lastUpdateCheck = Date()
        Task {
            guard let release = try? await UpdateChecker.check(current: Self.currentVersion, includePrerelease: settings.acceptPrerelease),
                  release.tag != settings.skippedVersion else { return }
            availableUpdate = release
        }
    }

    func show(_ message: String, error: Bool = false) {
        if error { Log.error(message) }
        toast = Toast(message: message, isError: error)
        UIAccessibility.post(notification: .announcement, argument: message)
    }

    /// Open a link passed in from outside: cloudn://resolve?text=...
    func handle(url: URL) {
        if url.isFileURL {
            if url.pathExtension.lowercased() == "torrent" { openTorrentFile(url) }
            return
        }
        guard url.scheme == "cloudn", let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
        // Tapping the Live Activity (Lock Screen / Dynamic Island): go straight to the Downloads page
        if comps.host == "downloads" {
            selectedTab = .downloads
            return
        }
        if let text = comps.queryItems?.first(where: { $0.name == "text" || $0.name == "url" })?.value, !text.isEmpty {
            pendingInput = text
            selectedTab = .resolve
        }
    }

    /// Read a torrent file: metadata goes straight into the cache, and the Resolve page lists files (no need to ask peers)
    func openTorrentFile(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let (info, trackers) = try TorrentInfo.parse(torrentFile: try Data(contentsOf: url))
            TorrentMetadataCache.save(info, in: downloads.engine.torrentCacheDirectory)
            pendingTorrent = TorrentTarget(magnet: MagnetLink(infoHash: info.infoHash, displayName: info.name, trackers: trackers))
            selectedTab = .resolve
        } catch {
            show("Couldn't open the torrent file: \(error.localizedDescription)", error: true)
        }
    }

    /// Entering the background: the remaining segments of single-file tasks go to the system background session; other tasks borrow some background execution time, pause before it expires and resume in the foreground.
    /// Only hand off when really entering the background: pulling down Notification Center / Control Center or system alerts are just inactive, and handing off would needlessly break the foreground multi-connection downloads
    func scenePhaseChanged(_ phase: ScenePhase) {
        let engine = downloads.engine
        switch phase {
        case .active:
            autoCheckForUpdates()
            endBackgroundTask()
            Notifier.resetSummary()
            let ids = suspendedIds
            suspendedIds = []
            let sessions = background
            Task {
                // Tasks handed to the background session come back to the foreground (written-back segments are kept), multi-connection and speed limits apply again; unfinished segments in the session are withdrawn
                let reclaimed = await engine.enterForeground()
                sessions.cancel(itemIds: Set(reclaimed))
                await engine.endSuspension()
                if !ids.isEmpty { await engine.resume(ids) }
            }
            return
        case .background:
            QuickActions.refresh(self)
            downloads.enterBackground()
        default:
            return
        }
        // Running single-file tasks go to the background session; single-file tasks queued afterwards are also probed and handed over one by one instead of starting foreground downloads
        let transfers = self.background
        Task { transfers.submit(await engine.enterBackground()) }
        guard downloads.activeCount > 0, backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "downloads") { [weak self] in
            // The background task must end before the callback returns, or the system kills the app outright; pausing and saving is done by the timer started early below
            MainActor.assumeIsolated { self?.endBackgroundTask() }
        }
        expiryWatch?.cancel()
        expiryWatch = Task { [weak self] in
            // When only a few seconds of background time remain, pause foreground tasks early, save cleanly, then hand back to the system
            while !Task.isCancelled {
                let remaining = UIApplication.shared.backgroundTimeRemaining
                if remaining < 6 { break }
                try? await Task.sleep(nanoseconds: UInt64(min(remaining - 6, 5) * 1_000_000_000))
            }
            guard !Task.isCancelled else { return }
            await self?.suspendForegroundTransfers()
        }
    }

    /// Background execution time ran out: pause tasks still downloading in the foreground, save cleanly, then hand back to the system
    private func suspendForegroundTransfers() async {
        suspendedIds += await downloads.engine.pauseForegroundForSuspension()
        endBackgroundTask()
    }

    private func endBackgroundTask() {
        expiryWatch?.cancel()
        expiryWatch = nil
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}
