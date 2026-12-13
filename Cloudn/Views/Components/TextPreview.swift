// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import SwiftUI
import UIKit

struct TextPreviewItem: Identifiable {
    let id = UUID()
    let url: String
    let headers: [String: String]
    let title: String
}

/// View text files in a drive online: only the first 2MB is fetched; if UTF-8 fails, retry as GB18030 (common for Chinese txt files)
struct TextPreviewView: View {
    let item: TextPreviewItem
    @Environment(\.dismiss) private var dismiss
    @State private var text: String?
    @State private var truncated = false
    @State private var error: String?
    @State private var copied = 0

    static let limit = 2 * 1024 * 1024

    var body: some View {
        NavigationStack {
            Group {
                if let text {
                    // Large text goes to UITextView: it only lays out the visible part, so even several MB doesn't stutter
                    VStack(alignment: .leading, spacing: 0) {
                        if truncated {
                            Label("Large file; showing only the first 2MB", glyph: .warning)
                                .font(.footnote)
                                .foregroundStyle(Color.ink3)
                                .padding(.horizontal, 16)
                                .padding(.top, 12)
                        }
                        ReadOnlyTextView(text: text)
                    }
                } else if let error {
                    ScrollView {
                        EmptyStateCard(icon: .warning, title: "Can't Open", detail: error, actionTitle: "Retry") {
                            self.error = nil
                            Task { await load() }
                        }
                        .padding(16)
                    }
                } else {
                    VStack(spacing: 12) {
                        Spinner(size: 26)
                        Text("Reading…").font(.footnote).foregroundStyle(Color.ink2)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(Color.paper)
            .navigationTitle(item.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                if let text {
                    ToolbarItem(placement: .primaryAction) {
                        Button { Clipboard.copy(text); copied += 1 } label: { Image(icon: .paste) }
                            .accessibilityLabel("Copy All")
                            .sensoryFeedback(.success, trigger: copied)
                    }
                }
            }
        }
        .task { await load() }
    }

    private func load() async {
        do {
            let r = try await HTTPClient.fetchPrefix(item.url, headers: item.headers.map { ($0.key, $0.value) }, limit: Self.limit)
            guard (200..<300).contains(r.status) else { throw CloudnError("Failed to read (HTTP \(r.status))") }
            truncated = r.partial
            // Encoding detection tries decoding the whole data several times, so do it in the background
            let data = Data(r.data)
            text = await Task.detached(priority: .userInitiated) { Self.decode(data) }.value
        } catch {
            self.error = error.localizedDescription
        }
    }

    nonisolated static func decode(_ data: Data) -> String {
        if let s = String(data: data, encoding: .utf8) { return s }
        // The truncation point may split a multi-byte character: drop a few trailing bytes and retry
        for cut in 1...3 where data.count > cut {
            if let s = String(data: data.dropLast(cut), encoding: .utf8) { return s }
        }
        let gb = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if let s = String(data: data, encoding: gb) { return s }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Read-only text view (UITextView): selectable and copyable, lays out on demand, and scrolls smoothly even for large text
struct ReadOnlyTextView: UIViewRepresentable {
    let text: String
    var monospaced = true

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.dataDetectorTypes = []
        view.backgroundColor = .clear
        view.textColor = .cloudnInk
        view.alwaysBounceVertical = true
        view.adjustsFontForContentSizeCategory = true
        view.textContainerInset = UIEdgeInsets(top: 12, left: 11, bottom: 24, right: 11)
        apply(to: view, coordinator: context.coordinator)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        apply(to: view, coordinator: context.coordinator)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var text: String?
        var monospaced: Bool?
    }

    /// Reassign only when the content or font changes (resetting the whole text isn't cheap)
    private func apply(to view: UITextView, coordinator: Coordinator) {
        if coordinator.monospaced != monospaced {
            coordinator.monospaced = monospaced
            let base = monospaced ? UIFont.monospacedSystemFont(ofSize: 13, weight: .regular) : UIFont.systemFont(ofSize: 15)
            view.font = UIFontMetrics(forTextStyle: monospaced ? .footnote : .body).scaledFont(for: base)
        }
        if coordinator.text != text {
            coordinator.text = text
            view.text = text
        }
    }
}
