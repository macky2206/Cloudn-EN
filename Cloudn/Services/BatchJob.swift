// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import Foundation
import Observation

/// Batch resolve and download: items of a collection / playlist, or several links pasted at once.
/// Resolves one by one (with a short gap to avoid triggering platform risk control), adding each to downloads with the default choice (highest quality), grouped into one download group.
/// Owned by AppModel: continues even after leaving the page
@MainActor
@Observable
final class BatchJob: Identifiable {
    enum State: Equatable {
        case waiting, parsing
        /// Number of files added to downloads
        case added(Int)
        case failed(String)
    }

    struct Item: Identifiable {
        let id = UUID()
        let title: String
        let url: String
        var state: State = .waiting
    }

    let id = UUID()
    let title: String
    private(set) var items: [Item]
    private(set) var running = false
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Incremented on every start / stop: after stopping, the old round may still be finishing (waiting on network requests); seeing the number change, it stops touching state,
    /// so "Stop" followed immediately by "Continue" never runs two rounds at once
    @ObservationIgnored private var runToken = 0
    @ObservationIgnored private let group: DownloadGroup

    init(title: String, entries: [(title: String, url: String)]) {
        self.title = title
        items = entries.map { Item(title: $0.title, url: $0.url) }
        group = DownloadGroup(title: title)
    }

    var doneCount: Int { items.filter { if case .added = $0.state { return true } else { return false } }.count }
    var failedCount: Int { items.filter { if case .failed = $0.state { return true } else { return false } }.count }
    var finished: Bool { !running && items.allSatisfy { $0.state != .waiting && $0.state != .parsing } }

    func start(app: AppModel) {
        guard !running else { return }
        running = true
        runToken += 1
        let token = runToken
        task = Task { [weak self] in
            await self?.run(app: app, token: token)
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        runToken += 1
        running = false
        for i in items.indices where items[i].state == .parsing { items[i].state = .waiting }
    }

    /// Requeue the failed ones and run again
    func retryFailed(app: AppModel) {
        for i in items.indices {
            if case .failed = items[i].state { items[i].state = .waiting }
        }
        start(app: app)
    }

    private func run(app: AppModel, token: Int) async {
        defer { if token == runToken { running = false } }
        let folder = FileNames.base(title, fallback: "Batch download")
        var first = true
        for i in items.indices where items[i].state == .waiting {
            if Task.isCancelled || token != runToken { return }
            if !first { try? await Task.sleep(nanoseconds: 800_000_000) }
            first = false
            if Task.isCancelled || token != runToken { return }
            items[i].state = .parsing
            let state = await parse(items[i].url, app: app, folder: folder)
            // Already stopped (or a new round started): cancel() resets this item to waiting, so don't write back
            guard token == runToken else { return }
            items[i].state = state
        }
    }

    private func parse(_ url: String, app: AppModel, folder: String) async -> State {
        guard let link = VideoLinkParser.parse(url) else { return .failed("Unrecognized link") }
        do {
            let result = try await app.videoService.parse(link)
            if Task.isCancelled { return .waiting }
            let medias = result.defaultDownloads
            guard !medias.isEmpty else {
                return .failed(result.entries.isEmpty ? "No downloadable media" : "This is also a collection; open it separately")
            }
            // Skip ones already in the download list (downloading / finished): repeated pastes and continuing after stop never enqueue duplicates
            let existing = Self.queuedKeys(app.downloads.items)
            for media in medias where !existing.contains(Self.key(url: media.url)) && !existing.contains(Self.key(page: result.url, file: media.fileName)) {
                app.downloads.enqueue(media: media, result: result, folder: folder, group: group)
            }
            return .added(medias.count)
        } catch is CancellationError {
            return .waiting
        } catch {
            if Task.isCancelled { return .waiting }
            return .failed(error.localizedDescription)
        }
    }

    /// Non-failed tasks in the download list: one key per direct link, and one per "post page + file name" (direct links carry signatures that change on re-resolve)
    private static func queuedKeys(_ items: [DownloadItem]) -> Set<String> {
        var keys = Set<String>()
        for item in items where item.status != .failed {
            keys.insert(key(url: item.request.url))
            if case .video(let page, let file, _) = item.request.refresh, !page.isEmpty { keys.insert(key(page: page, file: file)) }
        }
        return keys
    }

    private static func key(url: String) -> String { "u|" + url }
    private static func key(page: String, file: String) -> String { page.isEmpty ? "" : "p|\(page)|\(file)" }

    #if DEBUG
    /// Screenshot mode: set each item to the given state directly; running only makes the UI show it as in progress, without actually resolving
    func setDemoStates(_ states: [State], running: Bool) {
        for (i, state) in states.enumerated() where i < items.count { items[i].state = state }
        self.running = running
    }
    #endif
}

extension AppModel {
    /// Create and start a batch job
    @discardableResult
    func startBatch(title: String, entries: [(title: String, url: String)]) -> BatchJob {
        let job = BatchJob(title: title, entries: entries)
        batchJobs.append(job)
        job.start(app: self)
        show("Started batch resolving \(entries.count) items")
        return job
    }

    /// Subtitles: fetch, convert to SRT, and add to the download list as a completed download (the file sits next to the video in the Files app)
    func saveSubtitle(_ track: SubtitleTrack, title: String, source: String, page: String) async throws -> String {
        let r = try await HTTPClient.shared.send(.get(track.url, headers: track.headers.map { ($0.key, $0.value) }))
        guard r.isSuccess else { throw CloudnError("Subtitle download failed (HTTP \(r.status))") }
        guard let srt = SubtitleConverter.toSRT(r.body, format: track.format) else { throw CloudnError("Unrecognized subtitle format") }
        let name = FileNames.base(title, fallback: "subtitle") + "." + (track.language.isEmpty ? "sub" : track.language) + ".srt"
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".srt")
        try srt.write(to: temp, options: .atomic)
        do {
            let item = try await downloads.importLocalFile(temp, name: name, source: source, page: page)
            return item.outputPath.map { ($0 as NSString).lastPathComponent } ?? name
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
    }
}
