// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// Global download speed limit (one budget shared by all tasks and connections): each received chunk reserves the time it occupies,
/// and the caller waits until the reserved moment before continuing. A limit of 0 means unlimited.
final class RateLimiter: @unchecked Sendable {
    private let lock = NSLock()
    private var bytesPerSecond: Int64 = 0
    private var nextFree = Date.distantPast

    func setLimit(_ value: Int64) {
        lock.lock()
        if value != bytesPerSecond { nextFree = .distantPast }
        bytesPerSecond = max(0, value)
        lock.unlock()
    }

    var limit: Int64 {
        lock.lock(); defer { lock.unlock() }
        return bytesPerSecond
    }

    /// Reserve budget for `bytes` bytes, returning the number of seconds to wait
    func reserve(_ bytes: Int, now: Date = Date()) -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        guard bytesPerSecond > 0, bytes > 0 else { return 0 }
        // Don't accumulate budget after more than 1 second idle, to avoid a burst when downloads resume
        let start = max(nextFree, now.addingTimeInterval(-1))
        nextFree = start.addingTimeInterval(Double(bytes) / Double(bytesPerSecond))
        return max(0, nextFree.timeIntervalSince(now))
    }

    /// Synchronous wait (used on the URLSession delegate queue; that queue is serial, so all connections slow down together)
    func throttle(_ bytes: Int) {
        let wait = reserve(bytes)
        if wait > 0 { Thread.sleep(forTimeInterval: min(wait, 5)) }
    }

    func throttleAsync(_ bytes: Int) async throws {
        let wait = reserve(bytes)
        if wait > 0 { try await Task.sleep(nanoseconds: UInt64(min(wait, 30) * 1_000_000_000)) }
    }
}
