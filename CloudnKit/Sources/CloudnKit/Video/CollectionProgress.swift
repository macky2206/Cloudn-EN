// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// Live progress for batch resolving (Douyin / Kuaishou profiles, YouTube playlists, SoundCloud playlists…).
/// Paging can take tens of seconds: the caller wraps parsing in `CollectionProgress.$current.withValue(reporter) { … }`,
/// and each platform's paging loop reports "how many fetched (with the total if the API gives one)" per page, without changing parser signatures.
/// The UI reads progress from `updates` (only the latest is kept, merged automatically when consumed slowly); it can also `requestStop()` to make loops stop early and use what's been fetched.
public final class CollectionProgress: @unchecked Sendable {
    public struct Snapshot: Sendable, Equatable {
        /// Number of items fetched (after dedupe)
        public let fetched: Int
        /// Total: only when the API reports it
        public let total: Int?

        public init(fetched: Int, total: Int? = nil) {
            self.fetched = fetched
            self.total = total
        }
    }

    /// Progress receiver for the current resolve task; nil when nobody cares about progress, making reports no-ops
    @TaskLocal public static var current: CollectionProgress?

    /// Progress update stream: caches only the latest, single consumer. Ends after `finish()`
    public let updates: AsyncStream<Snapshot>
    private let continuation: AsyncStream<Snapshot>.Continuation
    private let lock = NSLock()
    private var last: Snapshot?
    private var stopped = false

    public init() {
        (updates, continuation) = AsyncStream.makeStream(of: Snapshot.self, bufferingPolicy: .bufferingNewest(1))
    }

    deinit { continuation.finish() }

    /// The most recently reported progress
    public var latest: Snapshot? {
        lock.lock()
        defer { lock.unlock() }
        return last
    }

    /// The user asked to stop early (paging loops see this, stop fetching the next page and produce results from what they have)
    public var isStopRequested: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    public func requestStop() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    /// Report progress. Fetched count only increases (doesn't go back when restarting with a different method); a missing total keeps the last one; no change, no emit
    public func report(fetched: Int, total: Int? = nil) {
        lock.lock()
        let count = max(fetched, last?.fetched ?? 0, 0)
        let known = total.flatMap { $0 > 0 ? $0 : nil } ?? last?.total
        let snapshot = Snapshot(fetched: count, total: known.map { max($0, count) })
        let changed = snapshot != last
        if changed { last = snapshot }
        lock.unlock()
        if changed { continuation.yield(snapshot) }
    }

    /// Resolving finished: end the update stream (later reports are still recorded in latest but no longer emitted)
    public func finish() {
        continuation.finish()
    }

    // MARK: Convenience entry points for paging loops (read the current task's receiver)

    /// Report progress to the current task's receiver; does nothing without a receiver
    public static func report(fetched: Int, total: Int? = nil) {
        current?.report(fetched: fetched, total: total)
    }

    /// Whether the current task's user asked to stop early
    public static var isStopRequested: Bool {
        current?.isStopRequested ?? false
    }

    /// Return value of the progress script in the hidden browser (`ProfileCollectionJS.progressScript`):
    /// a number is the fetched count; or JSON text / a dictionary of the form `{"fetched":N,"total":M}`. Ignored if unrecognized
    public static func report(scriptValue value: Any?) {
        guard let progress = current, let snapshot = snapshot(fromScriptValue: value) else { return }
        progress.report(fetched: snapshot.fetched, total: snapshot.total)
    }

    static func snapshot(fromScriptValue value: Any?) -> Snapshot? {
        switch value {
        case let n as Int:
            return Snapshot(fetched: n)
        case let d as Double:
            return d.isFinite ? Snapshot(fetched: JSON(NSNumber(value: d)).int) : nil
        case let n as NSNumber:
            return n.doubleValue.isFinite ? Snapshot(fetched: JSON(n).int) : nil
        case let s as String:
            if let n = Int(s.trimmingCharacters(in: .whitespaces)) { return Snapshot(fetched: n) }
            guard let json = JSON(text: s), json.isObject else { return nil }
            return snapshot(json)
        case let dict as [String: Any]:
            return snapshot(JSON(dict))
        default:
            return nil
        }
    }

    private static func snapshot(_ json: JSON) -> Snapshot? {
        guard json.has("fetched") else { return nil }
        let total = json["total"].int
        return Snapshot(fetched: json["fetched"].int, total: total > 0 ? total : nil)
    }
}
