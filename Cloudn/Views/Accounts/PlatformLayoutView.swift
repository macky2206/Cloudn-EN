// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import SwiftUI

/// Order and visibility of platforms on the "Me" tab, stored in UserDefaults (comma-separated rawValues)
enum PlatformLayout {
    enum Group: String, CaseIterable, Identifiable {
        case drives = "Drives", videos = "Video Platforms"
        var id: Self { self }
    }

    static func split(_ value: String) -> [String] { value.split(separator: ",").map(String.init) }
    static func join(_ kinds: some Sequence<AccountKind>) -> String { kinds.map(\.rawValue).joined(separator: ",") }

    /// Sort by the saved order; ones never seen (newly added platforms) keep their original order, placed after
    static func ordered(_ kinds: [AccountKind], by saved: String) -> [AccountKind] {
        var rank: [String: Int] = [:]
        for (i, raw) in split(saved).enumerated() where rank[raw] == nil { rank[raw] = i }
        return kinds.enumerated().sorted { a, b in
            (rank[a.element.rawValue] ?? 10_000 + a.offset) < (rank[b.element.rawValue] ?? 10_000 + b.offset)
        }.map(\.element)
    }

    /// What to show when never customized: signed-in ones; when none are signed in, the first 4 common ones (for both drives and video platforms), so it isn't empty and you can see what can be signed in to
    static func defaultPinned(_ kinds: [AccountKind], drives: Bool, hidden: [String], hasAccount: (AccountKind) -> Bool) -> [AccountKind] {
        let candidates = kinds.filter { !hidden.contains($0.rawValue) }
        let mine = candidates.filter(hasAccount)
        return mine.isEmpty ? Array(candidates.prefix(4)) : mine
    }
}

/// Sort & display: sort with the system list's drag handles (auto-scrolls at the edge); toggles decide whether each shows on the "Me" tab
struct PlatformLayoutView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var group: PlatformLayout.Group
    @State private var drives: [AccountKind] = []
    @State private var videos: [AccountKind] = []
    @State private var pinned: Set<AccountKind> = []
    @State private var loaded = false

    @AppStorage("accounts.driveOrder") private var driveOrder = ""
    @AppStorage("accounts.videoOrder") private var videoOrder = ""
    @AppStorage("accounts.drivePinned") private var drivePinned = ""
    @AppStorage("accounts.videoPinned") private var videoPinned = ""
    @AppStorage("accounts.drivePinnedSet") private var drivePinnedSet = false
    @AppStorage("accounts.videoPinnedSet") private var videoPinnedSet = false

    init(group: PlatformLayout.Group = .drives) {
        _group = State(initialValue: group)
    }

    private var items: Binding<[AccountKind]> { group == .drives ? $drives : $videos }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(items.wrappedValue) { row($0) }
                        .onMove { from, to in items.wrappedValue.move(fromOffsets: from, toOffset: to) }
                } header: {
                    HStack {
                        Text("Showing \(items.wrappedValue.filter(pinned.contains).count) / \(items.wrappedValue.count)")
                            .contentTransition(.numericText())
                        Spacer()
                        Text("Drag the handles on the right to reorder")
                    }
                } footer: {
                    Text(group == .drives
                         ? "Drives turned off don't show on the \"Me\" tab; login state is kept and resolving and downloads work as usual. Public shares from Lanzou Cloud, Lanzou Plus and GuangYa need no login; other drives can browse shares without login too."
                         : "Xiaohongshu and Zhihu require login; signing in to Douyin fetches all posts on a profile; signing in to X, Instagram, TikTok, Reddit and Facebook is optional and unlocks restricted content; other platforms need no login.")
                }
                .listRowBackground(Color.surface)
            }
            .environment(\.editMode, .constant(.active))
            .paperList()
            .animation(.snappy, value: group)
            .safeAreaInset(edge: .top, spacing: 0) {
                Picker("Category", selection: $group) {
                    ForEach(PlatformLayout.Group.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.paper)
            }
            .navigationTitle("Sort & Display")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Button { setAll(true) } label: { Label("Show All", systemImage: "eye") }
                        Button { setLoggedInOnly() } label: { Label("Show Signed-in Only", systemImage: "person.crop.circle.badge.checkmark") }
                        Divider()
                        Button { resetOrder() } label: { Label("Restore Default Order", systemImage: "arrow.counterclockwise") }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("More")
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .sensoryFeedback(.selection, trigger: pinned)
            .onAppear(perform: load)
            .onChange(of: drives) { save() }
            .onChange(of: videos) { save() }
            .onChange(of: pinned) { save() }
        }
    }

    private func row(_ kind: AccountKind) -> some View {
        let on = pinned.contains(kind)
        let account = app.accounts.accounts[kind]
        return HStack(spacing: 12) {
            PlatformTile(mark: .account(kind), size: 32, dimmed: !on)
            VStack(alignment: .leading, spacing: 2) {
                Text(kind.displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(on ? Color.ink : Color.ink2)
                Group {
                    if let account {
                        Text(app.accounts.isExpired(kind) ? "Login expired" : "Signed in · \(account.nickname)")
                            .foregroundStyle(app.accounts.isExpired(kind) ? Color.clayInk : Color.success)
                    } else {
                        Text("Not signed in").foregroundStyle(Color.ink3)
                    }
                }
                .font(.caption)
                .lineLimit(1)
            }
            Spacer(minLength: 8)
            Toggle("Show \(kind.displayName) on the \"Me\" tab", isOn: Binding(
                get: { on },
                set: { show in
                    withAnimation(.snappy) { if show { pinned.insert(kind) } else { pinned.remove(kind) } }
                }))
                .labelsHidden()
        }
        .padding(.vertical, 2)
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        let has: (AccountKind) -> Bool = { app.accounts.accounts[$0] != nil }
        drives = PlatformLayout.ordered(AccountKind.allCases.filter(\.isDrive), by: driveOrder)
        videos = PlatformLayout.ordered(AccountKind.allCases.filter { !$0.isDrive }, by: videoOrder)
        let d = drivePinnedSet ? drives.filter { PlatformLayout.split(drivePinned).contains($0.rawValue) }
            : PlatformLayout.defaultPinned(drives, drives: true, hidden: app.settings.hiddenDrives, hasAccount: has)
        let v = videoPinnedSet ? videos.filter { PlatformLayout.split(videoPinned).contains($0.rawValue) }
            : PlatformLayout.defaultPinned(videos, drives: false, hidden: [], hasAccount: has)
        pinned = Set(d + v)
    }

    private func save() {
        guard loaded else { return }
        driveOrder = PlatformLayout.join(drives)
        videoOrder = PlatformLayout.join(videos)
        drivePinned = PlatformLayout.join(drives.filter(pinned.contains))
        videoPinned = PlatformLayout.join(videos.filter(pinned.contains))
        drivePinnedSet = true
        videoPinnedSet = true
        // The old "Hidden drives" setting has been merged into this
        if !app.settings.hiddenDrives.isEmpty { app.settings.hiddenDrives = [] }
    }

    private func setAll(_ show: Bool) {
        withAnimation(.snappy) {
            for kind in items.wrappedValue { if show { pinned.insert(kind) } else { pinned.remove(kind) } }
        }
    }

    private func setLoggedInOnly() {
        withAnimation(.snappy) {
            for kind in items.wrappedValue {
                if app.accounts.accounts[kind] != nil { pinned.insert(kind) } else { pinned.remove(kind) }
            }
        }
    }

    private func resetOrder() {
        withAnimation(.snappy) {
            if group == .drives { drives = AccountKind.allCases.filter(\.isDrive) } else { videos = AccountKind.allCases.filter { !$0.isDrive } }
        }
    }
}
