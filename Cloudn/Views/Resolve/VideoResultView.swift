// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import SwiftUI
import UIKit

/// Video / gallery parse result: cover + author + text; videos download one by one, galleries show a two-column grid with multi-select
struct VideoResultView: View {
    @Environment(AppModel.self) private var app
    let result: VideoParseResult
    @State private var preview: MediaPreviewItem?
    @State private var selected = Set<UUID>()
    @State private var selecting = false
    @State private var textExpanded = false
    /// The selected item of each quality group (the group's first, i.e. highest quality, if never chosen)
    @State private var chosen: [String: UUID] = [:]
    /// Unchecked entries in a collection (all selected by default)
    @State private var unpicked = Set<UUID>()
    @State private var batchJob: BatchJob?
    /// Subtitles being saved (several can be saved at once)
    @State private var savingSubtitles = Set<UUID>()
    /// Size / quality / duration probed before download (only probed when the platform didn't provide them)
    @State private var probes: [UUID: MediaProbeResult] = [:]
    @State private var probing = Set<UUID>()
    /// Already probed (including failures), not probed again
    @State private var probed = Set<UUID>()
    /// Separate-track videos share the same audio track across qualities: the audio size is probed only once
    @State private var audioProbes = AudioProbeCache()
    /// Login page shown in place (when login has expired)
    @State private var loginKind: AccountKind?
    /// The navigation bar shows the title only after the title block scrolls off screen
    @State private var headerHidden = false
    private static let space = "video.scroll"
    /// Live Photos: image id → paired video. Paired videos hang off the image and aren't listed as separate videos
    private let livePairs: [UUID: VideoMedia]
    private let liveClipIDs: Set<UUID>
    /// The result doesn't change: videos, images and quality groups are computed once here and used directly in body, without refiltering on every redraw
    private let videos: [VideoMedia]
    private let images: [VideoMedia]
    /// Rows of the video section: one row per quality group
    private let videoRows: [[VideoMedia]]

    init(result: VideoParseResult) {
        self.result = result
        let pairs = result.livePairs
        livePairs = pairs
        let clipIDs = Set(pairs.values.map(\.id))
        liveClipIDs = clipIDs
        let videos = result.medias.filter { $0.kind != .image && !clipIDs.contains($0.id) }
        self.videos = videos
        images = result.medias.filter { $0.kind == .image }
        var rows: [[VideoMedia]] = []
        var index: [String: Int] = [:]
        for media in videos {
            if media.variantGroup.isEmpty {
                rows.append([media])
            } else if let i = index[media.variantGroup] {
                rows[i].append(media)
            } else {
                index[media.variantGroup] = rows.count
                rows.append([media])
            }
        }
        videoRows = rows
    }

    private func selection(_ options: [VideoMedia]) -> VideoMedia {
        let group = options[0].variantGroup
        return options.first { $0.id == chosen[group] } ?? options[0]
    }

    /// What "Download All" covers: images (with Live videos) + the selected video of each row
    private var downloadAll: [VideoMedia] { videoRows.map(selection) + withLive(images) }

    /// Each image is followed by its Live video (queued together; the Downloads page pairs them into a Live Photo)
    private func withLive(_ medias: [VideoMedia]) -> [VideoMedia] {
        medias.flatMap { media in [media] + (livePairs[media.id].map { [$0] } ?? []) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                if let kind = result.platform.accountKind, app.accounts.isExpired(kind) { expiredCard(kind) }
                if !result.notice.isEmpty {
                    HStack(alignment: .top, spacing: 10) {
                        IconView(.warning, size: 16)
                        Text(result.notice).font(.footnote).fixedSize(horizontal: false, vertical: true)
                    }
                    .foregroundStyle(Color.clayInk)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.claySoft, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                if !videos.isEmpty { videoSection }
                if !images.isEmpty { imageSection }
                if !result.entries.isEmpty { entriesSection }
                if !result.subtitles.isEmpty { subtitleSection }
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
        .navigationTitle(headerHidden ? (result.title.isEmpty ? result.platform.displayName : result.title) : "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if !result.url.isEmpty {
                        Button { Clipboard.copy(result.url); app.show("Post link copied") } label: {
                            Label { Text("Copy Post Link") } icon: { Image(icon: .link) }
                        }
                    }
                    if !result.text.isEmpty {
                        Button { Clipboard.copy(result.text); app.show("Caption copied") } label: {
                            Label { Text("Copy Caption") } icon: { Image(icon: .text) }
                        }
                    }
                    if let url = URL(string: result.url), !result.url.isEmpty {
                        Link(destination: url) { Label { Text("Open in Browser") } icon: { Image(icon: .share) } }
                    }
                } label: { Image(icon: .more).foregroundStyle(Color.ink) }
                .accessibilityLabel("More")
            }
        }
        .safeAreaInset(edge: .bottom) {
            bottomBar
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 8)
                .readableWidth()
                .bottomBarBackdrop()
        }
        .liftsToast()
        .sensoryFeedback(.selection, trigger: selected)
        .animation(.snappy(duration: 0.25), value: selecting)
        .fullScreenCover(item: $preview) { MediaPreviewView(item: $0) }
        .sheet(item: $batchJob) { BatchView(job: $0) }
        .sheet(item: $loginKind) { LoginSheet(kind: $0) }
        .task(id: result.medias.map(\.id)) { await probeAll() }
    }

    /// This platform's login expired: the result may be incomplete (limited quality, missing login-only content); a sign-in-again button sits next to it
    private func expiredCard(_ kind: AccountKind) -> some View {
        AdaptiveStack(spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                IconView(.user, size: 18).foregroundStyle(Color.clayInk)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(kind.displayName) login expired").font(.footnote.weight(.semibold))
                    Text("Sign in again for higher quality").font(.caption)
                }
                .foregroundStyle(Color.clayInk)
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            Button("Sign In Again") { loginKind = kind }
                .buttonStyle(PillButtonStyle(kind: .dark, height: 30))
                .font(.footnote)
        }
        .padding(14)
        .background(Color.claySoft, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Platform and date combined into one text: wraps naturally at large sizes instead of splitting into misaligned pieces
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                PlatformGlyph(mark: .video(result.platform), size: 15)
                Text(result.timestamp > 0
                     ? result.platform.displayName + " · "
                         + Date(timeIntervalSince1970: TimeInterval(result.timestamp)).formatted(date: .abbreviated, time: .omitted)
                     : result.platform.displayName)
            }
            .font(.footnote)
            .foregroundStyle(Color.ink2)
            .padding(.horizontal, 4)

            if !result.cover.isEmpty && !videos.isEmpty { cover }

            if !result.title.isEmpty {
                Text(result.title)
                    .font(.serif(22, relativeTo: .title2))
                    .foregroundStyle(Color.ink)
                    .textSelection(.enabled)
                    .padding(.horizontal, 4)
            }
            if !result.author.isEmpty {
                HStack(spacing: 8) {
                    if !result.avatar.isEmpty {
                        RemoteImage(url: result.avatar)
                            .frame(width: 24, height: 24)
                            .clipShape(Circle())
                            .overlay { Circle().strokeBorder(Color.hairline, lineWidth: 1) }
                    }
                    Text(result.author).font(.subheadline.weight(.medium)).foregroundStyle(Color.ink)
                }
                .padding(.horizontal, 4)
            }
            if !result.text.isEmpty && result.text != result.title {
                VStack(alignment: .leading, spacing: 4) {
                    Text(result.text)
                        .font(.callout)
                        .foregroundStyle(Color.ink2)
                        .lineLimit(textExpanded ? nil : 4)
                        .textSelection(.enabled)
                    if result.text.count > 90 {
                        Button(textExpanded ? "Less" : "More") { withAnimation(.snappy) { textExpanded.toggle() } }
                            .font(.footnote.weight(.medium))
                            .buttonStyle(TextLinkButtonStyle())
                    }
                }
                .padding(.horizontal, 4)
            }
        }
        .background {
            GeometryReader { geo in
                Color.clear.preference(key: HeaderOffsetKey.self, value: geo.frame(in: .named(Self.space)).maxY)
            }
        }
    }

    private var cover: some View {
        Button { play(videos[0]) } label: {
            Color.fillMuted
                .aspectRatio(16 / 10, contentMode: .fit)
                .overlay { RemoteImage(url: result.cover, headers: videos[0].headers) }
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.hairline, lineWidth: 1) }
                .overlay(alignment: .bottomLeading) {
                    HStack(spacing: 6) {
                        Image(icon: .play).resizable().scaledToFit().frame(width: 13, height: 13)
                        Text("Play").font(.footnote.weight(.semibold))
                    }
                    .foregroundStyle(Color.ink)
                    .padding(.horizontal, 14)
                    .frame(height: 34)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(12)
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Play Video")
        .contextMenu {
            Button { saveCover() } label: { Label { Text("Download Cover") } icon: { Image(icon: .download) } }
            Button { Clipboard.copy(result.cover); app.show("Cover URL copied") } label: {
                Label { Text("Copy Cover URL") } icon: { Image(icon: .link) }
            }
        }
    }

    /// Add the cover as a download (it can be saved to Photos from the Downloads page when done)
    private func saveCover() {
        let ext = URL(string: result.cover).map { $0.pathExtension.lowercased() } ?? ""
        let name = FileNames.base(result.title, fallback: result.platform.displayName) + "_cover."
            + (["jpg", "jpeg", "png", "webp", "heic", "avif", "gif"].contains(ext) ? ext : "jpg")
        if let item = app.downloads.items.last(where: { $0.request.url == result.cover }), item.status != .failed {
            app.show("The cover is already in the download list")
            return
        }
        app.downloads.enqueue(DownloadRequest(url: result.cover, headers: videos.first?.headers ?? [:], fileName: name,
                                              kind: .file, source: result.platform.displayName))
        app.show("Cover added to downloads")
    }

    // MARK: Videos

    private var videoSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            let rows = videoRows
            SectionLabel(title: (videos.allSatisfy { $0.kind == .audio } ? "Audio" : "Videos") + (rows.count > 1 ? " · \(rows.count)" : ""))
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.element[0].id) { index, options in
                    let media = selection(options)
                    HStack(spacing: 12) {
                        FileIcon(name: media.fileName)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(media.fileName).lineLimit(2).truncationMode(.middle).font(.subheadline).foregroundStyle(Color.ink)
                            if options.count > 1 { qualityPicker(options, selected: media) }
                            HStack(spacing: 6) {
                                if options.count == 1, let quality = qualityText(media) { Text(quality) }
                                if let size = sizeText(media) {
                                    Text(size)
                                } else if probing.contains(media.id) {
                                    Text("Getting size…")
                                }
                                if let duration = probes[media.id]?.duration { Text(Self.clock(duration)) }
                                if media.isHLS { Text("m3u8") }
                                if !media.audioURL.isEmpty { Text("Separate audio/video") }
                            }
                            .font(.figuresSmall)
                            .foregroundStyle(Color.ink3)
                        }
                        Spacer(minLength: 0)
                        Button { play(media) } label: { IconView(.play, size: 15) }
                            .buttonStyle(CircleIconButtonStyle(size: 32))
                            .accessibilityLabel("Play Online")
                        DownloadStateControl(item: state(of: media)) { download([media]) }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                    .contextMenu { videoMenu(media) }
                    if index < rows.count - 1 { RowDivider(leading: 64) }
                }
            }
            .card()
            if videos.contains(where: { !$0.audioURL.isEmpty }) {
                Text("Separate-track videos play without sound online; the audio is merged automatically after download")
                    .font(.caption)
                    .foregroundStyle(Color.ink3)
                    .padding(.horizontal, 4)
            }
        }
    }

    @ViewBuilder
    private func videoMenu(_ media: VideoMedia) -> some View {
        Button { Clipboard.copy(media.url); app.show("Direct link copied (downloading may need request headers)") } label: {
            Label { Text("Copy Direct Link") } icon: { Image(icon: .link) }
        }
        if let url = URL(string: media.url) {
            ShareLink(item: url) { Label { Text("Share Link") } icon: { Image(icon: .share) } }
        }
    }

    /// Quality picker: the group's first is the highest quality. Sizes of the other qualities are probed only when the menu opens
    private func qualityPicker(_ options: [VideoMedia], selected: VideoMedia) -> some View {
        Menu {
            ForEach(options) { option in
                Button {
                    chosen[option.variantGroup] = option.id
                    Task { await probe([option]) }
                } label: {
                    if option.id == selected.id {
                        Label(optionTitle(option), systemImage: "checkmark")
                    } else {
                        Text(optionTitle(option))
                    }
                }
            }
            .onAppear { Task { await probe(options) } }
        } label: {
            HStack(spacing: 4) {
                Text(qualityText(selected) ?? "Choose Quality")
                Image(icon: .chevronRight).resizable().scaledToFit().frame(width: 9, height: 9).rotationEffect(.degrees(90))
            }
            .font(.footnote.weight(.medium))
            .foregroundStyle(Color.clayInk)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.claySoft, in: Capsule())
            .expandedHitArea(10)
        }
        .accessibilityLabel("Quality: \(selected.quality)")
    }

    private func optionTitle(_ media: VideoMedia) -> String {
        var parts = [qualityText(media) ?? media.fileName]
        if let size = sizeText(media) { parts.append(size) }
        return parts.joined(separator: " · ")
    }

    // MARK: Size and quality probing

    private func qualityText(_ media: VideoMedia) -> String? {
        if !media.quality.isEmpty { return media.quality }
        if let height = probes[media.id]?.height, height > 0 { return "\(height)P" }
        return nil
    }

    private func sizeText(_ media: VideoMedia) -> String? {
        if media.size > 0 { return ByteFormat.string(media.size) }
        guard let info = probes[media.id], let size = info.size else { return nil }
        return (info.estimated ? "~" : "") + ByteFormat.string(size)
    }

    /// Only probe what the platform didn't provide: at first only each row's selected item; other qualities are probed when the quality menu opens
    private func probeAll() async {
        await probe(videoRows.map(selection))
    }

    /// Probe one by one (at most 4 at once), skipping already probed; a separate-track video's size = video + audio (the same audio track probed once)
    private func probe(_ medias: [VideoMedia]) async {
        let targets = medias.filter { ($0.size <= 0 || $0.quality.isEmpty) && !probed.contains($0.id) && !probing.contains($0.id) }
        guard !targets.isEmpty else { return }
        probing.formUnion(targets.map(\.id))
        let audio = audioProbes
        await withTaskGroup(of: (UUID, MediaProbeResult?).self) { group in
            var pending = targets.makeIterator()
            for _ in 0..<4 {
                if let media = pending.next() { group.addTask { await Self.probe(media, audio: audio) } }
            }
            for await (id, info) in group {
                probing.remove(id)
                if let info { probes[id] = info }
                // Cancelled ones (left the page) don't count as probed; probe again next time
                if !Task.isCancelled { probed.insert(id) }
                if let media = pending.next() { group.addTask { await Self.probe(media, audio: audio) } }
            }
        }
        probing.subtract(targets.map(\.id))
    }

    nonisolated private static func probe(_ media: VideoMedia, audio: AudioProbeCache) async -> (UUID, MediaProbeResult?) {
        guard var info = await MediaProbe.probe(media.url, headers: media.headers, isHLS: media.isHLS) else { return (media.id, nil) }
        if !media.audioURL.isEmpty, let size = info.size {
            let audioSize = await audio.size(media.audioURL, headers: media.headers)
            info.size = audioSize.map { size + $0 }
        }
        return (media.id, info)
    }

    // MARK: Gallery

    private var imageSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionLabel(title: "Images · \(images.count)")
                Spacer()
                Button(selecting ? "Done" : "Select") {
                    selecting.toggle()
                    selected = []
                }
                .font(.footnote.weight(.medium))
                .buttonStyle(TextLinkButtonStyle())
            }
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                ForEach(images) { media in
                    imageTile(media)
                }
            }
        }
    }

    private func imageTile(_ media: VideoMedia) -> some View {
        let on = selected.contains(media.id)
        let state = state(of: media)
        let live = livePairs[media.id]
        let position = (images.firstIndex { $0.id == media.id } ?? 0) + 1
        let spoken = "Image \(position) of \(images.count)" + (live != nil ? ", Live Photo" : "")
            + (state?.status == .completed ? ", downloaded" : "")
        return Button {
            if selecting {
                if on { selected.remove(media.id) } else { selected.insert(media.id) }
            } else {
                // Pass the whole set of images: swipe left/right in the preview to see the others
                preview = MediaPreviewItem(url: media.url, headers: media.headers, title: media.fileName, kind: .image,
                                           gallery: images.map { .init(url: $0.url, headers: $0.headers, title: $0.fileName) })
            }
        } label: {
            Color.fillMuted
                .aspectRatio(3 / 4, contentMode: .fit)
                .overlay { RemoteImage(url: media.url, headers: media.headers).allowsHitTesting(false) }
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                // Clipping only affects drawing, not touches: a filled large image extends past its cell and covers the neighbor, so tapping the left cell gets caught by the right image
                .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(on ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.hairline), lineWidth: on ? 2.5 : 1)
                }
                .overlay(alignment: .bottomLeading) {
                    if live != nil {
                        Text("Live")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(Color.ink)
                            .padding(.horizontal, 6)
                            .frame(height: 18)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(8)
                            .accessibilityLabel("Live Photo")
                    }
                }
                .scaleEffect(on ? 0.96 : 1)
                .overlay(alignment: .topTrailing) {
                    if selecting {
                        SelectMark(on: on)
                            .background(on ? Color.clear : Color.black.opacity(0.18), in: Circle())
                            .padding(8)
                    } else if state?.status == .completed {
                        IconView(.check, size: 12)
                            .foregroundStyle(Color.surface)
                            .frame(width: 22, height: 22)
                            .background(Color.success, in: Circle())
                            .padding(8)
                            .accessibilityLabel("Downloaded")
                    }
                }
                .animation(.spring(response: 0.3, dampingFraction: 0.7), value: on)
        }
        .buttonStyle(.plain)
        // VoiceOver: say which image, whether it's Live, whether it's downloaded; report selection state when multi-selecting
        .accessibilityLabel(spoken)
        .accessibilityAddTraits(selecting && on ? .isSelected : [])
        .contextMenu {
            Button { download(withLive([media])) } label: { Label { Text("Download This Image") } icon: { Image(icon: .download) } }
            if let live {
                Button { play(live) } label: { Label { Text("Play Live") } icon: { Image(icon: .play) } }
            }
            Button { Clipboard.copy(media.url); app.show("Image URL copied") } label: {
                Label { Text("Copy Image URL") } icon: { Image(icon: .link) }
            }
        }
    }

    // MARK: Collection

    private var pickedEntries: [VideoEntry] { result.entries.filter { !unpicked.contains($0.id) } }

    private var entriesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                // Profiles are called "Posts", playlists / collections "Collection"
                SectionLabel(title: "\(result.title.hasSuffix("'s posts") ? "Posts" : "Collection") · \(result.entries.count)")
                Spacer()
                Button(unpicked.isEmpty ? "Deselect All" : "Select All") {
                    unpicked = unpicked.isEmpty ? Set(result.entries.map(\.id)) : []
                }
                .font(.footnote.weight(.medium))
                .buttonStyle(TextLinkButtonStyle())
            }
            LazyVStack(spacing: 0) {
                ForEach(Array(result.entries.enumerated()), id: \.element.id) { index, entry in
                    Button {
                        if unpicked.contains(entry.id) { unpicked.remove(entry.id) } else { unpicked.insert(entry.id) }
                    } label: {
                        HStack(spacing: 12) {
                            SelectMark(on: !unpicked.contains(entry.id), size: 20)
                            if !entry.cover.isEmpty {
                                Color.fillMuted
                                    .frame(width: 64, height: 40)
                                    .overlay { RemoteImage(url: VideoHTTP.secureURL(entry.cover)) }
                                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                Text(entry.title.isEmpty ? entry.url : entry.title)
                                    .font(.subheadline).foregroundStyle(Color.ink).lineLimit(2)
                                if let d = entry.duration, d > 0 {
                                    Text(Self.clock(d)).font(.figuresSmall).foregroundStyle(Color.ink3)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if index < result.entries.count - 1 { RowDivider(leading: 46) }
                }
            }
            .card()
            Text("Each is added to downloads at the highest quality")
                .font(.caption)
                .foregroundStyle(Color.ink3)
                .padding(.horizontal, 4)
        }
    }

    static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < 1e9 else { return "--:--" }
        let s = Int(seconds.rounded())
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    // MARK: Subtitles

    private var subtitleSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel(title: "Subtitles · \(result.subtitles.count)")
            VStack(spacing: 0) {
                ForEach(Array(result.subtitles.enumerated()), id: \.element.id) { index, track in
                    HStack(spacing: 12) {
                        IconView(.text, size: 18).foregroundStyle(Color.ink2).frame(width: 26)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(track.name).font(.subheadline).foregroundStyle(Color.ink)
                            Text(track.automatic ? "Auto-generated · Save as SRT" : "Save as SRT").font(.caption).foregroundStyle(Color.ink3)
                        }
                        Spacer(minLength: 0)
                        if savingSubtitles.contains(track.id) {
                            Spinner(size: 18)
                        } else {
                            Button { saveSubtitle(track) } label: { IconView(.download, size: 15) }
                                .buttonStyle(CircleIconButtonStyle(size: 32))
                                .accessibilityLabel("Download \(track.name) subtitles")
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    if index < result.subtitles.count - 1 { RowDivider(leading: 52) }
                }
            }
            .card()
        }
    }

    private func saveSubtitle(_ track: SubtitleTrack) {
        guard savingSubtitles.insert(track.id).inserted else { return }
        Task {
            defer { savingSubtitles.remove(track.id) }
            do {
                let name = try await app.saveSubtitle(track, title: result.title.isEmpty ? result.platform.displayName : result.title,
                                                      source: result.platform.displayName, page: result.url)
                app.show("Subtitles added to downloads: \(name)")
            } catch {
                app.show(error.localizedDescription, error: true)
            }
        }
    }

    // MARK: Bottom

    @ViewBuilder
    private var bottomBar: some View {
        if !result.entries.isEmpty && !selecting {
            let picked = pickedEntries
            Button {
                startBatch(picked)
            } label: {
                HStack(spacing: 6) {
                    Image(icon: .download)
                    Text(picked.isEmpty ? "Select entries to download" : "Download Selected · \(picked.count)").contentTransition(.numericText())
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(PillButtonStyle(kind: .primary, height: 48))
            .disabled(picked.isEmpty)
            .floatingShadow()
        } else {
            mediaBottomBar
        }
    }

    @ViewBuilder
    private var mediaBottomBar: some View {
        let picked = images.filter { selected.contains($0.id) }
        let targets = selecting ? withLive(picked) : downloadAll
        // Count by post: a Live Photo's video downloads with its image and isn't counted separately
        let count = selecting ? picked.count : videoRows.count + images.count
        let title = selecting ? (picked.isEmpty ? "Select images to download" : "Download Selected · \(count)")
            : (count > 1 ? "Download All · \(count)" : "Download")
        Button {
            download(targets)
            selecting = false
            selected = []
        } label: {
            HStack(spacing: 6) {
                Image(icon: .download)
                Text(title).contentTransition(.numericText())
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(PillButtonStyle(kind: .primary, height: 48))
        .disabled(targets.isEmpty)
        .floatingShadow()
    }

    // MARK: Actions

    /// Collection batch download: if these same entries already have a batch job (double tap, or tapping again after closing the progress page), open it instead of creating another;
    /// stopped ones or ones with failures continue / retry from the progress page
    private func startBatch(_ picked: [VideoEntry]) {
        guard batchJob == nil, !picked.isEmpty else { return }
        let urls = Set(picked.map(\.url))
        if let existing = app.batchJobs.last(where: { Set($0.items.map(\.url)) == urls }) {
            batchJob = existing
            return
        }
        let title = result.title.isEmpty ? result.platform.displayName : result.title
        batchJob = app.startBatch(title: title, entries: picked.map { (title: $0.title, url: $0.url) })
    }

    private func state(of media: VideoMedia) -> DownloadItem? {
        app.downloads.itemsByURL[media.url]
    }

    private func play(_ media: VideoMedia) {
        preview = MediaPreviewItem(url: media.url, headers: media.headers, title: media.fileName,
                                   kind: media.kind == .audio ? .audio : .video)
    }

    private func download(_ medias: [VideoMedia]) {
        // Skip already downloaded or downloading ones
        let pending = medias.filter { m in state(of: m).map { $0.status == .failed } ?? true }
        guard !pending.isEmpty else {
            app.show("Already in the download list")
            return
        }
        // Multiple images go into a folder named after the post title; Live Photo videos follow their images (same folder to pair) and aren't counted separately
        let units = pending.filter { !liveClipIDs.contains($0.id) }.count
        let folder = units > 1 ? FileNames.base(result.title, fallback: result.platform.displayName) : ""
        let group = units > 1 ? DownloadGroup(title: result.title.isEmpty ? result.platform.displayName : result.title) : nil
        for m in pending { app.downloads.enqueue(media: m, result: result, folder: folder, group: group) }
        let skipped = medias.filter { !liveClipIDs.contains($0.id) }.count - units
        app.show(units > 1 ? "Added \(units) to downloads" + (skipped > 0 ? " · skipped \(skipped) already downloaded" : "") : "Added to downloads")
    }
}

/// Size probes of the same audio track merged into one (when qualities share one audio track)
private actor AudioProbeCache {
    private var tasks: [String: Task<Int64?, Never>] = [:]

    func size(_ url: String, headers: [String: String]) async -> Int64? {
        if let task = tasks[url] { return await task.value }
        let task = Task { await MediaProbe.probe(url, headers: headers, isHLS: false)?.size }
        tasks[url] = task
        return await task.value
    }
}
