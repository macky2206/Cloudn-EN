// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Resolve page: the input box sits at the bottom (reachable one-handed, moves up with the keyboard), with bookmarks and recents above
struct ResolveView: View {
    @Environment(AppModel.self) private var app
    @State private var input = ""
    @State private var pwd = ""
    @State private var editingPwd = false
    @FocusState private var pwdFocused: Bool
    @State private var confirmClearHistory = false
    @State private var working = false
    @State private var workTask: Task<Void, Never>?
    /// Number of the current resolve: an old task superseded by a new resolve doesn't hide the progress ring when it ends
    @State private var workID: UUID?
    /// Live progress of paged parsing like profiles / playlists (how many fetched); the user can stop early and use what's been fetched
    @State private var collectProgress: CollectionProgress?
    @State private var collectSnapshot: CollectionProgress.Snapshot?
    @State private var collectStopping = false
    @State private var shareModel: ShareBrowserModel?
    @State private var videoResult: VideoParseResult?
    @State private var githubLink: GitHubLink?
    @State private var torrentTarget: TorrentTarget?
    @State private var importingTorrent = false
    @State private var showBookmarks = false
    /// The item tapped in the bookmarks panel: opened after the panel closes, so the result / batch progress page isn't presented mid-dismissal and dropped by the system
    @State private var bookmarkToOpen: Bookmark?
    /// URL opened by the web sniffer
    @State private var sniffTarget: SniffTarget?
    /// After a platform parse fails, ask whether to use the web sniffer instead
    @State private var sniffOffer: SniffOffer?
    @State private var batchJob: BatchJob?
    /// Platform to sign in to in place after a failed parse; after signing in successfully, re-resolve the link in loginRetry
    @State private var loginKind: AccountKind?
    @State private var loginRetry: LoginRetry?
    /// The clipboard has a link that hasn't been handled yet
    @State private var clipboardOffer = false
    /// Clipboard versions already handled (pasted or dismissed), so the same content prompts only once; content the app copied itself is recorded here too (see Clipboard.copy)
    @AppStorage(Clipboard.handledChangeKey) private var handledChange = -1
    @FocusState private var focused: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    /// Bookmark card width grows with text size (max 260), so titles aren't down to one character at large sizes
    @ScaledMetric(relativeTo: .subheadline) private var bookmarkWidth: CGFloat = 124

    init() {}

    #if DEBUG
    /// Screenshot mode: the input box is prefilled, resting on the detection result
    init(demoInput: String) { _input = State(initialValue: demoInput) }
    #endif

    private var trimmed: String { input.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// Input detection (dozens of regexes): used in a dozen places in body, computed once per input
    private var detection: InputDetection { Self.detection(for: input) }
    private var detected: DetectedInput? { detection.detected }
    private var isXunleiKouling: Bool { detection.xunlei }
    private var isQuarkKouling: Bool { detection.quark }
    /// No link detected but looks like a Chinese passcode (Xunlei, or Quark / UC needing third-party parsing)
    private var isKouling: Bool { isXunleiKouling || isQuarkKouling }
    /// Quark / UC passcodes must be sent to a third-party service: ask first unless always allowed
    @State private var askingKoulingConsent = false
    private var canSubmit: Bool { detected != nil || isKouling }
    /// Several video links pasted at once: batch parse and download (only checked when detected as video)
    private var batchLinks: [String] { detection.batchLinks }

    @MainActor private static var detectionMemo: (text: String, value: InputDetection)?

    @MainActor private static func detection(for text: String) -> InputDetection {
        if let memo = detectionMemo, memo.text == text { return memo.value }
        let value = InputDetection(text)
        detectionMemo = (text, value)
        return value
    }

    /// All recognizable video / gallery links in the text (deduplicated by post: only the first form of the same post is kept, order preserved)
    static func videoLinks(in text: String) -> [String] {
        guard text.count < 200_000, let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return [] }
        let urls = detector.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match -> String? in
            guard let url = match.url?.absoluteString, url.hasPrefix("http") else { return nil }
            return url
        }
        return VideoLinkParser.uniqueLinks(urls)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if isFirstRun { firstRunCard }
                    if !app.batchJobs.isEmpty { batchSection }
                    if !app.bookmarks.bookmarks.isEmpty { bookmarkSection }
                    if !app.bookmarks.history.isEmpty { historySection }
                    supportFooter
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity, alignment: .leading)
                .readableWidth()
            }
            .scrollDismissesKeyboard(.immediately)
            // Tap empty space to dismiss the keyboard
            .simultaneousGesture(TapGesture().onEnded { focused = false })
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 8) {
                    if showsClipboardCard {
                        clipboardCard.transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    composer
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 8)
                .readableWidth()
                .bottomBarBackdrop()
                .animation(.spring(response: 0.35, dampingFraction: 0.86), value: clipboardOffer)
                .animation(.spring(response: 0.35, dampingFraction: 0.86), value: detectionKey)
            }
            .background(Color.paper)
            // The input box floats at the bottom: hints appear above it
            .liftsToast()
            .navigationTitle("Resolve")
            .navigationDestination(item: $shareModel) { ShareBrowserView(model: $0) }
            // Leaving the share page (back, or switching shares): clean up temporary saves left by preview / copying direct links
            .onChange(of: shareModel) { old, new in
                if let old, old != new { old.releaseAllTemporary() }
            }
            .navigationDestination(item: $videoResult) { VideoResultView(result: $0) }
            .navigationDestination(item: $githubLink) { link in
                switch link {
                case .account(let owner): GitHubAccountView(owner: owner)
                case .repository(let owner, let repo, let sub): GitHubRepoView(owner: owner, repo: repo, subPath: sub)
                case .file: EmptyView()
                }
            }
            .navigationDestination(item: $torrentTarget) { TorrentView(target: $0) }
            .documentPicker(isPresented: $importingTorrent, types: [.torrent, .data]) { urls in
                if let url = urls.first {
                    app.openTorrentFile(url)
                    try? FileManager.default.removeItem(at: url)
                }
            }
            .fullScreenCover(item: $sniffTarget) { SnifferView(url: $0.url) }
            .sheet(item: $batchJob) { BatchView(job: $0) }
            .alert("Use a third-party service to parse the passcode?", isPresented: $askingKoulingConsent) {
                Button("Cancel", role: .cancel) {}
                Button("Just Once") { resolveKouling(consented: true) }
                Button("Always Allow") {
                    app.settings.allowCommandService = true
                    resolveKouling(consented: true)
                }
            } message: {
                Text("Quark / UC passcodes must be sent to the third-party \"\(QuarkKouling.serviceName)\" service to get a share ID. Only the passcode text is sent, no account info. You can change this in Settings › Resolve.")
            }
            .alert(sniffOffer?.message ?? "", isPresented: Binding(get: { sniffOffer != nil }, set: { if !$0 { sniffOffer = nil } })) {
                // When sign-in is needed, "Sign In" comes first with sniffing as backup; for other failures sniffing is first, plus "Retry"
                if let kind = sniffOffer?.loginKind {
                    Button("Sign In") {
                        loginRetry = LoginRetry(text: sniffOffer?.text ?? "", kind: kind,
                                                stamp: app.accounts.list(kind).first?.updatedAt)
                        loginKind = kind
                    }
                    Button("Web Sniffer") { if let offer = sniffOffer { sniffTarget = SniffTarget(url: offer.url) } }
                } else {
                    Button("Web Sniffer") { if let offer = sniffOffer { sniffTarget = SniffTarget(url: offer.url) } }
                    Button("Retry") { if let text = sniffOffer?.text, !text.isEmpty { open(text: text) } }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(sniffOffer?.loginKind.map { "Sign in to \($0.displayName) to resolve again, or use the web sniffer: play it in the page and catch the video." }
                     ?? "You can retry, or use the web sniffer: play it in the page and catch the video.")
            }
            .sheet(item: $loginKind, onDismiss: {
                // Only re-resolve the failed link if the user actually signed in (the main account was newly saved); cancelling sign-in doesn't retry
                defer { loginRetry = nil }
                guard let retry = loginRetry, !retry.text.isEmpty,
                      let account = app.accounts.list(retry.kind).first, account.updatedAt != retry.stamp else { return }
                open(text: retry.text)
            }) { LoginSheet(kind: $0) }
            .sheet(isPresented: $showBookmarks, onDismiss: {
                guard let bookmark = bookmarkToOpen else { return }
                bookmarkToOpen = nil
                open(bookmark)
            }) {
                BookmarksView { bookmark in
                    bookmarkToOpen = bookmark
                    showBookmarks = false
                }
                .presentationDetents([.medium, .large])
            }
        }
        .sensoryFeedback(.selection, trigger: detectionKey) { _, new in !new.isEmpty }
        // When a post parses successfully and the result page opens
        .sensoryFeedback(.success, trigger: videoResult?.id) { _, new in new != nil }
        .onAppear(perform: consumePending)
        .onChange(of: app.pendingInput) { _, _ in consumePending() }
        .onChange(of: app.pendingTorrent) { _, _ in consumePending() }
        .task { await checkClipboard() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            Task { await checkClipboard() }
        }
    }

    /// A light haptic when the detection result changes
    private var detectionKey: String {
        switch detected {
        case .share(let s): return "s." + s.platform.rawValue
        case .video(let v): return "v." + v.platform.rawValue
        case .github: return "g"
        case .direct: return "d"
        case .magnet: return "m"
        case nil: return isKouling ? "k" : ""
        }
    }

    // MARK: Input box

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !trimmed.isEmpty {
                detectionRow.transition(.opacity.combined(with: .move(edge: .bottom)))
            }
            HStack(alignment: .bottom, spacing: 10) {
                IconView(.link, size: 18)
                    .foregroundStyle(Color.ink3)
                    .frame(height: 34)
                TextField("Paste a link or passcode", text: $input, axis: .vertical)
                    .lineLimit(1...4)
                    .font(.body)
                    .padding(.vertical, 6)
                    .focused($focused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .onChange(of: input) { old, new in
                        if handleReturnKey(old: old, new: new) { return }
                        // A link that needs the hidden browser was recognized: start the web process before the user taps "Resolve" (not while already resolving)
                        if !working, case .video(let link) = detected, HeadlessWebExtractor.needsWebPage(link) { HeadlessWebExtractor.prewarm() }
                        // Only clear a hand-edited access code when the link itself changed
                        if old.filter({ $0 != "\n" }) != new.filter({ $0 != "\n" }) { pwd = "" }
                    }
                trailingControl
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 7)
        .padding(.vertical, 7)
        .background(Color.surface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(focused || canSubmit ? Color.ink3.opacity(0.6) : Color.hairline, lineWidth: 1)
        }
        .floatingShadow()
    }

    @ViewBuilder
    private var trailingControl: some View {
        if working {
            // An × drawn inside the spinner: tapping cancels, it doesn't pause
            Button { cancelWork() } label: {
                ZStack {
                    ProgressRing(value: nil, size: 30, glyph: false)
                    IconView(.close, size: 10).foregroundStyle(.tint)
                }
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())
            }
                .buttonStyle(.plain)
                .accessibilityLabel("Resolving; tap to cancel")
        } else if trimmed.isEmpty {
            // Empty input box: one-tap paste (the system paste control, no permission prompt). Not repeated when a clipboard card is already above
            if !showsClipboardCard {
                // At accessibility sizes only the icon shows, so the input box isn't squeezed to one character
                if typeSize.isAccessibilitySize {
                    composerPasteButton.labelStyle(.iconOnly)
                } else {
                    composerPasteButton.labelStyle(.titleOnly)
                }
            }
            Menu {
                Button { sniffTarget = SniffTarget(url: BrowserAddress.home) } label: { Label { Text("Open Browser") } icon: { Image(icon: .search) } }
                Button { showBookmarks = true } label: { Label { Text("Open from Bookmarks") } icon: { Image(icon: .star) } }
                Button { importingTorrent = true } label: { Label { Text("Open Torrent File") } icon: { Image(icon: .magnet) } }
                Button { focused = true } label: { Label { Text("Type Manually") } icon: { Image(icon: .pencil) } }
            } label: {
                IconView(.plus, size: 18)
                    .frame(width: 34, height: 34)
                    .foregroundStyle(Color.ink2)
            }
            .accessibilityLabel("More Sources")
        } else {
            HStack(spacing: 2) {
                Button {
                    input = ""
                    focused = true
                } label: {
                    IconView(.close, size: 14).frame(width: 34, height: 34).contentShape(Rectangle().inset(by: -5)).foregroundStyle(Color.ink3)
                }
                .accessibilityLabel("Clear")
                Button(action: submit) { IconView(.arrowUp, size: 17) }
                    .buttonStyle(CircleIconButtonStyle(size: 34, filled: canSubmit))
                    .disabled(!canSubmit)
                    .accessibilityLabel(submitLabel)
            }
        }
    }

    private var composerPasteButton: some View {
        PasteButton(payloadType: String.self) { strings in
            guard let text = strings.first else { return }
            Task { @MainActor in
                markClipboardHandled()
                open(text: text)
            }
        }
        .buttonBorderShape(.capsule)
        .tint(Self.pasteTint)
        .controlSize(.small)
    }

    /// Return in a multi-line input inserts a newline: a single typed return acts as "Go" (resolve if possible, otherwise dismiss the keyboard). Pasted multi-line text isn't affected
    private func handleReturnKey(old: String, new: String) -> Bool {
        guard new.count == old.count + 1, new.filter({ $0 == "\n" }).count == old.filter({ $0 == "\n" }).count + 1 else { return false }
        input = old
        if canSubmit { submit() } else { focused = false }
        return true
    }

    private var submitLabel: String {
        if case .direct = detected { return "Add to Downloads" }
        if case .github(.file) = detected { return "Add to Downloads" }
        return "Resolve"
    }

    /// Detection result: platform + description; drive shares can edit the access code in place
    @ViewBuilder
    private var detectionRow: some View {
        if working, let snapshot = collectSnapshot, snapshot.fetched > 0 {
            collectProgressRow(snapshot)
        } else {
            plainDetectionRow
        }
    }

    /// Paged parsing in progress: fetched count (with the total when the API gives one); "Stop" on the right produces a result from what's fetched
    private func collectProgressRow(_ snapshot: CollectionProgress.Snapshot) -> some View {
        HStack(spacing: 8) {
            if let mark = detectedMark {
                PlatformGlyph(mark: mark, size: 15).foregroundStyle(Color.ink2)
            }
            Group {
                if let total = snapshot.total {
                    Text("Fetching \(snapshot.fetched) / \(total)")
                } else {
                    Text("Fetching, \(snapshot.fetched) so far")
                }
            }
            .font(.footnote)
            .monospacedDigit()
            .contentTransition(.numericText())
            .foregroundStyle(Color.ink2)
            .lineLimit(1)
            Spacer(minLength: 0)
            if collectStopping {
                Text("Stopping…").font(.footnote).foregroundStyle(Color.ink3)
            } else {
                Button("Stop") {
                    collectProgress?.requestStop()
                    collectStopping = true
                }
                    .font(.footnote.weight(.semibold))
                    .buttonStyle(TextLinkButtonStyle())
                    .accessibilityLabel("Stop loading and use the \(snapshot.fetched) fetched")
            }
        }
        .padding(.trailing, 8)
        .accessibilityElement(children: .combine)
    }

    private var plainDetectionRow: some View {
        HStack(spacing: 8) {
            if let mark = detectedMark {
                PlatformGlyph(mark: mark, size: 15).foregroundStyle(Color.ink2)
            } else {
                IconView(canSubmit ? .download : .warning, size: 15).foregroundStyle(Color.ink3)
            }
            Text(working ? detectionText + " · Resolving…" : detectionText).font(.footnote).foregroundStyle(Color.ink2).lineLimit(1)
            Spacer(minLength: 0)
            if case .share(let share) = detected {
                pwdToken(recognized: share.pwd)
            }
        }
        .padding(.trailing, 8)
    }

    private func pwdToken(recognized: String?) -> some View {
        let value = pwd.isEmpty ? (recognized ?? "") : pwd
        return Group {
            if editingPwd {
                TextField("Access code", text: $pwd)
                    .font(.mono)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .frame(width: 90)
                    .focused($pwdFocused)
                    .submitLabel(.done)
                    .onSubmit { editingPwd = false }
                    // Tapping "Add access code" goes straight into input, no second tap needed
                    .onAppear { pwdFocused = true }
            } else {
                Button { pwd = value; editingPwd = true } label: {
                    if value.isEmpty {
                        Text("Add access code").font(.caption).foregroundStyle(Color.ink2)
                    } else {
                        // Include the words "Access code", or it looks like a random pasted tag
                        HStack(spacing: 4) {
                            Text("Access code").font(.caption).foregroundStyle(Color.ink2)
                            Text(value).font(.mono).foregroundStyle(Color.clayInk)
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(value.isEmpty ? "Add access code" : "Access code \(value), tap to change")
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 26)
        .background(value.isEmpty && !editingPwd ? Color.fillMuted : Color.claySoft, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .expandedHitArea(9)
    }

    private var detectedMark: PlatformMark? {
        switch detected {
        case .share(let s): return .share(s.platform)
        case .video(let v): return .video(v.platform)
        case .github: return .github
        case .magnet: return .magnet
        case .direct, nil: return isKouling ? .share(isXunleiKouling && !QuarkKouling.mentionsQuarkOrUC(input) ? .xunlei : .quark) : nil
        }
    }

    private var detectionText: String {
        switch detected {
        case .share(let s): return s.platform.displayName
        case .video(let v):
            let count = batchLinks.count
            if count > 1 { return "\(count) video links found · Batch download" }
            return v.platform.displayName + (input.count > v.url.count + 8 ? " · Link extracted from text" : "")
        case .github(.file): return "GitHub file · Direct download"
        case .github(.account(let owner)): return "GitHub · \(owner)'s repositories"
        case .github: return "GitHub repository"
        case .direct: return "Link · Direct download or web sniffer"
        case .magnet(let m): return m.displayName.isEmpty ? "Magnet link" : "Magnet link · " + m.displayName
        case nil:
            guard isKouling else { return "No link detected" }
            if QuarkKouling.mentionsQuarkOrUC(input) || !isXunleiKouling { return "Quark / UC passcode" }
            return isQuarkKouling ? "Xunlei / Quark passcode" : "Xunlei passcode"
        }
    }

    // MARK: First use

    /// No bookmarks, recents or batch jobs yet
    private var isFirstRun: Bool {
        app.batchJobs.isEmpty && app.bookmarks.bookmarks.isEmpty && app.bookmarks.history.isEmpty
    }

    /// First launch: tell the user the first step ("Paste" is next to the input box below)
    private var firstRunCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Paste a link").font(.cardTitle).foregroundStyle(Color.ink)
            Text("Drive shares, short videos, web videos, GitHub or magnet links all work. After copying, tap \"Paste\" below and Cloudn detects and resolves it automatically.")
                .font(.subheadline)
                .foregroundStyle(Color.ink2)
                .fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                IconView(.share, size: 14).foregroundStyle(Color.ink3)
                Text("You can also tap \"Share\" → Cloudn in other apps to open directly")
                    .font(.footnote)
                    .foregroundStyle(Color.ink3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
        .accessibilityElement(children: .combine)
    }

    // MARK: Clipboard

    private var showsClipboardCard: Bool { clipboardOffer && trimmed.isEmpty && app.settings.clipboardHint }

    private var clipboardCard: some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color.fillMuted)
                .frame(width: 38, height: 38)
                .overlay { IconView(.paste, size: 20).foregroundStyle(Color.ink) }
            VStack(alignment: .leading, spacing: 2) {
                Text("There's a link on the clipboard").font(.subheadline)
                Text("Paste to detect and open it automatically").font(.caption).foregroundStyle(Color.ink2)
            }
            Spacer(minLength: 0)
            // System paste control: reading the clipboard shows no permission prompt
            PasteButton(payloadType: String.self) { strings in
                guard let text = strings.first else { return }
                Task { @MainActor in
                    markClipboardHandled()
                    open(text: text)
                }
            }
            .labelStyle(.titleOnly)
            .buttonBorderShape(.capsule)
            // The system paste button's text is always white: in dark mode the ink color is light, so use a dark warm gray, otherwise it's unreadable (the system also refuses to paste with insufficient contrast)
            .tint(Self.pasteTint)
            .controlSize(.small)
            Button { markClipboardHandled() } label: {
                IconView(.close, size: 12).frame(width: 36, height: 44).contentShape(Rectangle()).foregroundStyle(Color.ink3)
            }
            .accessibilityLabel("Dismiss")
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 10)
        .card()
    }

    private static let pasteTint = Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(hex: 0x57524A) : UIColor(hex: 0x1F1E1B) })

    private func markClipboardHandled() {
        handledChange = UIPasteboard.general.changeCount
        clipboardOffer = false
    }

    private func checkClipboard() async {
        // Only detect whether there's a link without reading content, so the system paste prompt doesn't trigger; the same handled content doesn't prompt again
        let board = UIPasteboard.general
        guard app.settings.clipboardHint, board.hasStrings, board.changeCount != handledChange else {
            clipboardOffer = false
            return
        }
        let pattern: PartialKeyPath<UIPasteboard.DetectedValues> = \.probableWebURL
        clipboardOffer = (try? await board.detectedPatterns(for: [pattern]))?.contains(pattern) ?? false
    }

    // MARK: Batch jobs

    /// Batch download jobs: after closing the progress page, go back from here to view progress, continue or retry failures
    private var batchSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionLabel(title: "Batch Jobs")
                if app.batchJobs.contains(where: { $0.finished && $0.failedCount == 0 }) {
                    Button("Clear Completed") { withAnimation { app.batchJobs.removeAll { $0.finished && $0.failedCount == 0 } } }
                        .font(.subheadline)
                        .buttonStyle(TextLinkButtonStyle())
                }
            }
            VStack(spacing: 0) {
                let jobs = Array(app.batchJobs.reversed())
                ForEach(Array(jobs.enumerated()), id: \.element.id) { index, job in
                    BatchJobRow(job: job) { batchJob = job }
                        .contextMenu {
                            if job.running {
                                Button { job.cancel() } label: { Label { Text("Stop") } icon: { Image(icon: .close) } }
                            } else if job.failedCount > 0 {
                                Button { job.retryFailed(app: app) } label: { Label { Text("Retry Failed") } icon: { Image(icon: .refresh) } }
                            } else if !job.finished {
                                Button { job.start(app: app) } label: { Label { Text("Continue") } icon: { Image(icon: .play) } }
                            }
                            if !job.running {
                                Button(role: .destructive) { withAnimation { app.batchJobs.removeAll { $0.id == job.id } } } label: {
                                    Label { Text("Remove") } icon: { Image(icon: .trash) }
                                }
                            }
                        }
                    if index < jobs.count - 1 { RowDivider() }
                }
            }
            .card()
        }
    }

    // MARK: Bookmarks and recents

    private var bookmarkSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                SectionLabel(title: "Bookmarks")
                Button("All") { showBookmarks = true }.font(.subheadline).buttonStyle(TextLinkButtonStyle())
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(app.bookmarks.bookmarks.prefix(12)) { b in
                        Button { open(b) } label: {
                            VStack(alignment: .leading, spacing: 14) {
                                markView(for: b.text, size: 22)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(b.title).font(.subheadline.weight(.medium)).lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                                        .foregroundStyle(Color.ink)
                                    Text(b.source).font(.caption).foregroundStyle(Color.ink2).lineLimit(1)
                                }
                            }
                            .frame(width: min(bookmarkWidth, 260), alignment: .leading)
                            .padding(12)
                            .card()
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button(role: .destructive) { app.bookmarks.remove([b.id]) } label: {
                                Label { Text("Remove Bookmark") } icon: { Image(icon: .trash) }
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
            }
            .padding(.horizontal, -16)
        }
    }

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionLabel(title: "Recent")
                Button("Clear") { confirmClearHistory = true }
                    .font(.subheadline)
                    .buttonStyle(TextLinkButtonStyle())
                    .rowDialog("Clear recent history?", isPresented: $confirmClearHistory, message: "Bookmarks aren't affected") {
                        Button("Clear", role: .destructive) { withAnimation { app.bookmarks.clearHistory() } }
                    }
            }
            VStack(spacing: 0) {
                let items = Array(app.bookmarks.history.prefix(10))
                ForEach(Array(items.enumerated()), id: \.element.id) { index, h in
                    HistoryRow(item: h, progress: downloadProgress(for: h.text)) { open(text: h.text) }
                        .contextMenu {
                            Button { Clipboard.copy(h.text) } label: { Label { Text("Copy Link") } icon: { Image(icon: .link) } }
                            Button {
                                app.bookmarks.add(title: h.title, text: h.text, source: h.source)
                                app.show("Bookmarked")
                            } label: {
                                Label { Text("Bookmark") } icon: { Image(icon: .star) }
                            }
                            Button(role: .destructive) { withAnimation { app.bookmarks.removeHistory(h.id) } } label: {
                                Label { Text("Delete This Entry") } icon: { Image(icon: .trash) }
                            }
                        }
                    if index < items.count - 1 { RowDivider() }
                }
            }
            .card()
        }
    }

    @ViewBuilder
    private func markView(for text: String, size: CGFloat) -> some View {
        if let mark = Self.mark(for: text) {
            PlatformGlyph(mark: mark, size: size).foregroundStyle(mark.isVideo ? Color.clayInk : Color.ink)
        } else {
            IconView(.link, size: size).foregroundStyle(Color.ink)
        }
    }

    /// Link detection runs dozens of regexes: cached per text, so redrawing recents and bookmarks doesn't redetect
    @MainActor private static var markCache: [String: PlatformMark?] = [:]

    @MainActor static func mark(for text: String) -> PlatformMark? {
        if let hit = markCache[text] { return hit }
        let mark: PlatformMark? = switch DetectedInput.detect(text) {
        case .share(let s): .share(s.platform)
        case .video(let v): .video(v.platform)
        case .github: .github
        default: nil
        }
        if markCache.count > 500 { markCache.removeAll() }
        markCache[text] = mark
        return mark
    }

    /// Download status of the share for an entry: (completed, total). Reads a summary updated only when counts change, so it doesn't redraw with progress
    private func downloadProgress(for text: String) -> (done: Int, total: Int)? {
        guard let share = Self.share(for: text),
              let key = app.downloads.shareKey(platform: share.platform, shareURL: share.url),
              let p = app.downloads.shareProgress[key] else { return nil }
        return (p.done, p.total)
    }

    /// Share links for recent entries: also cached per text, so each keystroke redrawing the page doesn't rerun regexes per entry
    @MainActor private static var shareCache: [String: ParsedShare?] = [:]

    @MainActor private static func share(for text: String) -> ParsedShare? {
        if let hit = shareCache[text] { return hit }
        let share = ShareLinkParser.parse(text)
        if shareCache.count > 500 { shareCache.removeAll() }
        shareCache[text] = share
        return share
    }

    private func glyphRows(_ marks: [PlatformMark], prefix: String) -> some View {
        ForEach(Array(stride(from: 0, to: marks.count, by: 10)), id: \.self) { start in
            HStack(spacing: 10) {
                ForEach(start..<min(start + 10, marks.count), id: \.self) { PlatformGlyph(mark: marks[$0], size: 15) }
            }
            .id("\(prefix)\(start)")
        }
    }

    /// Supported platforms: a row of icons, no long text
    private var supportFooter: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Drives in one group and video platforms in another, 10 per row each: columns align and narrow screens don't overflow
            glyphRows(SharePlatform.allCases.map(PlatformMark.share), prefix: "s")
            glyphRows(VideoPlatform.allCases.map(PlatformMark.video) + [.github], prefix: "v")
            Text("plus any http(s) direct download link and m3u8").font(.caption)
        }
        .foregroundStyle(Color.ink3)
        .padding(.horizontal, 4)
        .padding(.top, 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Supports \(SharePlatform.allCases.count) drives, \(VideoPlatform.allCases.count) video platforms, GitHub and direct download links")
    }

    // MARK: Actions

    private func consumePending() {
        if let t = app.pendingTorrent {
            app.pendingTorrent = nil
            torrentTarget = t
            return
        }
        guard let text = app.pendingInput else { return }
        app.pendingInput = nil
        // The share extension also puts the link on the clipboard: since it's already open, don't prompt "There's a link on the clipboard"
        markClipboardHandled()
        open(text: text)
    }

    private func open(_ bookmark: Bookmark) {
        if bookmark.isBrowserPage, let url = BrowserAddress.webURL(bookmark.text) {
            sniffTarget = SniffTarget(url: url.absoluteString)
        } else {
            open(text: bookmark.text)
        }
    }

    private func open(text: String) {
        input = text
        pwd = ""
        submit()
    }

    private func cancelWork() {
        workTask?.cancel()
        workTask = nil
        workID = nil
        working = false
        collectProgress = nil
        collectSnapshot = nil
        collectStopping = false
    }

    /// Whether to offer "Sign In" after a failed parse: the platform supports sign-in, and the error mentions login, not signed in, or login expired
    private func loginSuggestion(for platform: VideoPlatform, message: String) -> AccountKind? {
        guard let kind = platform.accountKind else { return nil }
        let mentionsLogin = message.contains("登录") || message.localizedCaseInsensitiveContains("login") || message.localizedCaseInsensitiveContains("sign in")
        return mentionsLogin || !app.accounts.isLoggedIn(kind) || app.accounts.isExpired(kind) ? kind : nil
    }

    private func submit() {
        focused = false
        editingPwd = false
        guard let detected else {
            if isKouling { resolveKouling() }
            return
        }
        // A new resolve supersedes an unfinished previous one: so a late old result doesn't push another page
        cancelWork()
        let links = batchLinks
        if case .video = detected, links.count > 1 {
            batchJob = app.startBatch(title: "Batch download of \(links.count)", entries: links.map { (title: "", url: $0) })
            input = ""
            return
        }
        switch detected {
        case .share(let share):
            guard share.platform.isResolvable else {
                app.show("Resolving \(share.platform.displayName) isn't supported yet", error: true)
                return
            }
            let effectivePwd = pwd.isEmpty ? share.pwd : pwd
            // Text saved in bookmarks/history carries the hand-entered access code, so tapping it next time resolves directly
            var source = trimmed
            if let p = effectivePwd, !p.isEmpty, ShareLinkParser.parse(source)?.pwd != p { source += " Access code: \(p)" }
            shareModel = ShareBrowserModel(app: app, share: share, pwd: effectivePwd, sourceText: source)
        case .video(let link):
            let text = input
            let progress = CollectionProgress()
            collectProgress = progress
            collectSnapshot = nil
            collectStopping = false
            run {
                // Paged parsing reports progress per page: keep only the latest, shown in the detection row
                let watcher = Task { @MainActor in
                    for await snapshot in progress.updates where collectProgress === progress {
                        withAnimation(.snappy) { collectSnapshot = snapshot }
                    }
                }
                defer {
                    watcher.cancel()
                    progress.finish()
                    if collectProgress === progress {
                        collectProgress = nil
                        collectSnapshot = nil
                        collectStopping = false
                    }
                }
                do {
                    let result = try await CollectionProgress.$current.withValue(progress) { try await parseVideo(link) }
                    try Task.checkCancellation()
                    guard !result.medias.isEmpty || !result.entries.isEmpty else { throw CloudnError("No downloadable media found") }
                    app.bookmarks.record(title: result.title.isEmpty ? result.platform.displayName : result.title,
                                         text: text, source: result.platform.displayName)
                    videoResult = result
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // When dedicated parsing fails, fall back to trying the web sniffer (when a short link expands to an unsupported page, sniff the expanded URL);
                    // for platforms needing sign-in / with expired login, also offer "Sign In"
                    guard !Task.isCancelled else { throw error }
                    let message = error.localizedDescription
                    let sniffURL = (error as? VideoParseError)?.sniffURL ?? link.url
                    sniffOffer = SniffOffer(url: sniffURL, message: message, text: text,
                                            loginKind: loginSuggestion(for: link.platform, message: message))
                }
            }
        case .github(let link):
            if case .file(let url, let name) = link {
                app.downloadGitHubFile(url: url, name: name)
                input = ""
            } else {
                app.bookmarks.record(title: trimmed, text: input, source: "GitHub")
                githubLink = link
            }
        case .magnet(let magnet):
            torrentTarget = TorrentTarget(magnet: magnet)
        case .direct(let url):
            if Self.mayBeWebPage(url) {
                run {
                    if try await Self.isWebPage(url) {
                        sniffTarget = SniffTarget(url: url)
                    } else {
                        enqueueDirect(url)
                    }
                }
            } else {
                enqueueDirect(url)
            }
        }
    }

    private func parseVideo(_ link: DetectedVideoLink) async throws -> VideoParseResult {
        #if DEBUG
        // Screenshot mode: resolving / failed states use demo results (see ScreenshotMode.swift)
        if let demo = try await ScreenshotMode.parse(link) { return demo }
        #endif
        let key = ParseCache.key(for: link, accounts: app.accounts)
        if let cached = ParseCache.shared.result(for: key) {
            Log.info("Resolve \(link.platform.displayName): using the last result from within 10 minutes")
            return cached
        }
        let result = try await app.videoService.parse(link)
        // A result with nothing parsed counts as a failure and isn't cached
        if !result.medias.isEmpty || !result.entries.isEmpty { ParseCache.shared.store(result, for: key) }
        return result
    }

    /// The URL has no file extension, or a web-page extension (html / php …): probably a web page rather than a file
    private static func mayBeWebPage(_ url: String) -> Bool {
        guard let u = URL(string: url) else { return false }
        let ext = u.pathExtension.lowercased()
        return ext.isEmpty || ["html", "htm", "shtml", "php", "asp", "aspx", "jsp", "do", "action"].contains(ext)
    }

    /// Look at the first few bytes to see if it's HTML
    private static func isWebPage(_ url: String) async throws -> Bool {
        let head = try await HTTPClient.fetchPrefix(url, headers: [("User-Agent", VideoHTTP.uaIPhone)], limit: 2048)
        let text = String(decoding: head.data, as: UTF8.self).lowercased()
        return text.contains("<html") || text.contains("<!doctype html") || text.contains("<head")
    }

    private func enqueueDirect(_ url: String) {
        let name = URL(string: url).map { u -> String in
            let last = u.lastPathComponent.removingPercentEncoding ?? u.lastPathComponent
            return last.isEmpty || last == "/" ? (u.host ?? "download") : last
        } ?? "download"
        let kind: DownloadKind = url.lowercased().contains(".m3u8") ? .hls : .file
        app.downloads.enqueue(DownloadRequest(url: url, headers: ["User-Agent": VideoHTTP.uaChrome],
                                              fileName: kind == .hls ? (name as NSString).deletingPathExtension + ".mp4" : name,
                                              kind: kind, source: "Direct link"))
        app.show("Added to downloads")
        input = ""
    }

    /// Run one resolve in the background; the send button becomes a cancellable progress ring
    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        workTask?.cancel()
        working = true
        let id = UUID()
        workID = id
        workTask = Task { @MainActor in
            // Only hide the progress ring if this is still the current resolve: a superseded old task ending late mustn't close the new task's ring
            defer {
                if workID == id {
                    working = false
                    workTask = nil
                    workID = nil
                }
            }
            do {
                try await operation()
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { app.show(error.localizedDescription, error: true) }
            }
        }
    }

    /// Chinese passcodes: ones marked Quark / UC are parsed directly as Quark passcodes; otherwise ask Xunlei first, and if Xunlei has no matching share, parse as a Quark / UC passcode.
    /// Quark / UC passcodes can only be exchanged for a share ID via the third-party "StarSea" service (only the passcode text is sent); ask for consent first unless "Always Allow" is on
    private func resolveKouling(consented: Bool = false) {
        let text = input
        let quarkFirst = QuarkKouling.mentionsQuarkOrUC(text)
        let tryXunlei = !quarkFirst && XunleiKouling.looksLikeKouling(text)
        let canQuark = QuarkKouling.extract(text) != nil
        let allowed = app.settings.allowCommandService || consented
        run {
            var lastError: Error?
            if tryXunlei {
                do {
                    let url = try await XunleiKouling.resolve(text)
                    try Task.checkCancellation()
                    guard let share = ShareLinkParser.parse(url) else { throw CloudnError("The passcode's link can't be recognized") }
                    shareModel = ShareBrowserModel(app: app, share: share, pwd: share.pwd, sourceText: url)
                    return
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    lastError = error
                }
            }
            guard canQuark else { throw lastError ?? CloudnError("Can't recognize this passcode") }
            guard allowed else {
                askingKoulingConsent = true
                return
            }
            let url = try await QuarkKouling.resolve(text)
            try Task.checkCancellation()
            guard let share = ShareLinkParser.parse(url) else { throw CloudnError("The passcode's link can't be recognized") }
            shareModel = ShareBrowserModel(app: app, share: share, pwd: share.pwd, sourceText: url)
        }
    }
}

/// A recent entry row: platform icon, title, source, download status
private struct HistoryRow: View {
    let item: Bookmark
    let progress: (done: Int, total: Int)?
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                if let mark = ResolveView.mark(for: item.text) {
                    PlatformTile(mark: mark, size: 36)
                } else {
                    RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.fillMuted).frame(width: 36, height: 36)
                        .overlay { IconView(.link, size: 18).foregroundStyle(Color.ink) }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title).font(.body).lineLimit(typeSize.isAccessibilitySize ? 3 : 1).foregroundStyle(Color.ink)
                    Text("\(item.source) · \(item.createdAt.formatted(.relative(presentation: .named)))")
                        .font(.caption).foregroundStyle(Color.ink2).lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                }
                Spacer(minLength: 0)
                trailing
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var trailing: some View {
        if let progress {
            if progress.done == progress.total {
                IconView(.check, size: 18).foregroundStyle(Color.success).accessibilityLabel("Downloaded")
            } else {
                HStack(spacing: 5) {
                    ZStack {
                        Circle().stroke(Color.track, lineWidth: 2)
                        Circle().trim(from: 0, to: Double(progress.done) / Double(max(1, progress.total)))
                            .stroke(.tint, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                    .frame(width: 15, height: 15)
                    Text("\(progress.done)/\(progress.total)").font(.figuresSmall).foregroundStyle(.tint)
                }
            }
        } else {
            IconView(.chevronRight, size: 14).foregroundStyle(Color.ink3)
        }
    }
}

/// A batch job row: title, progress, failure count; tap to return to the progress page
private struct BatchJobRow: View {
    let job: BatchJob
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                ZStack {
                    if job.running {
                        ProgressRing(value: Double(job.doneCount + job.failedCount) / Double(max(1, job.items.count)), size: 22)
                    } else if job.failedCount > 0 {
                        IconView(.warning, size: 18).foregroundStyle(Color.clayInk)
                    } else if job.finished {
                        IconView(.checkCircle, size: 18).foregroundStyle(Color.success)
                    } else {
                        IconView(.clock, size: 18).foregroundStyle(Color.ink3)
                    }
                }
                .frame(width: 36, height: 36)
                .background(Color.fillMuted, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(job.title).font(.body).lineLimit(typeSize.isAccessibilitySize ? 3 : 1).foregroundStyle(Color.ink)
                    Text(detail).font(.caption).foregroundStyle(job.failedCount > 0 ? Color.clayInk : Color.ink2)
                        .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                }
                Spacer(minLength: 0)
                IconView(.chevronRight, size: 14).foregroundStyle(Color.ink3)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(job.title), \(detail)")
    }

    private var detail: String {
        var text = "\(job.doneCount) / \(job.items.count) added to downloads"
        if job.failedCount > 0 { text += " · \(job.failedCount) failed" }
        if job.running { text += " · Resolving…" } else if !job.finished { text += " · Stopped" }
        return text
    }
}

/// Detection result for one input
private struct InputDetection {
    let detected: DetectedInput?
    /// When no link is detected: looks like a Xunlei passcode / a Quark (UC) passcode can be extracted
    let xunlei: Bool
    let quark: Bool
    /// When detected as video, all video links in the text (deduplicated)
    let batchLinks: [String]

    @MainActor init(_ text: String) {
        let detected = DetectedInput.detect(text)
        self.detected = detected
        xunlei = detected == nil && XunleiKouling.looksLikeKouling(text)
        quark = detected == nil && QuarkKouling.extract(text) != nil
        if case .video = detected { batchLinks = ResolveView.videoLinks(in: text) } else { batchLinks = [] }
    }
}

/// URL for the web sniffer to open
private struct SniffTarget: Identifiable {
    let url: String
    var id: String { url }
}

/// Link to re-resolve after "Sign In"; stamp is the main account's save time before signing in, used to tell whether the user actually signed in again
private struct LoginRetry {
    let text: String
    let kind: AccountKind
    let stamp: Date?
}

/// Sniffer offer after a failed parse
private struct SniffOffer {
    let url: String
    let message: String
    /// Original input: for re-resolving after signing in
    var text = ""
    /// Platform that can be signed in to in place (when sign-in is needed / login expired)
    var loginKind: AccountKind?
}
