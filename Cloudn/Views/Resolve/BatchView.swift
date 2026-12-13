// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import SwiftUI

/// Batch resolve progress: shows waiting / resolving / added to downloads / failed for each item
struct BatchView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let job: BatchJob
    /// Open the failed item with web sniffing instead
    @State private var sniffing: SniffLink?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(job.items) { item in
                        HStack(spacing: 12) {
                            stateIcon(item.state)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.title.isEmpty ? item.url : item.title)
                                    .font(.subheadline).foregroundStyle(Color.ink).lineLimit(2)
                                if let detail = detail(item.state) {
                                    Text(detail).font(.caption).foregroundStyle(stateColor(item.state)).lineLimit(2)
                                }
                            }
                            Spacer(minLength: 0)
                            // Failed to resolve: play it in a web page and capture it directly
                            if case .failed = item.state {
                                Button("Web Sniff") { sniffing = SniffLink(url: item.url) }
                                    .font(.footnote)
                                    .buttonStyle(TextLinkButtonStyle())
                            }
                        }
                        .padding(.vertical, 2)
                        .accessibilityElement(children: .combine)
                    }
                    .paperRow()
                } header: {
                    // Summary + overall progress: see at a glance how far along it is
                    VStack(alignment: .leading, spacing: 8) {
                        Text(summary).font(.subheadline).foregroundStyle(Color.ink2)
                        ProgressLine(value: Double(job.doneCount + job.failedCount) / Double(max(1, job.items.count)))
                    }
                    .textCase(nil)
                    .padding(.bottom, 4)
                } footer: {
                    Text("Each item is added to downloads at the highest quality, and continues even if you leave this page.")
                }
            }
            .paperList()
            .safeAreaInset(edge: .bottom) {
                // Finished: go straight to Downloads
                if job.finished && job.doneCount > 0 {
                    Button {
                        app.selectedTab = .downloads
                        dismiss()
                    } label: {
                        Label { Text("View Downloads") } icon: { Image(icon: .download) }.frame(maxWidth: .infinity)
                    }
                    .buttonStyle(PillButtonStyle(kind: .primary))
                    .floatingShadow()
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .padding(.bottom, 8)
                    .bottomBarBackdrop()
                }
            }
            .fullScreenCover(item: $sniffing) { SnifferView(url: $0.url) }
            .navigationTitle(job.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    if job.running {
                        Button("Stop") { job.cancel() }
                    } else if job.failedCount > 0 {
                        Button("Retry Failed") { job.retryFailed(app: app) }
                    } else if !job.finished {
                        Button("Continue") { job.start(app: app) }
                    }
                }
            }
        }
    }

    private var summary: String {
        let total = job.items.count
        var text = "\(job.doneCount) / \(total) added to downloads"
        if job.failedCount > 0 { text += " · \(job.failedCount) failed" }
        if job.running { text += " · Resolving…" }
        return text
    }

    @ViewBuilder
    private func stateIcon(_ state: BatchJob.State) -> some View {
        switch state {
        case .waiting: IconView(.clock, size: 16).foregroundStyle(Color.ink3).frame(width: 22)
        case .parsing: Spinner(size: 16).frame(width: 22)
        case .added: IconView(.checkCircle, size: 16).foregroundStyle(Color.success).frame(width: 22)
        case .failed: IconView(.warning, size: 16).foregroundStyle(Color.clayInk).frame(width: 22)
        }
    }

    private func detail(_ state: BatchJob.State) -> String? {
        switch state {
        case .waiting: return nil
        case .parsing: return "Resolving…"
        case .added(let n): return n > 1 ? "Added to downloads · \(n) files" : "Added to downloads"
        case .failed(let message): return message
        }
    }

    private func stateColor(_ state: BatchJob.State) -> Color {
        if case .failed = state { return Color.clayInk }
        return Color.ink3
    }
}

/// Post link to open with web sniffing
private struct SniffLink: Identifiable {
    let url: String
    var id: String { url }
}
