import XCTest
@testable import CloudnKit

final class BrowserTabsTests: XCTestCase {
    func testRestoreSelectionAndOpenExplicitLink() throws {
        var tabs = BrowserTabs(saved: nil, opening: "https://a.example")
        let first = tabs.selected
        tabs.add()
        tabs.update(address: "https://b.example/path", title: "B")
        tabs.select(first)
        let data = try JSONEncoder().encode(tabs)
        let restored = BrowserTabs(saved: data, opening: BrowserAddress.home)
        XCTAssertEqual(restored.selected, first)
        XCTAssertEqual(restored.pages.map(\.title), ["", "B"])
        let existing = BrowserTabs(saved: data, opening: "https://b.example/path")
        XCTAssertEqual(existing.selected, tabs.pages[1].id)
        XCTAssertEqual(existing.pages.count, 2)
        let new = BrowserTabs(saved: data, opening: "https://c.example")
        XCTAssertEqual(new.pages.count, 3)
        XCTAssertEqual(new.selected, new.pages.last?.id)
    }

    func testClosingAndInvalidAddresses() {
        var tabs = BrowserTabs(saved: Data([0]), opening: BrowserAddress.home)
        tabs.add("https://a.example")
        tabs.add("https://b.example")
        tabs.close(tabs.pages[0].id)
        XCTAssertEqual(tabs.selected, tabs.pages.last?.id)
        tabs.close(tabs.selected)
        XCTAssertEqual(tabs.selected, tabs.pages.first?.id)
        tabs.close(tabs.selected)
        tabs.update(address: "https://user:password@example.com", title: "Private")
        tabs.add("file:///tmp/test")
        XCTAssertEqual(tabs.pages.map(\.address), [BrowserAddress.home])
    }
}
