import XCTest
@testable import CloudnKit

/// Pure logic of elastic segments and slow connection preemption (offline)
final class ChunkSchedulerTests: XCTestCase {
    private let mb: Int64 = 1024 * 1024

    func testSplitHalvesRemainingRange() {
        let p = TransferProgress(chunks: [DownloadChunk(start: 0, end: 10 * mb - 1, received: 2 * mb)], total: 10 * mb)
        let new = p.split(0, minPiece: mb)
        XCTAssertEqual(new, 1)
        let c = p.chunks
        // [2MB, 10MB) remains, split at 6MB
        XCTAssertEqual(c[0].end, 6 * mb - 1)
        XCTAssertEqual(c[1].start, 6 * mb)
        XCTAssertEqual(c[1].end, 10 * mb - 1)
        XCTAssertEqual(c[1].received, 0)
        // The two pieces join end to end, total length unchanged
        XCTAssertEqual((c[0].end - c[0].start + 1) + (c[1].end - c[1].start + 1), 10 * mb)
    }

    func testSplitRefusesSmallOrOpenEndedChunks() {
        let p = TransferProgress(chunks: [DownloadChunk(start: 0, end: 3 * mb - 1, received: 2 * mb),
                                          DownloadChunk(start: 0, end: -1, received: 0)], total: 0)
        XCTAssertNil(p.split(0, minPiece: mb))
        XCTAssertNil(p.split(1, minPiece: mb))
        XCTAssertEqual(p.chunks.count, 2)
    }

    func testAddClampsToShrunkenEnd() {
        let p = TransferProgress(chunks: [DownloadChunk(start: 0, end: 4 * mb - 1, received: 0)], total: 4 * mb)
        _ = p.split(0, minPiece: mb)
        // A write issued before the split crossed the new end
        p.add(0, 3 * mb)
        XCTAssertEqual(p.chunk(0).received, 2 * mb)
        XCTAssertTrue(p.chunk(0).isDone)
        p.add(1, 2 * mb)
        XCTAssertEqual(p.received, 4 * mb)
    }

    func testClaimTakesUnclaimedThenSplitsLargest() {
        let p = TransferProgress(chunks: [DownloadChunk(start: 0, end: 8 * mb - 1, received: 0),
                                          DownloadChunk(start: 8 * mb, end: 10 * mb - 1, received: 0)], total: 10 * mb)
        let s = ChunkScheduler()
        XCTAssertEqual(s.claim(progress: p, splittable: true, minPiece: mb), 0)
        XCTAssertEqual(s.claim(progress: p, splittable: true, minPiece: mb), 1)
        // All taken: split segment 0, which has the most remaining
        XCTAssertEqual(s.claim(progress: p, splittable: true, minPiece: mb), 2)
        XCTAssertEqual(p.chunk(0).end, 4 * mb - 1)
        XCTAssertEqual(p.chunk(2).start, 4 * mb)
        // No more taking when unsplittable (single stream)
        XCTAssertNil(s.claim(progress: p, splittable: false, minPiece: mb))
    }

    func testSampleMarksSlowConnectionOnly() {
        let p = TransferProgress(chunks: [DownloadChunk(start: 0, end: 50 * mb - 1, received: 0),
                                          DownloadChunk(start: 50 * mb, end: 100 * mb - 1, received: 0)], total: 100 * mb)
        let s = ChunkScheduler()
        let t0 = Date()
        _ = s.claim(progress: p, splittable: true, minPiece: mb, now: t0)
        _ = s.claim(progress: p, splittable: true, minPiece: mb, now: t0)
        // In 20 seconds segment 0 got 20MB (about 1MB/s), segment 1 only 100KB (about 5KB/s)
        p.add(0, 20 * mb)
        p.add(1, 100 * 1024)
        s.sample(progress: p, now: t0.addingTimeInterval(20))
        XCTAssertFalse(s.shouldStop(0))
        XCTAssertTrue(s.shouldStop(1))
        // The flag is cleared after reconnecting
        s.restarted(1, received: p.chunk(1).received, now: t0.addingTimeInterval(20))
        XCTAssertFalse(s.shouldStop(1))
    }

    func testSampleWaitsBeforeJudgingNewConnections() {
        let p = TransferProgress(chunks: [DownloadChunk(start: 0, end: 50 * mb - 1, received: 0),
                                          DownloadChunk(start: 50 * mb, end: 100 * mb - 1, received: 0)], total: 100 * mb)
        let s = ChunkScheduler()
        let t0 = Date()
        _ = s.claim(progress: p, splittable: true, minPiece: mb, now: t0)
        _ = s.claim(progress: p, splittable: true, minPiece: mb, now: t0)
        p.add(0, 5 * mb)
        // Only 4 seconds in and not the tail phase yet: not judged slow
        s.sample(progress: p, now: t0.addingTimeInterval(4))
        XCTAssertFalse(s.shouldStop(1))
    }
}
