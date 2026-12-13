// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import ActivityKit
import SwiftUI
import UIKit
import WidgetKit

@main
struct CloudnWidgetBundle: WidgetBundle {
    var body: some Widget {
        DownloadLiveActivity()
    }
}

/// A few colors matching the main app's "paper and clay" (widgets can't access the main app's design tokens, so each keeps its own copy)
private enum Palette {
    static let clay = dynamic(0xB4532F, 0xE08A66)
    static let success = dynamic(0x3F7D52, 0x7FB38E)
    /// The Dynamic Island is always black, so use the dark set
    static let clayOnBlack = Color(hex: 0xE08A66)

    private static func dynamic(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(hex: dark) : UIColor(hex: light) })
    }
}

private extension UIColor {
    convenience init(hex: UInt32) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

private extension Color {
    init(hex: UInt32) { self.init(uiColor: UIColor(hex: hex)) }
}

/// Download progress: Lock Screen banner + Dynamic Island
struct DownloadLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DownloadActivityAttributes.self) { context in
            // No custom background: the Lock Screen renders light backgrounds as yellowish glass with unreadable light gray text. Use the system background + semantic text colors
            LockScreenView(state: context.state, stale: context.isStale)
                .padding(16)
                // Tap to open the Downloads page
                .widgetURL(DownloadLiveActivity.downloadsURL)
        } dynamicIsland: { context in
            let state = context.state
            // Past the stale date without new progress (the app gets no run time in the background): progress fades with a not-updated hint
            let stale = context.isStale && state.active > 0
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 8) {
                        Ring(fraction: state.fraction, done: state.active == 0, paused: state.isPaused, failed: state.isFailed,
                             tint: state.islandTint, size: 26)
                            .opacity(stale ? 0.5 : 1)
                        Text(state.active > 0 ? "\(state.active)" : (state.isFailed ? "Failed" : (state.isPaused ? "Paused" : "Done")))
                            .font(.subheadline.weight(.semibold))
                    }
                    .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    // Time remaining is most useful: shown on top when known, speed below
                    VStack(alignment: .trailing, spacing: 2) {
                        if let eta = state.etaText, !stale {
                            Text(eta).font(.subheadline.weight(.medium)).monospacedDigit()
                        }
                        Text(Self.speed(state.speed)).font(state.etaText == nil || stale ? .subheadline : .caption)
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                    .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(state.title).font(.footnote).lineLimit(1).foregroundStyle(.secondary)
                        if stale {
                            Text("Progress not updated; open the app to check").font(.caption2).foregroundStyle(.secondary)
                        } else if !state.note.isEmpty {
                            Text(state.note).font(.caption2).foregroundStyle(.secondary)
                        }
                        if state.fraction >= 0 && state.active > 0 {
                            Bar(fraction: state.fraction, tint: state.islandTint, track: .white.opacity(0.15)).opacity(stale ? 0.5 : 1)
                        }
                    }
                    .padding(.horizontal, 4)
                }
            } compactLeading: {
                // The left edge right against the capsule's rounded corner gets clipped a little: inset a bit and make the ring slightly smaller
                Ring(fraction: state.fraction, done: state.active == 0, paused: state.isPaused, failed: state.isFailed,
                     tint: state.islandTint, size: 16)
                    .opacity(stale ? 0.5 : 1)
                    .padding(.leading, 4)
            } compactTrailing: {
                Text(state.compactText)
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(state.islandTint)
                    .opacity(stale ? 0.5 : 1)
                    .padding(.trailing, 2)
            } minimal: {
                Ring(fraction: state.fraction, done: state.active == 0, paused: state.isPaused, failed: state.isFailed,
                     tint: state.islandTint, size: 16)
                    .opacity(stale ? 0.5 : 1)
            }
            .keylineTint(state.islandTint)
            .widgetURL(Self.downloadsURL)
        }
    }

    static let downloadsURL = URL(string: "cloudn://downloads")

    static func speed(_ bytes: Int64) -> String {
        bytes > 0 ? ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) + "/s" : ""
    }
}

extension DownloadActivityAttributes.ContentState {
    /// No tasks in progress; what remains has failed (none paused)
    var isFailed: Bool { active == 0 && (failed ?? 0) > 0 }

    /// No tasks in progress but not all done (paused; in older versions' state, failures also count here)
    var isPaused: Bool { active == 0 && !note.isEmpty && !isFailed }

    /// Time remaining (same wording as the app's Downloads page): only with a speed and a known remaining size
    var etaText: String? {
        guard active > 0, speed > 0, let remaining, remaining > 0 else { return nil }
        let seconds = Double(remaining) / Double(speed)
        if seconds < 10 { return "Almost done" }
        if seconds < 60 { return "Less than 1 min left" }
        if seconds < 3600 { return "About \(Int((seconds / 60).rounded())) min left" }
        if seconds > 86400 * 2 { return "A long time left" }
        let h = Int(seconds / 3600)
        let m = Int((seconds - Double(h) * 3600) / 60)
        return m > 0 ? "About \(h) h \(m) min left" : "About \(h) h left"
    }

    /// Light / dark versions of the theme color; nil if never set (default clay)
    private var accentColors: (light: UIColor, dark: UIColor)? {
        let parts = (accent ?? "").split(separator: ",").compactMap { UInt32($0, radix: 16) }
        guard parts.count == 2 else { return nil }
        return (UIColor(hex: parts[0]), UIColor(hex: parts[1]))
    }

    /// Accent color on the Lock Screen: follows the app's theme color
    var lockTint: Color {
        guard let colors = accentColors else { return Palette.clay }
        return Color(UIColor { $0.userInterfaceStyle == .dark ? colors.dark : colors.light })
    }

    /// The Dynamic Island is always black: use the dark version of the theme color
    var islandTint: Color {
        accentColors.map { Color(uiColor: $0.dark) } ?? Palette.clayOnBlack
    }

    /// Dynamic Island right side: percentage if progress is known, otherwise speed, otherwise task count
    var compactText: String {
        if active == 0 { return isFailed ? "Failed" : (isPaused ? "Paused" : "Done") }
        if fraction >= 0 { return "\(Int(fraction * 100))%" }
        if speed > 0 { return ByteCountFormatter.string(fromByteCount: speed, countStyle: .file) }
        return "\(active)"
    }
}

/// Progress ring; becomes a checkmark when done, a pause symbol when paused, an exclamation mark on failure; with unknown progress only the base ring is drawn (no fake progress)
private struct Ring: View {
    let fraction: Double
    let done: Bool
    var paused = false
    var failed = false
    let tint: Color
    var size: CGFloat

    var body: some View {
        ZStack {
            Circle().stroke(tint.opacity(0.25), lineWidth: size * 0.13)
            if failed {
                Image(systemName: "exclamationmark").font(.system(size: size * 0.45, weight: .bold)).foregroundStyle(tint)
            } else if paused {
                Image(systemName: "pause.fill").font(.system(size: size * 0.38, weight: .bold)).foregroundStyle(tint)
            } else if done {
                Image(systemName: "checkmark").font(.system(size: size * 0.45, weight: .bold)).foregroundStyle(tint)
            } else {
                if fraction >= 0 {
                    Circle()
                        .trim(from: 0, to: max(0.04, min(1, fraction)))
                        .stroke(tint, style: StrokeStyle(lineWidth: size * 0.13, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                Image(systemName: "arrow.down").font(.system(size: size * 0.4, weight: .bold)).foregroundStyle(tint)
            }
        }
        .frame(width: size, height: size)
    }
}

/// Thin progress bar
private struct Bar: View {
    let fraction: Double
    let tint: Color
    let track: Color

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(track)
                Capsule().fill(tint).frame(width: max(4, geo.size.width * min(1, max(0, fraction))))
            }
        }
        .frame(height: 4)
    }
}

private struct LockScreenView: View {
    let state: DownloadActivityAttributes.ContentState
    /// Past the stale date without new progress (the app is in the background)
    var stale = false

    private var dimmed: Bool { stale && state.active > 0 }

    private var headline: String {
        if state.active > 0 { return state.active == 1 ? "Downloading 1 file" : "Downloading \(state.active) files" }
        if state.isFailed { return "Download failed" }
        return state.isPaused ? "Download paused" : "Download complete"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Ring(fraction: state.fraction, done: state.active == 0, paused: state.isPaused, failed: state.isFailed,
                     tint: state.active == 0 && !state.isPaused && !state.isFailed ? Palette.success : state.lockTint, size: 34)
                    .opacity(dimmed ? 0.5 : 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(headline).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                    if !state.title.isEmpty {
                        Text(state.title).font(.footnote).lineLimit(1).foregroundStyle(.secondary)
                    }
                    if dimmed {
                        Text("Progress not updated; open the app to check").font(.caption).lineLimit(1).foregroundStyle(.secondary)
                    } else if !state.note.isEmpty {
                        Text(state.note).font(.caption).lineLimit(1).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 2) {
                    if state.fraction >= 0 && state.active > 0 {
                        Text("\(Int(state.fraction * 100))%").font(.subheadline.weight(.semibold)).monospacedDigit().foregroundStyle(.primary)
                    }
                    if let eta = state.etaText, !dimmed {
                        Text(eta).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    }
                    Text(DownloadLiveActivity.speed(state.speed)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            if state.fraction >= 0 && state.active > 0 {
                Bar(fraction: state.fraction, tint: state.lockTint, track: Color.secondary.opacity(0.25))
                    .opacity(dimmed ? 0.5 : 1)
            }
            if state.finished > 0 {
                Text("\(state.finished) done").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}
