// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// "My Drive" entry: quota + root folder
struct MyDriveView: View {
    let platform: SharePlatform
    @Environment(AppModel.self) private var app
    @State private var quota: DriveQuota?

    var body: some View {
        if let manager = app.resolvers.manager(for: platform) {
            DriveFolderView(platform: platform, manager: manager, folderId: manager.driveRootId, title: platform.displayName, quota: quota)
                // .task runs again when returning from a subfolder: don't re-request if already fetched
                .task { if quota == nil { quota = await manager.quota() } }
        } else {
            ScrollView {
                EmptyStateCard(icon: .cloud, title: "Not Supported Yet", detail: "\(platform.displayName) doesn't support file management yet").padding(16)
            }
            .background(Color.paper)
        }
    }
}

/// A drive folder: browse, download, create folders, rename, move, delete, share
struct DriveFolderView: View {
    let platform: SharePlatform
    let manager: DriveManager
    let folderId: String
    let title: String
    var quota: DriveQuota?

    @Environment(AppModel.self) private var app
    @State private var items: [ShareFile] = []
    /// Counts as "loading" from the start: so "Empty Folder" doesn't flash before the first request
    @State private var loading = true
    /// Already loaded: don't re-request when returning from a subfolder (pull to refresh; refreshed automatically after changes and uploads)
    @State private var loaded = false
    /// Files whose download links are being fetched (prevents duplicate queuing from repeated taps; a spinner shows at the row end)
    @State private var fetching = Set<String>()
    @State private var errorMessage: String?
    @State private var naming: NamingTarget?
    @State private var nameText = ""
    @State private var moving: ShareFile?
    /// File whose share settings page is open (when the platform supports fine-grained share settings)
    @State private var sharing: ShareFile?
    @State private var deleting: ShareFile?
    @State private var busy = false
    @State private var query = ""
    @State private var importingFiles = false
    @State private var pickingMedia = false
    @State private var mediaItems: [PhotosPickerItem] = []
    @State private var preparingMedia = false

    private var uploader: DriveUploader? { app.resolvers.uploader(for: platform) }
    private var offline: DriveOfflineDownloader? { app.resolvers.offline(for: platform) }
    @State private var showingOffline = false
    @State private var mediaPreview: MediaPreviewItem?
    @State private var textPreview: TextPreviewItem?
    @State private var filePreview: RemoteFileItem?
    private var uploads: [UploadStore.Item] { app.uploads.items(in: platform, folder: folderId) }

    private var visibleItems: [ShareFile] {
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? items : items.filter { $0.name.localizedCaseInsensitiveContains(q) }
    }

    enum NamingTarget: Identifiable {
        case newFolder
        case rename(ShareFile)
        var id: String {
            switch self {
            case .newFolder: return "new"
            case .rename(let f): return "rename-" + f.fid
            }
        }
    }

    private var caps: DriveCapabilities { manager.driveCapabilities }

    var body: some View {
        List {
            if let quota, quota.total > 0 {
                Section {
                    QuotaBar(quota: quota)
                        .paperRow()
                }
            }
            if !uploads.isEmpty {
                Section {
                    ForEach(uploads) { UploadRow(item: $0).paperRow() }
                }
            }
            if let errorMessage {
                EmptyStateCard(icon: .warning, title: "Failed to Load", detail: errorMessage, actionTitle: "Retry") { Task { await load() } }.inList()
            } else if items.isEmpty && !loading && uploads.isEmpty {
                EmptyStateCard(icon: .folder, title: "Empty Folder", actionTitle: uploader != nil ? "Upload Files" : nil) { importingFiles = true }
                    .inList()
            } else if visibleItems.isEmpty && !query.isEmpty {
                EmptyStateCard(icon: .search, title: "No Matching Files", detail: "No files in this folder have names containing \"\(query)\"").inList()
            }
            ForEach(visibleItems) { item in
                row(item)
                .paperRow()
                .rowDialog("Delete \"\(item.name)\"?", isPresented: presenting($deleting) { $0.fid == item.fid },
                           message: "It can usually be recovered from the drive's recycle bin") {
                    Button("Delete", role: .destructive) { perform("Deleted") { try await manager.delete([item]) } }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .readableWidth()
        .background(Color.paper)
        .overlay { if loading && items.isEmpty { Spinner(size: 28) } }
        .refreshable { await load() }
        .searchable(text: $query, prompt: "Search in This Folder")
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if busy || preparingMedia {
                    Spinner()
                } else if caps.contains(.createFolder) || uploader != nil || offline != nil {
                    Menu {
                        if caps.contains(.createFolder) {
                            Button { nameText = ""; naming = .newFolder } label: { Label("New Folder", glyph: .folderPlus) }
                        }
                        if uploader != nil {
                            Button { importingFiles = true } label: { Label("Upload Files", glyph: .arrowUp) }
                            Button { pickingMedia = true } label: { Label("Upload Photos or Videos", glyph: .image) }
                        }
                        if offline != nil {
                            Divider()
                            Button { showingOffline = true } label: { Label("Offline Download", glyph: .magnet) }
                        }
                    } label: { Image(icon: .plus).foregroundStyle(Color.ink) }
                    .accessibilityLabel("New or Upload")
                }
            }
        }
        .documentPicker(isPresented: $importingFiles, types: [.item], multiple: true) { urls in
            guard !urls.isEmpty else { return }
            // The picker hands back temporary copies: delete after uploading
            let files: [(url: URL, temporary: Bool, scoped: Bool)] = urls.map { (url: $0, temporary: true, scoped: false) }
            app.uploads.enqueue(files, platform: platform, folderId: folderId)
        }
        .photosPicker(isPresented: $pickingMedia, selection: $mediaItems, matching: .any(of: [.images, .videos]),
                      preferredItemEncoding: .current)
        .onChange(of: mediaItems) { _, picked in
            guard !picked.isEmpty else { return }
            mediaItems = []
            exportMedia(picked)
        }
        .onChange(of: app.uploads.finishedRevision) { _, _ in Task { await load() } }
        .task {
            guard !loaded else { return }
            await load()
        }
        .alert(namingTitle, isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } })) {
            TextField("Name", text: $nameText)
            Button("Cancel", role: .cancel) {}
            Button("OK") { if let target = naming { commitName(target) } }
                .disabled(nameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .navigationDestination(isPresented: $showingOffline) {
            OfflineTasksView(platform: platform, folderId: folderId, folderTitle: title)
        }
        .fullScreenCover(item: $mediaPreview) { MediaPreviewView(item: $0) }
        .fullScreenCover(item: $filePreview) { RemoteFilePreview(item: $0) }
        .sheet(item: $textPreview) { TextPreviewView(item: $0) }
        .sheet(item: $sharing) { file in
            DriveShareSheet(manager: manager, file: file)
        }
        .sheet(item: $moving) { file in
            DriveFolderPicker(platform: platform, manager: manager, excluding: file.fid) { target, _ in
                perform("Moved") { try await manager.move([file], to: target) }
            }
        }
    }

    private var namingTitle: String {
        if case .rename = naming { return "Rename" }
        return "New Folder"
    }

    @ViewBuilder
    private func row(_ item: ShareFile) -> some View {
        Group {
            if item.isDirectory {
                NavigationLink {
                    DriveFolderView(platform: platform, manager: manager, folderId: item.fid, title: item.name)
                } label: { label(item) }
            } else {
                // Tapping previews what can be previewed (video / audio / image / text / documents), downloads the rest; the download button on the right downloads directly
                Button { open(item) } label: { label(item) }
                    .buttonStyle(.plain)
            }
        }
        .swipeActions(edge: .trailing) {
            if caps.contains(.delete) {
                // No destructive role: it triggers the list delete animation, dismissing the dialog right as it appears and bouncing the row back
                Button { deleting = item } label: { Label("Delete", glyph: .trash) }
                    .tint(Color.swipeDestructive)
            }
        }
        .contextMenu {
            if !item.isDirectory {
                if OnlinePreview.supports(item.name) {
                    Button { preview(item) } label: { Label("Preview", glyph: .eye) }
                }
                Button { download(item) } label: { Label("Download", glyph: .download) }
            }
            if caps.contains(.share) && !manager.shareAudienceOptions.isEmpty {
                Button { sharing = item } label: { Label("Share Settings…", glyph: .link) }
            } else if caps.contains(.share) {
                let options = manager.shareExpiryOptions
                if options.count > 1 {
                    Menu {
                        ForEach(options) { expiry in
                            Button(expiry.label) { share(item, expiry: expiry) }
                        }
                    } label: { Label("Create Share and Copy", glyph: .link) }
                } else {
                    Button { share(item, expiry: options.first ?? .forever) } label: { Label("Create Share and Copy", glyph: .link) }
                }
            }
            if caps.contains(.rename) {
                Button { nameText = item.name; naming = .rename(item) } label: { Label("Rename", glyph: .pencil) }
            }
            if caps.contains(.move) {
                Button { moving = item } label: { Label("Move To…", glyph: .move) }
            }
            if caps.contains(.delete) {
                Button(role: .destructive) { deleting = item } label: { Label("Delete", glyph: .trash) }
            }
        }
    }

    private func label(_ item: ShareFile) -> some View {
        HStack(spacing: 12) {
            FileIcon(name: item.name, isDirectory: item.isDirectory)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.name).lineLimit(2).truncationMode(.middle).foregroundStyle(Color.ink)
                HStack(spacing: 6) {
                    if !item.isDirectory && item.size > 0 { Text(ByteFormat.string(item.size)) }
                    if !item.modified.isEmpty { Text(FileRow.dateText(item.modified)) }
                }
                .font(.caption).foregroundStyle(Color.ink3)
            }
            Spacer(minLength: 0)
            if !item.isDirectory {
                // Same row-end download button as the share page: a circled download button that spins in place while fetching the link
                DownloadStateControl(item: nil, busy: fetching.contains(item.fid)) { download(item) }
            }
        }
        .contentShape(Rectangle())
    }

    private func load() async {
        loading = true
        errorMessage = nil
        defer { loading = false }
        do {
            let list = try await manager.listDrive(folderId)
            items = list.sorted { a, b in
                if a.isDirectory != b.isDirectory { return a.isDirectory }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
            loaded = true
        } catch {
            // Cancellation (e.g. leaving the page during pull-to-refresh) doesn't count as failure
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func open(_ file: ShareFile) {
        if OnlinePreview.supports(file.name) { preview(file) } else { download(file) }
    }

    /// Preview by type after fetching the direct link: media plays online / images shown, text viewed online, documents downloaded to a temp folder for the system preview
    private func preview(_ file: ShareFile) {
        guard !fetching.contains(file.fid) else { return }
        let kind = FileNames.kind(of: file.name)
        if kind == .document, file.size > RemoteFileItem.limit {
            app.show("The file is large; download it to view", error: true)
            return
        }
        fetching.insert(file.fid)
        Task {
            defer { fetching.remove(file.fid) }
            do {
                let link = try await manager.driveDownloadLink(file)
                switch kind {
                case .video, .audio, .image:
                    mediaPreview = MediaPreviewItem(url: link.url, headers: link.headers, title: file.name,
                                                    kind: kind == .image ? .image : (kind == .audio ? .audio : .video))
                case .text:
                    textPreview = TextPreviewItem(url: link.url, headers: link.headers, title: file.name)
                default:
                    filePreview = RemoteFileItem(url: link.url, headers: link.headers, name: file.name, size: file.size)
                }
            } catch {
                app.show(error.localizedDescription, error: true)
            }
        }
    }

    private func download(_ file: ShareFile) {
        guard !fetching.contains(file.fid) else { return }
        fetching.insert(file.fid)
        Task {
            defer { fetching.remove(file.fid) }
            do {
                let link = try await manager.driveDownloadLink(file)
                app.downloads.enqueue(link: link, platform: platform, folder: "", origin: nil,
                                      refresh: .drive(platform: platform, file: DriveFileRef(file)))
                app.show("Added to downloads")
            } catch {
                app.show(error.localizedDescription, error: true)
            }
        }
    }

    /// Photos / videos from the library are first exported to temp files (keeping the original name and format), then added to the upload queue
    private func exportMedia(_ picked: [PhotosPickerItem]) {
        preparingMedia = true
        Task {
            defer { preparingMedia = false }
            var files: [(url: URL, temporary: Bool, scoped: Bool)] = []
            for item in picked {
                do {
                    if let f = try await item.loadTransferable(type: PickedMediaFile.self) { files.append((f.url, true, false)) }
                } catch {
                    app.show("Failed to read the photo library file: \(error.localizedDescription)", error: true)
                }
            }
            if !files.isEmpty { app.uploads.enqueue(files, platform: platform, folderId: folderId) }
        }
    }

    private func share(_ file: ShareFile, expiry: ShareExpiry) {
        perform(nil) {
            let link = try await manager.createShare([file], expiry: expiry)
            Clipboard.copy(link.text)
            app.show(expiry.isForever ? "Share link copied" : "Share link copied · valid for \(expiry.label)")
        }
    }

    private func commitName(_ target: NamingTarget) {
        let name = nameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        switch target {
        case .newFolder: perform("Folder created") { try await manager.createFolder(name, in: folderId) }
        case .rename(let file): perform("Renamed") { try await manager.rename(file, to: name) }
        }
    }

    /// Run an operation: show a message and refresh the list on success, show the error on failure
    private func perform(_ success: String?, _ action: @escaping () async throws -> Void) {
        // The previous operation hasn't finished (repeated confirm taps, duplicate submits): don't stack another
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                try await action()
                if let success {
                    app.show(success)
                    await load()
                }
            } catch {
                app.show(error.localizedDescription, error: true)
            }
        }
    }
}

/// Choose a destination folder (for moving, offline download save location); the callback gives the folder id and name
struct DriveFolderPicker: View {
    let platform: SharePlatform
    let manager: DriveManager
    let excluding: String
    var actionVerb = "Move to"
    let onPick: (String, String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            PickerLevel(manager: manager, folderId: manager.driveRootId, title: platform.displayName, excluding: excluding,
                        actionVerb: actionVerb) { id, title in
                onPick(id, title)
                dismiss()
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
    }

    private struct PickerLevel: View {
        let manager: DriveManager
        let folderId: String
        let title: String
        let excluding: String
        let actionVerb: String
        let onPick: (String, String) -> Void
        @State private var folders: [ShareFile] = []
        @State private var loading = true
        @State private var loaded = false
        @State private var errorMessage: String?

        var body: some View {
            List {
                if let errorMessage {
                    EmptyStateCard(icon: .warning, title: "Failed to Load", detail: errorMessage, actionTitle: "Retry") {
                        Task { await load() }
                    }
                    .inList()
                } else if !loading && folders.filter({ $0.fid != excluding }).isEmpty {
                    EmptyStateCard(icon: .folder, title: "No Subfolders Here", detail: "You can \(actionVerb.lowercased()) the current folder").inList()
                }
                ForEach(folders.filter { $0.fid != excluding }) { folder in
                    NavigationLink {
                        PickerLevel(manager: manager, folderId: folder.fid, title: folder.name, excluding: excluding, actionVerb: actionVerb, onPick: onPick)
                    } label: {
                        HStack(spacing: 12) {
                            FileIcon(name: folder.name, isDirectory: true)
                            Text(folder.name).lineLimit(2).foregroundStyle(Color.ink)
                        }
                    }
                    .paperRow()
                }
            }
            .paperList()
            .overlay { if loading { Spinner(size: 28) } }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) {
                Button { onPick(folderId, title) } label: {
                    Label("\(actionVerb) \"\(title)\"", glyph: .move).lineLimit(1).frame(maxWidth: .infinity)
                }
                .buttonStyle(PillButtonStyle(kind: .primary))
                .floatingShadow()
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 8)
                .bottomBarBackdrop()
            }
            .task {
                // Don't re-request when returning from a lower level
                guard !loaded else { return }
                await load()
            }
        }

        private func load() async {
            loading = true
            errorMessage = nil
            defer { loading = false }
            do {
                folders = try await manager.listDrive(folderId).filter(\.isDirectory)
                loaded = true
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
            }
        }
    }
}

/// Quota bar: used / total, turns dark clay as a warning above 90%
struct QuotaBar: View {
    let quota: DriveQuota
    @Environment(\.dynamicTypeSize) private var typeSize

    private var ratio: Double { quota.total > 0 ? min(1, Double(quota.used) / Double(quota.total)) : 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // At accessibility sizes "left" moves to the next line
            AdaptiveStack(spacing: 4, rowAlignment: .firstTextBaseline) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(ByteFormat.string(quota.used)).font(.serif(20, relativeTo: .title3)).foregroundStyle(Color.ink)
                    Text("/ \(ByteFormat.string(quota.total))").font(.figures).foregroundStyle(Color.ink3)
                        .lineLimit(1).minimumScaleFactor(0.7)
                }
                if !typeSize.isAccessibilitySize { Spacer() }
                Text("\(ByteFormat.string(max(0, quota.total - quota.used))) left").font(.caption).foregroundStyle(Color.ink2)
            }
            ProgressLine(value: ratio, tint: ratio > 0.9 ? Color.clayInk : nil)
        }
        .padding(.vertical, 4)
    }
}

/// Photo export: the temp file the system gives is deleted after the callback, so copy it to our own temp folder first
struct PickedMediaFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .item) { received in
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("upload-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let target = dir.appendingPathComponent(received.file.lastPathComponent)
            try FileManager.default.copyItem(at: received.file, to: target)
            return PickedMediaFile(url: target)
        }
    }
}

/// An uploading row: stage + progress, cancelable; failed ones can be retried
struct UploadRow: View {
    @Environment(AppModel.self) private var app
    let item: UploadStore.Item

    private var statusText: String {
        switch item.status {
        case .waiting: return "Waiting to upload"
        case .failed(let message): return message
        case .cancelled: return "Cancelled"
        case .done: return "Done"
        case .running:
            switch item.phase {
            case .hashing: return "Verifying \(Int(item.fraction * 100))%"
            case .uploading: return "Uploading \(Int(item.fraction * 100))% · \(ByteFormat.string(item.size))"
            case .finishing: return "Waiting for the drive to process"
            }
        }
    }

    private var failed: Bool { if case .failed = item.status { return true }; return false }

    var body: some View {
        HStack(spacing: 12) {
            FileIcon(name: item.name)
            VStack(alignment: .leading, spacing: 6) {
                Text(item.name).lineLimit(1).truncationMode(.middle).font(.subheadline).foregroundStyle(Color.ink)
                if item.status == .running {
                    ProgressLine(value: item.phase == .finishing ? nil : item.fraction)
                }
                Text(statusText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(failed ? Color.clayInk : Color.ink3)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
            if failed {
                Button { app.uploads.retry(item.id) } label: { IconView(.refresh, size: 15) }
                    .buttonStyle(CircleIconButtonStyle(size: 32))
                    .accessibilityLabel("Retry")
            }
            Button { app.uploads.dismiss(item.id) } label: { IconView(.close, size: 13) }
                .buttonStyle(CircleIconButtonStyle(size: 32))
                .accessibilityLabel(failed ? "Remove" : "Cancel Upload")
        }
        .padding(.vertical, 4)
    }
}
