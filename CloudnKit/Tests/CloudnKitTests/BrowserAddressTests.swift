import XCTest
@testable import CloudnKit

final class BrowserAddressTests: XCTestCase {
    func testURLsOpenDirectly() {
        XCTAssertEqual(BrowserAddress.url(for: "https://example.com/a?b=1")?.absoluteString, "https://example.com/a?b=1")
        XCTAssertEqual(BrowserAddress.url(for: " HTTP://example.com ")?.absoluteString, "HTTP://example.com")
        XCTAssertEqual(BrowserAddress.url(for: "vimeo.com/123")?.absoluteString, "https://vimeo.com/123")
    }

    func testEverythingElseSearches() {
        XCTAssertEqual(BrowserAddress.url(for: "cat videos")?.absoluteString, "https://duckduckgo.com/?q=cat%20videos")
        XCTAssertEqual(BrowserAddress.url(for: "localhost")?.absoluteString, "https://duckduckgo.com/?q=localhost")
        XCTAssertEqual(BrowserAddress.url(for: "v1.2 changelog")?.host, "duckduckgo.com")
        XCTAssertNil(BrowserAddress.url(for: "   "))
    }
}
