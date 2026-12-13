import XCTest
@testable import CloudnKit

/// Part downloaded in the foreground → handed to the "background session" (simulated here with HTTPClient) → segments written back → file identical byte for byte.
/// Needs the local test server (same as DownloadEngineTests).
final class BackgroundHandoffTests: XCTestCase {
    var server: String!
    var base: URL!

    override func setUpWithError() throws {
        guard let s = ProcessInfo.processInfo.environment["CLOUDN_TEST_SERVER"] else {
            throw XCTSkip("CLOUDN_TEST_SERVER not set")
        }
        server = s
        base = FileManager.default.temporaryDirectory.appendingPathComponent("cloudn-bg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    func makeEngine(connections: Int) -> DownloadEngine {
        DownloadEngine(baseDirectory: base.appendingPathComponent("state"), downloadsDirectory: base.appendingPathComponent("dl")) {
            DownloadSettings(maxConcurrentTasks: 3, connectionsPerTask: connections, retryCount: 2)
        }
    }

    func expected(_ size: Int) -> Data {
        Data((0..<size).map { UInt8(($0 * 7 + 3) % 251) })
    }

    func wait(_ engine: DownloadEngine, _ id: UUID, for status: DownloadStatus, timeout: TimeInterval = 30) async throws -> DownloadItem {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let item = await engine.snapshot().first(where: { $0.id == id }) {
                if item.status == status { return item }
                if item.status == .failed && status != .failed { XCTFail("download failed: \(item.errorMessage ?? "")"); return item }
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTFail("timed out waiting for \(status)")
        throw CancellationError()
    }

    /// Wait until the segment plan exists and the foreground has written some data
    func waitStarted(_ engine: DownloadEngine, _ id: UUID) async throws {
        for _ in 0..<100 {
            if let item = await engine.snapshot().first(where: { $0.id == id }), !item.chunks.isEmpty, item.receivedBytes > 0 { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTFail("the foreground download didn't start")
    }

    /// Simulate the system background session downloading one segment, returning (status code, temp file)
    func simulate(_ job: BackgroundChunkJob) async throws -> (Int, URL) {
        var headers = job.headers.map { ($0.key, $0.value) }
        if let range = job.rangeHeader { headers.append(("Range", range)) }
        let r = try await HTTPClient.shared.send(.get(job.url, headers: headers))
        let file = base.appendingPathComponent("bg-\(UUID().uuidString)")
        try r.body.write(to: file)
        return (r.status, file)
    }

    func testHandOffAndApply() async throws {
        let engine = makeEngine(connections: 4)
        let size = 8 * 1024 * 1024 + 77
        let id = await engine.enqueue(DownloadRequest(url: "\(server!)/file/\(size)?slow=1", fileName: "bg.bin"))
        try await waitStarted(engine, id)

        let jobs = await engine.handOffToBackground()
        XCTAssertFalse(jobs.isEmpty)
        XCTAssertTrue(jobs.allSatisfy { $0.itemId == id && $0.end >= 0 })
        let handed = await engine.snapshot().first { $0.id == id }!
        XCTAssertTrue(handed.backgrounded)
        XCTAssertEqual(handed.status, .running)
        // Calling again after handing off doesn't hand off twice
        let again = await engine.handOffToBackground()
        XCTAssertTrue(again.isEmpty)

        for job in jobs {
            XCTAssertEqual(BackgroundChunkJob.parse(taskDescription: job.taskDescription)?.chunkIndex, job.chunkIndex)
            let (status, file) = try await simulate(job)
            await engine.backgroundProgress(itemId: id, chunkIndex: job.chunkIndex, offset: job.offset, written: 1024)
            let ok = await engine.applyBackgroundChunk(itemId: id, chunkIndex: job.chunkIndex, offset: job.offset, status: status, file: file)
            XCTAssertTrue(ok)
        }
        let item = try await wait(engine, id, for: .completed)
        XCTAssertFalse(item.backgrounded)
        XCTAssertEqual(try Data(contentsOf: engine.fileURL(for: item)!), expected(size))
    }

    func testFailedChunkFallsBackToForeground() async throws {
        let engine = makeEngine(connections: 4)
        let size = 8 * 1024 * 1024
        let id = await engine.enqueue(DownloadRequest(url: "\(server!)/file/\(size)?slow=1", fileName: "fb.bin"))
        try await waitStarted(engine, id)
        let jobs = await engine.handOffToBackground()
        XCTAssertGreaterThan(jobs.count, 1)

        // The first segment completes in the background, the second returns a wrong status code (judged unusable)
        let (status, file) = try await simulate(jobs[0])
        let applied = await engine.applyBackgroundChunk(itemId: id, chunkIndex: jobs[0].chunkIndex, offset: jobs[0].offset, status: status, file: file)
        XCTAssertTrue(applied)
        let bad = base.appendingPathComponent("bad")
        try Data("x".utf8).write(to: bad)
        let rejected = await engine.applyBackgroundChunk(itemId: id, chunkIndex: jobs[1].chunkIndex, offset: jobs[1].offset, status: 403, file: bad)
        XCTAssertFalse(rejected)
        await engine.backgroundChunkFailed(itemId: id)

        // Back in the foreground, resume from the position already on disk; the result is still identical byte for byte
        let item = try await wait(engine, id, for: .completed, timeout: 60)
        XCTAssertEqual(try Data(contentsOf: engine.fileURL(for: item)!), expected(size))
    }

    func testRelaunchKeepsBackgroundedAndReconciles() async throws {
        var engine: DownloadEngine? = makeEngine(connections: 4)
        let size = 6 * 1024 * 1024
        let id = await engine!.enqueue(DownloadRequest(url: "\(server!)/file/\(size)?slow=1", fileName: "re.bin"))
        try await waitStarted(engine!, id)
        _ = await engine!.handOffToBackground()
        engine = nil

        // Relaunched after the system reclaimed the process: background tasks keep running and aren't changed to paused
        let engine2 = makeEngine(connections: 4)
        let restored = await engine2.snapshot().first { $0.id == id }!
        XCTAssertEqual(restored.status, .running)
        XCTAssertTrue(restored.backgrounded)
        let ids = await engine2.backgroundedItemIds()
        XCTAssertEqual(ids, [id])

        // The session no longer has the matching task (e.g. the user force-quit): fall back to the foreground and continue
        await engine2.reconcileBackground(activeItemIds: [])
        let item = try await wait(engine2, id, for: .completed, timeout: 60)
        XCTAssertEqual(try Data(contentsOf: engine2.fileURL(for: item)!), expected(size))
    }

    /// Each segment is cut into small pieces for the background: finished pieces are written back one by one, and pieces already written are kept when one fails and falls back to the foreground
    func testSplitHandOffKeepsFinishedPieces() async throws {
        let engine = makeEngine(connections: 1)
        await engine.setHandOffPieceSize(1024 * 1024)
        let size = 6 * 1024 * 1024 + 5
        let id = await engine.enqueue(DownloadRequest(url: "\(server!)/file/\(size)?slow=1", fileName: "split.bin"))
        try await waitStarted(engine, id)
        let jobs = await engine.handOffToBackground()
        XCTAssertGreaterThanOrEqual(jobs.count, 5)
        XCTAssertTrue(jobs.allSatisfy { $0.end - $0.offset + 1 <= 1024 * 1024 })
        // The pieces cover the rest seamlessly
        let handed = await engine.snapshot().first { $0.id == id }!
        XCTAssertEqual(jobs.map { $0.end - $0.offset + 1 }.reduce(0, +), Int64(size) - handed.receivedBytes)

        for job in jobs.prefix(2) {
            let (status, file) = try await simulate(job)
            let ok = await engine.applyBackgroundChunk(itemId: id, chunkIndex: job.chunkIndex, offset: job.offset, end: job.end,
                                                       status: status, file: file)
            XCTAssertTrue(ok)
        }
        // The third piece fails: fall back to the foreground, the first two are kept
        await engine.backgroundChunkFailed(itemId: id)
        let fallen = await engine.snapshot().first { $0.id == id }!
        XCTAssertFalse(fallen.backgrounded)
        for job in jobs.prefix(2) { XCTAssertTrue(fallen.chunks[job.chunkIndex].isDone) }
        let item = try await wait(engine, id, for: .completed, timeout: 60)
        XCTAssertEqual(try Data(contentsOf: engine.fileURL(for: item)!), expected(size))
    }

    /// Results handed off in an old round that don't match the current plan are discarded (not a failure, and undownloaded parts aren't marked complete)
    func testStaleBackgroundResultIgnored() async throws {
        let engine = makeEngine(connections: 1)
        await engine.setHandOffPieceSize(1024 * 1024)
        let id = await engine.enqueue(DownloadRequest(url: "\(server!)/file/\(4 * 1024 * 1024)?slow=1", fileName: "stale.bin"))
        try await waitStarted(engine, id)
        let jobs = await engine.handOffToBackground()
        let job = try XCTUnwrap(jobs.last)
        let before = await engine.snapshot().first { $0.id == id }!
        // The start is past the position on disk (a gap wasn't downloaded)
        let bad = base.appendingPathComponent("stale")
        try Data(count: 10).write(to: bad)
        let ok = await engine.applyBackgroundChunk(itemId: id, chunkIndex: job.chunkIndex, offset: job.offset + 5, end: job.end, status: 206, file: bad)
        XCTAssertTrue(ok)
        let after = await engine.snapshot().first { $0.id == id }!
        XCTAssertEqual(after.chunks, before.chunks)
        await engine.pause(id)
    }

    /// Back in the foreground: background downloads are taken back to continue in the foreground (pieces already written are kept), result identical byte for byte
    func testEnterForegroundReclaims() async throws {
        let engine = makeEngine(connections: 2)
        await engine.setHandOffPieceSize(1024 * 1024)
        let size = 5 * 1024 * 1024
        let id = await engine.enqueue(DownloadRequest(url: "\(server!)/file/\(size)?slow=1", fileName: "fg.bin"))
        try await waitStarted(engine, id)
        let jobs = await engine.enterBackground()
        XCTAssertFalse(jobs.isEmpty)
        let (status, file) = try await simulate(jobs[0])
        _ = await engine.applyBackgroundChunk(itemId: id, chunkIndex: jobs[0].chunkIndex, offset: jobs[0].offset, end: jobs[0].end,
                                              status: status, file: file)
        let reclaimed = await engine.enterForeground()
        XCTAssertEqual(reclaimed, [id])
        let back = await engine.snapshot().first { $0.id == id }!
        XCTAssertFalse(back.backgrounded)
        XCTAssertTrue(back.chunks[jobs[0].chunkIndex].isDone)
        let item = try await wait(engine, id, for: .completed, timeout: 60)
        XCTAssertEqual(try Data(contentsOf: engine.fileURL(for: item)!), expected(size))
    }

    /// Single-file tasks queued while in the background don't start foreground downloads: after probing the size they're handed in pieces to the background session; m3u8 etc. stay queued until back in the foreground
    func testQueuedItemsHandedOffWhileInBackground() async throws {
        let engine = makeEngine(connections: 2)
        await engine.setHandOffPieceSize(1024 * 1024)
        let collected = JobBox()
        await engine.setBackgroundSubmitter { collected.add($0) }
        _ = await engine.enterBackground()
        let size = 9 * 1024 * 1024 + 9
        let id = await engine.enqueue(DownloadRequest(url: "\(server!)/file/\(size)", fileName: "queued.bin"))
        let hls = await engine.enqueue(DownloadRequest(url: "\(server!)/hls/master.m3u8", fileName: "v.mp4", kind: .hls))
        var jobs: [BackgroundChunkJob] = []
        for _ in 0..<100 {
            jobs = collected.jobs
            if !jobs.isEmpty { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertGreaterThanOrEqual(jobs.count, 4)
        XCTAssertTrue(jobs.allSatisfy { $0.itemId == id })
        let handed = await engine.snapshot().first { $0.id == id }!
        XCTAssertEqual(handed.status, .running)
        XCTAssertTrue(handed.backgrounded)
        XCTAssertEqual(handed.totalBytes, Int64(size))
        let waiting = await engine.snapshot().first { $0.id == hls }!
        XCTAssertEqual(waiting.status, .queued)

        for job in jobs {
            let (status, file) = try await simulate(job)
            let ok = await engine.applyBackgroundChunk(itemId: id, chunkIndex: job.chunkIndex, offset: job.offset, end: job.end,
                                                       status: status, file: file)
            XCTAssertTrue(ok)
        }
        let item = try await wait(engine, id, for: .completed)
        XCTAssertEqual(try Data(contentsOf: engine.fileURL(for: item)!), expected(size))
        // m3u8 only starts after returning to the foreground
        await engine.enterForeground()
        _ = try await wait(engine, hls, for: .completed)
    }

    /// No foreground download when launched by the system in the background
    func testLaunchedInBackgroundDoesNotStartForeground() async throws {
        let engine = DownloadEngine(baseDirectory: base.appendingPathComponent("state"), downloadsDirectory: base.appendingPathComponent("dl"),
                                    launchedInBackground: true) {
            DownloadSettings(maxConcurrentTasks: 3, connectionsPerTask: 2, retryCount: 2)
        }
        let id = await engine.enqueue(DownloadRequest(url: "\(server!)/hls/master.m3u8", fileName: "v.mp4", kind: .hls))
        try await Task.sleep(nanoseconds: 800_000_000)
        let item = await engine.snapshot().first { $0.id == id }!
        XCTAssertEqual(item.status, .queued)
        await engine.enterForeground()
        _ = try await wait(engine, id, for: .completed)
    }

    /// After a link refresh the new direct link's size doesn't match what was downloaded: discard it and download the new file again
    func testReplaceLinkWithDifferentSizeRestarts() async throws {
        let engine = makeEngine(connections: 2)
        let id = await engine.enqueue(DownloadRequest(url: "\(server!)/file/\(6 * 1024 * 1024)?slow=1", fileName: "swap.bin"))
        try await waitStarted(engine, id)
        await engine.pause(id)
        let size = 5 * 1024 * 1024 + 3
        await engine.replaceLink(id, url: "\(server!)/file/\(size)", headers: [:])
        let item = try await wait(engine, id, for: .completed)
        XCTAssertEqual(item.totalBytes, Int64(size))
        XCTAssertEqual(try Data(contentsOf: engine.fileURL(for: item)!), expected(size))
    }

    /// After a link refresh the size matches: downloaded segments are kept and continued
    func testReplaceLinkWithSameSizeContinues() async throws {
        let engine = makeEngine(connections: 2)
        let size = 6 * 1024 * 1024
        let id = await engine.enqueue(DownloadRequest(url: "\(server!)/file/\(size)?slow=1", fileName: "same.bin"))
        try await waitStarted(engine, id)
        await engine.pause(id)
        let paused = await engine.snapshot().first { $0.id == id }!
        await engine.replaceLink(id, url: "\(server!)/file/\(size)?slow=1&new=1", headers: [:])
        let item = try await wait(engine, id, for: .completed)
        XCTAssertEqual(try Data(contentsOf: engine.fileURL(for: item)!), expected(size))
        XCTAssertGreaterThan(paused.receivedBytes, 0)
    }

    func testPauseLeavesBackground() async throws {
        let engine = makeEngine(connections: 2)
        let id = await engine.enqueue(DownloadRequest(url: "\(server!)/file/\(6 * 1024 * 1024)?slow=1", fileName: "p.bin"))
        try await waitStarted(engine, id)
        let jobs = await engine.handOffToBackground()
        await engine.pause(id)
        let paused = await engine.snapshot().first { $0.id == id }!
        XCTAssertEqual(paused.status, .paused)
        XCTAssertFalse(paused.backgrounded)
        // Pieces finished before pausing but delivered after pausing are still written back (a paused task has no connection writing), so resuming doesn't redownload
        let (status, file) = try await simulate(jobs[0])
        let ok = await engine.applyBackgroundChunk(itemId: id, chunkIndex: jobs[0].chunkIndex, offset: jobs[0].offset, end: jobs[0].end,
                                                   status: status, file: file)
        XCTAssertTrue(ok)
        let after = await engine.snapshot().first { $0.id == id }!
        XCTAssertEqual(after.status, .paused)
        XCTAssertFalse(paused.chunks[jobs[0].chunkIndex].isDone)
        XCTAssertTrue(after.chunks[jobs[0].chunkIndex].isDone)
        // After resuming, the result is identical byte for byte
        await engine.resume(id)
        let item = try await wait(engine, id, for: .completed, timeout: 60)
        XCTAssertEqual(try Data(contentsOf: engine.fileURL(for: item)!), expected(6 * 1024 * 1024))

        // Results delivered after resuming (with foreground connections writing) are discarded
        let late = base.appendingPathComponent("late")
        try Data(count: 10).write(to: late)
        let ignored = await engine.applyBackgroundChunk(itemId: id, chunkIndex: 0, offset: 0, status: 206, file: late)
        XCTAssertTrue(ignored)
    }
}

/// Collects tasks submitted to the "background session"
final class JobBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _jobs: [BackgroundChunkJob] = []
    func add(_ jobs: [BackgroundChunkJob]) { lock.lock(); _jobs += jobs; lock.unlock() }
    var jobs: [BackgroundChunkJob] { lock.lock(); defer { lock.unlock() }; return _jobs }
}
