// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import Foundation
import Observation
import UIKit

/// Upload queue: one at a time (drives are all sensitive to concurrent uploads), continues after leaving the page; borrows some execution time when going to the background
@MainActor
@Observable
final class UploadStore {
    struct Item: Identifiable, Equatable {
        enum Status: Equatable { case waiting, running, done, failed(String), cancelled }

        let id = UUID()
        let file: URL
        let name: String
        let size: Int64
        let platform: SharePlatform
        let folderId: String
        /// Delete when done (temp files exported from Photos)
        let temporary: Bool
        /// Security-scoped (picked from Files): keep access during the upload
        let scoped: Bool
        var status: Status = .waiting
        var phase: UploadPhase = .hashing
        var fraction: Double = 0

        var isActive: Bool { status == .waiting || status == .running }
    }

    private(set) var items: [Item] = []
    /// Incremented as each finishes; the "My Drive" page refreshes based on it
    private(set) var finishedRevision = 0

    @ObservationIgnored private let resolvers: ShareResolvers
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var current: Task<Void, Error>?
    @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored var onMessage: ((String, Bool) -> Void)?
    /// File names finished in this batch: merged into one message when the whole queue finishes, instead of one per file
    @ObservationIgnored private var uploadedNames: [String] = []

    init(resolvers: ShareResolvers) { self.resolvers = resolvers }

    func items(in platform: SharePlatform, folder: String) -> [Item] {
        items.filter { $0.platform == platform && $0.folderId == folder && $0.status != .done }
    }

    var activeCount: Int { items.filter(\.isActive).count }

    /// Add to the queue; files over the platform's per-file limit get a message right away
    func enqueue(_ files: [(url: URL, temporary: Bool, scoped: Bool)], platform: SharePlatform, folderId: String) {
        guard let uploader = resolvers.uploader(for: platform) else {
            onMessage?("\(platform.displayName) doesn't support uploads yet", true)
            // Nobody will use the temp file exported from Photos, so delete it
            for f in files where f.temporary { try? FileManager.default.removeItem(at: f.url) }
            return
        }
        var added = 0
        for f in files {
            if f.scoped { _ = f.url.startAccessingSecurityScopedResource() }
            let size = FileChunks.size(of: f.url)
            if let limit = uploader.uploadSizeLimit, size > limit {
                onMessage?("\"\(f.url.lastPathComponent)\" exceeds the \(ByteFormat.string(limit)) per-file limit", true)
                release(f.url, temporary: f.temporary, scoped: f.scoped)
                continue
            }
            items.append(Item(file: f.url, name: f.url.lastPathComponent, size: size, platform: platform, folderId: folderId,
                              temporary: f.temporary, scoped: f.scoped))
            added += 1
        }
        if added > 0 { onMessage?(added > 1 ? "Added to upload queue · \(added) files" : "Upload started", false) }
        pump()
    }

    func cancel(_ id: UUID) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        // The one uploading is wrapped up by run() after cancellation; queued ones release their files here
        if items[i].status == .running { current?.cancel() } else if items[i].status == .waiting { release(items[i]) }
        items.remove(at: i)
    }

    func retry(_ id: UUID) {
        guard let i = items.firstIndex(where: { $0.id == id }), case .failed = items[i].status else { return }
        if items[i].scoped { _ = items[i].file.startAccessingSecurityScopedResource() }
        items[i].status = .waiting
        items[i].fraction = 0
        pump()
    }

    func dismiss(_ id: UUID) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        if items[i].isActive {
            cancel(id)
            return
        }
        let item = items.remove(at: i)
        // No retry after failure: delete temp files exported from Photos (scope was already released on failure, so don't release again)
        if case .failed = item.status { release(item.file, temporary: item.temporary, scoped: false) }
    }

    private func pump() {
        guard worker == nil else { return }
        worker = Task { [weak self] in
            while let self, let next = self.items.first(where: { $0.status == .waiting }) {
                await self.run(next.id)
            }
            self?.worker = nil
            self?.reportUploaded()
            self?.endBackgroundTask()
        }
    }

    private func run(_ id: UUID) async {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        // Even without an uploader, change the "waiting" state, or pump would keep picking the same item and spin in place
        guard let uploader = resolvers.uploader(for: items[i].platform) else {
            items[i].status = .failed("Uploads not supported yet")
            return
        }
        let item = items[i]
        items[i].status = .running
        beginBackgroundTask()
        let progress = UploadProgress { [weak self] phase, fraction in
            Task { @MainActor in self?.update(id, phase: phase, fraction: fraction) }
        }
        let task = Task { try await uploader.upload(item.file, name: item.name, to: item.folderId, progress: progress) }
        current = task
        do {
            try await task.value
            set(id, .done)
            finishedRevision += 1
            Log.info("Upload finished: \(item.name) → \(item.platform.displayName)")
            items.removeAll { $0.id == id }
            release(item)
            uploadedNames.append(item.name)
        } catch _ where !items.contains(where: { $0.id == id }) {
            // User cancelled (task already removed from the list): a cancelled upload request mostly throws URLError.cancelled rather than CancellationError,
            // so whatever is thrown, wrap up as cancelled: release the scope and delete the temp file
            release(item)
        } catch {
            // Still in the list but cancelled (system interruption): treat as failed, kept for retry
            let message = Self.isCancellation(error) ? "Upload interrupted; please retry"
                : ((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            Log.error("Upload failed: \(item.name): \(message)")
            set(id, .failed(message))
            // Failed ones stay for retry; release the scope first and request it again on retry
            if item.scoped { item.file.stopAccessingSecurityScopedResource() }
        }
        current = nil
    }

    /// Queue finished: merge this batch's finished uploads into one message (failures show in the list, no separate popup)
    private func reportUploaded() {
        guard let first = uploadedNames.first else { return }
        onMessage?(uploadedNames.count > 1 ? "Uploaded \(uploadedNames.count) files" : "\"\(first)\" uploaded", false)
        uploadedNames = []
    }

    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let e = error as? URLError, e.code == .cancelled { return true }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
    }

    private func update(_ id: UUID, phase: UploadPhase, fraction: Double) {
        guard let i = items.firstIndex(where: { $0.id == id }), items[i].status == .running else { return }
        // Reported on every chunk read and every piece sent: don't update for changes under 1%, so the whole list doesn't redraw at high frequency
        guard phase != items[i].phase || (fraction >= 1 && items[i].fraction < 1) || abs(fraction - items[i].fraction) >= 0.01 else { return }
        items[i].phase = phase
        items[i].fraction = fraction
    }

    private func set(_ id: UUID, _ status: Item.Status) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].status = status
    }

    private func release(_ item: Item) { release(item.file, temporary: item.temporary, scoped: item.scoped) }

    private func release(_ url: URL, temporary: Bool, scoped: Bool) {
        if scoped { url.stopAccessingSecurityScopedResource() }
        if temporary { try? FileManager.default.removeItem(at: url) }
    }

    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        // The expiration handler is called synchronously on the main thread, and the background task must end before it returns or the system kills the app;
        // going through a Task is asynchronous and too late
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "uploads") { [weak self] in
            MainActor.assumeIsolated { self?.endBackgroundTask() }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}
