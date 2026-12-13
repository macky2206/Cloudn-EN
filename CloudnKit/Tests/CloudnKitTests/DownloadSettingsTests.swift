import XCTest
@testable import CloudnKit

final class DownloadSettingsTests: XCTestCase {
    func testRateLimiter() {
        let limiter = RateLimiter()
        let now = Date()
        XCTAssertEqual(limiter.reserve(1_000_000, now: now), 0)   // unlimited
        limiter.setLimit(1000)
        // 1000 B/s: starts with 1 second of allowance (1000 bytes without waiting), then each 500 bytes waits 0.5 seconds more
        XCTAssertEqual(limiter.reserve(500, now: now), 0, accuracy: 0.01)
        XCTAssertEqual(limiter.reserve(500, now: now), 0, accuracy: 0.01)
        XCTAssertEqual(limiter.reserve(500, now: now), 0.5, accuracy: 0.01)
        XCTAssertEqual(limiter.reserve(500, now: now), 1.0, accuracy: 0.01)
        // No allowance builds up after a long idle: at most 1 second is credited
        XCTAssertEqual(limiter.reserve(1000, now: now.addingTimeInterval(100)), 0, accuracy: 0.01)
        XCTAssertEqual(limiter.reserve(1000, now: now.addingTimeInterval(100)), 1, accuracy: 0.01)
    }

    func testConnectionsBySource() {
        let s = DownloadSettings(connectionsPerTask: 8, connectionsBySource: ["Baidu Netdisk": 2])
        XCTAssertEqual(s.connections(for: "Baidu Netdisk"), 2)
        XCTAssertEqual(s.connections(for: "Quark Drive"), 8)
        // Without a per-source setting, Baidu and 115 are capped at 2 by default; the user's setting takes priority
        let d = DownloadSettings(connectionsPerTask: 8)
        XCTAssertEqual(d.connections(for: "Baidu Netdisk"), 2)
        XCTAssertEqual(d.connections(for: "115 Drive"), 2)
        XCTAssertEqual(DownloadSettings(connectionsPerTask: 1).connections(for: "115 Drive"), 1)
        XCTAssertEqual(DownloadSettings(connectionsPerTask: 8, connectionsBySource: ["115 Drive": 6]).connections(for: "115 Drive"), 6)
    }

    func testResolverOptions() {
        let options = ResolverOptions()
        XCTAssertTrue(options.directFirst)
        options.directFirst = false
        XCTAssertFalse(ShareResolvers(credentials: NoCredentials(), options: options).options.directFirst)
    }

    func testLogRedactsQuery() {
        XCTAssertEqual(Log.redact("start download https://cdn.x.com/a/b.mp4?sign=SECRET&t=1 end"), "start download https://cdn.x.com/a/b.mp4?… end")
        XCTAssertEqual(Log.redact("no link"), "no link")
    }

    func testOldItemDecodesWithoutNewFields() throws {
        let json = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","request":{"url":"https://a","headers":{},"fileName":"a","folder":"","kind":{"file":{}},"expectedSize":-1,"source":"x"},"status":"completed","totalBytes":1,"receivedBytes":1,"createdAt":0,"chunks":[],"phase":0,"segmentsDone":0,"segmentsTotal":0}"#
        let item = try JSONDecoder().decode(DownloadItem.self, from: Data(json.utf8))
        XCTAssertFalse(item.backgrounded)
        XCTAssertNil(item.exportedTo)
        XCTAssertNil(item.request.group)
    }

    func testNetworkProxyValidation() {
        XCTAssertTrue(NetworkProxy(kind: .http, host: "127.0.0.1", port: 7890).isValid)
        XCTAssertFalse(NetworkProxy(kind: .socks5, host: "  ", port: 1080).isValid)
        XCTAssertFalse(NetworkProxy(kind: .http, host: "127.0.0.1", port: 0).isValid)
        XCTAssertFalse(NetworkProxy(kind: .http, host: "127.0.0.1", port: 70000).isValid)
        // An incomplete proxy doesn't take effect and doesn't trigger a session rebuild
        let before = NetworkProxy.generation
        NetworkProxy.current = NetworkProxy(kind: .http, host: "", port: 7890)
        XCTAssertNil(NetworkProxy.current)
        XCTAssertEqual(NetworkProxy.generation, before)
    }
}
