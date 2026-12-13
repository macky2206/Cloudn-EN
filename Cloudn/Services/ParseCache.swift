// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import Foundation

/// Short-lived in-memory cache of recent results on the Resolve page: reopening from "Recent" or resolving the same link again after going back reuses the last result without waiting on the network.
/// Direct links expire, so entries are kept only 10 minutes; failures aren't cached; signing in / switching accounts changes the key and triggers a fresh resolve.
/// Batch resolving and re-fetching links after a failed download (DownloadStore) bypass this and always resolve again
@MainActor
final class ParseCache {
    static let shared = ParseCache()
    static let lifetime: TimeInterval = 600
    static let capacity = 30

    private var entries: [String: (result: VideoParseResult, time: Date)] = [:]

    /// Link + the platform's current account: signing in, out or switching accounts never returns the old account's result
    static func key(for link: DetectedVideoLink, accounts: AccountStore) -> String {
        let cookie = link.platform.accountKind.flatMap { accounts.accounts[$0]?.cookie } ?? ""
        return "\(link.url)|\(cookie.hashValue)"
    }

    func result(for key: String, now: Date = Date()) -> VideoParseResult? {
        guard let entry = entries[key] else { return nil }
        guard now.timeIntervalSince(entry.time) < Self.lifetime else {
            entries[key] = nil
            return nil
        }
        return entry.result
    }

    func store(_ result: VideoParseResult, for key: String, now: Date = Date()) {
        entries = entries.filter { now.timeIntervalSince($0.value.time) < Self.lifetime }
        if entries.count >= Self.capacity, let oldest = entries.min(by: { $0.value.time < $1.value.time })?.key {
            entries[oldest] = nil
        }
        entries[key] = (result, now)
    }
}
