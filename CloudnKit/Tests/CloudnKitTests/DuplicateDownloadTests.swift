import XCTest
@testable import CloudnKit

/// Spotting an unfinished task for the same file, so a fresh link can continue it instead of making a second copy
final class DuplicateDownloadTests: XCTestCase {
    func item(_ name: String, folder: String = "", status: DownloadStatus) -> DownloadItem {
        var item = DownloadItem(request: DownloadRequest(url: "https://a.example/old", fileName: name, folder: folder))
        item.status = status
        return item
    }

    func testBrowserStreamUsesPageAssetAndQuality() {
        var old = DownloadRequest(url: "https://one.example/stream/oldsignature/video/1700000000/123456/master.m3u8",
                                  headers: ["Referer": "https://one.example/e/clip"], fileName: "video.mp4", kind: .hls, source: "Web Sniffer")
        var fresh = old
        fresh.url = "https://two.example/stream/newsignature/video/1800000000/123456/master.m3u8"
        fresh.headers["Referer"] = "https://two.example/e/clip"
        XCTAssertTrue(SniffedStream.matches(old, fresh))
        var different = fresh
        different.url = fresh.url.replacingOccurrences(of: "123456", with: "999999")
        XCTAssertFalse(SniffedStream.matches(old, different))
        different = fresh
        different.headers["Referer"] = "https://two.example/e/other"
        XCTAssertFalse(SniffedStream.matches(old, different))
        old.streamHeight = 720
        fresh.streamHeight = 1080
        XCTAssertFalse(SniffedStream.matches(old, fresh))
        fresh.streamHeight = 720
        old.streamDuration = 600
        fresh.streamDuration = 30
        XCTAssertFalse(SniffedStream.matches(old, fresh))
    }

    func testSignedQueryPreservesNonSigningParameters() {
        let old = DownloadRequest(url: "https://cdn.example/master.m3u8?id=42&sig=old",
                                  headers: ["Referer": "https://host.example/watch/42"], fileName: "video.mp4", kind: .hls, source: "Web Sniffer")
        var fresh = old
        fresh.url = "https://cdn.example/master.m3u8?id=42&sig=new"
        XCTAssertTrue(SniffedStream.matches(old, fresh))
        fresh.url = "https://cdn.example/master.m3u8?id=43&sig=new"
        XCTAssertFalse(SniffedStream.matches(old, fresh))
        fresh.url = "https://cdn.example/master.m3u8?id=42&sig=new&quality=720"
        XCTAssertFalse(SniffedStream.matches(old, fresh))
    }

    func testMatchesUnfinishedSameFile() {
        let new = DownloadRequest(url: "https://a.example/new", fileName: "movie.mp4")
        XCTAssertTrue(item("movie.mp4", status: .failed).isUnfinishedCopy(of: new))
        XCTAssertTrue(item("movie.mp4", status: .paused).isUnfinishedCopy(of: new))
    }

    func testIgnoresFinishedOtherFolderOrTorrent() {
        let new = DownloadRequest(url: "https://a.example/new", fileName: "movie.mp4")
        XCTAssertFalse(item("movie.mp4", status: .completed).isUnfinishedCopy(of: new))
        XCTAssertFalse(item("movie.mp4", folder: "Shows", status: .failed).isUnfinishedCopy(of: new))
        XCTAssertFalse(item("other.mp4", status: .failed).isUnfinishedCopy(of: new))
        let magnet = DownloadRequest(url: "magnet:?xt=urn:btih:abc", fileName: "movie.mp4", kind: .torrent(files: nil))
        XCTAssertFalse(item("movie.mp4", status: .failed).isUnfinishedCopy(of: magnet))
        let stream = DownloadRequest(url: "https://a.example/new.m3u8", fileName: "movie.mp4", kind: .hls)
        XCTAssertFalse(item("movie.mp4", status: .failed).isUnfinishedCopy(of: stream))
    }

    /// "Update Link" continues the same task with the new link: no second task, same id, new address
    func testReplaceLinkContinuesSameTask() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("cloudn-dup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let stateDir = base.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        let paused = item("movie.mp4", status: .paused)
        try JSONEncoder().encode([paused]).write(to: stateDir.appendingPathComponent("downloads.json"))
        let engine = DownloadEngine(baseDirectory: stateDir, downloadsDirectory: base.appendingPathComponent("dl")) { DownloadSettings() }

        await engine.replaceLink(paused.id, url: "https://a.invalid/new", headers: ["Referer": "https://a.invalid/"], kind: .file)
        let items = await engine.snapshot()
        XCTAssertEqual(items.map(\.id), [paused.id])
        XCTAssertEqual(items.first?.request.url, "https://a.invalid/new")
        XCTAssertEqual(items.first?.request.headers["Referer"], "https://a.invalid/")
        await engine.pause(paused.id)
    }
}
