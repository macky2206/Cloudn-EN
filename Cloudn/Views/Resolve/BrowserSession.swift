// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import SwiftUI
import WebKit

@MainActor
@Observable
final class BrowserSession {
    private static let key = "browser.openTabs"
    private(set) var tabs: BrowserTabs
    private(set) var browser: SnifferBrowser
    var showingTabs = false
    @ObservationIgnored private var inactive: [(UUID, SnifferBrowser)] = []
    @ObservationIgnored private let persistent: Bool

    init(url: String, demo: SnifferBrowser? = nil) {
        persistent = demo == nil
        let saved = demo == nil ? UserDefaults.standard.data(forKey: Self.key) : nil
        let restored = BrowserTabs(saved: saved, opening: url)
        tabs = restored
        let address = restored.pages.first { $0.id == restored.selected }?.address ?? BrowserAddress.home
        browser = demo ?? SnifferBrowser(url: address)
        save()
    }

    private func save() {
        guard persistent, let data = try? JSONEncoder().encode(tabs) else { return }
        UserDefaults.standard.set(data, forKey: Self.key)
    }

    func remember(_ page: SnifferBrowser) {
        guard page === browser, persistent else { return }
        tabs.update(address: page.currentURL, title: page.title)
        save()
    }

    func change(_ edit: (inout BrowserTabs) -> Void) {
        guard !browser.recording, !browser.savingRecording else { return }
        let previous = tabs.selected
        tabs.update(address: browser.currentURL, title: browser.title)
        edit(&tabs)
        let remaining = Set(tabs.pages.map(\.id))
        inactive.removeAll { id, page in
            guard !remaining.contains(id) else { return false }
            page.shutdown()
            return true
        }
        save()
        guard previous != tabs.selected else { return }
        if remaining.contains(previous) {
            browser.webView.pauseAllMediaPlayback(completionHandler: nil)
            inactive.append((previous, browser))
        } else {
            browser.shutdown()
        }
        if let i = inactive.firstIndex(where: { $0.0 == tabs.selected }) {
            browser = inactive.remove(at: i).1
            browser.syncAdRules()
        } else if let tab = tabs.pages.first(where: { $0.id == tabs.selected }) {
            browser = SnifferBrowser(url: tab.address)
        }
        // Keep two recent background pages warm. Older tabs reload on demand.
        while inactive.count > 2 { inactive.removeFirst().1.shutdown() }
    }

    func shutdown() {
        remember(browser)
        browser.shutdown()
        for (_, page) in inactive { page.shutdown() }
        inactive.removeAll()
    }
}

struct BrowserTabsView: View {
    let session: BrowserSession
    @State private var confirmClose = false

    var body: some View {
        NavigationStack {
            List {
                ForEach(session.tabs.pages) { tab in
                    HStack(spacing: 12) {
                        Button {
                            session.change { $0.select(tab.id) }
                            session.showingTabs = false
                        } label: {
                            HStack {
                                Image(systemName: session.tabs.selected == tab.id ? "checkmark.circle.fill" : "globe")
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(tab.title.isEmpty ? (URL(string: tab.address)?.host ?? tab.address) : tab.title)
                                        .foregroundStyle(Color.ink).lineLimit(2)
                                    Text(tab.address).font(.caption).foregroundStyle(Color.ink2)
                                        .lineLimit(1).truncationMode(.middle)
                                }
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .accessibilityAddTraits(session.tabs.selected == tab.id ? .isSelected : [])
                        Button { session.change { $0.close(tab.id) } } label: {
                            Image(systemName: "xmark").frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("Close Tab")
                    }
                    .buttonStyle(.borderless)
                    .listRowBackground(Color.surface)
                }
            }
            .paperList()
            .navigationTitle("Tabs (\(session.tabs.pages.count))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Close All", role: .destructive) { confirmClose = true }
                }
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { session.showingTabs = false } }
                ToolbarItem(placement: .bottomBar) {
                    Button {
                        session.change { $0.add() }
                        session.showingTabs = false
                    } label: { Label("New Tab", systemImage: "plus") }
                }
            }
            .alert("Close all tabs?", isPresented: $confirmClose) {
                Button("Close All", role: .destructive) {
                    session.change { $0 = BrowserTabs(saved: nil, opening: BrowserAddress.home) }
                    session.showingTabs = false
                }
                Button("Cancel", role: .cancel) {}
            }
        }
    }
}
