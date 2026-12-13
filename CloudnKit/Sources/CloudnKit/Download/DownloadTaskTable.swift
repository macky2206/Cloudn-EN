// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// The download task table on disk (downloads.json) with a backup of the previous version (downloads.json.bak):
/// one broken record or a corrupted main file doesn't wipe the list
struct DownloadTaskTable: Sendable {
    let state: URL
    let backup: URL

    init(directory: URL) {
        state = directory.appendingPathComponent("downloads.json")
        backup = directory.appendingPathComponent("downloads.json.bak")
    }

    var exists: Bool {
        FileManager.default.fileExists(atPath: state.path) || FileManager.default.fileExists(atPath: backup.path)
    }

    /// Read the task table: decode record by record, skipping (and logging) broken ones, so one bad record doesn't wipe the whole list; fall back to the previous backup when the main file can't be read.
    /// When damaged, keep an untouched downloads.damaged.json for troubleshooting; when switching to the backup, delete the broken main file so the next save doesn't treat it as the "previous version" and overwrite the good backup
    func load() -> [DownloadItem]? {
        let fm = FileManager.default
        let damaged = state.deletingLastPathComponent().appendingPathComponent("downloads.damaged.json")
        var mainDamaged = false
        if let data = try? Data(contentsOf: state) {
            if let decoded = Self.decodeItems(data), !(decoded.items.isEmpty && decoded.skipped > 0) {
                if decoded.skipped > 0 {
                    Log.error("\(decoded.skipped) records in the task table couldn't be read and were skipped")
                    try? data.write(to: damaged, options: .atomic)
                }
                return decoded.items
            }
            Log.error("The task table couldn't be read; trying to restore from backup")
            try? data.write(to: damaged, options: .atomic)
            mainDamaged = true
        }
        guard let data = try? Data(contentsOf: backup), let decoded = Self.decodeItems(data) else { return nil }
        if decoded.skipped > 0 { Log.error("\(decoded.skipped) records in the task table backup couldn't be read and were skipped") }
        if mainDamaged { try? fm.removeItem(at: state) }
        Log.info("Restored the task table from backup: \(decoded.items.count) tasks")
        return decoded.items
    }

    /// Keep the previous version as a backup before overwriting: if the new file gets corrupted (or space runs out mid-write), it can still be restored from the backup at launch
    func save(_ items: [DownloadItem]) {
        guard let data = try? JSONEncoder().encode(items) else { return }
        let fm = FileManager.default
        if fm.fileExists(atPath: state.path) {
            try? fm.removeItem(at: backup)
            try? fm.moveItem(at: state, to: backup)
        }
        try? data.write(to: state, options: [.atomic])
    }

    /// Decode the task table: nil if it isn't a JSON array; records in the array that fail to decode are skipped and counted
    static func decodeItems(_ data: Data) -> (items: [DownloadItem], skipped: Int)? {
        guard let list = try? JSONDecoder().decode([LossyItem].self, from: data) else { return nil }
        let decoded = list.compactMap(\.item)
        return (decoded, list.count - decoded.count)
    }

    private struct LossyItem: Decodable {
        let item: DownloadItem?
        init(from decoder: Decoder) {
            item = try? DownloadItem(from: decoder)
        }
    }
}
