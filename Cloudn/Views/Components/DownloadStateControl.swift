// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import SwiftUI

/// Download button at the row end: a download button when not downloaded, a spinner while fetching the link, a progress ring while downloading (tap to pause / resume), a checkmark when done, retry on failure
struct DownloadStateControl: View {
    @Environment(AppModel.self) private var app
    let item: DownloadItem?
    var busy = false
    var size: CGFloat = 32
    let start: () -> Void
    /// Re-fetching the link for a task whose direct link expired
    @State private var refreshing = false

    var body: some View {
        Group {
            if busy || refreshing {
                ProgressRing(value: nil, size: size - 6, glyph: false)
            } else if let item {
                switch item.status {
                case .completed:
                    IconView(.checkCircle, size: size * 0.7)
                        .foregroundStyle(Color.success)
                        .accessibilityLabel("Downloaded")
                case .failed:
                    Button { retry(item) } label: { IconView(.refresh, size: size * 0.55) }
                        .buttonStyle(CircleIconButtonStyle(size: size, foreground: Color.clayInk))
                        .accessibilityLabel("Download failed, retry")
                default:
                    Button {
                        if item.status == .paused { app.downloads.resume(item) } else { app.downloads.pause(item) }
                    } label: {
                        ProgressRing(value: item.fraction, size: size - 4, paused: item.status == .paused)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(item.status == .paused ? "Resume Download" : "Pause Download")
                }
            } else {
                Button(action: start) { IconView(.download, size: size * 0.53) }
                    .buttonStyle(CircleIconButtonStyle(size: size))
                    .accessibilityLabel("Download")
            }
        }
        .frame(width: max(size, 44), height: max(size, 44))
        .animation(.snappy(duration: 0.25), value: item?.status)
        .animation(.snappy(duration: 0.25), value: busy)
        // Watched it finish: a gentle tap the moment it completes
        .sensoryFeedback(.success, trigger: item?.status) { old, new in Self.justCompleted(old, new) }
    }

    /// Just changed from another state to "completed" (a separate function: inside a closure in the modifier chain, the compiler's type inference is too slow)
    static func justCompleted(_ old: DownloadStatus?, _ new: DownloadStatus?) -> Bool {
        guard let old, let new else { return false }
        return old != .completed && new == .completed
    }

    /// Expired direct links are re-fetched before continuing; other failures (network, etc.) retry with the original URL as before
    private func retry(_ item: DownloadItem) {
        guard item.needsFreshLink else {
            app.downloads.resume(item)
            return
        }
        refreshing = true
        Task {
            defer { refreshing = false }
            do {
                try await app.downloads.refreshLink(item)
                app.show("Direct link re-fetched")
            } catch {
                app.show(error.localizedDescription, error: true)
            }
        }
    }
}

extension DownloadItem {
    /// Failed tasks whose direct link expired (HTTP 403 / 404 / 410 / 412, same check as AppModel.didFail's automatic link refresh) and whose link can be re-fetched:
    /// retrying needs a new direct link, since the old URL would fail again
    var needsFreshLink: Bool {
        guard status == .failed, request.canRefresh, let message = errorMessage else { return false }
        return ["HTTP 403", "HTTP 404", "HTTP 410", "HTTP 412"].contains { message.hasPrefix($0) }
    }
}

/// Multi-select dot
struct SelectMark: View {
    let on: Bool
    var size: CGFloat = 22
    var body: some View {
        ZStack {
            // Unselected circles use the tertiary ink color (about 5:1 on cards); the hairline color is nearly invisible on cards
            Circle().strokeBorder(on ? Color.clear : Color.ink3, lineWidth: 1.5)
            if on {
                Circle().fill(.tint)
                Image(icon: .check).resizable().scaledToFit().frame(width: size * 0.5, height: size * 0.5)
                    .modifier(OnAccentForeground(fallback: nil))
            }
        }
        .frame(width: size, height: size)
        .animation(.spring(response: 0.25, dampingFraction: 0.6), value: on)
        .accessibilityHidden(true)
    }
}
