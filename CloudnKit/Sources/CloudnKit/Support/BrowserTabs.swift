// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// Browser session metadata. Web views and detected media are never serialized.
public struct BrowserTabs: Codable {
    public struct Tab: Identifiable, Codable {
        public let id: UUID
        public fileprivate(set) var address: String
        public fileprivate(set) var title: String
    }

    public private(set) var pages: [Tab]
    public private(set) var selected: UUID

    public init(saved: Data?, opening address: String) {
        if let saved, let session = try? JSONDecoder().decode(Self.self, from: saved),
           session.pages.contains(where: { $0.id == session.selected }),
           Set(session.pages.map(\.id)).count == session.pages.count,
           session.pages.allSatisfy({ Self.canSave($0.address) }) {
            self = session
            if address != BrowserAddress.home && Self.canSave(address) {
                if let existing = pages.first(where: { $0.address == address }) {
                    selected = existing.id
                } else {
                    add(address)
                }
            }
        } else {
            let id = UUID()
            pages = [Tab(id: id, address: Self.canSave(address) ? address : BrowserAddress.home, title: "")]
            selected = id
        }
    }

    private static func canSave(_ address: String) -> Bool {
        guard let url = BrowserAddress.webURL(address) else { return false }
        return url.user == nil && url.password == nil
    }

    public mutating func add(_ address: String = BrowserAddress.home) {
        guard Self.canSave(address) else { return }
        selected = UUID()
        pages.append(Tab(id: selected, address: address, title: ""))
    }

    public mutating func update(address: String, title: String) {
        guard let i = pages.firstIndex(where: { $0.id == selected }), Self.canSave(address) else { return }
        pages[i].address = address
        pages[i].title = title
    }

    public mutating func select(_ id: UUID) {
        if pages.contains(where: { $0.id == id }) { selected = id }
    }

    public mutating func close(_ id: UUID) {
        guard let i = pages.firstIndex(where: { $0.id == id }) else { return }
        pages.remove(at: i)
        if pages.isEmpty { add() }
        else if selected == id { selected = pages[min(i, pages.count - 1)].id }
    }
}
