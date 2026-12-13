// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

extension UTType {
    static let torrent = UTType(importedAs: "org.bittorrent.torrent")
}

/// The magnet link to open (from the input box or an imported .torrent file)
struct TorrentTarget: Hashable, Identifiable {
    let magnet: MagnetLink
    var id: String { magnet.hexHash }
}

/// Magnet / torrent: ask peers for torrent info first, list files to select, then download
struct TorrentView: View {
    @Environment(AppModel.self) private var app
    let target: TorrentTarget
    @State private var selected = Set<Int>()
    @State private var offlining = false
    /// The nav bar shows the title only after the title block scrolls off screen
    @State private var headerHidden = false
    private static let space = "torrent.scroll"

    /// Lookup runs at the app level: leaving this page doesn't interrupt it; come back to keep watching
    private var status: TorrentFetchStore.Status { app.torrents.status(target.magnet) }
    private var info: TorrentInfo? { status.info }
    private var errorMessage: String? { status.error }
    private var peers: (connected: Int, known: Int) { (status.connected, status.known) }
    private var note: String { status.note }

    private var files: [TorrentFile] { info?.visibleFiles ?? [] }
    private var selectedSize: Int64 { files.reduce(0) { selected.contains($1.id) ? $0 + $1.length : $0 } }
    private var title: String {
        if let info { return info.name }
        return target.magnet.displayName.isEmpty ? "Magnet link" : target.magnet.displayName
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                if !app.offlineDrives.isEmpty { offlineCard }
                if let info {
                    fileSection(info)
                } else if let errorMessage {
                    EmptyStateCard(icon: .warning, title: "Couldn't Get Torrent Info", detail: errorMessage, actionTitle: "Retry") {
                        app.torrents.start(target.magnet)
                    }
                } else {
                    loadingCard
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 96)
            .readableWidth()
        }
        .coordinateSpace(name: Self.space)
        .background(Color.paper)
        .onPreferenceChange(HeaderOffsetKey.self) { y in
            let hidden = y < 0
            if hidden != headerHidden { headerHidden = hidden }
        }
        .navigationTitle(headerHidden ? title : "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button { Clipboard.copy(target.magnet.uri); app.show("Magnet link copied") } label: {
                        Label { Text("Copy Magnet Link") } icon: { Image(icon: .link) }
                    }
                    // Goes through Clipboard: so the Resolve page won't treat the just-copied info hash as "a link on the clipboard" and prompt
                    Button { Clipboard.copy(target.magnet.hexHash); app.show("Info hash copied") } label: {
                        Label { Text("Copy Info Hash") } icon: { Image(icon: .tag) }
                    }
                } label: { Image(icon: .more).foregroundStyle(Color.ink) }
                .accessibilityLabel("More")
            }
        }
        .safeAreaInset(edge: .bottom) {
            if info != nil {
                bottomBar
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .padding(.bottom, 8)
                    .readableWidth()
                    .bottomBarBackdrop()
            }
        }
        .liftsToast()
        .sheet(isPresented: $offlining) { AddOfflineTaskView(links: target.magnet.uri) }
        .sensoryFeedback(.selection, trigger: selected)
        .onAppear {
            // Recorded in "Recent" as soon as it opens: even if you leave before torrent info arrives, you can find it again from the Resolve page
            if info == nil { app.bookmarks.record(title: title, text: target.magnet.uri, source: "Magnet link") }
            app.torrents.start(target.magnet)
            if let info, selected.isEmpty { selected = Set(info.visibleFiles.map(\.id)) }
        }
        .onChange(of: info?.hexHash) { _, _ in
            guard let info else { return }
            selected = Set(info.visibleFiles.map(\.id))
            app.bookmarks.record(title: info.name, text: target.magnet.uri, source: "Magnet link")
        }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                PlatformGlyph(mark: .magnet, size: 15)
                Text("Magnet link")
                if let info {
                    Text("·")
                    Text(ByteFormat.string(info.totalLength))
                    Text("·")
                    Text("\(info.visibleFiles.count) files")
                }
            }
            .font(.footnote)
            .foregroundStyle(Color.ink2)
            Text(title)
                .font(.serif(22, relativeTo: .title2))
                .foregroundStyle(Color.ink)
                .textSelection(.enabled)
                .lineLimit(4)
            Text(target.magnet.hexHash)
                .font(.monoSmall)
                .foregroundStyle(Color.ink3)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
        .padding(.horizontal, 4)
        .background {
            GeometryReader { geo in
                Color.clear.preference(key: HeaderOffsetKey.self, value: geo.frame(in: .named(Self.space)).maxY)
            }
        }
    }

    /// When signed in to drives supporting offline download: hand it to the drive's servers, no waiting for peers and no phone data used
    private var offlineCard: some View {
        Button { offlining = true } label: {
            HStack(spacing: 12) {
                IconView(.cloud, size: 20)
                    .foregroundStyle(Color.clayInk)
                    .frame(width: 36, height: 36)
                    .background(Color.claySoft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Offline to Drive").font(.subheadline.weight(.semibold)).foregroundStyle(Color.ink)
                    Text("Downloaded by " + app.offlineDrives.prefix(3).map(\.displayName).joined(separator: ", ") + ", without using phone data")
                        .font(.caption).foregroundStyle(Color.ink3).lineLimit(1)
                }
                Spacer(minLength: 0)
                IconView(.chevronRight, size: 13).foregroundStyle(Color.ink3)
            }
            .padding(12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .card()
    }

    private var loadingCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Spinner(size: 18)
                Text("Getting torrent info from peers").font(.subheadline.weight(.medium)).foregroundStyle(Color.ink)
            }
            Text(peers.known == 0 ? "Looking for peers via DHT and trackers…" : "\(peers.connected) peers connected · \(peers.known) discovered")
                .font(.footnote.monospacedDigit())
                .foregroundStyle(Color.ink2)
                .contentTransition(.numericText())
            if !note.isEmpty {
                Text(note).font(.caption.monospacedDigit()).foregroundStyle(Color.ink3)
            }
            Text("Popular torrents are usually ready in seconds; rare ones may take minutes. The search continues if you leave this page; come back from \"Recent\" on the Resolve page.")
                .font(.caption)
                .foregroundStyle(Color.ink3)
                .fixedSize(horizontal: false, vertical: true)
            Button(action: downloadWithoutWaiting) {
                Label("Download All Now", glyph: .download).frame(maxWidth: .infinity)
            }
            .buttonStyle(PillButtonStyle(kind: .secondary, height: 40))
            .padding(.top, 4)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
        .animation(.snappy, value: peers.known)
    }

    // MARK: Files

    private func fileSection(_ info: TorrentInfo) -> some View {
        // visibleFiles re-filters on every access: get it once here instead of recomputing in every row
        let files = info.visibleFiles
        let multi = files.count > 1
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionLabel(title: "\(files.count) Files")
                Spacer()
                if multi {
                    Button(selected.count == files.count ? "Deselect All" : "Select All") {
                        selected = selected.count == files.count ? [] : Set(files.map(\.id))
                    }
                    .font(.footnote.weight(.medium))
                }
            }
            LazyVStack(spacing: 0) {
                ForEach(Array(files.enumerated()), id: \.element.id) { index, file in
                    fileRow(file, multi: multi)
                    if index < files.count - 1 { RowDivider(leading: multi ? 92 : 64) }
                }
            }
            .card()
            Text("Download only, no upload; pauses about half a minute after going to the background and resumes automatically in the foreground.")
                .font(.caption)
                .foregroundStyle(Color.ink3)
                .padding(.horizontal, 4)
        }
    }

    private func fileRow(_ file: TorrentFile, multi: Bool) -> some View {
        let on = selected.contains(file.id)
        let folder = file.path.dropLast().joined(separator: "/")
        return Button {
            guard multi else { return }
            if on { selected.remove(file.id) } else { selected.insert(file.id) }
        } label: {
            HStack(spacing: 12) {
                if multi { SelectMark(on: on) }
                FileIcon(name: file.name)
                VStack(alignment: .leading, spacing: 3) {
                    Text(file.name).lineLimit(2).truncationMode(.middle).font(.subheadline).foregroundStyle(Color.ink)
                    HStack(spacing: 6) {
                        Text(ByteFormat.string(file.length))
                        if !folder.isEmpty { Text(folder).lineLimit(1).truncationMode(.head) }
                    }
                    .font(.figuresSmall)
                    .foregroundStyle(Color.ink3)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private var bottomBar: some View {
        let count = selected.count
        let all = count == files.count
        let label = count == 0 ? "Select files to download" : (all ? "Download All" : "Download Selected · \(count)") + " · " + ByteFormat.string(selectedSize)
        return Button(action: download) {
            HStack(spacing: 6) {
                Image(icon: .download)
                Text(label).contentTransition(.numericText())
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(PillButtonStyle(kind: .primary, height: 48))
        .disabled(count == 0)
        .floatingShadow()
    }

    // MARK: Actions

    /// Don't wait for torrent info: create the download task directly (the task fetches it itself; progress and peers are on the Downloads page)
    private func downloadWithoutWaiting() {
        guard !isQueued(target.magnet) else {
            app.show("This torrent is already in the download list")
            return
        }
        app.torrents.cancel(target.magnet)
        let dn = target.magnet.displayName.trimmingCharacters(in: .whitespaces)
        let name = dn.isEmpty ? "Magnet link " + String(target.magnet.hexHash.prefix(8)) : dn
        app.downloads.enqueue(DownloadRequest(url: target.magnet.uri, fileName: name, kind: .torrent(files: nil), source: "Magnet link"))
        app.show("Added to downloads; torrent info will be fetched shortly")
    }

    private func isQueued(_ magnet: MagnetLink) -> Bool {
        app.downloads.items.contains { item in
            if case .torrent = item.request.kind, item.request.url.contains(magnet.hexHash), item.status != .failed, item.status != .completed { return true }
            return false
        }
    }

    private func download() {
        guard let info, !selected.isEmpty else { return }
        let ids = files.map(\.id)
        let all = Set(ids).isSubset(of: selected)
        // Put the torrent name in the link, so the task has a decent name even if the metadata cache is lost
        let magnet = MagnetLink(infoHash: target.magnet.infoHash, displayName: info.name, trackers: target.magnet.trackers)
        guard !isQueued(magnet) else {
            app.show("This torrent is already in the download list")
            return
        }
        app.downloads.enqueue(DownloadRequest(url: magnet.uri, fileName: info.name,
                                              kind: .torrent(files: all ? nil : selected.sorted()),
                                              expectedSize: selectedSize, source: "Magnet link"))
        app.show("Added to downloads")
    }
}
