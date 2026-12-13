// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// Merging separate audio/video tracks (implemented with AVFoundation on iOS): takes video and audio track files, outputs the merged file
public typealias TrackMerger = @Sendable (_ video: URL, _ audio: URL, _ output: URL) async throws -> Void

/// Download engine: task queueing and concurrency control, resuming, task table persistence.
///
/// - The work folder `workDirectory/<id>/` holds unfinished data; when done it moves to `downloadsDirectory/<folder>/<file name>`.
/// - Settings are read via closures, so changes take effect for the next task that starts.
public actor DownloadEngine {
    public nonisolated let downloadsDirectory: URL
    /// BT metadata cache (torrent info fetched on the resolve page, used directly when the download starts)
    public nonisolated let torrentCacheDirectory: URL
    private let torrentNetwork: TorrentNetwork
    private let workDirectory: URL
    private let stateFile: URL
    /// Previous task table: a copy is kept before each overwrite; if the task table gets corrupted, it's restored from this at launch
    private let backupFile: URL
    private let settings: @Sendable () -> DownloadSettings
    private var merger: TrackMerger?
    private var onFinished: (@Sendable (DownloadItem) async -> Void)?
    private var onFailed: (@Sendable (DownloadItem) async -> Void)?

    private var items: [DownloadItem]
    private var runners: [UUID: Task<Void, Never>] = [:]
    private var progress: [UUID: TransferProgress] = [:]
    private var lastBytes: [UUID: (Int64, Date)] = [:]
    /// Bytes each segment has received in the background session but not yet written back to the data file (for showing progress only)
    private var backgroundBytes: [UUID: [Int: Int64]] = [:]
    /// Last time the list was pushed due to background progress: with a dozen segments reporting at once it could be dozens per second, so pushes are throttled to once every 0.5 seconds
    private var lastBackgroundPush = Date.distantPast
    private var observers: [UUID: AsyncStream<[DownloadItem]>.Continuation] = [:]
    private var ticker: Task<Void, Never>?
    private var lastSave = Date.distantPast
    /// The app is about to be suspended: pausing tasks shouldn't let queued tasks take their place
    private var suspended = false
    /// Each run start gets a number; an old run (paused / cancelled for a link change) ending mustn't change the new run's state
    private var runIds: [UUID: UUID] = [:]
    /// Tasks completed before callbacks are configured (background session wake-ups may arrive before configure); delivered after configuration
    private var pendingFinished: [DownloadItem] = []
    /// The most recently started run of each task: a new run waits for the old (cancelled) one to fully exit, so two runs never write the same files at once
    private var lastRunner: [UUID: Task<Void, Never>] = [:]
    /// The app is in the background (or launched in the background by the system): no foreground downloads; queued single-file tasks are probed and handed to the system background session
    private var backgroundMode = false
    /// Hands segments to the system background session (set by the app)
    private var backgroundSubmitter: (@Sendable ([BackgroundChunkJob]) -> Void)?
    /// Tasks being probed for handing to the background
    private var handingOff = Set<UUID>()
    /// Tasks that already failed in the background this time: not handed to the background session again, left for the foreground engine on return (avoids repeated fail-and-hand-off)
    private var handOffBlocked = Set<UUID>()
    /// Size limit per piece when handing to the background session: each piece is written back when done, and a failure or cancellation only loses that piece
    private var handOffPieceSize: Int64 = 32 * 1024 * 1024
    private let limiter: RateLimiter
    private let streamer: StreamingSession
    private let client: HTTPClient

    /// launchedInBackground: the system launched the app in the background to deliver background session events; no foreground downloads now (it'll be suspended soon)
    public init(baseDirectory: URL, downloadsDirectory: URL, client: HTTPClient = .shared,
                torrentNetwork: TorrentNetwork = TorrentNetworks.system, launchedInBackground: Bool = false,
                settings: @escaping @Sendable () -> DownloadSettings) {
        let workDir = baseDirectory.appendingPathComponent("work", isDirectory: true)
        let state = baseDirectory.appendingPathComponent("downloads.json")
        let backup = baseDirectory.appendingPathComponent("downloads.json.bak")
        self.downloadsDirectory = downloadsDirectory
        torrentCacheDirectory = baseDirectory.appendingPathComponent("torrents", isDirectory: true)
        self.torrentNetwork = torrentNetwork
        workDirectory = workDir
        stateFile = state
        backupFile = backup
        self.settings = settings
        self.client = client
        backgroundMode = launchedInBackground
        let limiter = RateLimiter()
        self.limiter = limiter
        streamer = StreamingSession(limiter: limiter)
        let fm = FileManager.default
        try? fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: downloadsDirectory, withIntermediateDirectories: true)
        let hadState = fm.fileExists(atPath: state.path) || fm.fileExists(atPath: backup.path)
        if let saved = Self.loadItems(state: state, backup: backup) {
            // Tasks still running when the process was last killed are restored as paused, letting the user decide whether to continue (direct links may have expired);
            // tasks handed to the system background session stay running until the session delivers results (or reconcileBackground returns them to the foreground)
            let restored = saved.map { item in
                var copy = item
                if (copy.status == .running && !copy.backgrounded) || copy.status == .merging { copy.status = .paused }
                if copy.status != .running { copy.backgrounded = false }
                return copy
            }
            items = restored
            Self.removeOrphanWork(in: workDir, keeping: Set(restored.filter { $0.status != .completed }.map(\.id)))
        } else {
            items = []
            if !hadState {
                Self.removeOrphanWork(in: workDir, keeping: [])
            }
        }
        // When the task table exists but can't be read at all, don't clean the work folder: it may still have recoverable data
    }

    /// Read the task table: decode record by record, skipping (and logging) broken ones, so one bad record doesn't wipe the whole list; fall back to the previous backup when the main file can't be read.
    /// When damaged, keep an untouched downloads.damaged.json for troubleshooting; when switching to the backup, delete the broken main file so the next save doesn't treat it as the "previous version" and overwrite the good backup
    static func loadItems(state: URL, backup: URL) -> [DownloadItem]? {
        let fm = FileManager.default
        let damaged = state.deletingLastPathComponent().appendingPathComponent("downloads.damaged.json")
        var mainDamaged = false
        if let data = try? Data(contentsOf: state) {
            if let decoded = decodeItems(data), !(decoded.items.isEmpty && decoded.skipped > 0) {
                if decoded.skipped > 0 {
                    Log.error("\(decoded.skipped) records in the task table couldn't be read and were skipped")
                    try? data.write(to: damaged, options: .atomic)
                }
                return decoded.items
            }
            Log.error("The task table couldn't be read; trying to restore from backup")
            try? data.write(to: damaged, options: .atomic)
            mainDamaged = true
        }
        guard let data = try? Data(contentsOf: backup), let decoded = decodeItems(data) else { return nil }
        if decoded.skipped > 0 { Log.error("\(decoded.skipped) records in the task table backup couldn't be read and were skipped") }
        if mainDamaged { try? fm.removeItem(at: state) }
        Log.info("Restored the task table from backup: \(decoded.items.count) tasks")
        return decoded.items
    }

    /// Decode the task table: nil if it isn't a JSON array; records in the array that fail to decode are skipped and counted
    static func decodeItems(_ data: Data) -> (items: [DownloadItem], skipped: Int)? {
        guard let list = try? JSONDecoder().decode([LossyItem].self, from: data) else { return nil }
        let decoded = list.compactMap(\.item)
        return (decoded, list.count - decoded.count)
    }

    private struct LossyItem: Decodable {
        let item: DownloadItem?
        init(from decoder: Decoder) {
            item = try? DownloadItem(from: decoder)
        }
    }

    /// Delete `<id>` folders in the work folder that no task references (left behind when the process was killed just as a task was deleted, etc.)
    static func removeOrphanWork(in directory: URL, keeping ids: Set<UUID>) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for entry in entries {
            guard let id = UUID(uuidString: entry.lastPathComponent), !ids.contains(id) else { continue }
            Log.info("Cleaning up leftover download data: \(entry.lastPathComponent)")
            try? fm.removeItem(at: entry)
        }
    }

    public func configure(merger: TrackMerger?, onFinished: (@Sendable (DownloadItem) async -> Void)?,
                          onFailed: (@Sendable (DownloadItem) async -> Void)? = nil) {
        self.merger = merger
        self.onFinished = onFinished
        self.onFailed = onFailed
        if let onFinished, !pendingFinished.isEmpty {
            let finished = pendingFinished
            pendingFinished = []
            Task { for item in finished { await onFinished(item) } }
        }
    }

    // MARK: Observing

    public func updates() -> AsyncStream<[DownloadItem]> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<[DownloadItem]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        observers[id] = continuation
        continuation.yield(items)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(id) }
        }
        return stream
    }

    private func removeObserver(_ id: UUID) { observers[id] = nil }

    public func snapshot() -> [DownloadItem] { items }

    private func publish() {
        for c in observers.values { c.yield(items) }
    }

    // MARK: Operations

    @discardableResult
    public func enqueue(_ request: DownloadRequest) -> UUID {
        let item = DownloadItem(request: request)
        items.insert(item, at: 0)
        changed()
        schedule()
        return item.id
    }

    public func pause(_ id: UUID) {
        pause([id])
    }

    /// Batch pause: persist and publish only once
    public func pause(_ ids: [UUID]) {
        var touched = false
        for id in ids {
            guard let i = index(id), items[i].status.isActive else { continue }
            runners[id]?.cancel()
            runners[id] = nil
            runIds[id] = nil
            syncProgress(i)
            leaveBackground(i)
            items[i].status = .paused
            items[i].speed = 0
            touched = true
        }
        guard touched else { return }
        changed(force: true)
        schedule()
    }

    public func resume(_ id: UUID) {
        resume([id])
    }

    /// Batch resume (paused and failed): persist and publish only once
    public func resume(_ ids: [UUID]) {
        suspended = false
        var touched = false
        for id in ids {
            guard let i = index(id), items[i].status == .paused || items[i].status == .failed else { continue }
            handOffBlocked.remove(id)
            items[i].status = .queued
            items[i].errorMessage = nil
            touched = true
        }
        guard touched else { return }
        changed(force: true)
        schedule()
    }

    /// Restart with a new direct link (obtained by re-resolving after the link expired)
    public func restart(_ id: UUID, with request: DownloadRequest) {
        guard let i = index(id) else { return }
        runners[id]?.cancel()
        runners[id] = nil
        runIds[id] = nil
        try? FileManager.default.removeItem(at: workDir(id))
        leaveBackground(i)
        handOffBlocked.remove(id)
        items[i].request = request
        items[i].chunks = []
        items[i].receivedBytes = 0
        items[i].totalBytes = request.expectedSize
        items[i].phase = 0
        items[i].segmentsDone = 0
        items[i].segmentsTotal = 0
        items[i].status = .queued
        items[i].errorMessage = nil
        progress[id] = nil
        changed(force: true)
        schedule()
    }

    /// Continue downloading with a new direct link (link re-fetched for the same file, downloaded segments kept). When kind is non-nil it's replaced too (the audio link of separate-track videos expires as well).
    /// Before resuming, the new link's size is probed: if it doesn't match the total length of the downloaded part (no longer the same file), downloaded segments are dropped and it redownloads
    public func replaceLink(_ id: UUID, url: String, headers: [String: String], kind: DownloadKind? = nil) {
        guard let i = index(id), items[i].status != .completed else { return }
        runners[id]?.cancel()
        runners[id] = nil
        runIds[id] = nil
        syncProgress(i)
        leaveBackground(i)
        handOffBlocked.remove(id)
        if let kind, !Self.sameKind(kind, items[i].request.kind) {
            // The type changed (like the direct link becoming m3u8): the downloaded data doesn't match, start over
            try? FileManager.default.removeItem(at: workDir(id))
            items[i].chunks = []
            items[i].receivedBytes = 0
            items[i].totalBytes = items[i].request.expectedSize
            items[i].phase = 0
            items[i].segmentsDone = 0
            items[i].segmentsTotal = 0
            progress[id] = nil
        }
        items[i].request.url = url
        items[i].request.headers = headers
        if let kind { items[i].request.kind = kind }
        // Other accounts' old direct links have most likely expired too; only use the new link after switching
        items[i].request.mirrors = nil
        items[i].status = .queued
        items[i].errorMessage = nil
        changed(force: true)
        schedule()
    }

    /// Same kind of download (direct link / m3u8 / separate tracks / BT); a changed audio link for separate tracks doesn't count as a kind change
    static func sameKind(_ a: DownloadKind, _ b: DownloadKind) -> Bool {
        switch (a, b) {
        case (.file, .file), (.hls, .hls), (.dash, .dash), (.torrent, .torrent): return true
        default: return false
        }
    }

    public func remove(_ id: UUID, deleteFile: Bool) {
        remove([id], deleteFile: deleteFile)
    }

    /// Batch delete: persist and publish only once
    public func remove(_ ids: [UUID], deleteFile: Bool) {
        let targets = Set(ids)
        guard items.contains(where: { targets.contains($0.id) }) else { return }
        let fm = FileManager.default
        for item in items where targets.contains(item.id) {
            runners[item.id]?.cancel()
            runners[item.id] = nil
            runIds[item.id] = nil
            lastRunner[item.id]?.cancel()
            lastRunner[item.id] = nil
            handingOff.remove(item.id)
            handOffBlocked.remove(item.id)
            progress[item.id] = nil
            backgroundBytes[item.id] = nil
            try? fm.removeItem(at: workDir(item.id))
            if deleteFile, let path = item.outputPath {
                try? fm.removeItem(at: downloadsDirectory.appendingPathComponent(path))
            }
        }
        items.removeAll { targets.contains($0.id) }
        changed(force: true)
        schedule()
    }

    public func pauseAll() {
        pause(items.filter(\.status.isActive).map(\.id))
    }

    /// Resume all: requeue both paused and failed
    public func resumeAll() {
        resume(items.filter { $0.status == .paused || $0.status == .failed }.map(\.id))
    }

    public func clearFinished() {
        items.removeAll { $0.status == .completed }
        changed(force: true)
    }

    public nonisolated func fileURL(for item: DownloadItem) -> URL? {
        item.outputPath.map { downloadsDirectory.appendingPathComponent($0) }
    }

    // MARK: Scheduling

    private func schedule() {
        if backgroundMode {
            // In the background: no foreground downloads (it'll be suspended soon); queued single-file tasks go to the system background session
            handOffQueued()
            ensureTicker()
            return
        }
        guard !suspended else { return }
        let limit = max(1, settings().maxConcurrentTasks)
        var running = items.filter { $0.status == .running || $0.status == .merging }.count
        // The queue is first in, first out by creation time
        for item in items.reversed() where item.status == .queued {
            guard running < limit else { break }
            start(item.id)
            running += 1
        }
        ensureTicker()
    }

    private func start(_ id: UUID) {
        guard let i = index(id) else { return }
        Log.info("Starting download: \(items[i].request.fileName) (\(items[i].request.source)) \(items[i].request.url)")
        items[i].status = .running
        let item = items[i]
        // Each run uses a new progress box: cancelled connections from the previous run may still have callbacks in flight and mustn't record into this run's box
        let box = TransferProgress(chunks: item.chunks, total: item.totalBytes)
        progress[id] = box
        lastBytes[id] = (box.received, Date())
        // "Running" is always restored as paused after a restart, so it doesn't need its own persist
        changed()
        let config = settings()
        let run = UUID()
        runIds[id] = run
        let previous = lastRunner[id]
        let runner = Task { [weak self] in
            // The previous run (paused / cancelled for a link change) may still be wrapping up (like remuxing, concatenating): wait for it to fully exit before starting, so the two runs don't write the same files
            await previous?.value
            guard let self, !Task.isCancelled else { return }
            do {
                let output = try await self.perform(item, box: box, config: config, run: run)
                if Task.isCancelled { return }
                await self.finish(id, output: output, run: run)
            } catch is CancellationError {
                // Pause/delete: the state was already set by the caller
            } catch {
                if Task.isCancelled { return }
                await self.fail(id, error, run: run)
            }
        }
        runners[id] = runner
        lastRunner[id] = runner
    }

    /// Estimate the storage still needed before starting (returns 0 if unknown, no check):
    /// regular files use the remaining bytes; m3u8 needs remuxing after concatenation and separate tracks need merging, so estimate double
    /// The estimated size comes from the parse result (bitrate × duration etc.) and may be absurdly large: on × 2 overflow use the max (space is surely insufficient anyway)
    private static func doubled(_ size: Int64) -> Int64 { size > Int64.max / 2 ? Int64.max : size * 2 }

    static func estimatedSpace(kind: DownloadKind, expected: Int64, total: Int64, received: Int64, phase: Int = 0) -> Int64 {
        let size = total > 0 ? total : expected
        guard size > 0 else { return 0 }
        switch kind {
        case .file, .torrent:
            return max(0, size - received)
        case .hls:
            return expected > 0 ? max(0, doubled(expected) - received) : 0
        case .dash:
            return phase == 0 && expected > 0 ? max(0, doubled(expected) - received) : 0
        }
    }

    private nonisolated func perform(_ item: DownloadItem, box: TransferProgress, config: DownloadSettings, run: UUID) async throws -> URL {
        let dir = workDir(item.id)
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let request = item.request
        // With a known size, check space first and fail right away if insufficient (instead of filling up halfway)
        try DiskSpace.ensure(needed: Self.estimatedSpace(kind: request.kind, expected: request.expectedSize, total: item.totalBytes,
                                                         received: item.receivedBytes, phase: item.phase), at: dir)
        limiter.setLimit(config.speedLimit)
        let connections = config.connections(for: request.source)
        switch request.kind {
        case .file:
            let target = dir.appendingPathComponent("data")
            var transfer = RangeTransfer(url: request.url, headers: request.headers, destination: target, progress: box,
                                         connections: connections, retryCount: config.retryCount, streamer: streamer,
                                         mirrors: request.mirrors ?? [])
            // Check the size once before resuming existing segments (after a link change the new link may not be the same file)
            transfer.verifyExisting = true
            try await transfer.run()
            // The share list gave a size but far less was received: most likely an abnormal server response (like only 1 byte), don't treat it as done
            if let message = Self.sizeMismatch(expected: request.expectedSize, actual: Self.size(of: target) ?? 0) {
                throw TransferError(message)
            }
            return target
        case .hls:
            let result = try await HLSTransfer(url: request.url, headers: request.headers, workDir: dir.appendingPathComponent("hls"),
                                               progress: box, connections: connections, retryCount: config.retryCount,
                                               client: client, limiter: limiter).run()
            // Each run uses its own output file: even if the old run hasn't stopped after pausing, it won't write the same file as the new run
            let output = dir.appendingPathComponent("merged-\(run.uuidString.prefix(8)).mp4")
            // TS: Photos / Files mostly can't play it, so remux to MP4 (merging a separate audio track that's also TS); fall back to the original .ts if remuxing fails
            if result.video.pathExtension == "ts" {
                let video = result.video
                let tsAudio: URL? = result.audio?.pathExtension == "ts" ? result.audio : nil
                let tsSize = (Self.size(of: video) ?? 0) + (tsAudio.flatMap { Self.size(of: $0) } ?? 0)
                if let message = DiskSpace.shortage(needed: tsSize, available: DiskSpace.available(at: dir)) {
                    Log.error("Not enough space to remux to MP4; keeping the original TS: \(message)")
                    return video
                }
                await markMerging(item.id, run: run)
                do {
                    try await Self.remuxCancellable(video: video, audio: tsAudio, to: output)
                    // Delete the TS once converted, so it doesn't take space alongside the MP4
                    try? fm.removeItem(at: video)
                    if let tsAudio { try? fm.removeItem(at: tsAudio) }
                    return output
                } catch {
                    try? fm.removeItem(at: output)
                    // Pause / delete: can't fall back to the TS as done
                    if error is CancellationError || Task.isCancelled { throw CancellationError() }
                    Log.error("TS to MP4 failed; keeping the original TS: \(error.localizedDescription)")
                    return video
                }
            }
            // Separate audio track: when both sides are fMP4, merge losslessly with AVFoundation
            guard let audio = result.audio, result.video.pathExtension == "mp4", audio.pathExtension == "mp4",
                  let merger = await currentMerger() else { return result.video }
            await markMerging(item.id, run: run)
            try await merger(result.video, audio, output)
            try Task.checkCancellation()
            return output
        case .dash(let audioURL):
            let video = dir.appendingPathComponent("video.m4s")
            let audio = dir.appendingPathComponent("audio.m4s")
            if item.phase == 0 {
                try await RangeTransfer(url: request.url, headers: request.headers, destination: video, progress: box,
                                        connections: connections, retryCount: config.retryCount, streamer: streamer).run()
                await advancePhase(item.id, to: 1, box: box)
            }
            if await currentPhase(item.id) <= 1 {
                try await RangeTransfer(url: audioURL, headers: request.headers, destination: audio, progress: box,
                                        connections: connections, retryCount: config.retryCount, streamer: streamer).run()
                await advancePhase(item.id, to: 2, box: box)
            }
            guard let merger = await currentMerger() else { throw TransferError("Audio/video merging isn't supported on this platform") }
            // Each run uses its own output file (the old run's merge may not have stopped after pausing)
            let output = dir.appendingPathComponent("merged-\(run.uuidString.prefix(8)).mp4")
            try await merger(video, audio, output)
            try Task.checkCancellation()
            return output
        case .torrent(let files):
            guard let magnet = MagnetLink.parse(request.url) else { throw TransferError("Invalid magnet link") }
            return try await TorrentTransfer(magnet: magnet, selection: files, workDir: dir, cacheDir: torrentCacheDirectory, progress: box,
                                             network: torrentNetwork, client: client, limiter: limiter,
                                             extraTrackers: config.useExtraTrackers ? TorrentDefaults.publicTrackers : []).run()
        }
    }

    private func currentMerger() -> TrackMerger? { merger }

    /// Remuxing runs on a background thread; when the task is cancelled (pause / delete) remuxing stops at the next batch of data
    static func remuxCancellable(video: URL, audio: URL?, to output: URL) async throws {
        let task = Task.detached(priority: .utility) {
            try TSRemuxer.remux(video: video, audio: audio, to: output, shouldCancel: { Task.isCancelled })
        }
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Downloaded and converting (remuxing / merging): the UI shows "Processing"
    private func markMerging(_ id: UUID, run: UUID) {
        guard runIds[id] == run, let i = index(id), items[i].status == .running else { return }
        syncProgress(i)
        items[i].status = .merging
        items[i].speed = 0
        changed(force: true)
    }
    private func currentPhase(_ id: UUID) -> Int { index(id).map { items[$0].phase } ?? 0 }

    private func advancePhase(_ id: UUID, to phase: Int, box: TransferProgress) {
        guard let i = index(id) else { return }
        items[i].phase = phase
        if phase == 2 { items[i].status = .merging }
        box.reset(chunks: [], total: -1)
        items[i].chunks = []
        items[i].receivedBytes = 0
        items[i].totalBytes = -1
        changed(force: true)
    }

    private func finish(_ id: UUID, output: URL, run: UUID? = nil) async {
        // This run was superseded by a pause / link change / restart: discard the result
        if let run, runIds[id] != run { return }
        guard let i = index(id) else { return }
        let request = items[i].request
        var name = FileNames.sanitize(request.fileName)
        if name.isEmpty { name = "download" }
        if case .hls = request.kind, output.pathExtension == "ts" {
            name = (name as NSString).deletingPathExtension + ".ts"
        }
        if case .torrent = request.kind {
            // A torrent's output name comes from its metadata (single file = file name, multiple files = folder name)
            name = FileNames.sanitize(output.lastPathComponent)
            if name.isEmpty { name = "download" }
        }
        let folder = FileNames.sanitizeRelativePath(request.folder) ?? ""
        let dir = folder.isEmpty ? downloadsDirectory : downloadsDirectory.appendingPathComponent(folder, isDirectory: true)
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let target = Self.uniqueURL(in: dir, name: name)
            try fm.moveItem(at: output, to: target)
            try? fm.removeItem(at: workDir(id))
            syncProgress(i)
            leaveBackground(i)
            items[i].status = .completed
            Log.info("Download finished: \(request.fileName)")
            items[i].finishedAt = Date()
            items[i].speed = 0
            let size = Self.size(of: target) ?? items[i].receivedBytes
            items[i].totalBytes = size
            items[i].receivedBytes = size
            items[i].chunks = []
            // Folders (multi-file torrents) end with /, so the UI treats them as folders
            let isDir = (try? target.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            let leaf = target.lastPathComponent + (isDir ? "/" : "")
            items[i].outputPath = folder.isEmpty ? leaf : folder + "/" + leaf
            runners[id] = nil
            runIds[id] = nil
            lastRunner[id] = nil
            progress[id] = nil
            handOffBlocked.remove(id)
            changed(force: true)
            let done = items[i]
            schedule()
            // Post-completion wrap-up (cleaning temporary saves, notifications, saving to Photos, moving to an external folder) doesn't block the engine or hold up the system background session's callback
            if let onFinished {
                Task { await onFinished(done) }
            } else {
                pendingFinished.append(done)
            }
        } catch {
            fail(id, error)
        }
    }

    private func fail(_ id: UUID, _ error: Error, run: UUID? = nil) {
        if let run, runIds[id] != run { return }
        guard let i = index(id) else { return }
        syncProgress(i)
        leaveBackground(i)
        items[i].status = .failed
        items[i].speed = 0
        items[i].errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        Log.error("Download failed: \(items[i].request.fileName): \(items[i].errorMessage ?? "") (\(items[i].request.url))")
        runners[id] = nil
        runIds[id] = nil
        changed(force: true)
        if let onFailed {
            let item = items[i]
            Task { await onFailed(item) }
        }
        schedule()
    }

    /// File size; for folders (multi-file torrents) the sum of all files inside
    static func size(of url: URL) -> Int64? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return nil }
        guard isDir.boolValue else { return (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value }
        var total: Int64 = 0
        let walker = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey])
        while let f = walker?.nextObject() as? URL {
            total += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    static func uniqueURL(in dir: URL, name: String) -> URL {
        let fm = FileManager.default
        var candidate = dir.appendingPathComponent(name)
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var n = 1
        while fm.fileExists(atPath: candidate.path) {
            candidate = dir.appendingPathComponent(ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)")
            n += 1
        }
        return candidate
    }

    // MARK: Background downloads (system background session)

    /// Before handing to the background session, cut unfinished segments into pieces of at most maxPiece: the original segment shrinks to the first piece, the rest are appended at the end (existing segment indexes unchanged).
    /// Each piece is one background task, written back when done; a failed or cancelled piece only loses that piece
    static func splitForHandOff(_ chunks: [DownloadChunk], maxPiece: Int64) -> [DownloadChunk] {
        guard maxPiece > 0 else { return chunks }
        var result = chunks
        for i in chunks.indices {
            let c = chunks[i]
            guard c.end >= 0, !c.isDone else { continue }
            let cur = c.start + c.received
            guard c.end - cur + 1 > maxPiece else { continue }
            result[i].end = cur + maxPiece - 1
            var start = cur + maxPiece
            while start <= c.end {
                let end = min(c.end, start + maxPiece - 1)
                result.append(DownloadChunk(start: start, end: end, received: 0))
                start = end + 1
            }
        }
        return result
    }

    /// One background task per unfinished segment
    static func backgroundJobs(itemId: UUID, chunks: [DownloadChunk], url: String, headers: [String: String]) -> [BackgroundChunkJob] {
        chunks.indices.filter { !chunks[$0].isDone }.map { index in
            let chunk = chunks[index]
            // Streams of unknown length can only be redownloaded whole
            let offset = chunk.end < 0 ? 0 : chunk.start + chunk.received
            return BackgroundChunkJob(itemId: itemId, chunkIndex: index, url: url, headers: headers, offset: offset, end: chunk.end)
        }
    }

    /// For tests: shrink the piece size when handing to the background
    func setHandOffPieceSize(_ size: Int64) { handOffPieceSize = size }

    /// Task i switches to background session download: segments cut smaller, marked as background download, returning the tasks to submit
    private func moveToBackground(_ i: Int) -> [BackgroundChunkJob] {
        let id = items[i].id
        let request = items[i].request
        // Concurrency-sensitive platforms (Baidu, 115 default to at most 2 connections, or the user limits a source to ≤ 2) aren't cut smaller: the background session can't limit a single task's concurrency
        let config = settings()
        let cap = config.connectionsBySource[request.source] ?? DownloadSettings.defaultCaps[request.source] ?? Int.max
        let maxPiece = cap <= 2 ? Int64.max : handOffPieceSize
        let chunks = Self.splitForHandOff(items[i].chunks, maxPiece: maxPiece)
        items[i].chunks = chunks
        progress[id] = TransferProgress(chunks: chunks, total: items[i].totalBytes)
        items[i].backgrounded = true
        items[i].speed = 0
        return Self.backgroundJobs(itemId: id, chunks: chunks, url: request.url, headers: request.headers)
    }

    /// The app went to the background: hand unfinished segments of running single-file tasks to the system background session, cancelling the foreground connections.
    /// m3u8 / separate-track tasks aren't handed off; tasks still probing (no segment plan) stay in the foreground.
    public func handOffToBackground() -> [BackgroundChunkJob] {
        var jobs: [BackgroundChunkJob] = []
        for i in items.indices where items[i].status == .running && !items[i].backgrounded {
            guard case .file = items[i].request.kind else { continue }
            let id = items[i].id
            syncProgress(i)
            guard items[i].chunks.contains(where: { !$0.isDone }) else { continue }
            runners[id]?.cancel()
            runners[id] = nil
            runIds[id] = nil
            jobs += moveToBackground(i)
        }
        if !jobs.isEmpty {
            Log.info("Handed to the background session: \(Set(jobs.map(\.itemId)).count) tasks, \(jobs.count) pieces")
            changed(force: true)
        }
        return jobs
    }

    /// Set how background tasks are submitted (the app connects it to the system background session)
    public func setBackgroundSubmitter(_ submit: @escaping @Sendable ([BackgroundChunkJob]) -> Void) {
        backgroundSubmitter = submit
        if backgroundMode { schedule() }
    }

    /// The app entered the background: running single-file tasks go to the background session (returns tasks to submit); no more foreground downloads after that,
    /// and queued single-file tasks are probed for size and handed to the background session one by one via the callback set by setBackgroundSubmitter
    public func enterBackground() -> [BackgroundChunkJob] {
        backgroundMode = true
        let jobs = handOffToBackground()
        schedule()
        return jobs
    }

    /// Back to the foreground: tasks handed to the background session are reclaimed (written-back segments kept), and multiple connections and speed limits take effect again.
    /// Returns the reclaimed tasks so the caller can cancel their tasks in the background session
    @discardableResult
    public func enterForeground() -> [UUID] {
        guard backgroundMode else { return [] }
        backgroundMode = false
        handOffBlocked = []
        var reclaimed: [UUID] = []
        for i in items.indices where items[i].backgrounded && items[i].status == .running {
            leaveBackground(i)
            items[i].status = .queued
            reclaimed.append(items[i].id)
        }
        if !reclaimed.isEmpty {
            Log.info("Back to the foreground: \(reclaimed.count) background downloads reclaimed to continue in the foreground")
            changed(force: true)
        }
        schedule()
        return reclaimed
    }

    /// In the background, hand queued single-file tasks to the background session: probe size and plan segments first (at most 4 probes at once), then submit by piece
    private func handOffQueued() {
        guard backgroundMode, let submit = backgroundSubmitter else { return }
        let candidates = items.reversed().filter { item in
            guard item.status == .queued, case .file = item.request.kind else { return false }
            return !handingOff.contains(item.id) && !handOffBlocked.contains(item.id)
        }
        guard !candidates.isEmpty else { return }
        for item in candidates { handingOff.insert(item.id) }
        let config = settings()
        Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                var iterator = candidates.makeIterator()
                func addNext() {
                    guard let item = iterator.next() else { return }
                    group.addTask {
                        guard let self else { return }
                        do {
                            let plan = try await self.preparePlan(item, config: config)
                            let jobs = await self.adoptBackgroundPlan(item.id, chunks: plan.chunks, total: plan.total)
                            if !jobs.isEmpty { submit(jobs) }
                        } catch {
                            await self.handOffFailed(item.id, error)
                        }
                    }
                }
                for _ in 0..<4 { addNext() }
                while await group.next() != nil { addNext() }
            }
        }
    }

    /// Prepare a segment plan for handing to the background session: use an existing plan (partly downloaded before) directly, otherwise probe the size and create the data file
    private nonisolated func preparePlan(_ item: DownloadItem, config: DownloadSettings) async throws -> (chunks: [DownloadChunk], total: Int64) {
        let dir = workDir(item.id)
        let target = dir.appendingPathComponent("data")
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if !item.chunks.isEmpty, fm.fileExists(atPath: target.path) { return (item.chunks, item.totalBytes) }
        try DiskSpace.ensure(needed: Self.estimatedSpace(kind: item.request.kind, expected: item.request.expectedSize,
                                                         total: item.totalBytes, received: item.receivedBytes), at: dir)
        let box = TransferProgress(chunks: [], total: item.totalBytes)
        let transfer = RangeTransfer(url: item.request.url, headers: item.request.headers, destination: target, progress: box,
                                     connections: config.connections(for: item.request.source), retryCount: config.retryCount,
                                     streamer: streamer)
        try await transfer.plan()
        if let message = Self.sizeMismatch(expected: item.request.expectedSize, actual: box.total), box.total > 0 {
            throw TransferError(message)
        }
        return (box.chunks, box.total)
    }

    /// Probe done: if the task is still queued and the app still in the background, switch to background session download and return the tasks to submit; if back in the foreground, just record the segment plan and leave it to the foreground
    private func adoptBackgroundPlan(_ id: UUID, chunks: [DownloadChunk], total: Int64) -> [BackgroundChunkJob] {
        handingOff.remove(id)
        guard let i = index(id), items[i].status == .queued else { return [] }
        items[i].chunks = chunks
        if total > 0 { items[i].totalBytes = total }
        items[i].receivedBytes = chunks.reduce(0) { $0 + $1.received }
        progress[id] = nil
        guard backgroundMode, chunks.contains(where: { !$0.isDone }) else {
            changed(force: true)
            schedule()
            return []
        }
        items[i].status = .running
        let jobs = moveToBackground(i)
        lastBytes[id] = (items[i].receivedBytes, Date())
        Log.info("Queued task handed to the background session: \(items[i].request.fileName), \(jobs.count) pieces")
        changed(force: true)
        ensureTicker()
        return jobs
    }

    /// Probe failed: don't try again during this background period; the foreground engine handles it on return (retry, re-fetch the link)
    private func handOffFailed(_ id: UUID, _ error: Error) {
        handingOff.remove(id)
        handOffBlocked.insert(id)
        Log.info("Queued task couldn't be handed to the background session; will download in the foreground: \(error.localizedDescription)")
        if !backgroundMode { schedule() }
    }

    /// The system background session finished a piece: write it back into the data file at its offset, and wrap up once all pieces are done.
    /// end is this piece's end (not passed by older callers): used to recognize tasks handed off by an old run that no longer match the current plan.
    /// Returns false when the data is unusable (wrong status code, too short), and the caller should treat it as a failure.
    @discardableResult
    public func applyBackgroundChunk(itemId: UUID, chunkIndex: Int, offset: Int64, end: Int64? = nil, status: Int, file: URL) async -> Bool {
        defer { try? FileManager.default.removeItem(at: file) }
        // The task was deleted / returned to the foreground (a foreground connection may be writing the same piece): this data is void, but not a failure.
        // Paused tasks have no connection writing, so pieces finished before pausing that just arrived are still written back and needn't be redownloaded on resume
        guard let i = index(itemId), chunkIndex < items[i].chunks.count else { return true }
        let inBackground = items[i].backgrounded && items[i].status == .running
        let pausedIdle = items[i].status == .paused && runners[itemId] == nil
        guard inBackground || pausedIdle else { return true }
        var chunk = items[i].chunks[chunkIndex]
        if chunk.isDone { return true }
        // Tasks handed off by an old run (returned to the foreground in between, plan changed): ones that can't join the persisted position or don't reach the segment end are void, but not a failure
        if chunk.end >= 0 {
            if offset > chunk.start + chunk.received { return true }
            if let end, end >= 0, end < chunk.end { return true }
        } else if offset != 0 || (end ?? -1) >= 0 {
            // Streams of unknown length can only download whole: a whole-file result not starting at 0 doesn't fit
            return true
        }
        let fm = FileManager.default
        let dest = workDir(itemId).appendingPathComponent("data")
        let size = (try? fm.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
        do {
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            if chunk.end < 0 {
                guard (200..<300).contains(status), size > 0 else { return false }
                try? fm.removeItem(at: dest)
                try fm.moveItem(at: file, to: dest)
                chunk = DownloadChunk(start: 0, end: size - 1, received: size)
                items[i].totalBytes = size
            } else {
                // The server ignored Range and returned the whole file: only a segment starting at 0 can still use it
                guard status == 206 || (status == 200 && offset == 0) else { return false }
                let expected = chunk.end - offset + 1
                guard expected > 0, size >= expected else { return false }
                try Self.copy(file, into: dest, at: offset, length: expected)
                chunk.received = chunk.end - chunk.start + 1
            }
        } catch {
            return false
        }
        items[i].chunks[chunkIndex] = chunk
        backgroundBytes[itemId]?[chunkIndex] = nil
        progress[itemId] = TransferProgress(chunks: items[i].chunks, total: items[i].totalBytes)
        syncProgress(i)
        if inBackground && items[i].chunks.allSatisfy(\.isDone) {
            await finish(itemId, output: dest)
        } else {
            changed(force: true)
        }
        return true
    }

    /// Background session download progress (display only; the segment plan isn't changed before data is written back, so the foreground can resume from the right position on failure)
    public func backgroundProgress(itemId: UUID, chunkIndex: Int, offset: Int64, written: Int64) {
        guard let i = index(itemId), items[i].backgrounded, chunkIndex < items[i].chunks.count else { return }
        let chunk = items[i].chunks[chunkIndex]
        // The part persisted before the offset is already counted in chunk.received; only record the new bytes here
        let alreadyOnDisk = chunk.end < 0 ? 0 : offset - chunk.start - chunk.received
        backgroundBytes[itemId, default: [:]][chunkIndex] = max(0, written + alreadyOnDisk)
        syncProgress(i)
        // Push throttling (applyBackgroundChunk and backgroundChunkFailed push immediately on write-back / failure, and the timer refreshes periodically)
        let now = Date()
        guard now.timeIntervalSince(lastBackgroundPush) >= Self.backgroundPushInterval else {
            ensureTicker()
            return
        }
        lastBackgroundPush = now
        changed()
    }

    static let backgroundPushInterval: TimeInterval = 0.5

    /// A background segment failed: the task returns to the foreground engine and resumes from the position written back to the data file (written pieces kept).
    /// While the app is still in the background, queue it first and start on return to the foreground (not handed to the background session again, to avoid repeated failures)
    public func backgroundChunkFailed(itemId: UUID) {
        guard let i = index(itemId), items[i].backgrounded else { return }
        Log.error("Background segment failed; returning to the foreground: \(items[i].request.fileName)")
        returnFromBackground(i, block: true)
    }

    /// Check at launch: tasks marked as background downloads with no matching task left in the system session (e.g. the user force-quit) return to the foreground
    public func reconcileBackground(activeItemIds: Set<UUID>) {
        for item in items where item.backgrounded && !activeItemIds.contains(item.id) {
            guard let i = index(item.id) else { continue }
            Log.info("The background session no longer has this task; returning to the foreground: \(item.request.fileName)")
            returnFromBackground(i, block: false)
        }
    }

    private func returnFromBackground(_ i: Int, block: Bool) {
        leaveBackground(i)
        items[i].status = .queued
        if block && backgroundMode { handOffBlocked.insert(items[i].id) }
        changed(force: true)
        schedule()
    }

    /// The finished file was moved to a folder outside the app: record where it went, and the task no longer points to a file in the downloads folder
    public func markExported(_ id: UUID, to location: String) {
        guard let i = index(id), items[i].status == .completed else { return }
        items[i].outputPath = nil
        items[i].exportedTo = location
        changed(force: true)
    }

    /// The app is about to be suspended: pause tasks still downloading in the foreground (m3u8 / separate tracks etc. that can't go to the background session), returning their ids to resume on return to the foreground
    public func pauseForegroundForSuspension() -> [UUID] {
        // Suspend scheduling first, so queued tasks don't take over when these pause (they couldn't finish while suspended and would become "paused" at next launch anyway)
        suspended = true
        let ids = items.filter { $0.status == .running && !$0.backgrounded }.map(\.id)
        pause(ids)
        return ids
    }

    /// Tasks currently handled by the background session
    public func backgroundedItemIds() -> Set<UUID> {
        Set(items.filter(\.backgrounded).map(\.id))
    }

    /// Back to the foreground: resume scheduling (tasks paused before suspension are resumed separately by the caller)
    public func endSuspension() {
        guard suspended else { return }
        suspended = false
        schedule()
    }

    /// End the background state: discard in-flight progress and rebuild progress boxes from the persisted segment plans
    private func leaveBackground(_ i: Int) {
        guard items[i].backgrounded else { return }
        let id = items[i].id
        items[i].backgrounded = false
        backgroundBytes[id] = nil
        progress[id] = TransferProgress(chunks: items[i].chunks, total: items[i].totalBytes)
        items[i].receivedBytes = items[i].chunks.reduce(0) { $0 + $1.received }
    }

    /// Write the first length bytes of source into dest at offset (1MB at a time, not reading it whole into memory)
    static func copy(_ source: URL, into dest: URL, at offset: Int64, length: Int64) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: dest.path) { _ = fm.createFile(atPath: dest.path, contents: nil) }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: dest)
        defer { try? output.close() }
        try output.seek(toOffset: UInt64(offset))
        var remaining = length
        while remaining > 0 {
            guard let data = try input.read(upToCount: Int(min(remaining, 1 << 20))), !data.isEmpty else {
                throw TransferError("Background segment data is incomplete")
            }
            try output.write(contentsOf: data)
            remaining -= Int64(data.count)
        }
    }

    // MARK: Progress

    private func ensureTicker() {
        guard ticker == nil else { return }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self else { return }
                if await !self.tick() { return }
            }
        }
    }

    /// Refresh progress and speed; stop the timer when no task is active
    private func tick() -> Bool {
        let now = Date()
        // Speed limit changes take effect immediately for tasks in progress
        limiter.setLimit(settings().speedLimit)
        var active = false
        for i in items.indices where items[i].status == .running || items[i].status == .merging {
            active = true
            let id = items[i].id
            syncProgress(i)
            if let (bytes, time) = lastBytes[id] {
                let dt = now.timeIntervalSince(time)
                if dt > 0 {
                    let instant = Double(max(0, items[i].receivedBytes - bytes)) / dt
                    items[i].speed = items[i].speed == 0 ? instant : items[i].speed * 0.6 + instant * 0.4
                }
            }
            lastBytes[id] = (items[i].receivedBytes, now)
        }
        if active {
            changed()
            // After raising "Concurrent Downloads", queued tasks don't have to wait for others to finish before starting
            let running = items.filter { $0.status == .running || $0.status == .merging }.count
            if !suspended, running < max(1, settings().maxConcurrentTasks), items.contains(where: { $0.status == .queued }) {
                schedule()
            }
        } else {
            ticker = nil
        }
        return active
    }

    private func syncProgress(_ i: Int) {
        if items[i].backgrounded {
            // Downloading in the background: the segment plan follows what's been written back to the data file, plus in-flight bytes in the session for progress
            let extra = backgroundBytes[items[i].id]?.values.reduce(0, +) ?? 0
            items[i].receivedBytes = items[i].chunks.reduce(0) { $0 + $1.received } + extra
            return
        }
        guard let box = progress[items[i].id] else { return }
        items[i].chunks = box.chunks
        items[i].receivedBytes = box.received
        let total = box.total
        if total > 0 { items[i].totalBytes = total }
        let peers = box.peers
        items[i].peers = peers.connected
        items[i].knownPeers = peers.known
        if let note = box.note { items[i].note = note }
        if let title = box.title, !title.isEmpty, items[i].request.fileName != title { items[i].request.fileName = title }
        let seg = box.segments
        if seg.total > 0 {
            items[i].segmentsDone = seg.done
            items[i].segmentsTotal = seg.total
        }
    }

    private func changed(force: Bool = false) {
        publish()
        let now = Date()
        if force || now.timeIntervalSince(lastSave) > 2 {
            lastSave = now
            save()
        }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(items) else { return }
        let fm = FileManager.default
        // Keep the previous version as a backup before overwriting: if the new file gets corrupted (or space runs out mid-write), it can still be restored from the backup at launch
        if fm.fileExists(atPath: stateFile.path) {
            try? fm.removeItem(at: backupFile)
            try? fm.moveItem(at: stateFile, to: backupFile)
        }
        try? data.write(to: stateFile, options: [.atomic])
    }

    private func index(_ id: UUID) -> Int? { items.firstIndex(where: { $0.id == id }) }
    private nonisolated func workDir(_ id: UUID) -> URL { workDirectory.appendingPathComponent(id.uuidString, isDirectory: true) }
}

// MARK: Importing local files

extension DownloadEngine {
    /// Error message when the actual size is far smaller than the size in the share list (under half); files of unknown or very small size aren't checked
    static func sizeMismatch(expected: Int64, actual: Int64) -> String? {
        guard expected > 64 * 1024, actual < expected / 2 else { return nil }
        return "Download incomplete: only \(ByteFormat.string(actual)) received, expected \(ByteFormat.string(expected)); retry"
    }

    /// Register a local file the app already produced (like a stream recorded by the web sniffer) as a completed download:
    /// the file moves into the downloads folder (by the request's file name / folder, auto-numbered on name conflicts) and goes through the normal completion callback (notification, save to Photos, etc.).
    /// If moving fails, no task record is left and the error is thrown to the caller.
    @discardableResult
    public func importFinishedFile(_ file: URL, request: DownloadRequest) async throws -> DownloadItem {
        var item = DownloadItem(request: request)
        // Not queued: the scheduler won't download it
        item.status = .merging
        items.insert(item, at: 0)
        await finish(item.id, output: file)
        guard let i = index(item.id) else { throw CloudnError("Save failed") }
        if items[i].status == .completed { return items[i] }
        let message = items[i].errorMessage ?? "Save failed"
        items.remove(at: i)
        changed(force: true)
        throw CloudnError(message)
    }
}
