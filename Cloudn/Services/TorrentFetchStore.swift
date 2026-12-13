// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import Foundation
import Observation

/// Fetching torrent info for magnet links lives at the app level: leaving the torrent page doesn't interrupt it, and coming back shows the same lookup's progress and results
@MainActor
@Observable
final class TorrentFetchStore {
    struct Status: Equatable {
        var connected = 0
        var known = 0
        var note = ""
        var info: TorrentInfo?
        var error: String?

        static func == (a: Status, b: Status) -> Bool {
            a.connected == b.connected && a.known == b.known && a.note == b.note && a.error == b.error
                && a.info?.infoHash == b.info?.infoHash
        }
    }

    private(set) var statuses: [String: Status] = [:]
    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
    /// Number for each start: a cancelled old lookup uses it to recognize it's no longer the current one when finishing
    @ObservationIgnored private var tokens: [String: UUID] = [:]
    @ObservationIgnored private let cacheDirectory: URL
    @ObservationIgnored private let extraTrackers: () -> [String]

    init(cacheDirectory: URL, extraTrackers: @escaping () -> [String]) {
        self.cacheDirectory = cacheDirectory
        self.extraTrackers = extraTrackers
    }

    func status(_ magnet: MagnetLink) -> Status { statuses[magnet.hexHash] ?? Status() }

    /// Start only when not already looking up and there's no result; calling again after a failure retries
    func start(_ magnet: MagnetLink) {
        let key = magnet.hexHash
        if tasks[key] != nil || statuses[key]?.info != nil { return }
        statuses[key] = Status()
        let cache = cacheDirectory
        let trackers = extraTrackers()
        let token = UUID()
        tokens[key] = token
        tasks[key] = Task { [weak self] in
            do {
                let info = try await TorrentMetadata.fetch(magnet, cacheDirectory: cache, extraTrackers: trackers) { connected, known, note in
                    Task { @MainActor in self?.update(key, token) { $0.connected = connected; $0.known = known; $0.note = note } }
                }
                self?.update(key, token) { $0.info = info; $0.error = nil }
            } catch is CancellationError {
                self?.update(key, token) { $0.error = nil }
            } catch {
                self?.update(key, token) { $0.error = error.localizedDescription }
            }
            // Cancelled and then restarted: tasks already holds the new one, so don't clear it
            if self?.tokens[key] == token {
                self?.tasks[key] = nil
                self?.tokens[key] = nil
            }
        }
    }

    /// Handed off to the download task to fetch itself: stop the lookup here so both don't connect to peers at once
    func cancel(_ magnet: MagnetLink) {
        tasks[magnet.hexHash]?.cancel()
        tasks[magnet.hexHash] = nil
        tokens[magnet.hexHash] = nil
    }

    /// Only accept reports from the current lookup: late progress or errors from a cancelled old lookup must not overwrite the restarted state
    private func update(_ key: String, _ token: UUID, _ change: (inout Status) -> Void) {
        guard tokens[key] == token else { return }
        var s = statuses[key] ?? Status()
        change(&s)
        // Peer progress reports are frequent: don't write when unchanged, so the torrent page doesn't redraw
        if statuses[key] != s { statuses[key] = s }
    }
}
