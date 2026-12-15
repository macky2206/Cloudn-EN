// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

public struct BrowserHistory {
    public struct Visit: Codable, Identifiable {
        public let address: String
        public let title: String
        public let date: Date
        public var id: String { address }
    }

    private let file: URL
    public private(set) var visits: [Visit]

    public private(set) var saveFailed = false

    public init(directory: URL) {
        file = directory.appendingPathComponent("browser-history.json")
        visits = (try? JSONDecoder().decode([Visit].self, from: Data(contentsOf: file))) ?? []
    }

    public mutating func record(_ address: String, title: String) {
        guard let url = BrowserAddress.webURL(address), let host = url.host,
              url.user == nil, url.password == nil, address != BrowserAddress.home else { return }
        visits.removeAll { $0.address == address }
        visits.insert(Visit(address: address, title: title.isEmpty ? host : title, date: Date()), at: 0)
        if visits.count > 100 { visits.removeLast(visits.count - 100) }
        save()
    }

    public mutating func remove(_ addresses: Set<String>) {
        visits.removeAll { addresses.contains($0.address) }
        save()
    }

    public mutating func clear() {
        visits.removeAll()
        save()
    }

    private mutating func save() {
        do {
            try JSONEncoder().encode(visits).write(to: file, options: .atomic)
            saveFailed = false
        } catch {
            saveFailed = true
        }
    }
}
