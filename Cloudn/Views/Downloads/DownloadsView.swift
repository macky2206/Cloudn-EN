// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import SwiftUI
import UIKit

struct DownloadsView: View {
    @Environment(AppModel.self) private var app
    @State private var filter: Filter = .all
    @State private var previewURL: URL?
    @State private var selecting = false
    /// Files to export to the Files app (shows the system export UI when non-empty)
    @State private var exportURLs: [URL] = []
    @State private var selection = Set<UUID>()
    @State private var deleting: DownloadItem?
    @State private var confirmClear = false
    @State private var refreshing = Set<UUID>()
    /// Speed chart samples live in a separate observable object: only the summary card reads it, so per-second sampling doesn't redraw the whole list
    @State private var speed = SpeedSampler()
    /// Expanded groups
    @State private var expanded = Set<UUID>()
    /// The task whose debug info is being viewed
    @State private var debugging: DownloadItem?
    /// File info of completed tasks (for the long-press menu), cached per task so list refreshes don't hit the disk
    @State private var fileFacts = FileFactsCache()

    enum Filter: String, CaseIterable, Identifiable {
        case all = "All", active = "Active", done = "Completed", failed = "Failed"
        var id: String { rawValue }
    }

    private var items: [DownloadItem] {
        let all = app.downloads.items
        switch filter {
        case .all: return all
        case .active: return all.filter { $0.status != .completed }
        case .done: return all.filter { $0.status == .completed }
        case .failed: return all.filter { $0.status == .failed }
        }
    }

    /// Tasks from the same batch are grouped (ordered by first appearance); the rest get their own rows
    private var entries: [DownloadEntry] {
        var result: [DownloadEntry] = []
        var grouped: [UUID: [DownloadItem]] = [:]
        var order: [DownloadGroup] = []
        for item in items {
            if let group = item.request.group {
                if grouped[group.id] == nil {
                    order.append(group)
                    result.append(.group(group, []))
                }
                grouped[group.id, default: []].append(item)
            } else {
                result.append(.single(item))
            }
        }
        return result.map { entry in
            guard case .group(let g, _) = entry else { return entry }
            let members = grouped[g.id] ?? []
            // A batch with only one task left doesn't need collapsing
            return members.count == 1 ? .single(members[0]) : .group(g, members)
        }
    }

    /// One card per task: tap to open the file / pause / resume, swipe left to delete, swipe right to pause / resume, long press for all actions; tap to check in multi-select mode.
    /// The card background is drawn on the row content (not the list's row background), so the whole card moves with its rounded corners when swiping
    private func row(_ item: DownloadItem, inset: CGFloat = 0) -> some View {
        let on = selection.contains(item.id)
        let save = selecting ? nil : saveAction(item)
        return HStack(spacing: 12) {
            if selecting {
                SelectMark(on: on).transition(.move(edge: .leading).combined(with: .opacity))
            }
            DownloadRow(item: item, refreshing: refreshing.contains(item.id), showsControl: !selecting, save: save)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(on ? Color.claySoft.opacity(0.5) : Color.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(on ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.hairline), lineWidth: on ? 1.5 : 1)
        }
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 18, style: .continuous))
        .onTapGesture { selecting ? toggle([item.id]) : primaryAction(item) }
        // VoiceOver: read the whole card as one item, reporting "Selected" when multi-selecting
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selecting && on ? [.isButton, .isSelected] : [.isButton])
        .accessibilityAction { selecting ? toggle([item.id]) : primaryAction(item) }
        .accessibilityActions {
            if let save { Button(save.label, action: save.action) }
        }
        .contextMenu { menu(item) }
        .rowDialog(item.displayName, isPresented: presenting($deleting) { $0.id == item.id }) {
            if item.status == .completed {
                Button("Delete Task and File", role: .destructive) { app.downloads.remove(item, deleteFile: true) }
                Button("Delete Record Only") { app.downloads.remove(item, deleteFile: false) }
            } else {
                Button("Delete Task", role: .destructive) { app.downloads.remove(item, deleteFile: true) }
            }
        }
        // No destructive role: it makes the list play the "delete this row" animation immediately, the dialog disappears with the row, and the row bounces back overlapping other cards
        .modifier(SwipeAction(edge: .trailing, action: selecting ? nil : SwipeAction.Item(title: "Delete", glyph: .trash, tint: Color.swipeDestructive) {
            deleting = item
        }))
        .modifier(SwipeAction(edge: .leading, action: selecting ? nil : leadingAction(item)))
        .listRowInsets(EdgeInsets(top: 4, leading: 16 + inset, bottom: 4, trailing: 16))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    /// "Save" at the end of completed task rows: images / videos save to Photos, other files to Files; not offered for multi-file torrents (folders)
    private func saveAction(_ item: DownloadItem) -> DownloadRow.Save? {
        guard item.status == .completed, let facts = fileFacts.facts(for: item, resolve: { app.downloads.fileURL(item) }),
              !facts.isDirectory else { return nil }
        let url = facts.url
        if facts.canSaveToPhotos {
            return DownloadRow.Save(toPhotos: true, label: facts.isLivePhoto ? "Save as Live Photo" : "Save to Photos") {
                Task {
                    do { app.show(try await MediaTools.saveToPhotosSmart(url)) } catch { app.show(error.localizedDescription, error: true) }
                }
            }
        }
        return DownloadRow.Save(toPhotos: false, label: "Save to Files") { exportURLs = [url] }
    }

    /// Swipe right: "Pause" while downloading, "Resume" when paused / failed, nothing when completed (no empty swipe registered, so no misplaced button appears)
    private func leadingAction(_ item: DownloadItem) -> SwipeAction.Item? {
        if item.status.isActive {
            return SwipeAction.Item(title: "Pause", glyph: .pause, tint: Color.swipeNeutral) { app.downloads.pause(item) }
        }
        if item.needsFreshLink {
            return SwipeAction.Item(title: "Retry", glyph: .refresh, tint: Color.swipePositive) { refresh(item) }
        }
        if item.status == .paused || item.status == .failed {
            return SwipeAction.Item(title: "Resume", glyph: .play, tint: Color.swipePositive) { app.downloads.resume(item) }
        }
        return nil
    }

    /// A group's title card: tap to expand / collapse, member cards are slightly indented when expanded; tap the title to check the whole group in multi-select mode
    private func groupHeader(_ group: DownloadGroup, _ members: [DownloadItem]) -> some View {
        let open = expanded.contains(group.id)
        let ids = Set(members.map(\.id))
        let allOn = ids.isSubset(of: selection)
        return HStack(spacing: 12) {
            if selecting { SelectMark(on: allOn) }
            // Completed count and totals cover the whole group: the filter (like "Active") only decides which are listed when expanded, and shouldn't make the title say "0/2 completed"
            GroupHeader(title: group.title, items: app.downloads.itemsByGroup[group.id] ?? [])
            Spacer(minLength: 0)
            IconView(.chevronRight, size: 14)
                .foregroundStyle(Color.ink3)
                .rotationEffect(.degrees(open ? 90 : 0))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.hairline, lineWidth: 1) }
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 18, style: .continuous))
        .onTapGesture { tapGroup(group.id, ids: ids, allOn: allOn, open: open) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selecting && allOn ? [.isButton, .isSelected] : [.isButton])
        .accessibilityHint(selecting ? "" : (open ? "Collapse" : "Expand"))
        .accessibilityAction { tapGroup(group.id, ids: ids, allOn: allOn, open: open) }
        .contextMenu { groupMenu(members) }
        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func tapGroup(_ id: UUID, ids: Set<UUID>, allOn: Bool, open: Bool) {
        if selecting {
            if allOn { selection.subtract(ids) } else { selection.formUnion(ids) }
        } else {
            withAnimation(.snappy(duration: 0.25)) {
                if open { expanded.remove(id) } else { expanded.insert(id) }
            }
        }
    }

    @ViewBuilder
    private func groupMenu(_ members: [DownloadItem]) -> some View {
        Button { app.downloads.resume(members.filter { $0.status == .paused || $0.status == .failed }) } label: {
            Label("Resume All", glyph: .play)
        }
        Button { app.downloads.pause(members.filter(\.status.isActive)) } label: { Label("Pause All", glyph: .pause) }
        Menu {
            Button("Delete Tasks and Files", role: .destructive) { app.downloads.remove(members, deleteFile: true) }
            Button("Delete Records Only") { app.downloads.remove(members, deleteFile: false) }
        } label: { Label("Delete This Group", glyph: .trash) }
    }

    var body: some View {
        NavigationStack {
            List {
                if !app.downloads.items.isEmpty {
                    SummaryCard(items: app.downloads.items, sampler: speed)
                        .plainListRow(top: 4, bottom: 6)
                    filterChips
                        .plainListRow(top: 4, bottom: 8)
                }
                if items.isEmpty { emptyState.plainListRow(top: 0, bottom: 0) }
                ForEach(entries) { entry in
                    switch entry {
                    case .single(let item):
                        row(item)
                    case .group(let group, let members):
                        groupHeader(group, members)
                        if expanded.contains(group.id) {
                            ForEach(members) { row($0, inset: 14) }
                        }
                    }
                }
                Color.clear.frame(height: selecting ? 96 : 16).plainListRow(top: 0, bottom: 0)
            }
            .listStyle(.plain)
            #if DEBUG
            // Screenshot mode: show only active tasks and expand all groups (to see failed tasks in groups)
            .task {
                guard ScreenshotMode.screen == .downloadsGroup else { return }
                filter = .active
                for _ in 0..<50 where expanded.isEmpty {
                    expanded = Set(app.downloads.items.compactMap { $0.request.group?.id })
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            #endif
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 0)
            .readableWidth()
            .background(Color.paper)
            .navigationTitle("Downloads")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if selecting {
                        // Judge by the tasks under the current filter (selection may still hold tasks selected under another filter, or deleted ones)
                        let visible = Set(items.map(\.id))
                        let allOn = !visible.isEmpty && visible.isSubset(of: selection)
                        Button(allOn ? "Deselect All" : "Select All") {
                            if allOn { selection.subtract(visible) } else { selection.formUnion(visible) }
                        }
                        .disabled(visible.isEmpty)
                        Button("Done") { withAnimation(.snappy(duration: 0.25)) { selecting = false; selection = [] } }.fontWeight(.semibold)
                    } else {
                        Menu {
                            Button { withAnimation(.snappy(duration: 0.25)) { selecting = true } } label: { Label("Select", glyph: .checkCircle) }
                            Button { app.downloads.resumeAll() } label: { Label("Resume All", glyph: .play) }
                                .disabled(!app.downloads.items.contains { $0.status == .paused || $0.status == .failed })
                            Button { app.downloads.pauseAll() } label: { Label("Pause All", glyph: .pause) }
                                .disabled(!app.downloads.items.contains { $0.status.isActive })
                            Button(role: .destructive) { confirmClear = true } label: {
                                Label("Clear Completed Records", glyph: .trash)
                            }
                            .disabled(!app.downloads.items.contains { $0.status == .completed })
                        } label: { Image(icon: .more).foregroundStyle(Color.ink) }
                        .accessibilityLabel("More")
                        .disabled(app.downloads.items.isEmpty)
                        .rowDialog("Clear completed records?", isPresented: $confirmClear, message: "Only the list records are cleared; downloaded files are kept") {
                            Button("Clear Records", role: .destructive) { app.downloads.clearFinished() }
                        }
                    }
                }
            }
            .exportPicker(urls: $exportURLs) { done in
                guard done else { return }
                app.show("Saved to Files")
                withAnimation(.snappy(duration: 0.25)) { selecting = false; selection = [] }
            }
            .safeAreaInset(edge: .bottom) {
                if selecting {
                    selectionBar
                        .padding(.horizontal, 16)
                        .padding(.top, 6)
                        .padding(.bottom, 8)
                        .bottomBarBackdrop()
                }
            }
            .sensoryFeedback(.selection, trigger: selection)
            .task { await speed.run(app.downloads) }
            .fullScreenCover(item: Binding(get: { previewURL.map(IdentifiedURL.init) }, set: { previewURL = $0?.url })) { item in
                FilePreviewView(url: item.url)
            }
            .sheet(item: $debugging) { item in
                DownloadDebugView(itemId: item.id)
            }
        }
    }

    /// Floating action bar at the bottom when multi-selecting
    private var selectionBar: some View {
        let chosen = app.downloads.items.filter { selection.contains($0.id) }
        let canPause = chosen.contains { $0.status.isActive }
        let canResume = chosen.contains { $0.status == .paused || $0.status == .failed }
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(chosen.isEmpty ? "None selected" : "\(chosen.count) selected").font(.subheadline.weight(.semibold)).foregroundStyle(Color.ink)
                    .contentTransition(.numericText())
                let size = chosen.reduce(Int64(0)) { $0 + max(0, $1.totalBytes) }
                if size > 0 { Text(ByteFormat.string(size)).font(.figuresSmall).foregroundStyle(Color.ink3) }
            }
            Spacer(minLength: 0)
            let files = chosen.filter { $0.status == .completed }.compactMap { app.downloads.fileURL($0) }
            if !files.isEmpty {
                Button { exportURLs = files } label: { IconView(.folder, size: 16) }
                    .buttonStyle(CircleIconButtonStyle(size: 40))
                    .accessibilityLabel("Save to Files")
            }
            if canResume {
                Button { app.downloads.resume(chosen.filter { $0.status == .paused || $0.status == .failed }) } label: {
                    IconView(.play, size: 16)
                }
                .buttonStyle(CircleIconButtonStyle(size: 40))
                .accessibilityLabel("Resume Selected")
            }
            if canPause {
                Button { app.downloads.pause(chosen.filter(\.status.isActive)) } label: { IconView(.pause, size: 16) }
                    .buttonStyle(CircleIconButtonStyle(size: 40))
                    .accessibilityLabel("Pause Selected")
            }
            Menu {
                Button("Delete Tasks and Files", role: .destructive) { removeSelected(deleteFiles: true) }
                Button("Delete Records Only") { removeSelected(deleteFiles: false) }
            } label: {
                HStack(spacing: 6) { Image(icon: .trash); Text("Delete") }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.surface)
                    .padding(.horizontal, 16)
                    .frame(height: 40)
                    .background(Color.clayInk, in: Capsule())
            }
            .disabled(chosen.isEmpty)
            .opacity(chosen.isEmpty ? 0.5 : 1)
        }
        .padding(.leading, 18)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .background(Color.surface, in: Capsule())
        .overlay { Capsule().strokeBorder(Color.hairline, lineWidth: 1) }
        .floatingShadow()
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func toggle(_ ids: [UUID]) {
        for id in ids {
            if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
        }
    }

    private func removeSelected(deleteFiles: Bool) {
        let chosen = app.downloads.items.filter { selection.contains($0.id) }
        app.downloads.remove(chosen, deleteFile: deleteFiles)
        app.show("Deleted \(chosen.count) task" + (chosen.count == 1 ? "" : "s"))
        withAnimation(.snappy(duration: 0.25)) {
            selection = []
            selecting = false
        }
    }

    private var filterChips: some View {
        let all = app.downloads.items
        var completed = 0
        var failed = 0
        for item in all {
            if item.status == .completed { completed += 1 }
            else if item.status == .failed { failed += 1 }
        }
        let active = all.count - completed
        // At large sizes the capsules don't fit on one line: they scroll horizontally without truncating text
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                FilterChip(title: "All \(all.count)", selected: filter == .all) { filter = .all }
                FilterChip(title: "Active \(active)", selected: filter == .active) { filter = .active }
                FilterChip(title: "Completed \(completed)", selected: filter == .done) { filter = .done }
                // Only appears when there are failures: no need to dig through "Active" when many fail
                if failed > 0 || filter == .failed {
                    FilterChip(title: "Failed \(failed)", selected: filter == .failed) { filter = .failed }
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .sensoryFeedback(.selection, trigger: filter)
    }

    private var emptyTitle: String {
        switch filter {
        case .all: return "No downloads yet"
        case .active: return "No active tasks"
        case .done: return "No completed tasks yet"
        case .failed: return "No failed tasks"
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            IconView(.download, size: 28).foregroundStyle(Color.ink3)
            Text(emptyTitle)
                .font(.cardTitle)
                .foregroundStyle(Color.ink)
            if filter == .all {
                Text("Paste a link on the Resolve tab to get started").font(.footnote).foregroundStyle(Color.ink2)
                Button("Go to Resolve") { app.selectedTab = .resolve }
                    .buttonStyle(PillButtonStyle(kind: .secondary, height: 38))
                    .padding(.top, 4)
            } else {
                Button("View All Tasks") { filter = .all }
                    .buttonStyle(PillButtonStyle(kind: .secondary, height: 38))
                    .padding(.top, 4)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
    }

    private func primaryAction(_ item: DownloadItem) {
        switch item.status {
        case .completed:
            // When the file was deleted or moved by the Files app, explain instead of opening an empty preview
            guard let url = app.downloads.fileURL(item), FileManager.default.fileExists(atPath: url.path) else {
                app.show("File not found; it may have been moved or deleted", error: true)
                return
            }
            if url.hasDirectoryPath || Self.isDirectory(url) { Self.revealInFiles(url) } else { previewURL = url }
        case .running, .queued: app.downloads.pause(item)
        case .failed where item.needsFreshLink: refresh(item)
        case .paused, .failed: app.downloads.resume(item)
        case .merging: break
        }
    }

    @ViewBuilder
    private func menu(_ item: DownloadItem) -> some View {
        // File info is cached per task: the menu is built along with the list and can't hit the disk on every refresh
        if item.status == .completed, let facts = fileFacts.facts(for: item, resolve: { app.downloads.fileURL(item) }) {
            let url = facts.url
            if facts.isDirectory {
                Button { Self.revealInFiles(url) } label: { Label("Show in Files", glyph: .folder) }
            } else {
                Button { previewURL = url } label: { Label("Open", glyph: .eye) }
            }
            ShareLink(item: url) { Label("Share / Save to Files", glyph: .share) }
            if facts.canSaveToPhotos {
                Button {
                    Task {
                        do { app.show(try await MediaTools.saveToPhotosSmart(url)) } catch { app.show(error.localizedDescription, error: true) }
                    }
                } label: { Label(facts.isLivePhoto ? "Save as Live Photo" : "Save to Photos", glyph: .image) }
            }
        } else {
            if item.status.isActive {
                Button { app.downloads.pause(item) } label: { Label("Pause", glyph: .pause) }
            } else {
                Button { app.downloads.resume(item) } label: { Label("Resume", glyph: .play) }
            }
            if item.request.canRefresh {
                Button { refresh(item) } label: { Label("Refresh Direct Link and Resume", glyph: .refresh) }
            }
        }
        Button { Clipboard.copy(item.request.url); app.show("Download URL copied") } label: {
            Label("Copy Download URL", glyph: .link)
        }
        Button { debugging = item } label: { Label("Debug Info", glyph: .doc) }
        // Delete lives in a submenu: choosing a specific option is the confirmation, no extra dialog
        Menu {
            if item.status == .completed {
                Button("Delete Task and File", role: .destructive) { app.downloads.remove(item, deleteFile: true) }
                Button("Delete Record Only") { app.downloads.remove(item, deleteFile: false) }
            } else {
                Button("Delete Task", role: .destructive) { app.downloads.remove(item, deleteFile: true) }
            }
        } label: { Label("Delete", glyph: .trash) }
    }

    /// A finished multi-file torrent is a folder: QuickLook can't open it, so the Files app opens that location
    static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    static func revealInFiles(_ url: URL) {
        guard let target = URL(string: "shareddocuments://" + url.path) else { return }
        UIApplication.shared.open(target)
    }

    private func refresh(_ item: DownloadItem) {
        refreshing.insert(item.id)
        Task {
            defer { refreshing.remove(item.id) }
            do {
                try await app.downloads.refreshLink(item)
                app.show("Direct link refreshed")
            } catch {
                app.show(error.localizedDescription, error: true)
            }
        }
    }
}

/// File info cache for completed tasks: whether it's a folder, can be saved to Photos, is a Live Photo.
/// A plain class outside UI observation, so reads/writes while building menus don't trigger refreshes; re-checked when the file location changes (moved to an external folder)
@MainActor
final class FileFactsCache {
    struct Facts {
        let url: URL
        let isDirectory: Bool
        let canSaveToPhotos: Bool
        let isLivePhoto: Bool
    }

    private struct Entry {
        let location: String?
        let facts: Facts?
    }

    private var entries: [UUID: Entry] = [:]

    func facts(for item: DownloadItem, resolve: () -> URL?) -> Facts? {
        let location = item.outputPath ?? item.exportedTo
        if let entry = entries[item.id], entry.location == location { return entry.facts }
        let facts = resolve().map { url in
            let canSave = MediaTools.canSaveToPhotos(url)
            return Facts(url: url, isDirectory: DownloadsView.isDirectory(url), canSaveToPhotos: canSave,
                         isLivePhoto: canSave && LivePhoto.pair(for: url) != nil)
        }
        entries[item.id] = Entry(location: location, facts: facts)
        return facts
    }
}

/// Conditional swipe actions: no swipe registered in a direction without an action
private struct SwipeAction: ViewModifier {
    struct Item {
        let title: String
        let glyph: Glyph
        let tint: Color
        let run: () -> Void
    }

    let edge: HorizontalEdge
    let action: Item?

    func body(content: Content) -> some View {
        if let action {
            content.swipeActions(edge: edge, allowsFullSwipe: false) {
                Button(action: action.run) { Label(action.title, glyph: action.glyph) }
                    .tint(action.tint)
            }
        } else {
            content
        }
    }
}

private extension View {
    /// A row in a plain list without row background or separators, aligned left and right with the cards
    func plainListRow(top: CGFloat, bottom: CGFloat) -> some View {
        self
            .listRowInsets(EdgeInsets(top: top, leading: 16, bottom: bottom, trailing: 16))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }
}

enum DownloadEntry: Identifiable {
    case single(DownloadItem)
    case group(DownloadGroup, [DownloadItem])

    var id: String {
        switch self {
        case .single(let item): return item.id.uuidString
        case .group(let g, _): return "g-" + g.id.uuidString
        }
    }
}

/// Records total speed once per second for the speed chart; cleared when nothing is downloading
@MainActor
@Observable
final class SpeedSampler {
    private(set) var samples: [Double] = []

    func run(_ store: DownloadStore) async {
        while !Task.isCancelled {
            let running = store.items.filter { $0.status == .running }
            if running.isEmpty {
                if !samples.isEmpty { samples = [] }
            } else {
                samples.append(running.reduce(0) { $0 + $1.speed })
                if samples.count > 48 { samples.removeFirst(samples.count - 48) }
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }
}

/// Top summary: total speed, estimated time left, speed chart, overall progress
private struct SummaryCard: View {
    let items: [DownloadItem]
    let sampler: SpeedSampler

    var body: some View {
        let active = items.filter { $0.status.isActive }
        let speed = items.filter { $0.status == .running }.reduce(0) { $0 + $1.speed }
        let total = active.reduce(Int64(0)) { $0 + max(0, $1.totalBytes) }
        let received = active.reduce(Int64(0)) { $0 + $1.receivedBytes }
        let done = items.filter { $0.status == .completed }
        VStack(alignment: .leading, spacing: 12) {
            if active.isEmpty {
                HStack(alignment: .firstTextBaseline) {
                    Text(items.contains { $0.status == .failed } ? "Some tasks didn't finish" : "All done")
                        .font(.cardTitle)
                        .foregroundStyle(Color.ink)
                    Spacer()
                    Text("\(done.count) · \(ByteFormat.string(done.reduce(Int64(0)) { $0 + max(0, $1.totalBytes) }))")
                        .font(.figures)
                        .foregroundStyle(Color.ink2)
                }
            } else {
                HStack(alignment: .firstTextBaseline) {
                    Text(ByteFormat.speed(speed))
                        .font(.serif(26, relativeTo: .title))
                        .foregroundStyle(Color.ink)
                        .contentTransition(.numericText())
                        .animation(.snappy, value: speed)
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        let eta = speed > 0 && total > received ? Humanize.eta(Double(total - received) / speed) : ""
                        Text(eta.isEmpty ? "\(active.count) active" : eta).font(.subheadline.weight(.medium)).foregroundStyle(Color.ink)
                        if !eta.isEmpty { Text("\(active.count) active").font(.caption).foregroundStyle(Color.ink3) }
                    }
                }
                Sparkline(values: sampler.samples)
                    .frame(height: 40)
                if total > 0 {
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressLine(value: Double(received) / Double(total))
                        Text("\(ByteFormat.string(received)) / \(ByteFormat.string(total))").font(.figuresSmall).foregroundStyle(Color.ink3)
                    }
                }
            }
        }
        .padding(16)
        .card()
    }
}

/// Speed chart: total speed over the last few dozen seconds, with a light fill
private struct Sparkline: View {
    let values: [Double]

    var body: some View {
        GeometryReader { geo in
            let peak = max(values.max() ?? 0, 1)
            let points = values.enumerated().map { index, v in
                CGPoint(x: values.count > 1 ? geo.size.width * CGFloat(index) / CGFloat(values.count - 1) : geo.size.width,
                        y: geo.size.height * (1 - CGFloat(v / peak) * 0.9))
            }
            ZStack {
                if points.count > 1 {
                    Path { p in
                        p.move(to: CGPoint(x: points[0].x, y: geo.size.height))
                        points.forEach { p.addLine(to: $0) }
                        p.addLine(to: CGPoint(x: points[points.count - 1].x, y: geo.size.height))
                        p.closeSubpath()
                    }
                    .fill(.tint.opacity(0.10))
                    Path { p in p.addLines(points) }
                        .stroke(.tint, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                } else {
                    Path { p in
                        p.move(to: CGPoint(x: 0, y: geo.size.height - 1))
                        p.addLine(to: CGPoint(x: geo.size.width, y: geo.size.height - 1))
                    }
                    .stroke(Color.hairline, style: StrokeStyle(lineWidth: 1, dash: [3, 4]))
                }
            }
            .animation(.easeOut(duration: 0.6), value: values)
        }
        .accessibilityHidden(true)
    }
}

enum Humanize {
    /// Time left in plain words
    static func eta(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "" }
        if seconds < 10 { return "Almost done" }
        if seconds < 60 { return "Less than 1 min left" }
        if seconds < 3600 { return "About \(Int((seconds / 60).rounded())) min left" }
        if seconds > 86400 * 2 { return "A long time left" }
        let h = Int(seconds / 3600)
        let m = Int((seconds - Double(h) * 3600) / 60)
        return m > 0 ? "About \(h) h \(m) min left" : "About \(h) h left"
    }
}

/// Group title: name + completed count + overall progress
private struct GroupHeader: View {
    let title: String
    let items: [DownloadItem]

    var body: some View {
        let done = items.filter { $0.status == .completed }.count
        let failed = items.filter { $0.status == .failed }.count
        let total = items.reduce(Int64(0)) { $0 + max(0, $1.totalBytes) }
        let received = items.reduce(Int64(0)) { $0 + ($1.status == .completed ? max(0, $1.totalBytes) : $1.receivedBytes) }
        HStack(spacing: 12) {
            FileIcon(name: title, isDirectory: true)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.subheadline.weight(.medium)).foregroundStyle(Color.ink).lineLimit(1)
                if done < items.count {
                    ProgressLine(value: total > 0 ? min(1, Double(received) / Double(total)) : Double(done) / Double(max(1, items.count)))
                }
                HStack(spacing: 8) {
                    Text("\(done)/\(items.count) completed")
                    if failed > 0 { Text("\(failed) failed").foregroundStyle(Color.clayInk) }
                    if total > 0 { Text(ByteFormat.string(total)) }
                }
                .font(.figuresSmall)
                .foregroundStyle(Color.ink3)
            }
        }
        .padding(.vertical, 2)
    }
}

private struct IdentifiedURL: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

struct DownloadRow: View {
    /// Trailing action for completed tasks: save to Photos or Files
    struct Save {
        let toPhotos: Bool
        /// Full phrasing for VoiceOver and accessibility actions
        let label: String
        let action: () -> Void
    }

    let item: DownloadItem
    var refreshing = false
    var showsControl = true
    var save: Save?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(spacing: 12) {
            FileIcon(name: item.displayName, isDirectory: isFolder)
            VStack(alignment: .leading, spacing: 6) {
                Text(item.displayName)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Color.ink)
                if item.status != .completed {
                    if let fraction = item.fraction {
                        ProgressLine(value: fraction, tint: item.status == .paused ? Color.ink2 : (item.status == .failed ? Color.clayInk : nil))
                    } else if item.status == .running || item.status == .merging {
                        ProgressLine(value: nil)
                    }
                }
                // At accessibility sizes, status, source and size each get their own line
                AdaptiveStack(spacing: typeSize.isAccessibilitySize ? 2 : 6) {
                    Text(statusText).foregroundStyle(statusColor)
                        .fontWeight(isTransferring ? .medium : nil)
                        .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                        .minimumScaleFactor(0.85)
                        .layoutPriority(1)
                    // While downloading this line only shows speed and time left; the source shows when queued, paused, failed or completed
                    if !item.request.source.isEmpty && !isTransferring {
                        Text(typeSize.isAccessibilitySize ? item.request.source : "· \(item.request.source)").lineLimit(1).truncationMode(.tail)
                    }
                    if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                    Text(sizeText).monospacedDigit()
                        .lineLimit(1)
                        .fixedSize()
                }
                .font(.caption)
                .foregroundStyle(Color.ink3)
                if item.status == .failed, let message = item.errorMessage {
                    // Expired direct link: say that tapping retry fetches a new link automatically (the platform's message says to "resolve again", which isn't needed)
                    Text(item.needsFreshLink ? "\(message.prefix(8)) · Direct link expired; tap retry to fetch a new one" : message)
                        .font(.caption2).foregroundStyle(Color.clayInk).lineLimit(3)
                }
                if let exported = item.exportedTo {
                    Label("Moved to: \(exported)", glyph: .folder).font(.caption2).foregroundStyle(Color.ink3).lineLimit(2)
                }
            }
            if showsControl {
                if let save {
                    // The most common step after a download finishes goes at the row's end, no long press needed
                    Button(action: save.action) {
                        HStack(spacing: 4) {
                            IconView(save.toPhotos ? .image : .folder, size: 14)
                            Text("Save")
                        }
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(Color.ink)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 32)
                        .overlay { Capsule().strokeBorder(Color.hairline, lineWidth: 1) }
                        .expandedHitArea(6)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(save.label)
                } else {
                    DownloadStateControl(item: item, busy: refreshing || item.status == .merging) {}
                }
            }
        }
        .padding(.vertical, 4)
        // A light haptic when a task finishes while watching the Downloads page (the trailing becomes "Save" and the progress ring is gone, so it's on the whole row)
        .sensoryFeedback(.success, trigger: item.status) { old, new in DownloadStateControl.justCompleted(old, new) }
    }

    private var isTransferring: Bool { item.status == .running || item.status == .merging }

    /// Multi-file torrent: the result is a folder
    private var isFolder: Bool {
        item.outputPath?.hasSuffix("/") == true
    }

    private var statusText: String {
        if case .torrent = item.request.kind, item.status == .running {
            if item.totalBytes <= 0 { return "Getting torrent info · " + (item.note ?? "\(item.peers) peers connected") }
            let eta = item.totalBytes > item.receivedBytes && item.speed > 0
                ? " · " + Humanize.eta(Double(item.totalBytes - item.receivedBytes) / item.speed) : ""
            return ByteFormat.speed(item.speed) + " · \(item.peers) peers" + eta
        }
        switch item.status {
        case .queued: return "Queued"
        case .running:
            let eta = item.totalBytes > item.receivedBytes && item.speed > 0
                ? " · " + Humanize.eta(Double(item.totalBytes - item.receivedBytes) / item.speed) : ""
            if item.backgrounded { return "Downloading in background " + ByteFormat.speed(item.speed) }
            if item.segmentsTotal > 0 { return "Segments \(item.segmentsDone)/\(item.segmentsTotal)" }
            if case .dash = item.request.kind { return (item.phase == 0 ? "Video " : "Audio ") + ByteFormat.speed(item.speed) }
            return ByteFormat.speed(item.speed) + eta
        case .paused: return "Paused"
        case .merging: return "Merging"
        case .failed: return "Failed"
        case .completed: return item.finishedAt.map { $0.formatted(.relative(presentation: .named)) } ?? "Completed"
        }
    }

    private var statusColor: Color {
        switch item.status {
        case .failed: return Color.clayInk
        case .paused: return Color.ink2
        case .completed: return Color.ink3
        default: return Color.ink2
        }
    }

    private var sizeText: String {
        if item.status == .completed || item.totalBytes <= 0 {
            return item.receivedBytes > 0 ? ByteFormat.string(item.receivedBytes) : ""
        }
        if case .dash = item.request.kind { return ByteFormat.string(item.receivedBytes) }
        return "\(ByteFormat.string(item.receivedBytes)) / \(ByteFormat.string(item.totalBytes))"
    }
}
