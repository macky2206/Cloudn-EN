// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import ActivityKit
import CloudnKit
import Foundation
import UIKit

/// Live Activity for download progress: created when a task starts, updated with throttling as progress changes, and shows "Downloads finished" when all are done before disappearing a bit later
@MainActor
final class DownloadActivity {
    private var activity: Activity<DownloadActivityAttributes>?
    private var lastUpdate = Date.distantPast
    private var lastState: DownloadActivityAttributes.ContentState?
    /// Tasks already finished when this round started, used to count "finished this round"
    private var baselineCompleted = Set<UUID>()

    /// Time of the last failed creation (creating in the background always fails, so don't retry on every progress refresh)
    private var lastStartFailure = Date.distantPast
    /// This round's Live Activity was swiped away by the user (or ended by the system): don't recreate it; show again next round after all tasks finish
    private var suppressed = false
    /// Cached accent color (avoids resolving trait colors twice on every activity refresh)
    private var cachedAccentHex: String?
    private var cachedAccentPair: String?

    /// Settings toggle (on by default)
    private var enabled: Bool { UserDefaults.standard.object(forKey: "liveActivity") as? Bool ?? true }

    init() {
        // Live Activities left by a previous process (killed before it could end them): take over the first, end the extras
        // Ended or swiped-away ones can't be updated; taking one over would only hide this round
        let existing = Activity<DownloadActivityAttributes>.activities
        let alive = existing.first { $0.activityState == .active || $0.activityState == .stale }
        activity = alive
        for extra in existing where extra.id != alive?.id {
            Task { await extra.end(nil, dismissalPolicy: .immediate) }
        }
    }

    func update(with items: [DownloadItem]) {
        guard enabled, ActivityAuthorizationInfo().areActivitiesEnabled else {
            end(final: nil)
            return
        }
        let active = items.filter { $0.status.isActive }
        if let current = activity, current.activityState == .dismissed || current.activityState == .ended {
            activity = nil
            lastState = nil
            suppressed = !active.isEmpty
        }
        if activity == nil {
            if active.isEmpty { suppressed = false }
            guard !active.isEmpty, !suppressed, Date().timeIntervalSince(lastStartFailure) > 30 else { return }
            baselineCompleted = Set(items.filter { $0.status == .completed }.map(\.id))
            start(state(items, active: active))
            return
        }
        if active.isEmpty {
            end(final: state(items, active: active))
            return
        }
        let finished = finishedCount(items)
        // Live Activity updates have a frequency budget: do the cheap throttle check first, skipping unnecessary aggregation and color resolution
        let countsChanged = active.count != lastState?.active || finished != lastState?.finished
        guard countsChanged || Date().timeIntervalSince(lastUpdate) >= 5 else { return }
        let next = state(items, active: active, finished: finished)
        guard next != lastState else { return }
        lastUpdate = Date()
        lastState = next
        let content = ActivityContent(state: next, staleDate: Date().addingTimeInterval(120))
        Task { await activity?.update(content) }
    }

    private func finishedCount(_ items: [DownloadItem]) -> Int {
        var count = 0
        for item in items where item.status == .completed && !baselineCompleted.contains(item.id) {
            count += 1
        }
        return count
    }

    private func state(_ items: [DownloadItem], active: [DownloadItem], finished: Int? = nil) -> DownloadActivityAttributes.ContentState {
        // Accumulate as Double: server-reported sizes aren't trustworthy, and adding a few absurdly large numbers would overflow Int64 and crash
        let total = active.reduce(0.0) { $0 + Double(max(0, $1.totalBytes)) }
        let received = active.reduce(0.0) { $0 + Double(max(0, $1.receivedBytes)) }
        let unknown = active.contains { $0.totalBytes <= 0 }
        let finished = finished ?? finishedCount(items)
        let main = active.first { $0.status == .running } ?? active.first
        var note = ""
        var failedCount: Int? = nil
        if let main, case .torrent = main.request.kind, main.totalBytes <= 0 {
            note = "Fetching torrent info"
        } else if active.isEmpty {
            // With nothing in progress, distinguish: truly all finished, or paused / failed
            let paused = items.filter { $0.status == .paused }.count
            let failed = items.filter { $0.status == .failed }.count
            if paused > 0 {
                note = "\(paused) paused, return to the app to continue"
            } else if failed > 0 {
                note = "\(failed) downloads failed"
                failedCount = failed
            }
        }
        return .init(active: active.count, finished: finished,
                     fraction: unknown || total <= 0 ? -1 : min(1, received / total),
                     speed: Int64(saturating: active.reduce(0.0) { $0 + max(0, $1.speed) }), title: main?.displayName ?? "", note: note,
                     failed: failedCount,
                     remaining: unknown || total <= 0 ? nil : Int64(saturating: max(0, total - received)),
                     accent: accentPair())
    }

    private func accentPair() -> String? {
        let hex = UserDefaults.standard.string(forKey: "accentHex") ?? ""
        if hex != cachedAccentHex {
            cachedAccentHex = hex
            cachedAccentPair = Self.computeAccentPair(hex: hex)
        }
        return cachedAccentPair
    }

    /// Light / dark versions of the current accent color (matching what's applied in the app); nil when using the default terracotta
    private static func computeAccentPair(hex: String) -> String? {
        guard let color = AppSettings.accentUIColor(hex: hex) else { return nil }
        func hexString(_ style: UIUserInterfaceStyle) -> String {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            color.resolvedColor(with: UITraitCollection(userInterfaceStyle: style)).getRed(&r, green: &g, blue: &b, alpha: &a)
            func byte(_ c: CGFloat) -> Int { Int((min(1, max(0, c)) * 255).rounded()) }
            return String(format: "%02X%02X%02X", byte(r), byte(g), byte(b))
        }
        return hexString(.light) + "," + hexString(.dark)
    }

    /// Going to the background: the app likely won't get run time afterwards and progress won't refresh, so write a note first to avoid a stale progress sitting on the Lock Screen.
    /// Zero the speed (a speed that no longer refreshes only misleads) and set a stale date: after it, the Lock Screen / Dynamic Island shows the progress as "not updated"
    func enterBackground(_ items: [DownloadItem]) {
        guard let activity else { return }
        let active = items.filter { $0.status.isActive }
        guard !active.isEmpty else { return }
        var next = state(items, active: active)
        let foregroundOnly = active.contains { !$0.backgrounded && !($0.request.kind == .file) }
        next.note = foregroundOnly ? "Some tasks continue when you return to the app" : "Downloading in the background; open the app to see progress"
        next.speed = 0
        lastState = next
        lastUpdate = Date()
        Task { await activity.update(ActivityContent(state: next, staleDate: Date().addingTimeInterval(60))) }
    }

    private func start(_ state: DownloadActivityAttributes.ContentState) {
        do {
            activity = try Activity.request(attributes: DownloadActivityAttributes(),
                                            content: ActivityContent(state: state, staleDate: Date().addingTimeInterval(120)))
            lastState = state
            lastUpdate = Date()
        } catch {
            // Can only be created in the foreground; if it fails (e.g. in the background), retry after a while
            activity = nil
            lastStartFailure = Date()
        }
    }

    private func end(final: DownloadActivityAttributes.ContentState?) {
        guard let current = activity else { return }
        activity = nil
        lastState = nil
        let content = final.map { ActivityContent(state: $0, staleDate: nil) }
        Task { await current.end(content, dismissalPolicy: .after(Date().addingTimeInterval(8))) }
    }
}
