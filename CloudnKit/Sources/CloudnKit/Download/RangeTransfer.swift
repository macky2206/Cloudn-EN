// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Shared download progress state (written by worker threads, read periodically by the engine)
final class TransferProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var _chunks: [DownloadChunk]
    private var _total: Int64
    private var _segmentsDone = 0
    private var _segmentsTotal = 0
    private var _hlsBytes: Int64 = 0
    private var _title: String?
    private var _peers = 0
    private var _knownPeers = 0
    private var _note: String?

    init(chunks: [DownloadChunk], total: Int64) {
        _chunks = chunks
        _total = total
    }

    var chunks: [DownloadChunk] { lock.lock(); defer { lock.unlock() }; return _chunks }
    var total: Int64 { lock.lock(); defer { lock.unlock() }; return _total }

    var received: Int64 {
        lock.lock(); defer { lock.unlock() }
        return _chunks.reduce(0) { $0 + $1.received } + _hlsBytes
    }

    /// BT: torrent name once metadata arrives (the task name updates with it)
    var title: String? { lock.lock(); defer { lock.unlock() }; return _title }
    func setTitle(_ t: String) { lock.lock(); _title = t; lock.unlock() }
    /// BT: connected / known peer counts
    var peers: (connected: Int, known: Int) { lock.lock(); defer { lock.unlock() }; return (_peers, _knownPeers) }
    func setPeers(_ connected: Int, known: Int) { lock.lock(); _peers = connected; _knownPeers = known; lock.unlock() }
    /// BT: peer-search diagnostics (shown in the UI)
    var note: String? { lock.lock(); defer { lock.unlock() }; return _note }
    func setNote(_ n: String) { lock.lock(); _note = n; lock.unlock() }

    var segments: (done: Int, total: Int) { lock.lock(); defer { lock.unlock() }; return (_segmentsDone, _segmentsTotal) }

    func reset(chunks: [DownloadChunk], total: Int64) {
        lock.lock(); _chunks = chunks; _total = total; _hlsBytes = 0; lock.unlock()
    }

    func add(_ index: Int, _ bytes: Int64) {
        lock.lock()
        _chunks[index].received += bytes
        // When the second half is split off, the write in progress may cross the new end: received bytes don't exceed the segment length, so it isn't counted twice with the new segment
        let c = _chunks[index]
        if c.end >= 0 { _chunks[index].received = min(c.received, c.end - c.start + 1) }
        lock.unlock()
    }

    /// Elastic segments: split the undownloaded part of segment index in half, appending the second half as a new segment, returning its index; nil if too little is left to split
    func split(_ index: Int, minPiece: Int64) -> Int? {
        lock.lock(); defer { lock.unlock() }
        let c = _chunks[index]
        guard c.end >= 0 else { return nil }
        let cur = c.start + c.received
        let remaining = c.end - cur + 1
        guard remaining >= minPiece * 2 else { return nil }
        let mid = cur + remaining / 2
        _chunks.append(DownloadChunk(start: mid, end: c.end, received: 0))
        _chunks[index].end = mid - 1
        return _chunks.count - 1
    }

    func setReceived(_ index: Int, _ value: Int64) {
        lock.lock(); if index < _chunks.count { _chunks[index].received = value }; lock.unlock()
    }

    /// When a stream of unknown length finishes, backfill the actual length as the total size
    func finishOpenEnded(_ index: Int) {
        lock.lock()
        if _chunks[index].end < 0 {
            _chunks[index].end = _chunks[index].start + _chunks[index].received - 1
            _total = _chunks[index].start + _chunks[index].received
        }
        lock.unlock()
    }

    func chunk(_ index: Int) -> DownloadChunk { lock.lock(); defer { lock.unlock() }; return _chunks[index] }

    /// bytes: bytes of segments already downloaded when resuming (counted toward downloaded size)
    func setSegments(done: Int, total: Int, bytes: Int64 = 0) {
        lock.lock(); _segmentsDone = done; _segmentsTotal = total; _hlsBytes = bytes; lock.unlock()
    }
    func segmentFinished(bytes: Int64) { lock.lock(); _segmentsDone += 1; _hlsBytes += bytes; lock.unlock() }
}

struct TransferError: Error, LocalizedError {
    let message: String
    /// Error caused by an HTTP status code (decides whether to retry); nil for other errors
    var status: Int?
    /// Retry-After given by the server (seconds)
    var retryAfter: TimeInterval?
    /// Errors retrying won't fix (like out of storage): the task fails directly
    var permanent = false
    init(_ m: String, permanent: Bool = false) {
        message = m
        self.permanent = permanent
    }
    /// HTTP status error: the message matches RangeTransfer.statusMessage (the app decides whether to re-fetch the link by prefixes like "HTTP 403")
    init(status: Int, retryAfter: TimeInterval? = nil) {
        message = RangeTransfer.statusMessage(status)
        self.status = status
        self.retryAfter = retryAfter
    }
    var errorDescription: String? { message }

    /// Worth trying again later (408 / 429 / 5xx)
    var isRetryableStatus: Bool { status.map(RetryPolicy.isRetryable) ?? false }
}

/// Segmented download of a single file: probe → plan segments → multiple connections write concurrently to different offsets of the same file → resume
struct RangeTransfer {
    let url: String
    let headers: [String: String]
    let destination: URL
    let progress: TransferProgress
    let connections: Int
    let retryCount: Int
    let streamer: StreamingSession
    /// Other direct links for the same file: segments rotate through the links by index; when one fails, retry with the next
    var mirrors: [DownloadSource] = []
    /// Before resuming an existing segment plan, probe the total length once (after switching links, the new link may no longer be the same file)
    var verifyExisting = false

    /// Main link first
    var sources: [DownloadSource] { [DownloadSource(url: url, headers: headers)] + mirrors }

    /// Which link segment index uses on attempt
    static func sourceIndex(chunk index: Int, attempt: Int, count: Int) -> Int {
        count <= 1 ? 0 : (index + attempt) % count
    }

    static let minChunkSize: Int64 = 2 * 1024 * 1024
    /// Each half split off by elastic segmentation is at least this large (too small and connection setup costs more than it saves)
    static let minStealPiece: Int64 = 1024 * 1024

    func run() async throws {
        let fm = FileManager.default
        if progress.chunks.isEmpty || !fm.fileExists(atPath: destination.path) {
            try await withRetry { try await self.plan() }
        } else if verifyExisting {
            try await verifyPlan()
        }
        // Only tasks planned as multiple Range segments can split segments and switch connections (a single stream may mean the server doesn't support Range)
        let splittable = progress.chunks.count > 1
        let scheduler = ChunkScheduler()
        let workers = max(1, connections)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<workers {
                scheduler.workerStarted()
                group.addTask {
                    defer { scheduler.workerFinished() }
                    // Idle connections take unstarted segments first; when none are left, split the segment with the most remaining in half and continue: no single slow connection grinding out the tail while the others sit idle
                    while let index = scheduler.claim(progress: self.progress, splittable: splittable, minPiece: Self.minStealPiece) {
                        defer { scheduler.release(index) }
                        try await self.runChunk(index, scheduler: scheduler)
                    }
                }
            }
            if splittable {
                group.addTask {
                    // Watchdog: sample each connection's speed every 2 seconds and reconnect clearly slow ones (written bytes are kept, resuming from where they stopped)
                    while scheduler.hasWorkers, !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        scheduler.sample(progress: self.progress, now: Date())
                    }
                }
            }
            try await group.waitForAll()
        }
        // With a known length, verify the total written, so a server cutting off early doesn't leave a broken file
        let total = progress.total
        if total > 0, progress.received < total { throw TransferError("Download incomplete; retry") }
    }

    /// Response to the segment probe (Range: bytes=0-0) → (total length, segments supported); nil means this response isn't trustworthy, ask again without Range.
    /// Only 206 + `Content-Range: bytes 0-0/total` counts (based on YunX's ChunkDownloader):
    /// a 206's Content-Length is this segment's (1 byte) length; some servers (GuangYa Drive) answer range requests with 200 / non-standard headers,
    /// and taking Content-Length as the total would treat the whole file as 1 byte. Web pages (text/html) are mostly hotlink protection / expiry pages, not trustworthy
    static func planTotal(status: Int, headers: [String: String]) -> (total: Int64, ranged: Bool)? {
        if (headers["content-type"] ?? "").lowercased().contains("text/html") { return nil }
        guard status == 206, let cr = headers["content-range"] else { return nil }
        let spec = cr.lowercased().replacingOccurrences(of: "bytes", with: "").trimmed
        let parts = spec.split(separator: "/", maxSplits: 1)
        guard parts.count == 2, String(parts[0]).trimmed == "0-0", let total = Int64(String(parts[1]).trimmed), total > 1 else { return nil }
        return (total, true)
    }

    /// A 206 must start exactly where this segment continues and belong to a file of the planned size:
    /// otherwise the bytes land at the wrong place (a CDN rounding the range) or come from a different file (a mirror / refreshed link), and the video breaks at that point
    static func rangeProblem(_ contentRange: String?, offset: Int64, total: Int64) -> String? {
        guard let contentRange else { return nil }
        let spec = contentRange.lowercased().replacingOccurrences(of: "bytes", with: "").trimmed
        let parts = spec.split(separator: "/", maxSplits: 1)
        guard let first = parts.first, let start = first.split(separator: "-").first.flatMap({ Int64(String($0).trimmed) }) else { return nil }
        if start != offset { return "The server sent the wrong part of the file" }
        if parts.count == 2, let size = Int64(String(parts[1]).trimmed), total > 0, size != total {
            return "The file at this link changed (different size)"
        }
        return nil
    }

    /// Probe without Range: only 200 + Content-Length counts (not a web page); otherwise the length is unknown and it downloads as a whole
    static func plainTotal(status: Int, headers: [String: String]) -> Int64 {
        if (headers["content-type"] ?? "").lowercased().contains("text/html") { return -1 }
        guard status == 200, let len = headers["content-length"].flatMap({ Int64($0.trimmed) }), len > 0 else { return -1 }
        return len
    }

    /// Only fetch response headers (disconnect once received)
    private func head(range: Bool) async throws -> (status: Int, headers: [String: String]) {
        var request = makeRequest()
        if range { request.setValue("bytes=0-0", forHTTPHeaderField: "Range") }
        var status = 0
        var respHeaders: [String: String] = [:]
        do {
            try await streamer.run(request, onResponse: { r in
                status = r.status
                respHeaders = r.headers
                return false
            }, onData: { _ in })
        } catch is StreamingSession.Rejected {
            // Cancelling right after getting the headers is expected
        }
        return (status, respHeaders)
    }

    /// Probe the total length and segment support (Range 0-0; ask once more without Range if untrustworthy)
    func probe() async throws -> (total: Int64, ranged: Bool) {
        let probe = try await head(range: true)
        Log.info("Download probe (Range 0-0): HTTP \(probe.status) Content-Range=\(probe.headers["content-range"] ?? "none") "
                 + "Content-Length=\(probe.headers["content-length"] ?? "none") Content-Type=\(probe.headers["content-type"] ?? "none")")
        guard (200..<300).contains(probe.status) else {
            throw TransferError(status: probe.status, retryAfter: RetryPolicy.parseRetryAfter(probe.headers["retry-after"]))
        }
        if let planned = Self.planTotal(status: probe.status, headers: probe.headers) { return planned }
        // The range response isn't trustworthy: ask for the total length again without Range (if unavailable, download as a whole with unknown length)
        let plain = try await head(range: false)
        let total = Self.plainTotal(status: plain.status, headers: plain.headers)
        Log.info("Download probe (no Range): HTTP \(plain.status) Content-Length=\(plain.headers["content-length"] ?? "none") → total \(total)")
        return (total, false)
    }

    /// Segment by the probe result: split by connection count when Range is supported and the file is big enough, otherwise a single stream
    static func makeChunks(total: Int64, ranged: Bool, connections: Int) -> [DownloadChunk] {
        guard ranged && total > minChunkSize * 2 else {
            // Segments not supported (or a non-standard range response): single stream, reading start to end without Range; the total is only used for progress and verification
            return [DownloadChunk(start: 0, end: -1, received: 0)]
        }
        let count = Int(min(Int64(max(1, connections)), max(1, total / minChunkSize)))
        let size = total / Int64(count)
        return (0..<count).map { i in
            let start = Int64(i) * size
            let end = i == count - 1 ? total - 1 : start + size - 1
            return DownloadChunk(start: start, end: end, received: 0)
        }
    }

    /// Probe and set up the segment plan: the data file is cleared and recreated, its length reserved, and the progress box switched to the new plan
    func plan() async throws {
        let (total, ranged) = try await probe()
        try startPlan(total: total, ranged: ranged)
    }

    private func startPlan(total: Int64, ranged: Bool) throws {
        // Check there's enough space before writing (the length-reserved file is sparse; it doesn't mean the space is taken)
        if total > 0 { try DiskSpace.ensure(needed: total, at: destination.deletingLastPathComponent()) }
        _ = FileManager.default.createFile(atPath: destination.path, contents: nil)
        let chunks = Self.makeChunks(total: total, ranged: ranged, connections: connections)
        if total > 0 {
            let handle = try FileHandle(forWritingTo: destination)
            try handle.truncate(atOffset: UInt64(total))
            try handle.close()
        }
        progress.reset(chunks: chunks, total: total)
    }

    /// Whether a partly downloaded plan can still be used: if both old and new totals are known and differ (after switching links it's no longer the same file), it must be redownloaded
    static func planStillValid(knownTotal: Int64, probedTotal: Int64) -> Bool {
        knownTotal <= 0 || probedTotal <= 0 || knownTotal == probedTotal
    }

    /// Check before resuming after switching links: if the new link's total length differs from the existing plan, drop downloaded segments and plan from scratch for the new link
    private func verifyPlan() async throws {
        let known = progress.total
        let probed: (total: Int64, ranged: Bool)
        do {
            probed = try await withRetry { try await self.probe() }
        } catch let e as TransferError where e.status != nil {
            throw e
        } catch {
            if Task.isCancelled { throw CancellationError() }
            // The probe itself failed (network glitch): keep the downloaded part and let the later segment requests deal with it
            Log.info("Size check after switching links failed; keeping the downloaded part: \(error.localizedDescription)")
            return
        }
        guard !Self.planStillValid(knownTotal: known, probedTotal: probed.total) else { return }
        Log.info("The new direct link's file size (\(probed.total)) doesn't match the downloaded part (\(known)); redownloading")
        try startPlan(total: probed.total, ranged: probed.ranged)
    }

    /// Retries for probe requests: network errors and 408 / 429 / 5xx retry with backoff, other errors are thrown directly
    private func withRetry<T>(_ body: () async throws -> T) async throws -> T {
        var attempt = 0
        while true {
            do {
                return try await body()
            } catch let e as TransferError where e.permanent || (e.status != nil && !e.isRetryableStatus) {
                throw e
            } catch {
                if Task.isCancelled { throw CancellationError() }
                attempt += 1
                if attempt > retryCount { throw error }
                try await RetryPolicy.sleep(attempt: attempt, retryAfter: (error as? TransferError)?.retryAfter)
            }
        }
    }

    private func runChunk(_ index: Int, scheduler: ChunkScheduler? = nil) async throws {
        // attempt only counts consecutive failures without progress: receiving data resets it, so occasional drops in a long download don't use up the retries
        var attempt = 0
        // Number of link switches after rejection (4xx), used to rotate through multiple sources
        var rotation = 0
        while true {
            let before = progress.chunk(index).received
            do {
                try await fetchChunk(index, source: Self.sourceIndex(chunk: index, attempt: rotation, count: sources.count), scheduler: scheduler)
                return
            } catch is ChunkScheduler.Preempted {
                // A slow connection was replaced: written data is kept, reconnect from where it stopped immediately, not counted as failure, no backoff
                scheduler?.restarted(index, received: progress.chunk(index).received)
            } catch let e as TransferError where e.status.map({ (400..<500).contains($0) && !RetryPolicy.isRetryable(status: $0) }) ?? false {
                // With multiple sources, when a link is rejected switch to the next; give up only after every one was rejected (a single link throws directly and the app re-fetches it)
                rotation += 1
                if sources.count <= 1 || rotation >= sources.count { throw e }
            } catch let e as TransferError where e.permanent {
                throw e
            } catch {
                if Task.isCancelled { throw CancellationError() }
                // Disk write failure (storage full): retrying won't help
                if DiskSpace.isOutOfSpace(error) { throw TransferError(DiskSpace.writeFailedMessage, permanent: true) }
                if progress.chunk(index).received > before { attempt = 0 }
                attempt += 1
                if attempt > retryCount { throw error }
                // With multiple sources, switch links too (server errors are usually just that one machine)
                if sources.count > 1 { rotation += 1 }
                try await RetryPolicy.sleep(attempt: attempt, retryAfter: (error as? TransferError)?.retryAfter)
            }
        }
    }

    /// Upper limit per request: YouTube (googlevideo.com) throttles requests pulling more than about 10MB at once, so request in 10MB pieces
    static func requestCap(for url: String) -> Int64? {
        guard let host = URL(string: url)?.host?.lowercased(), host.hasSuffix("googlevideo.com") else { return nil }
        return 10 * 1024 * 1024
    }

    private func fetchChunk(_ index: Int, source: Int = 0, scheduler: ChunkScheduler? = nil) async throws {
        let picked = sources[min(max(0, source), sources.count - 1)].url
        guard let cap = Self.requestCap(for: picked), progress.chunk(index).end >= 0 else {
            return try await fetchPart(index, source: source, scheduler: scheduler, cap: nil)
        }
        while !progress.chunk(index).isDone {
            let before = progress.chunk(index).received
            try await fetchPart(index, source: source, scheduler: scheduler, cap: cap)
            if progress.chunk(index).received == before { throw TransferError("Connection closed early") }
        }
    }

    /// Download a segment (when cap is set, take at most cap bytes from the current position; fetchChunk loops until done)
    private func fetchPart(_ index: Int, source: Int, scheduler: ChunkScheduler?, cap: Int64?) async throws {
        let chunk = progress.chunk(index)
        if chunk.isDone { return }
        let single = progress.chunks.count == 1
        var offset = chunk.start + chunk.received
        var request = makeRequest(source: source)
        let partEnd: Int64 = cap.map { min(chunk.end, offset + $0 - 1) } ?? chunk.end
        if offset > 0 || chunk.end >= 0 {
            request.setValue("bytes=\(offset)-\(partEnd >= 0 ? String(partEnd) : "")", forHTTPHeaderField: "Range")
        }
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        var failure: Error?
        do {
            try await streamer.run(request, onResponse: { r in
                if r.status == 200 && offset > 0 {
                    // The server ignored Range: a single stream can restart from the beginning, multiple segments can't continue
                    guard single else {
                        failure = TransferError("The server doesn't support resuming")
                        return false
                    }
                    offset = 0
                    self.progress.setReceived(index, 0)
                    try? handle.seek(toOffset: 0)
                    return true
                }
                guard r.status == 200 || r.status == 206 else {
                    failure = TransferError(status: r.status, retryAfter: RetryPolicy.parseRetryAfter(r.headers["retry-after"]))
                    return false
                }
                if r.status == 206, let problem = Self.rangeProblem(r.headers["content-range"], offset: offset, total: self.progress.total) {
                    failure = TransferError(problem)
                    return false
                }
                return true
            }, onData: { data in
                if let scheduler, scheduler.shouldStop(index) { throw ChunkScheduler.Preempted() }
                var payload = data
                // Re-read the end each time: the second half may be split off by an idle connection mid-download
                let end = chunk.end >= 0 ? self.progress.chunk(index).end : -1
                if end >= 0 {
                    // Don't write past the segment boundary (some CDNs send extra, or the second half was already split off)
                    let remaining = end - offset + 1
                    if remaining <= 0 { throw ChunkScheduler.Reached() }
                    if Int64(payload.count) > remaining { payload = payload.prefix(Int(remaining)) }
                }
                try handle.write(contentsOf: payload)
                offset += Int64(payload.count)
                self.progress.add(index, Int64(payload.count))
                // Disconnect once the (possibly shortened) end is reached, instead of receiving the data after it for nothing
                if end >= 0 && offset > end { throw ChunkScheduler.Reached() }
            })
        } catch is ChunkScheduler.Reached {
            // Disconnecting on reaching the end is a normal finish
        } catch {
            throw failure ?? error
        }
        if let failure { throw failure }
        if chunk.end < 0 {
            // The probe without Range gave a total: not receiving enough means the stream ended early (the total mustn't be changed to the received length and treated as done); retries resume from where it stopped
            if Self.endedEarly(received: progress.chunk(index).received, total: progress.total) { throw TransferError("Connection closed early") }
            progress.finishOpenEnded(index)
        } else if cap != nil {
            // Range request: only counts as disconnected if this piece wasn't finished (and the segment wasn't shortened to already done)
            let current = progress.chunk(index)
            if !current.isDone && current.start + current.received <= min(partEnd, current.end) {
                throw TransferError("Connection closed early")
            }
        } else if !progress.chunk(index).isDone {
            throw TransferError("Connection closed early")
        }
    }

    /// Whether a single stream (segment of unknown length) ended early: the probe got a total and not enough was received
    static func endedEarly(received: Int64, total: Int64) -> Bool {
        total > 0 && received < total
    }

    /// source is the link index (0 is the main link; probing the total always uses the main link)
    private func makeRequest(source: Int = 0) -> URLRequest {
        let all = sources
        let picked = all[min(max(0, source), all.count - 1)]
        // When the link can't be parsed, use an address that's sure to fail, so this request fails normally instead of crashing
        var request = URLRequest(url: URL(string: picked.url) ?? URL(string: url) ?? URL(fileURLWithPath: "/dev/null/invalid"))
        request.httpShouldHandleCookies = false
        for (k, v) in picked.headers { request.setValue(v, forHTTPHeaderField: k) }
        return request
    }

    static func statusMessage(_ status: Int) -> String {
        switch status {
        case 403: return "HTTP 403: the direct link expired or was refused; resolve again and download"
        case 404, 410: return "HTTP \(status): the file doesn't exist or the direct link expired"
        case 412: return "HTTP 412: direct link verification failed; resolve again and download"
        case 416: return "HTTP 416: invalid request range"
        case 429: return "HTTP 429: too many requests; the server is rate limiting"
        case 0: return "Network connection failed"
        default: return "HTTP \(status)"
        }
    }
}

/// Elastic segment scheduling and slow connection preemption (based on YunX's task pool + elastic zones and slow connection preemption)
final class ChunkScheduler: @unchecked Sendable {
    /// A slow connection was replaced
    struct Preempted: Error {}
    /// The segment reached its end; disconnect deliberately
    struct Reached: Error {}

    private struct Active {
        var startedAt: Date
        var lastBytes: Int64
        var lastAt: Date
        var speed: Double = -1
        var stop = false
    }

    /// Absolute floor: only below 12KB/s can a connection count as slow (normal connections run tens to hundreds of KB/s or more)
    static let minBytesPerSecond: Double = 12 * 1024
    /// At most 3 connection switches per segment (prevents repeated reconnects when the whole site is slow)
    static let maxPreempts = 3

    private let lock = NSLock()
    private var claimed = Set<Int>()
    private var active: [Int: Active] = [:]
    private var preempts: [Int: Int] = [:]
    private var lastPreemptAt: [Int: Date] = [:]
    private var workers = 0
    private var peakWorkers = 0

    func workerStarted() { lock.lock(); workers += 1; peakWorkers = max(peakWorkers, workers); lock.unlock() }
    func workerFinished() { lock.lock(); workers -= 1; lock.unlock() }
    var hasWorkers: Bool { lock.lock(); defer { lock.unlock() }; return workers > 0 }

    /// Take a segment: unstarted ones first; if all are being downloaded, split the one with the most remaining in half
    func claim(progress: TransferProgress, splittable: Bool, minPiece: Int64, now: Date = Date()) -> Int? {
        lock.lock(); defer { lock.unlock() }
        let chunks = progress.chunks
        if let i = chunks.indices.first(where: { !claimed.contains($0) && !chunks[$0].isDone }) {
            begin(i, received: chunks[i].received, now: now)
            return i
        }
        guard splittable else { return nil }
        let candidates = claimed.sorted { remaining(chunks[$0]) > remaining(chunks[$1]) }
        for i in candidates {
            if let new = progress.split(i, minPiece: minPiece) {
                begin(new, received: 0, now: now)
                return new
            }
        }
        return nil
    }

    func release(_ index: Int) {
        lock.lock(); claimed.remove(index); active[index] = nil; lock.unlock()
    }

    func shouldStop(_ index: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }; return active[index]?.stop ?? false
    }

    func restarted(_ index: Int, received: Int64, now: Date = Date()) {
        lock.lock(); begin(index, received: received, now: now); lock.unlock()
    }

    /// Sample each connection's speed; those slower than both "half this task's average per-connection speed" and the absolute floor are marked for switching.
    /// Normally it must have run a full 15 seconds with ≥128KB left; when connections exit with no work left (the real tail end), this relaxes to 3 seconds and ≥16KB
    func sample(progress: TransferProgress, now: Date) {
        lock.lock(); defer { lock.unlock() }
        let chunks = progress.chunks
        for (i, a) in active where i < chunks.count {
            let received = chunks[i].received
            let dt = now.timeIntervalSince(a.lastAt)
            guard dt > 0.5 else { continue }
            active[i]?.speed = Double(max(0, received - a.lastBytes)) / dt
            active[i]?.lastBytes = received
            active[i]?.lastAt = now
        }
        let known = active.values.filter { $0.speed >= 0 }.map(\.speed)
        guard !known.isEmpty else { return }
        let average = known.reduce(0, +) / Double(known.count)
        let threshold = max(Self.minBytesPerSecond, average / 2)
        let pendingUnclaimed = chunks.indices.contains { !claimed.contains($0) && !chunks[$0].isDone }
        let endgame = !pendingUnclaimed && workers < peakWorkers
        var marked = 0
        for (i, a) in active.sorted(by: { $0.value.speed < $1.value.speed }) where marked < 2 && i < chunks.count {
            guard a.speed >= 0, a.speed < threshold, !a.stop, (preempts[i] ?? 0) < Self.maxPreempts,
                  now.timeIntervalSince(lastPreemptAt[i] ?? .distantPast) > 10 else { continue }
            let age = now.timeIntervalSince(a.startedAt)
            let left = remaining(chunks[i])
            guard endgame ? (age >= 3 && left >= 16 * 1024) : (age >= 15 && left >= 128 * 1024) else { continue }
            active[i]?.stop = true
            preempts[i, default: 0] += 1
            lastPreemptAt[i] = now
            marked += 1
            Log.info("Replaced slow connection: segment \(i) \(Int(a.speed / 1024))KB/s (threshold \(Int(threshold / 1024))KB/s), \(left / 1024)KB left")
        }
    }

    private func begin(_ index: Int, received: Int64, now: Date) {
        claimed.insert(index)
        active[index] = Active(startedAt: now, lastBytes: received, lastAt: now)
    }

    private func remaining(_ c: DownloadChunk) -> Int64 {
        c.end < 0 ? 0 : max(0, c.end - (c.start + c.received) + 1)
    }
}
