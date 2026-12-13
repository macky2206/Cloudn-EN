// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import SwiftUI
import UIKit

struct ShareBrowserView: View {
    @Environment(AppModel.self) private var app
    @Bindable var model: ShareBrowserModel
    @State private var actionFile: ShareFile?
    @State private var preview: MediaPreviewItem?
    @State private var retryPwd = ""
    @FocusState private var retryPwdFocused: Bool
    @State private var saveItems: SaveItems?
    /// Login page shown in place; after signing in successfully, reopen the share (with the login state)
    @State private var loginKind: AccountKind?
    /// Save time of the main account before showing the login page: used on close to tell whether the user actually (re)signed in
    @State private var loginStamp: Date?
    @State private var textPreview: TextPreviewItem?
    /// Direct link fetched for the file being previewed: may be a temporary save, cleaned up when the preview closes
    @State private var previewLink: DownloadLink?
    @State private var filePreview: RemoteFileItem?
    @State private var query = ""
    /// The navigation bar shows the title only after the title block scrolls off screen
    @State private var headerHidden = false
    /// Which row each folder was left at, to return to the same place
    @State private var topRow: String?
    @State private var anchors: [String: String] = [:]
    /// Drag-select: start point, whether selecting or deselecting, and the selection before it began
    @State private var rowFrames = FrameBox()
    @State private var drag: (start: String, adding: Bool, base: Set<String>)?
    @Environment(\.dynamicTypeSize) private var typeSize

    private static let topID = "share.top"
    private static let space = "share.scroll"

    /// Filter the current folder by file name (case-insensitive)
    private var visibleFiles: [ShareFile] {
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? model.files : model.files.filter { $0.name.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    header.id(Self.topID)
                    if let notice = model.guestNotice { guestCard(notice) }
                    if !model.crumbs.isEmpty { pathBar(proxy) }
                    content(proxy)
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 96)
                .readableWidth()
            }
            .coordinateSpace(name: Self.space)
            .scrollPosition(id: $topRow, anchor: .top)
            .scrollDismissesKeyboard(.immediately)
            .background(Color.paper)
            .onPreferenceChange(HeaderOffsetKey.self) { y in
                let hidden = y < 0
                if hidden != headerHidden { headerHidden = hidden }
            }
            .navigationTitle(headerHidden ? (model.crumbs.last?.name ?? model.title) : "")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Search in this folder")
            .onChange(of: model.currentDir) { query = "" }
            .toolbar { toolbar }
            .safeAreaInset(edge: .bottom) {
                actionBar
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .padding(.bottom, 8)
                    .readableWidth()
                    .bottomBarBackdrop()
            }
            .liftsToast(72)
            .refreshable { await model.reloadCurrent(force: true) }
            .task { await model.open() }
            // Leaving the share page (back, switching tabs): clean up temporary saves left by preview / copying direct links; being covered by a full-screen preview doesn't count as leaving
            .onDisappear { if preview == nil && textPreview == nil && filePreview == nil { model.releaseAllTemporary() } }
            .sensoryFeedback(.selection, trigger: model.selection)
            .animation(.snappy(duration: 0.25), value: model.selecting)
            // A light tap when the share opens successfully (list appears)
            .sensoryFeedback(.success, trigger: model.session != nil) { old, new in !old && new }
            .animation(.snappy(duration: 0.25), value: model.batch?.total)
        }
        .fullScreenCover(item: $preview, onDismiss: releasePreviewLink) { item in
            MediaPreviewView(item: item)
        }
        .sheet(item: $textPreview, onDismiss: releasePreviewLink) { TextPreviewView(item: $0) }
        .fullScreenCover(item: $filePreview, onDismiss: releasePreviewLink) { RemoteFilePreview(item: $0) }
        .sheet(item: $saveItems) { items in
            SaveToDriveView(model: model, files: items.files)
        }
        .sheet(item: $loginKind, onDismiss: {
            // Only reopen with the login state if the user actually signed in; closing the login page directly doesn't reopen (reopening would go back to the share root)
            guard let kind = model.share.platform.accountKind, app.accounts.isLoggedIn(kind),
                  app.accounts.list(kind).first?.updatedAt != loginStamp else { return }
            Task { await model.retry(with: model.pwd) }
        }) { LoginSheet(kind: $0) }
    }

    // MARK: Title block

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                PlatformGlyph(mark: .share(model.share.platform), size: 15)
                Text(model.share.platform.displayName)
                if let kind = model.share.platform.accountKind {
                    Text("·")
                    if model.loginExpired {
                        Button { presentLogin() } label: {
                            Text("Login expired · Sign in again").foregroundStyle(Color.clayInk)
                        }
                        .buttonStyle(.plain)
                    } else {
                        Text(app.accounts.isLoggedIn(kind) ? "Signed in" : "Not signed in")
                    }
                }
            }
            .font(.footnote)
            .foregroundStyle(Color.ink2)
            Text(headline)
                .font(.pageTitle)
                .foregroundStyle(Color.ink)
                .lineLimit(3)
                .textSelection(.enabled)
            if !summary.isEmpty {
                Text(summary).font(.figuresSmall).foregroundStyle(Color.ink3)
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, 8)
        .background {
            GeometryReader { geo in
                Color.clear.preference(key: HeaderOffsetKey.self, value: geo.frame(in: .named(Self.space)).maxY)
            }
        }
    }

    /// Large title: when opening fails, say what happened instead of only showing the platform name
    private var headline: String {
        guard model.session == nil else { return model.title }
        if model.errorMessage == nil { return "Opening share…" }
        if model.needsPassword { return "Access code required" }
        return model.linkInvalid ? "Share expired" : "Can't open share"
    }

    private var summary: String {
        let dirs = model.files.filter(\.isDirectory).count
        let count = model.files.count - dirs
        let size = model.files.reduce(Int64(0)) { $0 + ($1.isDirectory ? 0 : $1.size) }
        var parts: [String] = []
        if dirs > 0 { parts.append("\(dirs) folder" + (dirs == 1 ? "" : "s")) }
        if count > 0 { parts.append("\(count) file" + (count == 1 ? "" : "s")) }
        if size > 0 { parts.append(ByteFormat.string(size)) }
        return parts.joined(separator: " · ")
    }

    /// Not-signed-in hint: explain what's possible, with the sign-in button next to it
    private func guestCard(_ notice: String) -> some View {
        AdaptiveStack(spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                IconView(.user, size: 18).foregroundStyle(Color.clayInk)
                Text(notice)
                    .font(.footnote)
                    .foregroundStyle(Color.clayInk)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            Button(model.loginExpired ? "Sign In Again" : "Sign In") { presentLogin() }
                .buttonStyle(PillButtonStyle(kind: .dark, height: 30))
                .font(.footnote)
        }
        .padding(14)
        .background(Color.claySoft, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    /// Path bar: each level is a capsule, the current folder filled
    private func pathBar(_ proxy: ScrollViewProxy) -> some View {
        ScrollViewReader { bar in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    crumbChip("All Files", current: false) { navigate(proxy) { await model.jump(to: nil) } }
                    ForEach(Array(model.crumbs.enumerated()), id: \.offset) { index, crumb in
                        IconView(.chevronRight, size: 12).foregroundStyle(Color.ink3)
                        let current = index == model.crumbs.count - 1
                        crumbChip(crumb.name, current: current) { navigate(proxy) { await model.jump(to: index) } }
                            .id(index)
                    }
                }
                .padding(.horizontal, 2)
            }
            .onAppear { bar.scrollTo(model.crumbs.count - 1, anchor: .trailing) }
            .onChange(of: model.crumbs.count) { withAnimation { bar.scrollTo(model.crumbs.count - 1, anchor: .trailing) } }
        }
    }

    private func crumbChip(_ title: String, current: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.footnote.weight(current ? .semibold : .regular))
                .lineLimit(1)
                .frame(maxWidth: 180)
                .padding(.horizontal, 12)
                .frame(height: 30)
                .foregroundStyle(current ? Color.paper : Color.ink)
                .background(current ? Color.ink : Color.surface, in: Capsule())
                .overlay { if !current { Capsule().strokeBorder(Color.hairline, lineWidth: 1) } }
                .expandedHitArea(7)
        }
        .buttonStyle(.plain)
        .disabled(current)
    }

    // MARK: File list

    @ViewBuilder
    private func content(_ proxy: ScrollViewProxy) -> some View {
        if let error = model.errorMessage {
            errorCard(error)
        } else if model.loading && model.files.isEmpty {
            placeholderList
        } else if model.files.isEmpty {
            EmptyStateCard(icon: .folder, title: "Empty Folder", detail: "There are no files here")
        } else if visibleFiles.isEmpty {
            EmptyStateCard(icon: .search, title: "No Matching Files", detail: "No file names in this folder contain \"\(query.trimmingCharacters(in: .whitespaces))\"")
        } else {
            VStack(spacing: 0) {
                if model.loading { ProgressLine(value: nil).padding(.horizontal, 14).padding(.top, 2) }
                LazyVStack(spacing: 0) {
                    let files = visibleFiles
                    ForEach(Array(files.enumerated()), id: \.element.fid) { index, file in
                        row(file, proxy: proxy)
                        if index < files.count - 1 { RowDivider(leading: model.selecting ? 96 : 64) }
                    }
                }
                .scrollTargetLayout()
            }
            .card()
            .overlay(alignment: .leading) { if model.selecting { dragStrip } }
            .onPreferenceChange(RowFrameKey.self) { rowFrames.frames = $0 }
        }
    }

    private func row(_ file: ShareFile, proxy: ScrollViewProxy) -> some View {
        let selected = model.selection.contains(file.fid)
        return HStack(spacing: 12) {
            if model.selecting {
                SelectMark(on: selected)
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }
            FileIcon(name: file.name, isDirectory: file.isDirectory)
            VStack(alignment: .leading, spacing: 3) {
                Text(file.name)
                    .font(.body)
                    .foregroundStyle(Color.ink)
                    .lineLimit(2)
                    .truncationMode(.middle)
                HStack(spacing: 8) {
                    if !file.isDirectory && file.size > 0 { Text(ByteFormat.string(file.size)) }
                    if !file.modified.isEmpty { Text(FileRow.dateText(file.modified)) }
                }
                .font(.caption)
                .foregroundStyle(Color.ink3)
            }
            Spacer(minLength: 0)
            if !model.selecting {
                ShareRowTrailing(shareURL: model.share.url, file: file, busy: model.busyFileIds.contains(file.fid)) {
                    download(file)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(selected ? Color.claySoft.opacity(0.55) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { tap(file, proxy: proxy) }
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .contextMenu { menu(for: file, proxy: proxy) }
        .rowDialog(file.name, isPresented: presenting($actionFile) { $0.fid == file.fid }) { fileActions(file) }
        .background {
            if model.selecting {
                GeometryReader { geo in
                    Color.clear.preference(key: RowFrameKey.self, value: [file.fid: geo.frame(in: .named(Self.space))])
                }
            }
        }
    }

    /// Drag strip on the left when multi-selecting: hold and slide up/down to select (or deselect) a run at once
    private var dragStrip: some View {
        Color.clear
            .frame(width: 52)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 6, coordinateSpace: .named(Self.space))
                    .onChanged { value in
                        let files = visibleFiles
                        guard let current = fileIndex(at: value.location.y, in: files) else { return }
                        if drag == nil {
                            guard let start = fileIndex(at: value.startLocation.y, in: files) else { return }
                            let fid = files[start].fid
                            drag = (fid, !model.selection.contains(fid), model.selection)
                        }
                        guard let drag, let start = files.firstIndex(where: { $0.fid == drag.start }) else { return }
                        let range = Set(files[min(start, current)...max(start, current)].map(\.fid))
                        let next = drag.adding ? drag.base.union(range) : drag.base.subtracting(range)
                        if next != model.selection { model.selection = next }
                    }
                    .onEnded { _ in drag = nil }
            )
            .simultaneousGesture(
                SpatialTapGesture(coordinateSpace: .named(Self.space)).onEnded { value in
                    let files = visibleFiles
                    guard let index = fileIndex(at: value.location.y, in: files) else { return }
                    let fid = files[index].fid
                    if model.selection.contains(fid) { model.selection.remove(fid) } else { model.selection.insert(fid) }
                }
            )
    }

    private func fileIndex(at y: CGFloat, in files: [ShareFile]) -> Int? {
        files.firstIndex { rowFrames.frames[$0.fid].map { $0.minY <= y && y < $0.maxY } ?? false }
    }

    private var placeholderList: some View {
        VStack(spacing: 0) {
            ForEach(0..<6, id: \.self) { index in
                HStack(spacing: 12) {
                    RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.fillMuted).frame(width: 38, height: 38)
                    VStack(alignment: .leading, spacing: 6) {
                        Capsule().fill(Color.fillMuted).frame(width: [180, 140, 210, 120, 160, 190][index], height: 11)
                        Capsule().fill(Color.fillMuted.opacity(0.7)).frame(width: 70, height: 8)
                    }
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                if index < 5 { RowDivider(leading: 64) }
            }
        }
        .card()
        .phaseAnimator([0.55, 1]) { view, phase in view.opacity(phase) } animation: { _ in .easeInOut(duration: 0.9) }
        .accessibilityLabel("Loading")
    }

    /// On error give the next step directly: enter a missing access code in place, retry for other errors
    private func errorCard(_ error: String) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 10) {
                IconView(model.needsPassword ? .lock : .warning, size: 18).foregroundStyle(Color.clayInk)
                Text(error).font(.subheadline).foregroundStyle(Color.ink).fixedSize(horizontal: false, vertical: true)
            }
            if model.needsPassword {
                HStack(spacing: 10) {
                    TextField("Access code", text: $retryPwd)
                        .font(.mono)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .focused($retryPwdFocused)
                        .onSubmit { retry() }
                        // When an access code is needed, go straight into input
                        .onAppear { retryPwdFocused = true }
                        .padding(.horizontal, 14)
                        .frame(height: 40)
                        .background(Color.fillMuted, in: Capsule())
                    Button("Resolve", action: retry)
                        .buttonStyle(PillButtonStyle(kind: .primary, height: 40))
                        .disabled(retryPwd.trimmingCharacters(in: .whitespaces).isEmpty || model.loading)
                }
            } else if model.linkInvalid {
                // Retrying an expired share is pointless: offer next steps that work (stacked at large sizes)
                AdaptiveStack(spacing: 10) {
                    Button { Clipboard.copy(model.sourceText); app.show("Share link copied") } label: {
                        Label { Text("Copy Link").lineLimit(1) } icon: { Image(icon: .link) }
                    }
                    .buttonStyle(PillButtonStyle(kind: .secondary, height: 38))
                    if let url = URL(string: model.share.url) {
                        Link(destination: url) {
                            Label { Text("Open in Browser").lineLimit(1) } icon: { Image(icon: .share) }
                        }
                        .buttonStyle(PillButtonStyle(kind: .secondary, height: 38))
                    }
                }
            } else {
                Button { Task { await model.reloadCurrent(force: true) } } label: {
                    Label { Text("Retry") } icon: { Image(icon: .refresh) }
                }
                .buttonStyle(PillButtonStyle(kind: .secondary, height: 38))
                .disabled(model.loading)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private func retry() {
        let pwd = retryPwd.trimmingCharacters(in: .whitespaces)
        guard !pwd.isEmpty, !model.loading else { return }
        Task { await model.retry(with: pwd) }
    }

    // MARK: Toolbar and bottom actions

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            if model.selecting {
                // Judge by the files visible after search filtering (selection may include filtered-out ones)
                let visible = Set(visibleFiles.map(\.fid))
                let allOn = !visible.isEmpty && visible.isSubset(of: model.selection)
                Button(allOn ? "Deselect All" : "Select All") {
                    if allOn { model.selection.subtract(visible) } else { model.selection.formUnion(visible) }
                }
                .disabled(visible.isEmpty)
                Button("Done") { model.selecting = false; model.selection = [] }
                    .fontWeight(.semibold)
            } else {
                Button { model.toggleBookmark() } label: {
                    Image(icon: .star).foregroundStyle(model.isBookmarked ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.ink))
                }
                .accessibilityLabel(model.isBookmarked ? "Remove Bookmark" : "Bookmark")
                .disabled(model.session == nil)
                // Bookmarking is a "success"; removing is just a light tap
                .sensoryFeedback(trigger: model.isBookmarked) { _, now in now ? .success : .selection }
                Menu {
                    Button { model.selecting = true } label: { Label { Text("Select") } icon: { Image(icon: .checkCircle) } }
                        .disabled(model.files.isEmpty)
                    Button { Clipboard.copy(model.sourceText); app.show("Share link copied") } label: {
                        Label { Text("Copy Share Link") } icon: { Image(icon: .link) }
                    }
                    if let url = URL(string: model.share.url) {
                        Link(destination: url) { Label { Text("Open in Browser") } icon: { Image(icon: .share) } }
                    }
                } label: {
                    Image(icon: .more).foregroundStyle(Color.ink)
                }
                .accessibilityLabel("More")
            }
        }
    }

    /// Floating bottom action bar: normally "Download All / Save / Select", the selection count and actions when multi-selecting, progress during batch link fetching
    @ViewBuilder
    private var actionBar: some View {
        if let batch = model.batch {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(batch.total == 0 ? "Reading folder…" : "Getting direct links").font(.footnote.weight(.medium))
                    Spacer()
                    if batch.total > 0 { Text("\(batch.done) / \(batch.total)").font(.figuresSmall) }
                }
                .foregroundStyle(Color.ink)
                ProgressLine(value: batch.total == 0 ? nil : Double(batch.done) / Double(batch.total))
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .background(Color.surface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Color.hairline, lineWidth: 1) }
            .floatingShadow()
            .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if model.selecting {
            let chosen = model.files.filter { model.selection.contains($0.fid) }
            let large = typeSize.isAccessibilitySize
            // At accessibility sizes: selection count on top, two buttons below, each half width
            AdaptiveStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(chosen.isEmpty ? "None selected" : "\(chosen.count) selected").font(.subheadline.weight(.semibold))
                    Text(selectionDetail(chosen)).font(.figuresSmall).foregroundStyle(Color.ink3)
                }
                .foregroundStyle(Color.ink)
                .contentTransition(.numericText())
                if !large { Spacer(minLength: 0) }
                // Buttons keep their width, the description on the left gets squeezed; at accessibility sizes the two buttons stack, each filling a row
                AdaptiveStack(spacing: 10) {
                    if model.saver != nil {
                        // Width goes on the label: on the outside it can't stretch the capsule
                        Button { startSave(chosen) } label: { Text("Save").frame(maxWidth: large ? .infinity : nil) }
                            .buttonStyle(PillButtonStyle(kind: .secondary, height: 40))
                    }
                    Button { whenLoggedIn { Task { await model.downloadSelected() } } } label: {
                        Label { Text("Download") } icon: { Image(icon: .download) }
                            .frame(maxWidth: large ? .infinity : nil)
                    }
                    .buttonStyle(PillButtonStyle(kind: .primary, height: 40))
                }
                .fixedSize(horizontal: !large, vertical: false)
            }
            .disabled(chosen.isEmpty)
            .padding(.leading, large ? 14 : 18)
            .padding(.trailing, large ? 14 : 8)
            .padding(.vertical, large ? 12 : 8)
            .background(Color.surface, in: RoundedRectangle(cornerRadius: large ? 24 : 30, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: large ? 24 : 30, style: .continuous).strokeBorder(Color.hairline, lineWidth: 1) }
            .floatingShadow()
            .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if !model.files.isEmpty && model.errorMessage == nil {
            // At accessibility sizes: "Download All" fills a row, "Save" and Select go on the next
            AdaptiveStack(spacing: 8) {
                Button { whenLoggedIn { Task { await model.downloadAll() } } } label: {
                    HStack(spacing: 6) {
                        Image(icon: model.downloadNeedsLogin ? .user : .download)
                        if model.downloadNeedsLogin {
                            // Can't download without signing in: the main button states the next step and signs in in place when tapped
                            Text("Sign In to Download")
                        } else if typeSize.isAccessibilitySize {
                            // At large sizes, combined into one text so wrapping doesn't split it in two
                            Text("Download All · \(model.files.count)").multilineTextAlignment(.center)
                        } else {
                            Text("Download All")
                            // Follows the button's foreground color (dark ink on the light accent), just fainter
                            Text("· \(model.files.count)").opacity(0.75)
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(PillButtonStyle(kind: .primary, height: 46))
                HStack(spacing: 8) {
                    if model.saver != nil {
                        Button { startSave(model.files) } label: {
                            Text("Save").frame(maxWidth: typeSize.isAccessibilitySize ? .infinity : nil)
                        }
                        .buttonStyle(PillButtonStyle(kind: .secondary, height: 46))
                    }
                    Button { model.selecting = true } label: { IconView(.checkCircle, size: 19) }
                        .buttonStyle(CircleIconButtonStyle(size: 46))
                        .background(Color.surface, in: Circle())
                        .accessibilityLabel("Select")
                }
            }
            .padding(6)
            .background(Color.paper.opacity(0.92), in: RoundedRectangle(cornerRadius: 29, style: .continuous))
            .floatingShadow()
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func selectionDetail(_ files: [ShareFile]) -> String {
        let dirs = files.filter(\.isDirectory).count
        let size = files.reduce(Int64(0)) { $0 + ($1.isDirectory ? 0 : $1.size) }
        var parts: [String] = []
        if size > 0 { parts.append(ByteFormat.string(size)) }
        if dirs > 0 { parts.append("incl. \(dirs) folder" + (dirs == 1 ? "" : "s")) }
        return parts.isEmpty ? "Hold the left edge and slide to select continuously" : parts.joined(separator: " · ")
    }

    // MARK: Actions

    /// Open "Save to My Drive"; if not signed in, guide to "Me"
    private func startSave(_ files: [ShareFile]) {
        guard !files.isEmpty else { return }
        if model.saveNeedsLogin {
            app.show("Saving requires signing in to \(model.share.platform.displayName) first", error: true)
            presentLogin()
            return
        }
        saveItems = SaveItems(files: files)
    }

    private func presentLogin() {
        guard let kind = model.share.platform.accountKind else { return }
        loginStamp = app.accounts.list(kind).first?.updatedAt
        loginKind = kind
    }

    /// Switch folders: remember the position when leaving, new folders start at the top, returning restores the old position
    private func navigate(_ proxy: ScrollViewProxy, _ action: @escaping () async -> Void) {
        if let topRow { anchors[model.currentDir] = topRow }
        Task {
            await action()
            try? await Task.sleep(for: .milliseconds(40))
            proxy.scrollTo(anchors[model.currentDir] ?? Self.topID, anchor: .top)
        }
    }

    private func tap(_ file: ShareFile, proxy: ScrollViewProxy) {
        if model.selecting {
            if model.selection.contains(file.fid) { model.selection.remove(file.fid) } else { model.selection.insert(file.fid) }
        } else if file.isDirectory {
            navigate(proxy) { await model.enter(file) }
        } else {
            actionFile = file
        }
    }

    @ViewBuilder
    private func menu(for file: ShareFile, proxy: ScrollViewProxy) -> some View {
        if file.isDirectory {
            Button { navigate(proxy) { await model.enter(file) } } label: { Label { Text("Open") } icon: { Image(icon: .folder) } }
            Button { whenLoggedIn { Task { await model.downloadFolder(file) } } } label: { Label { Text("Download Entire Folder") } icon: { Image(icon: .download) } }
            if model.saver != nil {
                Button { startSave([file]) } label: { Label { Text("Save to My Drive") } icon: { Image(icon: .save) } }
            }
        } else {
            fileActions(file)
        }
    }

    @ViewBuilder
    private func fileActions(_ file: ShareFile) -> some View {
        Button { download(file) } label: {
            Label { Text("Download") } icon: { Image(icon: .download) }
        }
        let kind = FileNames.kind(of: file.name)
        if kind == .video || kind == .audio || kind == .image {
            Button {
                run {
                    let link = try await model.temporaryLink(for: file)
                    model.releaseTemporary(previewLink)
                    previewLink = link
                    preview = MediaPreviewItem(url: link.url, headers: link.headers, title: file.name,
                                               kind: kind == .image ? .image : (kind == .audio ? .audio : .video))
                }
            } label: {
                Label { Text(kind == .image ? "Preview" : "Play Online") } icon: { Image(icon: kind == .image ? .eye : .play) }
            }
        }
        if kind == .document {
            Button {
                run {
                    let link = try await model.temporaryLink(for: file)
                    model.releaseTemporary(previewLink)
                    previewLink = link
                    filePreview = RemoteFileItem(url: link.url, headers: link.headers, name: file.name, size: file.size)
                }
            } label: {
                Label { Text("Preview") } icon: { Image(icon: .eye) }
            }
        }
        if kind == .text {
            Button {
                run {
                    let link = try await model.temporaryLink(for: file)
                    model.releaseTemporary(previewLink)
                    previewLink = link
                    textPreview = TextPreviewItem(url: link.url, headers: link.headers, title: file.name)
                }
            } label: {
                Label { Text("View Online") } icon: { Image(icon: .text) }
            }
        }
        Button {
            run {
                let link = try await model.temporaryLink(for: file)
                Clipboard.copy(link.url)
                // Direct link from a temporary save: leave a minute for another app to start downloading, then clean up the temp file in the drive
                model.releaseTemporary(link, after: 60)
                app.show(link.cleanupToken == nil ? "Direct link copied (downloading may need request headers)" : "Direct link copied (the temporary save is cleaned up in about 1 minute)")
            }
        } label: {
            Label { Text("Copy Direct Link") } icon: { Image(icon: .link) }
        }
        if model.saver != nil {
            Button { startSave([file]) } label: { Label { Text("Save to My Drive") } icon: { Image(icon: .save) } }
        }
    }

    /// Single-file download: one already fetching its link (double tap, or tapped again from the menu) isn't fetched again
    /// When signing in is required to download, show sign-in in place (the share reopens after signing in); otherwise run directly
    private func whenLoggedIn(_ action: () -> Void) {
        if model.downloadNeedsLogin { presentLogin() } else { action() }
    }

    private func download(_ file: ShareFile) {
        guard !model.downloadNeedsLogin else { presentLogin(); return }
        guard !model.busyFileIds.contains(file.fid) else { return }
        run {
            // When two taps are both queued, the second sees here that the first has claimed it (recorded synchronously before link fetching starts)
            guard !model.busyFileIds.contains(file.fid) else { return }
            try await model.download(file)
            app.show("Added to downloads")
        }
    }

    private func releasePreviewLink() {
        model.releaseTemporary(previewLink)
        previewLink = nil
    }

    private func run(_ work: @escaping () async throws -> Void) {
        Task {
            do { try await work() } catch { app.show(error.localizedDescription, error: true) }
        }
    }
}

/// Row positions are only for drag-select; no redraw needed when they change
private final class FrameBox {
    var frames: [String: CGRect] = [:]
}

struct HeaderOffsetKey: PreferenceKey {
    static let defaultValue: CGFloat = .infinity
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

private struct RowFrameKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

enum FileRow {
    /// Times from the API may be millisecond timestamps or already text
    static func dateText(_ raw: String) -> String {
        guard let n = Double(raw) else { return raw }
        let date = Date(timeIntervalSince1970: n > 1e12 ? n / 1000 : n)
        return date.formatted(date: .numeric, time: .shortened)
    }
}

/// Row trailing: an arrow for folders, download state for files (observes a single row's download state independently, so progress updates don't redraw the whole list)
private struct ShareRowTrailing: View {
    @Environment(AppModel.self) private var app
    let shareURL: String
    let file: ShareFile
    let busy: Bool
    let start: () -> Void

    var body: some View {
        if file.isDirectory && !busy {
            IconView(.chevronRight, size: 14).foregroundStyle(Color.ink3)
        } else {
            DownloadStateControl(item: app.downloads.shareFiles[shareURL]?[file.fid], busy: busy, start: start)
        }
    }
}

/// Entries to save (for the sheet)
struct SaveItems: Identifiable {
    let id = UUID()
    let files: [ShareFile]
}
