import XCTest
@testable import CloudnKit
#if canImport(WebKit)
import WebKit
#endif

final class BrowserAdBlockTests: XCTestCase {
    func testExceptionHostKeepsOnlyTheExactSite() {
        XCTAssertEqual(BrowserAdBlock.exceptionHost("  Video.Example.COM  "), "video.example.com")
        XCTAssertEqual(BrowserAdBlock.exceptionHost("https://video.example.com:8443/watch?q=1#part"), "video.example.com")
        XCTAssertEqual(BrowserAdBlock.exceptionHost("example.com/path"), "example.com")
        XCTAssertEqual(BrowserAdBlock.exceptionHost("http://127.0.0.1:8765/watch"), "127.0.0.1")
        for input in ["", "search words", "https://", "*.example.com", "a..com", "-a.com",
                      "user@example.com", "ftp://example.com", "https://a.com@b.com"] {
            XCTAssertNil(BrowserAdBlock.exceptionHost(input), input)
        }
    }

    private func triggers(_ exceptions: Set<String> = []) throws -> [[String: Any]] {
        let json = try BrowserAdBlock.rules(exceptions: exceptions)
        let rules = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]])
        XCTAssertFalse(rules.isEmpty)
        return try rules.map { rule in
            XCTAssertEqual(rule["action"] as? [String: String], ["type": "block"])
            return try XCTUnwrap(rule["trigger"] as? [String: Any])
        }
    }

    func testOnlyThirdPartyAdAssetsAreBlocked() throws {
        for trigger in try triggers() {
            XCTAssertEqual(trigger["load-type"] as? [String], ["third-party"])
            XCTAssertEqual(trigger["resource-type"] as? [String], ["script", "image", "style-sheet"])
            XCTAssertNil(trigger["unless-domain"])
        }
    }

    func testExceptionsApplyToEveryRule() throws {
        for trigger in try triggers(["watch.example", "player.example"]) {
            XCTAssertEqual(trigger["unless-domain"] as? [String], ["player.example", "watch.example"])
        }
    }

    func testDomainBoundaries() throws {
        let patterns = try triggers().map { try XCTUnwrap($0["url-filter"] as? String) }
        func matches(_ url: String) -> Bool {
            patterns.contains { url.range(of: $0, options: .regularExpression) != nil }
        }
        XCTAssertTrue(matches("https://ads.eu.doubleclick.net/banner.js"))
        XCTAssertTrue(matches("http://doubleclick.net:80/banner.js"))
        XCTAssertFalse(matches("https://notdoubleclick.net/player.js"))
        XCTAssertFalse(matches("https://doubleclick.net.example/player.js"))
        XCTAssertFalse(matches("https://video.example/doubleclick.net/player.js"))
    }

    #if canImport(WebKit)
    @MainActor
    func testWebKitCompilesRules() async throws {
        let store: WKContentRuleListStore = .default()
        let id = "Cloudn.BrowserAds.Tests"
        for exceptions: Set<String> in [[], ["watch.example"]] {
            let json = try BrowserAdBlock.rules(exceptions: exceptions)
            let list = try await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json)
            XCTAssertNotNil(list)
        }
        try await store.removeContentRuleList(forIdentifier: id)
    }
    #endif
}
