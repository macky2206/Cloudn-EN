// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// Download retry policy: which status codes are worth retrying and how long to wait before each retry
enum RetryPolicy {
    /// Start and cap of exponential backoff (seconds)
    static let baseDelay: TimeInterval = 0.8
    static let maxDelay: TimeInterval = 30
    /// Honor Retry-After for at most this long (some servers say hours; no need to actually wait)
    static let maxRetryAfter: TimeInterval = 120

    /// 408 request timeout, 429 too many requests, 5xx server errors: usually fine if retried a bit later.
    /// 403 / 404 / 410 / 412 and the like mean the direct link expired; retrying won't help, so re-fetch the link instead
    static func isRetryable(status: Int) -> Bool {
        status == 408 || status == 429 || (500...599).contains(status)
    }

    /// Seconds to wait before retry number attempt (from 1): 0.8, 1.6, 3.2 … capped at 30 seconds; follows Retry-After when the server gives one
    static func delay(attempt: Int, retryAfter: TimeInterval? = nil) -> TimeInterval {
        if let retryAfter, retryAfter > 0 { return min(retryAfter, maxRetryAfter) }
        let n = max(1, attempt)
        // Cap the power of 2 to avoid overflow
        let factor = pow(2.0, Double(min(n - 1, 16)))
        return min(maxDelay, baseDelay * factor)
    }

    /// Parse Retry-After: seconds, or an HTTP date (e.g. `Wed, 21 Oct 2026 07:28:00 GMT`); nil if unparseable
    static func parseRetryAfter(_ value: String?, now: Date = Date()) -> TimeInterval? {
        guard let raw = value?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }
        if let seconds = Double(raw) { return seconds >= 0 ? seconds : nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: raw) else { return nil }
        return max(0, date.timeIntervalSince(now))
    }

    /// Backoff wait (cancellable)
    static func sleep(attempt: Int, retryAfter: TimeInterval? = nil) async throws {
        let seconds = delay(attempt: attempt, retryAfter: retryAfter)
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
}

/// Storage space check: compare needed vs. available space before downloading and fail early if short, rather than filling up halfway
public enum DiskSpace {
    /// Available space on url's volume (iOS uses "available capacity for important usage", for which the system purges purgeable caches); nil if unavailable
    public static func available(at url: URL) -> Int64? {
        var probe = url
        let fm = FileManager.default
        // The directory may not exist yet: walk up to the first level that does
        while !fm.fileExists(atPath: probe.path), probe.pathComponents.count > 1 {
            probe = probe.deletingLastPathComponent()
        }
        #if canImport(Darwin)
        if let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let important = values.volumeAvailableCapacityForImportantUsage, important > 0 {
            return important
        }
        #endif
        if let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityKey]), let capacity = values.volumeAvailableCapacity {
            return Int64(capacity)
        }
        if let attrs = try? fm.attributesOfFileSystem(forPath: probe.path), let free = attrs[.systemFreeSize] as? NSNumber {
            return free.int64Value
        }
        return nil
    }

    /// Returns an error description when needed space exceeds available space; doesn't block if either is unknown (≤ 0 / nil)
    public static func shortage(needed: Int64, available: Int64?) -> String? {
        guard needed > 0, let available, available >= 0, needed > available else { return nil }
        return "Not enough storage space: about \(ByteFormat.string(needed)) needed, \(ByteFormat.string(available)) available"
    }

    /// Throws TransferError when short
    static func ensure(needed: Int64, at url: URL) throws {
        guard needed > 0 else { return }
        if let message = shortage(needed: needed, available: available(at: url)) { throw TransferError(message, permanent: true) }
    }

    /// Message when storage fills up mid-download
    public static let writeFailedMessage = "Not enough storage space; write failed. Free up space to continue"

    /// Whether a disk write error was caused by lack of space (ENOSPC / quota exceeded / Cocoa's out-of-space error, including ones wrapped in underlying)
    public static func isOutOfSpace(_ error: Error) -> Bool {
        var current: NSError? = error as NSError
        var depth = 0
        while let e = current, depth < 4 {
            if e.domain == NSPOSIXErrorDomain && (e.code == Int(ENOSPC) || e.code == Int(EDQUOT)) { return true }
            if e.domain == NSCocoaErrorDomain && e.code == NSFileWriteOutOfSpaceError { return true }
            current = e.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return false
    }
}
