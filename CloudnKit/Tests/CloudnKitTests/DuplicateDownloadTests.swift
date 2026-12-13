import XCTest
@testable import CloudnKit

/// Spotting an unfinished task for the same file, so a fresh link can continue it instead of making a second copy
final class DuplicateDownloadTests: XCTestCase {
    func item(_ name: String, folder: String = "", status: DownloadStatus) -> DownloadItem {
        var item = DownloadItem(request: DownloadRequest(url: "https://a.example/old", fileName: name, folder: folder))
        item.status = status
        return item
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
