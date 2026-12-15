import XCTest
@testable import CloudnKit

final class BrowserHistoryTests: XCTestCase {
    func testRecentPagesAndRemovalPersist() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var history = BrowserHistory(directory: directory)
        for address in [BrowserAddress.home, "about:blank", "file:///tmp/test", "https://user:pass@example.com"] {
            history.record(address, title: "")
        }
        XCTAssertTrue(history.visits.isEmpty)
        for i in 0...100 { history.record("https://example.com/\(i)", title: "") }
        XCTAssertEqual(history.visits.count, 100)
        XCTAssertEqual(history.visits.last?.address, "https://example.com/1")
        XCTAssertEqual(history.visits.first?.title, "example.com")
        history.record("https://example.com/1", title: "Revisited")
        XCTAssertEqual(history.visits.filter { $0.address == "https://example.com/1" }.count, 1)
        XCTAssertEqual(BrowserHistory(directory: directory).visits.first?.title, "Revisited")
        history.remove(["https://example.com/1"])
        XCTAssertEqual(BrowserHistory(directory: directory).visits.count, 99)
        history.clear()
        XCTAssertFalse(history.saveFailed)
        XCTAssertTrue(BrowserHistory(directory: directory).visits.isEmpty)
    }
}
