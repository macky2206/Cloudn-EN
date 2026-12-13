// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import Foundation

/// System background download session: when the app goes to the background, the remaining part of single-file tasks is split into small segments (≤32MB) handed to it to continue (not interrupted by locking or the system reclaiming the process).
/// Each finished segment is written back into the engine's data file by offset; a segment failing from network problems is retried twice in the background from its start,
/// and only if it still fails (or the server refuses) is the task returned to the foreground engine, resuming from the written-back position (written-back segments are kept).
///
/// Failed segments aren't resumed with resume data: our requests carry their own Range header, and how the system rewrites Range when resuming isn't documented;
/// getting the position wrong would silently corrupt the file; segments are already small, so re-downloading from a segment's start costs little.
final class BackgroundTransfers: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let identifier = "com.mengangs.Cloudn.background"

    private let engine: DownloadEngine
    private let staging: URL
    private var session: URLSession!
    private let lock = NSLock()
    /// Callback handed over when the system wakes the app to handle session events: may only be called after all segments are written back, or the app may be suspended mid-copy
    private var systemCompletion: (() -> Void)?
    private var eventsFinished = false
    private var pendingApplies = 0
    private var lastProgress: [Int: Date] = [:]
    /// Number of background retries per segment (by taskDescription)
    private var retries: [String: Int] = [:]
    static let maxRetries = 2

    init(engine: DownloadEngine, staging: URL) {
        self.engine = engine
        self.staging = staging
        super.init()
        let fm = FileManager.default
        // Segments a previous process moved to the staging folder but was killed before writing back: no task will reference them again, so clean up before the session is created
        if let leftovers = try? fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil), !leftovers.isEmpty {
            Log.info("Cleaning up background download staging files: \(leftovers.count)")
            for file in leftovers { try? fm.removeItem(at: file) }
        }
        try? fm.createDirectory(at: staging, withIntermediateDirectories: true)
        let config = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        // Same as HTTPClient: each drive puts cookies in request headers explicitly; don't let the system cookie jar mix in
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.httpMaximumConnectionsPerHost = 16
        // A background session's configuration can't change after creation: the proxy follows the setting at app launch
        NetworkProxy.apply(to: config)
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    func submit(_ jobs: [BackgroundChunkJob]) {
        for job in jobs {
            guard let url = URL(string: job.url) else { continue }
            var request = URLRequest(url: url)
            request.httpShouldHandleCookies = false
            for (k, v) in job.headers { request.setValue(v, forHTTPHeaderField: k) }
            if let range = job.rangeHeader { request.setValue(range, forHTTPHeaderField: "Range") }
            let task = session.downloadTask(with: request)
            task.taskDescription = job.taskDescription
            task.resume()
        }
    }

    /// Cancel all of a task's segments in the session (when pausing, deleting, switching direct links, or returning to the foreground on failure). Segments already downloaded and written back are unaffected
    func cancel(itemId: UUID) {
        cancel(itemIds: [itemId])
    }

    /// Batch cancel (when reclaiming several tasks on returning to the foreground)
    func cancel(itemIds: Set<UUID>) {
        guard !itemIds.isEmpty else { return }
        session.getAllTasks { [weak self] tasks in
            var cancelled: [String] = []
            for task in tasks {
                guard let id = BackgroundChunkJob.parse(taskDescription: task.taskDescription)?.itemId, itemIds.contains(id) else { continue }
                task.cancel()
                if let d = task.taskDescription { cancelled.append(d) }
            }
            guard let self else { return }
            self.lock.lock()
            for d in cancelled { self.retries[d] = nil }
            self.lock.unlock()
        }
    }

    /// Check at launch: tasks marked as background downloads whose segments no longer exist in the session are returned to the foreground
    func reconcile() {
        session.getAllTasks { [engine] tasks in
            let active = Set(tasks.compactMap { BackgroundChunkJob.parse(taskDescription: $0.taskDescription)?.itemId })
            Task { await engine.reconcileBackground(activeItemIds: active) }
        }
    }

    func setSystemCompletion(_ handler: @escaping () -> Void) {
        lock.lock()
        systemCompletion = handler
        lock.unlock()
        // Session events may have been processed before the callback was handed over (the session is created at app init), so do it once more here
        callSystemCompletionIfIdle()
    }

    // MARK: URLSessionDownloadDelegate

    /// Drop Authorization when redirected to another host (GitHub private assets 302 to a signed storage URL, which rejects a token)
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let newHost = request.url?.host?.lowercased(), newHost != task.originalRequest?.url?.host?.lowercased(),
              request.value(forHTTPHeaderField: "Authorization") != nil else {
            completionHandler(request)
            return
        }
        var copy = request
        copy.setValue(nil, forHTTPHeaderField: "Authorization")
        completionHandler(copy)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let job = BackgroundChunkJob.parse(taskDescription: downloadTask.taskDescription) else { return }
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        // 408 / 429 / 5xx: the server is temporarily overwhelmed, so re-download this segment in the background (only expired direct links like 403 / 404 go back to the foreground to re-fetch)
        if Self.isRetryable(status: status), retryLater(downloadTask, reason: "HTTP \(status)") { return }
        // The system deletes the temp file once the callback returns, so it must be moved synchronously here
        let file = staging.appendingPathComponent(UUID().uuidString)
        do {
            try FileManager.default.moveItem(at: location, to: file)
        } catch {
            fail(job.itemId)
            return
        }
        beginApply()
        lock.lock()
        retries[downloadTask.taskDescription ?? ""] = nil
        lock.unlock()
        Task { [engine] in
            let ok = await engine.applyBackgroundChunk(itemId: job.itemId, chunkIndex: job.chunkIndex, offset: job.offset, end: job.end,
                                                       status: status, file: file)
            if !ok { self.fail(job.itemId) }
            self.endApply()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let job = BackgroundChunkJob.parse(taskDescription: downloadTask.taskDescription) else { return }
        // Progress is only for display; report every half second
        let now = Date()
        lock.lock()
        let due = now.timeIntervalSince(lastProgress[downloadTask.taskIdentifier] ?? .distantPast) > 0.5
        if due { lastProgress[downloadTask.taskIdentifier] = now }
        lock.unlock()
        guard due else { return }
        Task { [engine] in
            await engine.backgroundProgress(itemId: job.itemId, chunkIndex: job.chunkIndex, offset: job.offset, written: totalBytesWritten)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        lastProgress[task.taskIdentifier] = nil
        lock.unlock()
        guard let error, let job = BackgroundChunkJob.parse(taskDescription: task.taskDescription) else { return }
        // Ones we cancelled ourselves (pause / delete / return to foreground) don't count as failures
        if (error as NSError).domain == NSURLErrorDomain && (error as NSError).code == NSURLErrorCancelled { return }
        // Network problem: re-download this segment from its own start in the background; other segments are unaffected
        if Self.isTransient(error), retryLater(task, reason: error.localizedDescription) { return }
        Log.error("Background segment failed: \(error.localizedDescription)")
        fail(job.itemId)
    }

    /// Re-download this segment in the background with the original request (same Range); returns false when over the limit, and the caller treats it as failed
    private func retryLater(_ task: URLSessionTask, reason: String) -> Bool {
        guard let request = task.originalRequest, let description = task.taskDescription else { return false }
        lock.lock()
        let attempt = (retries[description] ?? 0) + 1
        let retry = attempt <= Self.maxRetries
        retries[description] = retry ? attempt : nil
        lock.unlock()
        guard retry else { return false }
        Log.info("Background segment error (\(reason)), retry \(attempt)")
        let again = session.downloadTask(with: request)
        again.taskDescription = description
        // Wait a moment before starting so we don't hit the same problem immediately
        again.earliestBeginDate = Date().addingTimeInterval(Double(attempt) * 5)
        again.resume()
        return true
    }

    static func isRetryable(status: Int) -> Bool {
        status == 408 || status == 429 || (500...599).contains(status)
    }

    /// Network errors that will likely be fine if retried later
    static func isTransient(_ error: Error) -> Bool {
        guard let code = (error as? URLError)?.code else { return false }
        let transient: [URLError.Code] = [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost,
                                          .cannotFindHost, .dnsLookupFailed, .internationalRoamingOff, .dataNotAllowed,
                                          .callIsActive, .backgroundSessionWasDisconnected, .secureConnectionFailed]
        return transient.contains(code)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        lock.lock()
        eventsFinished = true
        lock.unlock()
        callSystemCompletionIfIdle()
    }

    // MARK: Internal

    /// If any segment fails, the whole task returns to the foreground to resume, and its other segments in the session are withdrawn
    private func fail(_ itemId: UUID) {
        cancel(itemId: itemId)
        beginApply()
        Task { [engine] in
            await engine.backgroundChunkFailed(itemId: itemId)
            self.endApply()
        }
    }

    private func beginApply() {
        lock.lock()
        pendingApplies += 1
        lock.unlock()
    }

    private func endApply() {
        lock.lock()
        pendingApplies -= 1
        lock.unlock()
        callSystemCompletionIfIdle()
    }

    private func callSystemCompletionIfIdle() {
        lock.lock()
        guard eventsFinished, pendingApplies == 0, let completion = systemCompletion else {
            lock.unlock()
            return
        }
        systemCompletion = nil
        eventsFinished = false
        lock.unlock()
        DispatchQueue.main.async { completion() }
    }
}
