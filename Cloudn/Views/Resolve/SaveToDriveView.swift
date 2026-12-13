// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import SwiftUI

/// Pick a destination folder in "My Drive" and save there
struct SaveToDriveView: View {
    let model: ShareBrowserModel
    let files: [ShareFile]
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var path: [Crumb] = []
    @State private var folders: [ShareFile] = []
    @State private var loading = false
    @State private var errorMessage: String?
    @State private var saving = false
    @State private var quota: DriveQuota?
    /// New folder: whether the input is shown, the name, and whether it's being created
    @State private var naming = false
    @State private var newName = ""
    @State private var creating = false

    /// Only platforms that can create folders in "My Drive" get the entry
    private var manager: DriveManager? {
        guard let manager = app.resolvers.manager(for: model.share.platform),
              manager.driveCapabilities.contains(.createFolder) else { return nil }
        return manager
    }

    /// Known size (folder sizes aren't available from the list, so they aren't counted)
    private var knownSize: Int64 { files.reduce(0) { $0 + ($1.isDirectory ? 0 : max(0, $1.size)) } }
    private var notEnoughSpace: Bool {
        guard let quota, quota.total > 0 else { return false }
        return knownSize > quota.total - quota.used
    }

    private var root: String { model.saver?.rootFolderId ?? "" }
    private var current: String { path.last?.id ?? root }
    private var platformName: String { model.share.platform.displayName }

    var body: some View {
        NavigationStack {
            List {
                if let quota, quota.total > 0 {
                    Section {
                        QuotaBar(quota: quota).paperRow()
                    } footer: {
                        if notEnoughSpace {
                            Text("Not enough free space: the selected files are about \(ByteFormat.string(knownSize))").foregroundStyle(Color.clayInk)
                        } else if knownSize > 0 {
                            Text("Selected files are about \(ByteFormat.string(knownSize))")
                        }
                    }
                }
                Section {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            Button { path = [] } label: {
                                HStack(spacing: 5) { IconView(.cloud, size: 14); Text("My Drive") }
                            }
                            .foregroundStyle(path.isEmpty ? Color.ink : Color.ink2)
                            .disabled(path.isEmpty)
                            ForEach(Array(path.enumerated()), id: \.offset) { index, crumb in
                                IconView(.chevronRight, size: 11).foregroundStyle(Color.ink3)
                                Button(crumb.name) { path = Array(path.prefix(index + 1)) }
                                    .lineLimit(1)
                                    .foregroundStyle(index == path.count - 1 ? Color.ink : Color.ink2)
                                    .disabled(index == path.count - 1)
                            }
                        }
                        .font(.subheadline.weight(.medium))
                        .buttonStyle(.borderless)
                    }
                    .paperRow()
                }
                if let errorMessage {
                    Section {
                        Label(errorMessage, glyph: .warning).foregroundStyle(Color.clayInk)
                        Button("Retry") { Task { await load() } }
                    }
                    .paperRow()
                } else if folders.isEmpty && !loading {
                    Section { Text("No subfolders here").foregroundStyle(Color.ink3) }.paperRow()
                } else {
                    Section {
                        ForEach(folders) { folder in
                            Button {
                                path.append(Crumb(id: folder.fid, name: folder.name))
                            } label: {
                                HStack(spacing: 12) {
                                    FileIcon(name: folder.name, isDirectory: true)
                                    Text(folder.name).lineLimit(2).foregroundStyle(Color.ink)
                                    Spacer(minLength: 0)
                                    IconView(.chevronRight, size: 14).foregroundStyle(Color.ink3)
                                }
                            }
                            .paperRow()
                        }
                    }
                }
            }
            .paperList()
            .listStyle(.insetGrouped)
            .overlay { if loading && folders.isEmpty { Spinner(size: 28) } }
            .navigationTitle("Save to \(platformName)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(saving) }
                if manager != nil {
                    ToolbarItem(placement: .primaryAction) {
                        Button { newName = ""; naming = true } label: { Image(icon: .folderPlus).foregroundStyle(Color.ink) }
                            .disabled(saving || creating || errorMessage != nil)
                            .accessibilityLabel("New Folder")
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button {
                    // Claim it synchronously first so repeated taps save only once
                    guard !saving else { return }
                    saving = true
                    Task { await save() }
                } label: {
                    HStack(spacing: 8) {
                        if saving { Spinner(size: 18, usesForeground: true) } else { Image(icon: .save) }
                        Text(saving ? "Saving…" : (notEnoughSpace ? "Space may be insufficient; save anyway" : "Save \(files.count) items to \"\(path.last?.name ?? "My Drive")\"")).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(PillButtonStyle(kind: .primary))
                .disabled(saving || errorMessage != nil)
                .floatingShadow()
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 8)
                .bottomBarBackdrop()
            }
            .alert("New Folder", isPresented: $naming) {
                TextField("Folder name", text: $newName)
                Button("Cancel", role: .cancel) {}
                Button("Create") { Task { await createFolder() } }
                    .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
            } message: {
                Text("Created in \"\(path.last?.name ?? "My Drive")\"; you can save into it right away")
            }
            .task(id: current) { await load() }
            .task { quota = await app.resolvers.manager(for: model.share.platform)?.quota() }
            .interactiveDismissDisabled(saving)
        }
    }

    private func load() async {
        guard let saver = model.saver else { return }
        let target = current
        loading = true
        errorMessage = nil
        // Clear the previous level's list when entering a new folder, so old folders can't be tapped while loading
        folders = []
        // Old requests superseded by a new folder don't touch the loading state: otherwise "No subfolders here" would flash while the new folder loads
        defer { if target == current { loading = false } }
        do {
            let list = try await saver.listFolders(target)
            guard target == current else { return }
            folders = list.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        } catch {
            guard target == current else { return }
            folders = []
            errorMessage = error.localizedDescription
        }
    }

    /// Create a folder in the current folder, then refresh and enter it
    private func createFolder() async {
        let name = newName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, let manager, !creating else { return }
        creating = true
        defer { creating = false }
        do {
            try await manager.createFolder(name, in: current)
            await load()
            if let made = folders.first(where: { $0.name == name }) {
                path.append(Crumb(id: made.fid, name: made.name))
            }
        } catch {
            app.show("Failed to create folder: \(error.localizedDescription)", error: true)
        }
    }

    private func save() async {
        saving = true
        defer { saving = false }
        do {
            try await model.save(files, to: current)
            app.show("Saved \(files.count) items to \(platformName) \"\(path.last?.name ?? "My Drive")\"")
            dismiss()
        } catch {
            app.show("Save failed: \(error.localizedDescription)", error: true)
        }
    }
}
