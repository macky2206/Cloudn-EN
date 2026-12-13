// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import SwiftUI

extension AppModel {
    /// Signed-in drives that support offline download (in the "Me" tab's display order)
    var offlineDrives: [SharePlatform] {
        let order = PlatformLayout.ordered(AccountKind.allCases.filter(\.isDrive),
                                           by: UserDefaults.standard.string(forKey: "accounts.driveOrder") ?? "")
        return order.compactMap { kind in
            guard accounts.accounts[kind] != nil, let platform = kind.drivePlatform, resolvers.offline(for: platform) != nil else { return nil }
            return platform
        }
    }
}

/// Offline task list: in-progress tasks refresh every few seconds; add from the top right
struct OfflineTasksView: View {
    let platform: SharePlatform
    let folderId: String
    let folderTitle: String

    @Environment(AppModel.self) private var app
    @State private var tasks: [OfflineTask] = []
    @State private var loading = true
    @State private var errorMessage: String?
    @State private var adding = false

    private var downloader: DriveOfflineDownloader? { app.resolvers.offline(for: platform) }
    private var hasRunning: Bool { tasks.contains { !$0.state.isFinished } }

    var body: some View {
        List {
            if let errorMessage, tasks.isEmpty {
                EmptyStateCard(icon: .warning, title: "Failed to Load", detail: errorMessage, actionTitle: "Retry") {
                    Task { await load() }
                }
                .inList()
            } else if !loading && tasks.isEmpty {
                EmptyStateCard(icon: .magnet, title: "No Offline Tasks Yet", detail: "Add a magnet or URL link and the drive's servers download it, without using your phone's data",
                               actionTitle: "Add Task") { adding = true }
                    .inList()
            }
            if !tasks.isEmpty {
                Section {
                    ForEach(tasks) { task in
                        row(task)
                            .paperRow()
                            .swipeActions {
                                Button { remove(task) } label: { Label("Delete", glyph: .trash) }.tint(Color.swipeDestructive)
                            }
                    }
                } footer: {
                    if let note = downloader?.offlineNote, !note.isEmpty { Text(note) }
                }
            }
        }
        .paperList()
        .readableWidth()
        .overlay { if loading && tasks.isEmpty { Spinner(size: 28) } }
        .refreshable { await load() }
        .navigationTitle("Offline Download")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { adding = true } label: { Image(icon: .plus) }
                    .accessibilityLabel("Add Offline Task")
            }
        }
        .sheet(isPresented: $adding, onDismiss: { Task { await load() } }) {
            AddOfflineTaskView(platform: platform, folderId: folderId, folderTitle: folderTitle)
        }
        // Poll while there are tasks in progress; stops automatically when leaving the page
        .task(id: hasRunning) {
            if tasks.isEmpty && loading { await load() }
            while hasRunning, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled else { break }
                await load()
            }
        }
    }

    private func row(_ task: OfflineTask) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                FileIcon(name: task.name, isDirectory: false)
                VStack(alignment: .leading, spacing: 3) {
                    Text(task.name).font(.subheadline).foregroundStyle(Color.ink).lineLimit(2)
                    Text(detail(task))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(stateColor(task.state))
                        .lineLimit(2)
                        .contentTransition(.numericText())
                }
                Spacer(minLength: 0)
                if case .done = task.state {
                    IconView(.checkCircle, size: 18).foregroundStyle(Color.success)
                }
            }
            if !task.state.isFinished, let progress = task.progress {
                ProgressLine(value: progress)
            }
        }
        .padding(.vertical, 4)
        .animation(.snappy, value: task.progress)
    }

    private func detail(_ task: OfflineTask) -> String {
        let size = task.size > 0 ? ByteFormat.string(task.size) : nil
        let state: String
        switch task.state {
        case .waiting: state = "Queued"
        case .running: state = task.progress.map { "Downloading \(Int(($0 * 100).rounded()))%" } ?? "Downloading"
        case .done: state = "Done, saved in the drive"
        case .failed(let reason): state = reason.isEmpty ? "Failed" : "Failed: \(reason)"
        }
        return [state, size].compactMap { $0 }.joined(separator: " · ")
    }

    private func stateColor(_ state: OfflineTaskState) -> Color {
        switch state {
        case .failed: return Color.clayInk
        case .done: return Color.success
        default: return Color.ink2
        }
    }

    private func load() async {
        guard let downloader else { return }
        defer { loading = false }
        do {
            let fresh = try await downloader.offlineTasks()
            if fresh != tasks { tasks = fresh }
            errorMessage = nil
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func remove(_ task: OfflineTask) {
        guard let downloader else { return }
        withAnimation(.snappy) { tasks.removeAll { $0.id == task.id } }
        Task {
            do {
                try await downloader.removeOfflineTasks([task.id])
            } catch {
                app.show(error.localizedDescription, error: true)
                await load()
            }
        }
    }
}

/// Add offline tasks: paste links (one per line) → choose drive and save location → submit
struct AddOfflineTaskView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

    @State private var platform: SharePlatform?
    @State private var folderId: String
    @State private var folderTitle: String
    @State private var links: String
    @State private var picking = false
    @State private var submitting = false
    @FocusState private var editing: Bool
    /// When entered from a drive folder, the drive is fixed and the drive picker is hidden
    private let fixedPlatform: Bool

    init(platform: SharePlatform? = nil, folderId: String? = nil, folderTitle: String? = nil, links: String = "") {
        _platform = State(initialValue: platform)
        _folderId = State(initialValue: folderId ?? "")
        _folderTitle = State(initialValue: folderTitle ?? "")
        _links = State(initialValue: links)
        fixedPlatform = platform != nil
    }

    private var downloader: DriveOfflineDownloader? { platform.flatMap { app.resolvers.offline(for: $0) } }
    private var manager: DriveManager? { platform.flatMap { app.resolvers.manager(for: $0) } }

    private var lines: [String] {
        links.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private var unsupported: [String] {
        guard let downloader else { return [] }
        return lines.filter { !downloader.acceptsOffline($0) }
    }

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Section {
                        TextField("Magnet links or URLs, one per line", text: $links, axis: .vertical)
                            .lineLimit(3...8)
                            .font(.mono)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .focused($editing)
                    } footer: {
                        if !unsupported.isEmpty {
                            Text("\(unsupported.count) links aren't supported for offline by \(platform?.displayName ?? "this drive") and will be skipped")
                                .foregroundStyle(Color.clayInk)
                        }
                    }

                    Section {
                        if !fixedPlatform {
                            Picker("Drive", selection: $platform) {
                                ForEach(app.offlineDrives) { p in
                                    Text(p.displayName).tag(Optional(p))
                                }
                            }
                        }
                        Button { picking = true } label: {
                            LabeledContent("Save To") {
                                HStack(spacing: 4) {
                                    Text(folderTitle.isEmpty ? "Root folder" : folderTitle).lineLimit(1)
                                    IconView(.chevronRight, size: 12)
                                }
                                .foregroundStyle(Color.ink2)
                            }
                        }
                        .foregroundStyle(Color.ink)
                        .disabled(manager == nil)
                    } footer: {
                        if let note = downloader?.offlineNote, !note.isEmpty { Text(note) }
                    }
                }
                .listRowBackground(Color.surface)
            }
            .paperList()
            .navigationTitle("Offline Download")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if submitting { Spinner() } else {
                        Button("Add") { submit() }
                            .disabled(downloader == nil || lines.count == unsupported.count)
                    }
                }
            }
            .sheet(isPresented: $picking) {
                if let platform, let manager {
                    DriveFolderPicker(platform: platform, manager: manager, excluding: "", actionVerb: "Save to") { id, title in
                        folderId = id
                        folderTitle = title
                    }
                }
            }
            .onAppear {
                if platform == nil { platform = app.offlineDrives.first }
                if links.isEmpty { editing = true }
            }
            .onChange(of: platform) { _, _ in
                // Switched drives: the save location goes back to the root folder
                guard !fixedPlatform else { return }
                folderId = ""
                folderTitle = ""
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .interactiveDismissDisabled(submitting)
    }

    private func submit() {
        guard let downloader, let platform, !submitting else { return }
        let targets = lines.filter(downloader.acceptsOffline)
        guard !targets.isEmpty else { return }
        let folder = folderId.isEmpty ? (manager?.driveRootId ?? "") : folderId
        submitting = true
        Task {
            defer { submitting = false }
            var added: [String] = []
            var failure: String?
            for link in targets {
                do {
                    let name = try await downloader.addOfflineTask(link, to: folder)
                    added.append(name ?? link)
                } catch {
                    failure = error.localizedDescription
                }
            }
            if added.isEmpty {
                app.show(failure ?? "Failed to add", error: true)
                return
            }
            let summary = added.count == 1 ? "Offline task added: \(added[0])" : "Added \(added.count) offline tasks"
            app.show(failure.map { "\(summary); \(targets.count - added.count) failed: \($0)" } ?? "\(summary); view them under \(platform.displayName) \"Offline Download\"",
                     error: failure != nil)
            dismiss()
        }
    }
}
