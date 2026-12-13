// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// Diagnostic log: appended to a single text file (keeps the latter half when over 2MB); can be exported from Settings for troubleshooting.
/// Records only events and errors, never credentials such as cookies / tokens.
public enum Log {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var url: URL?
    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()
    private static let redactRx = Rx(#"(https?://[^\s?]+)\?[^\s]*"#)
    static let maxSize = 2 * 1024 * 1024

    /// Set the log file location (called at app launch; nothing is written until set)
    public static func configure(file: URL) {
        lock.lock()
        url = file
        lock.unlock()
    }

    public static var fileURL: URL? {
        lock.lock(); defer { lock.unlock() }
        return url
    }

    public static func info(_ message: String) { write("INFO", message) }
    public static func error(_ message: String) { write("ERROR", message) }

    public static func clear() {
        lock.lock(); defer { lock.unlock() }
        guard let url else { return }
        try? Data().write(to: url)
    }

    private static func write(_ level: String, _ message: String) {
        lock.lock()
        let hasTarget = url != nil
        lock.unlock()
        guard hasTarget else { return }
        let redacted = redact(message)
        lock.lock()
        defer { lock.unlock() }
        guard let url else { return }
        let line = "\(dateFormatter.string(from: Date())) [\(level)] \(redacted)\n"
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            _ = fm.createFile(atPath: url.path, contents: nil)
        }
        guard let handle = try? FileHandle(forUpdating: url) else { return }
        defer { try? handle.close() }
        if let size = try? handle.seekToEnd(), size > UInt64(maxSize) {
            // Too long: keep only the latter half
            try? handle.seek(toOffset: size / 2)
            let tail = (try? handle.readToEnd()) ?? Data()
            try? handle.truncate(atOffset: 0)
            try? handle.write(contentsOf: tail)
        }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(line.utf8))
    }

    /// Strip signatures / tokens from URL query strings so logs don't leak direct-link credentials
    static func redact(_ message: String) -> String {
        redactRx.replacing(in: message, with: "$1?…")
    }
}
