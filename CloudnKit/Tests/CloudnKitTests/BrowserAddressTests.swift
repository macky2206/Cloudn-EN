import XCTest
@testable import CloudnKit

final class BrowserAddressTests: XCTestCase {
    func testURLsOpenDirectly() {
        XCTAssertEqual(BrowserAddress.url(for: "https://example.com/a?b=1")?.absoluteString, "https://example.com/a?b=1")
        XCTAssertEqual(BrowserAddress.url(for: " HTTP://example.com ")?.absoluteString, "HTTP://example.com")
        XCTAssertEqual(BrowserAddress.url(for: "vimeo.com/123")?.absoluteString, "https://vimeo.com/123")
    }

    func testWebBookmarksRequireStandaloneHTTPAddresses() {
        XCTAssertEqual(BrowserAddress.webURL("https://example.com/a%20b")?.host, "example.com")
        XCTAssertNotNil(BrowserAddress.webURL("HTTP://example.com"))
        for text in ["https://example.com/ code 1234", "example.com", "file:///tmp/a", "magnet:?xt=abc", "about:blank"] {
            XCTAssertNil(BrowserAddress.webURL(text))
        }
    }

    func testSearchPreservesPlusSigns() {
        XCTAssertEqual(BrowserAddress.url(for: "C++ guide")?.absoluteString, "https://duckduckgo.com/?q=C%2B%2B%20guide")
    }

    func testEverythingElseSearches() {
        XCTAssertEqual(BrowserAddress.url(for: "cat videos")?.absoluteString, "https://duckduckgo.com/?q=cat%20videos")
        XCTAssertEqual(BrowserAddress.url(for: "localhost")?.absoluteString, "https://duckduckgo.com/?q=localhost")
        XCTAssertEqual(BrowserAddress.url(for: "v1.2 changelog")?.host, "duckduckgo.com")
        XCTAssertNil(BrowserAddress.url(for: "   "))
    }
}
