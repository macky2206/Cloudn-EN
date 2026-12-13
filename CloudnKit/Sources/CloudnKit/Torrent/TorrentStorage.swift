// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// Writes torrent data to disk: verified pieces are written into each file by offset; unselected files aren't created and their bytes are discarded
final class TorrentStorage: @unchecked Sendable {
    let info: TorrentInfo
    let root: URL
    let selected: Set<Int>
    private let lock = NSLock()

    init(info: TorrentInfo, root: URL, selected: Set<Int>) {
        self.info = info
        self.root = root
        self.selected = selected
    }

    /// The output handed to the engine when done: the file itself for single-file torrents, a directory named after the torrent for multi-file ones
    var outputURL: URL {
        info.isSingleFile ? root.appendingPathComponent(info.files[0].path[0]) : root.appendingPathComponent(info.name, isDirectory: true)
    }

    func fileURL(_ f: TorrentFile) -> URL {
        if info.isSingleFile { return outputURL }
        return f.path.reduce(outputURL) { $0.appendingPathComponent($1) }
    }

    /// Create the selected files up front (zero-length files never get data written but must still appear in the result)
    func prepare() throws {
        let fm = FileManager.default
        for f in info.files where selected.contains(f.id) && !f.isPadding {
            let url = fileURL(f)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !fm.fileExists(atPath: url.path) { _ = fm.createFile(atPath: url.path, contents: nil) }
        }
    }

    /// Description of a write failure: out of space gets its own message (re-downloading won't help, so the whole task stops)
    static func writeFailureMessage(_ error: Error) -> String {
        if DiskSpace.isOutOfSpace(error) { return "Out of storage space; BT download stopped. Free up space to continue" }
        return "Failed to write file; BT download stopped: \((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)"
    }

    func write(piece index: Int, data: Data) throws {
        let start = Int64(index) * info.pieceLength
        let end = start + Int64(data.count)
        lock.lock()
        defer { lock.unlock() }
        // Files are ordered by offset: binary search for the first file that may overlap
        var lo = 0, hi = info.files.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if info.files[mid].offset + info.files[mid].length <= start { lo = mid + 1 } else { hi = mid }
        }
        var i = lo
        while i < info.files.count, info.files[i].offset < end {
            let f = info.files[i]
            i += 1
            guard f.length > 0, selected.contains(f.id), !f.isPadding else { continue }
            let from = max(start, f.offset), to = min(end, f.offset + f.length)
            guard from < to else { continue }
            let url = fileURL(f)
            if !FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                _ = FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(from - f.offset))
            let lower = data.startIndex + Int(from - start)
            try handle.write(contentsOf: data[lower ..< lower + Int(to - from)])
        }
    }
}

/// Resume state: bitmap of verified pieces + the files selected at the time
struct TorrentResumeState: Codable {
    var have: Data
    var selected: [Int]

    static func load(_ url: URL) -> TorrentResumeState? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(TorrentResumeState.self, from: data)
    }

    func save(_ url: URL) {
        if let data = try? JSONEncoder().encode(self) { try? data.write(to: url, options: [.atomic]) }
    }
}

/// Metadata cache: torrent info fetched on the Resolve page is stored here so it doesn't have to be requested from peers again when the download starts
public enum TorrentMetadataCache {
    public static func url(in directory: URL, infoHash: [UInt8]) -> URL {
        directory.appendingPathComponent(Crypto.hex(infoHash) + ".info")
    }

    public static func load(in directory: URL, infoHash: [UInt8]) -> TorrentInfo? {
        guard let raw = try? Data(contentsOf: url(in: directory, infoHash: infoHash)) else { return nil }
        return try? TorrentInfo.parse(info: raw, expectedHash: infoHash)
    }

    public static func save(_ info: TorrentInfo, in directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? info.rawInfo.write(to: url(in: directory, infoHash: info.infoHash), options: [.atomic])
    }
}
