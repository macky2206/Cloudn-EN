// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import Foundation
import Observation

struct Crumb: Hashable {
    let id: String
    let name: String
}

@MainActor
@Observable
final class ShareBrowserModel: Hashable, Identifiable {
    nonisolated static func == (lhs: ShareBrowserModel, rhs: ShareBrowserModel) -> Bool { lhs === rhs }
    nonisolated func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }

    let share: ParsedShare
    let sourceText: String
    var pwd: String
    private(set) var session: ShareSession?
    private(set) var crumbs: [Crumb] = []
    private(set) var files: [ShareFile] = []
    private(set) var loading = false
    private(set) var errorMessage: String?
    private(set) var needsPassword = false
    var selecting = false
    var selection = Set<String>()
    private(set) var busyFileIds = Set<String>()
    /// Batch link-fetch progress; total 0 means folders are still being expanded and files to download counted
    private(set) var batch: (done: Int, total: Int)?

    @ObservationIgnored private unowned let app: AppModel
    @ObservationIgnored private var cache: [String: [ShareFile]] = [:]
    /// Temporary saves made for preview / online viewing / copying direct links (Quark / UC fallback, 115, GuangYa): cleanup credential → account index.
    /// Queued downloads are cleaned after they finish; these have no download task to rely on, so they're cleaned here when the preview closes, about a minute after copying, or on leaving the share page
    @ObservationIgnored private var temporaryCopies: [String: Int] = [:]
    /// Opening a share: open only once when .task re-entry (page reappearing), retrying after login, etc. trigger at the same time
    @ObservationIgnored private var opening = false

    init(app: AppModel, share: ParsedShare, pwd: String?, sourceText: String) {
        self.app = app
        self.share = share
        self.pwd = pwd ?? ""
        self.sourceText = sourceText
    }

    private var resolver: ShareResolver? {
        #if DEBUG
        // Screenshot mode: swap in local demo data (see ScreenshotMode.swift)
        if let demo = ScreenshotMode.shareService(for: share.platform) { return demo }
        #endif
        return app.resolvers.resolver(for: share.platform)
    }
    var title: String { session?.title ?? share.platform.displayName }
    var currentDir: String { crumbs.last?.id ?? session?.rootId ?? "0" }

    /// The platform's main account login has expired (detected by the "Me" tab)
    var loginExpired: Bool {
        guard let kind = share.platform.accountKind else { return false }
        return app.accounts.isExpired(kind)
    }

    /// Not signed in, and this platform only allows browsing without login: download buttons prompt sign-in first
    var downloadNeedsLogin: Bool {
        guard let kind = share.platform.accountKind, !app.accounts.isLoggedIn(kind) else { return false }
        return resolver?.supportsGuestDownload == false
    }

    /// Capability note for the user when not signed in / login expired (nil means no note needed)
    var guestNotice: String? {
        guard let kind = share.platform.accountKind else { return nil }
        if app.accounts.isExpired(kind) { return "\(kind.displayName) login expired; downloading and saving may fail" }
        guard !app.accounts.isLoggedIn(kind) else { return nil }
        switch share.platform {
        case .quark: return "Not signed in to Quark: only files under about 50MB can be downloaded"
        case .uc: return "Not signed in to UC: can download directly; sign in for original-quality video"
        case .pan115: return "Not signed in to 115: only small files can be downloaded"
        default:
            guard resolver?.supportsGuestDownload == false else { return nil }
            return "Not signed in to \(kind.displayName): can browse; sign in to download"
        }
    }

    // MARK: Browsing

    func open() async {
        guard session == nil, !opening, let resolver else { return }
        opening = true
        loading = true
        errorMessage = nil
        needsPassword = false
        defer {
            opening = false
            loading = false
        }
        do {
            let s = try await resolver.openSession(share, pwd: pwd.isEmpty ? nil : pwd)
            session = s
            crumbs = []
            app.bookmarks.record(title: s.title, text: sourceText, source: share.platform.displayName)
            try await load(s.rootId)
        } catch {
            let message = error.localizedDescription
            needsPassword = message.contains("提取码") || message.contains("密码") || message.contains("访问码") || ["passcode", "password", "access code", "extraction code"].contains { message.lowercased().contains($0) }
            errorMessage = message
        }
    }

    /// The share itself is invalid (expired, cancelled, missing, deleted): it fails on open and retrying is pointless. Network errors and the like don't count
    var linkInvalid: Bool {
        guard session == nil, !needsPassword, let message = errorMessage else { return false }
        return ["过期", "失效", "取消", "不存在", "删除", "违规", "封禁", "expired", "cancel", "doesn't exist", "deleted", "violat", "banned"].contains { message.lowercased().contains($0) }
    }

    func retry(with newPwd: String) async {
        pwd = newPwd
        session = nil
        cache = [:]
        await open()
    }

    private func load(_ dir: String, force: Bool = false) async throws {
        guard let session, let resolver else { return }
        if !force, let hit = cache[dir] {
            files = hit
            return
        }
        let list = try await resolver.list(session, dirId: dir)
        let sorted = Self.sorted(list)
        cache[dir] = sorted
        // Switched to another folder while waiting (or reopened the share): the result only goes into the cache, without overwriting the current list
        guard self.session == session, dir == currentDir else { return }
        files = sorted
    }

    /// Folders first, then natural sort by file name (all cached lists use this order)
    private static func sorted(_ list: [ShareFile]) -> [ShareFile] {
        list.sorted { a, b in
            a.isDirectory != b.isDirectory ? a.isDirectory : a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    func enter(_ dir: ShareFile) async {
        crumbs.append(Crumb(id: dir.fid, name: dir.name))
        selection = []
        await reloadCurrent(force: false)
    }

    func jump(to index: Int?) async {
        if let index { crumbs = Array(crumbs.prefix(index + 1)) } else { crumbs = [] }
        selection = []
        await reloadCurrent(force: false)
    }

    func reloadCurrent(force: Bool) async {
        if session == nil { await open(); return }
        let dir = currentDir
        loading = true
        errorMessage = nil
        do {
            try await load(dir, force: force)
        } catch {
            // Switched to another folder: don't show the old folder's error
            if dir == currentDir { errorMessage = error.localizedDescription }
        }
        // Switched to another folder: the loading state is cleared by the new folder's load
        if dir == currentDir { loading = false }
    }

    // MARK: Downloads

    func link(for file: ShareFile, slot: Int = 0) async throws -> DownloadLink {
        guard let session, let resolver else { throw CloudnError("The share session expired; resolve again") }
        busyFileIds.insert(file.fid)
        defer { busyFileIds.remove(file.fid) }
        return try await AccountSlot.$current.withValue(slot) {
            try await resolver.downloadLink(session, file: file)
        }
    }

    /// Link fetching for preview, online viewing and copying direct links: records cleanup credentials when a temporary save is needed; call releaseTemporary when done
    func temporaryLink(for file: ShareFile) async throws -> DownloadLink {
        let link = try await link(for: file)
        if let token = link.cleanupToken { temporaryCopies[token] = 0 }
        return link
    }

    /// Clean up one temporary save; after delay seconds (give other apps time to start downloading a copied direct link)
    func releaseTemporary(_ link: DownloadLink?, after delay: TimeInterval = 0) {
        guard let token = link?.cleanupToken, let slot = temporaryCopies.removeValue(forKey: token), let resolver else { return }
        Task {
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            await AccountSlot.$current.withValue(slot) { await resolver.cleanup(token: token) }
        }
    }

    /// Leaving the share page: clean up all temporary saves not yet cleaned (those with a delayed cleanup scheduled aren't handled here)
    func releaseAllTemporary() {
        guard !temporaryCopies.isEmpty, let resolver else { return }
        let pending = temporaryCopies
        temporaryCopies = [:]
        Task {
            for (token, slot) in pending {
                await AccountSlot.$current.withValue(slot) { await resolver.cleanup(token: token) }
            }
        }
    }

    func download(_ file: ShareFile, folder: String = "", group: DownloadGroup? = nil, slot: Int = 0) async throws {
        let link = try await link(for: file, slot: slot)
        let mirrors = await extraSources(for: file, primarySlot: slot, primary: link)
        app.downloads.enqueue(link: link, platform: share.platform, folder: folder,
                              origin: ShareOrigin(platform: share.platform, shareURL: share.url, pwd: pwd, file: file), group: group, slot: slot,
                              mirrors: mirrors)
    }

    /// Multi-source segments: large files get another direct link from each other account. Links that need a temporary save aren't used (can't be cleaned one by one after download); cleaned immediately if obtained
    private func extraSources(for file: ShareFile, primarySlot: Int, primary: DownloadLink) async -> [DownloadLink] {
        let rotation = rotationCount
        guard app.settings.multiSourceDownload, rotation > 1, !file.isDirectory,
              max(file.size, primary.size) >= 64 * 1024 * 1024, let session, let resolver else { return [] }
        var result: [DownloadLink] = []
        for offset in 1..<rotation {
            let slot = (primarySlot + offset) % rotation
            guard let extra = try? await AccountSlot.$current.withValue(slot, operation: {
                try await resolver.downloadLink(session, file: file)
            }) else { continue }
            if let token = extra.cleanupToken {
                await AccountSlot.$current.withValue(slot) { await resolver.cleanup(token: token) }
                continue
            }
            if extra.url != primary.url { result.append(extra) }
        }
        return result
    }

    /// Multi-account download: when on and several accounts are signed in for this platform, batch downloads rotate accounts per file
    private var rotationCount: Int {
        guard app.settings.multiAccountDownload, let kind = share.platform.accountKind else { return 1 }
        return max(1, app.accounts.count(for: kind))
    }

    /// Download selected: files are queued directly, folders expanded recursively keeping the folder hierarchy
    func downloadSelected() async {
        let chosen = files.filter { selection.contains($0.fid) }
        selecting = false
        selection = []
        await downloadBatch(chosen)
    }

    func downloadFolder(_ dir: ShareFile) async {
        await downloadBatch([dir])
    }

    func downloadAll() async {
        await downloadBatch(files)
    }

    private func downloadBatch(_ items: [ShareFile]) async {
        guard let session, let resolver else { return }
        // The previous batch is still fetching links (tapping "Download All" repeatedly, or tapping "Download Entire Folder" again): don't start another batch in parallel, to avoid duplicate queuing
        guard batch == nil else {
            app.show("The previous batch is still fetching direct links; please wait")
            return
        }
        // Take the progress bar first: expanding folders takes a request per level, and the bottom shows in-progress meanwhile
        batch = (0, 0)
        defer { batch = nil }
        var queue: [(ShareFile, String)] = []
        do {
            for item in items {
                if item.isDirectory {
                    try await collect(item.fid, path: FileNames.sanitize(item.name), into: &queue, session: session, resolver: resolver, depth: 0)
                } else {
                    queue.append((item, ""))
                }
                if queue.count > 2000 { break }
            }
        } catch {
            app.show("Failed to read the folder: \(error.localizedDescription)", error: true)
            return
        }
        guard !queue.isEmpty else {
            app.show("No downloadable files", error: true)
            return
        }
        // Skip files already downloaded or downloading, so tapping "Download All" again won't queue duplicates
        let existing = Set(app.downloads.items.compactMap { item -> String? in
            guard item.status != .failed, let origin = item.request.origin,
                  origin.platform == share.platform, origin.shareURL == share.url else { return nil }
            return origin.fileId
        })
        let total = queue.count
        queue.removeAll { existing.contains($0.0.fid) }
        let skipped = total - queue.count
        guard !queue.isEmpty else {
            app.show("These files are all already in the download list")
            return
        }
        batch = (0, queue.count)
        // Group multiple files together: named after the folder if only one folder was selected, otherwise the share title
        let groupTitle = items.count == 1 && items[0].isDirectory ? items[0].name : title
        let group = queue.count > 1 ? DownloadGroup(title: groupTitle) : nil
        var failures = 0
        var lastError = ""
        let rotation = rotationCount
        for (index, entry) in queue.enumerated() {
            do {
                try await download(entry.0, folder: entry.1, group: group, slot: index % rotation)
            } catch {
                failures += 1
                lastError = error.localizedDescription
            }
            batch = (index + 1, queue.count)
        }
        let skipNote = skipped > 0 ? " · skipped \(skipped) already downloaded" : ""
        if failures == 0 {
            app.show("Added \(queue.count) to downloads\(skipNote)")
        } else {
            app.show("\(queue.count - failures) added to downloads, \(failures) failed: \(lastError)", error: true)
        }
    }

    private func collect(_ dir: String, path: String, into queue: inout [(ShareFile, String)],
                         session: ShareSession, resolver: ShareResolver, depth: Int) async throws {
        guard depth < 12 else { return }
        let list: [ShareFile]
        if let hit = cache[dir] { list = hit } else {
            // Sorted the same way as when browsing before caching: opening this folder later won't be out of order
            list = try await Self.sorted(resolver.list(session, dirId: dir))
            cache[dir] = list
        }
        for f in list {
            if f.isDirectory {
                try await collect(f.fid, path: path + "/" + FileNames.sanitize(f.name), into: &queue, session: session, resolver: resolver, depth: depth + 1)
            } else {
                queue.append((f, path))
            }
        }
    }

    // MARK: Save to My Drive

    var saver: ShareSaver? {
        #if DEBUG
        if let demo = ScreenshotMode.shareService(for: share.platform) { return demo }
        #endif
        return app.resolvers.saver(for: share.platform)
    }

    /// Supports saving, but the matching account isn't signed in
    var saveNeedsLogin: Bool {
        guard let kind = share.platform.accountKind else { return false }
        return !app.accounts.isLoggedIn(kind)
    }

    func save(_ items: [ShareFile], to folderId: String) async throws {
        guard let session, let saver else { throw CloudnError("The share session expired; resolve again") }
        try await saver.save(session, files: items, to: folderId)
    }

    // MARK: Bookmarks

    var isBookmarked: Bool { app.bookmarks.isBookmarked(sourceText) }

    func toggleBookmark() {
        app.bookmarks.toggle(title: title, text: sourceText, source: share.platform.displayName)
    }
}
