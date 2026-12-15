// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import SwiftUI
import UIKit
import WebKit

/// One media URL caught in a web page
struct SniffedMedia: Identifiable, Equatable {
    enum Kind { case hls, video, audio }
    let id = UUID()
    let url: String
    let kind: Kind
    /// The page it was found on (used as Referer when downloading)
    let page: String
    let title: String
    /// Size / duration / quality probed before download
    var info: MediaProbeResult?
    var probing = true

    /// One line of description shown in the list: quality · size · duration
    var detail: String {
        guard let info else { return probing ? "Getting size…" : "Size unknown" }
        var parts: [String] = []
        if info.height > 0 { parts.append("\(info.height)p") }
        if let size = info.size { parts.append((info.estimated ? "~" : "") + ByteFormat.string(size)) }
        if let d = info.duration { parts.append(Self.clock(d)) }
        return parts.isEmpty ? "Size unknown" : parts.joined(separator: " · ")
    }

    var isPreview: Bool { info?.looksLikePreview ?? false }

    /// For sorting: duration first, then size
    var weight: Double { (info?.duration ?? 0) * 1_000_000_000 + Double(info?.size ?? 0) }

    static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < 1e9 else { return "--:--" }
        let s = Int(seconds.rounded())
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    var label: String {
        switch kind {
        case .hls: return "m3u8 stream"
        case .video: return "Video"
        case .audio: return "Audio"
        }
    }

    static func classify(_ url: String) -> Kind {
        let lower = url.lowercased()
        let path = (URL(string: url)?.path ?? lower).lowercased()
        if path.hasSuffix(".m3u8") || lower.contains(".m3u8?") || lower.contains("mime_type=application/x-mpegurl") { return .hls }
        for ext in [".mp3", ".m4a", ".aac", ".wav", ".ogg", ".flac", ".opus"] where path.hasSuffix(ext) { return .audio }
        return .video
    }
}

/// Web sniffer: opens a web page in-app and lists the audio/video URLs the page plays / requests; tap one to download.
/// Good for sites without dedicated support; sites using MSE segmented playback (blob: URLs) can't be caught as whole files,
/// but you can "Record Stream": the data the page feeds to its player is saved while it plays.
struct SnifferView: View {
    private let url: String
    private var demo: SnifferBrowser?
    @State private var session: BrowserSession?

    init(url: String) { self.url = url }

    #if DEBUG
    init(browser: SnifferBrowser) {
        url = browser.currentURL
        demo = browser
    }
    #endif

    var body: some View {
        ZStack {
            if let session {
                SnifferPage(browser: session.browser, session: session)
                    .id(session.tabs.selected)
            } else {
                ProgressView()
            }
        }
        .sheet(isPresented: Binding(get: { session?.showingTabs ?? false },
                                    set: { session?.showingTabs = $0 })) {
            if let session { BrowserTabsView(session: session) }
        }
        .onAppear { if session == nil { session = BrowserSession(url: url, demo: demo) } }
        .onDisappear {
            session?.shutdown()
            session = nil
        }
    }
}

private struct SnifferPage: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Bindable var browser: SnifferBrowser
    let session: BrowserSession
    /// URLs being prepared for download (fetching cookies takes a moment): double taps don't queue twice
    @State private var enqueuing = Set<String>()
    /// Address bar text while editing; shows the current page URL otherwise
    @State private var address = ""
    @State private var showingHistory = false
    @FocusState private var addressFocused: Bool

    var body: some View {
        NavigationStack {
            SnifferWebView(browser: browser)
                .ignoresSafeArea(edges: .bottom)
                .overlay { if let error = browser.loadError { loadErrorCard(error) } }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    VStack(spacing: 0) {
                        if browser.mseDetected || browser.recording { recordBar }
                        addressBar
                        bottomBar
                    }
                }
                .navigationTitle(browser.title.isEmpty ? "Web Sniffer" : browser.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { dismiss() }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            addressFocused = false
                            session.showingTabs = true
                        } label: {
                            Text("\(session.tabs.pages.count)").font(.caption.bold())
                                .frame(minWidth: 23, minHeight: 23)
                                .overlay(RoundedRectangle(cornerRadius: 5).stroke(lineWidth: 1.6))
                        }
                        .accessibilityLabel("Tabs")
                        .accessibilityValue("\(session.tabs.pages.count)")
                        .disabled(browser.recording || browser.savingRecording)
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            adBlockControls
                            Button { browser.navigate(BrowserAddress.home) } label: {
                                Label("Home", systemImage: "house")
                            }
                            pageActions
                            Button { showingHistory = true } label: {
                                Label("History", systemImage: "clock.arrow.circlepath")
                            }
                            Menu {
                                ForEach(app.bookmarks.bookmarks.filter { BrowserAddress.webURL($0.text) != nil }) { bookmark in
                                    Button { browser.navigate(bookmark.text) } label: {
                                        Text(bookmark.title)
                                        Text(bookmark.text)
                                    }
                                }
                            } label: { Label("Web Bookmarks", glyph: .star) }
                            .disabled(!app.bookmarks.bookmarks.contains { BrowserAddress.webURL($0.text) != nil })
                        } label: {
                            IconView(.more, size: 20).foregroundStyle(Color.ink)
                        }
                        .accessibilityLabel("More")
                    }
                }
                .sheet(isPresented: $browser.showingList) { mediaList.presentationDetents([.medium, .large]) }
                .sheet(isPresented: $browser.showingRecorder) { recorderSheet.presentationDetents([.medium, .large]) }
                .sheet(isPresented: $showingHistory) {
                    BrowserHistoryView { browser.navigate($0) }
                }
        }
        // A light haptic the first time media is found (the bottom button goes from gray to lit)
        .sensoryFeedback(.success, trigger: browser.medias.isEmpty) { wasEmpty, isEmpty in wasEmpty && !isEmpty }
        .onChange(of: browser.currentURL) { _, _ in session.remember(browser) }
        .onChange(of: browser.title) { _, _ in session.remember(browser) }
    }

    private var adBlockControls: some View {
        Section {
            Toggle("Block Ads", isOn: Binding(
                get: { browser.blocksAds },
                set: { browser.setBlocking($0) }
            ))
            if browser.blocksAds, let host = BrowserAdBlock.exceptionHost(browser.currentURL) {
                Toggle("Allow Ads on \(host)", isOn: Binding(
                    get: { browser.adExceptions.contains(host) },
                    set: { browser.setException($0, host: host) }
                ))
            }
            if browser.blockerFailed { Text("Ad blocker unavailable") }
        }
        .disabled(browser.recording || browser.savingRecording || browser.updatingRules || browser.loading)
    }

    @ViewBuilder
    private var pageActions: some View {
        if let url = BrowserAddress.webURL(browser.currentURL) {
            let saved = app.bookmarks.isBookmarked(url.absoluteString)
            Button {
                let title = browser.title.isEmpty ? (url.host ?? url.absoluteString) : browser.title
                app.bookmarks.toggle(title: title, text: url.absoluteString, source: Bookmark.browserSource)
                app.show(saved ? "Bookmark removed" : "Bookmarked")
            } label: {
                Label(saved ? "Remove Bookmark" : "Bookmark Page", systemImage: saved ? "star.slash" : "star")
            }
            .disabled(browser.loading)
            Button {
                Clipboard.copy(url.absoluteString)
                app.show("Page URL copied")
            } label: { Label("Copy Page URL", glyph: .link) }
            ShareLink(item: url) { Label("Share Page", systemImage: "square.and.arrow.up") }
            Button { UIApplication.shared.open(url) } label: { Label("Open in Safari", systemImage: "safari") }
        }
    }

    /// The page didn't open (offline, wrong address, certificate problem): explain why and offer retry, instead of a blank screen
    private func loadErrorCard(_ message: String) -> some View {
        ZStack {
            Color.paper.ignoresSafeArea()
            EmptyStateCard(icon: .warning, title: "Couldn't Open Page", detail: message, actionTitle: "Retry") { browser.retry() }
                .padding(.horizontal, 24)
        }
    }

    // MARK: Recording MSE streams

    private var recordBar: some View {
        Button { browser.showingRecorder = true } label: {
            HStack(spacing: 8) {
                Image(systemName: browser.recording ? "record.circle.fill" : "record.circle")
                    .foregroundStyle(browser.recording ? Color.red : Color.clayInk)
                if browser.recording {
                    Text("Recording · " + ByteFormat.string(browser.recordedBytes))
                        .font(.subheadline.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(Color.ink)
                } else {
                    Text("MSE stream detected (recordable)")
                        .font(.subheadline)
                        .foregroundStyle(Color.ink)
                }
                Spacer(minLength: 8)
                Text(browser.recording ? "Stop Recording" : "Record Stream")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.clayInk)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(.bar)
    }

    private var recorderSheet: some View {
        NavigationStack {
            List {
                Section {
                    recorderStatus
                }
                Section {
                    tip("1", "Tap \"Start Recording\", go back to the page and play from start to finish. If part was already played, reload the page first, or the beginning won't be recorded.")
                    tip("2", "Only what the page actually loads is recorded; parts skipped by seeking aren't.")
                    tip("3", "You can speed up recording with the player's playback speed; avoid switching quality midway.")
                    tip("4", "When it finishes, tap \"Stop & Save\" and the video appears in the download list. At most 2 GB per recording.")
                } header: {
                    Text("How to Record")
                } footer: {
                    Text("This site plays in segments (MSE) with no directly downloadable URL, so it can only be recorded while playing. You can close this panel while recording.")
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { recorderButtons }
            .navigationTitle("Record Stream")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var recorderStatus: some View {
        VStack(alignment: .leading, spacing: 4) {
            if browser.savingRecording {
                HStack(spacing: 8) {
                    Spinner(size: 14)
                    Text("Saving…").font(.subheadline.weight(.semibold)).foregroundStyle(Color.ink)
                }
            } else if browser.recording {
                HStack(spacing: 6) {
                    Image(systemName: "record.circle.fill").foregroundStyle(Color.red)
                    Text("Recorded " + ByteFormat.string(browser.recordedBytes))
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(Color.ink)
                    if browser.recordedTracks > 0 {
                        Text("· \(browser.recordedTracks) track" + (browser.recordedTracks == 1 ? "" : "s")).font(.subheadline).foregroundStyle(Color.ink2)
                    }
                }
                if browser.recordCapped {
                    Text("Reached the 2 GB limit; further content won't be recorded. Stop and save.")
                        .font(.footnote)
                        .foregroundStyle(Color.clayInk)
                } else if browser.recordedBytes == 0 {
                    Text("No data yet: play the video on the page.")
                        .font(.footnote)
                        .foregroundStyle(Color.ink2)
                }
            } else {
                Text("MSE stream detected").font(.subheadline.weight(.semibold)).foregroundStyle(Color.ink)
                if !browser.mseSummary.isEmpty {
                    Text(browser.mseSummary).font(.monoSmall).foregroundStyle(Color.ink3).lineLimit(3)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func tip(_ number: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(number).font(.figuresSmall).foregroundStyle(Color.clayInk)
            Text(text).font(.subheadline).foregroundStyle(Color.ink)
        }
    }

    private var recorderButtons: some View {
        HStack(spacing: 12) {
            if browser.recording {
                Button("Discard") {
                    browser.cancelRecording()
                    app.show("Recording discarded")
                }
                .buttonStyle(PillButtonStyle(kind: .secondary, height: 44))
                // Width goes on the label so the capsule fills (on the outside it can't stretch)
                Button { saveRecording() } label: { Text("Stop & Save").frame(maxWidth: .infinity) }
                    .buttonStyle(PillButtonStyle(kind: .primary, height: 44))
            } else {
                Button {
                    browser.startRecording()
                    browser.showingRecorder = false
                    app.show("Recording started: play the video on the page")
                } label: {
                    Text("Start Recording").frame(maxWidth: .infinity)
                }
                .buttonStyle(PillButtonStyle(kind: .primary, height: 44))
                .disabled(browser.savingRecording)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func saveRecording() {
        Task {
            // Double-tapping "Stop & Save": the first already stopped it, later ones don't report "not recording"
            guard browser.recording else { return }
            do {
                let message = try await browser.stopRecording(into: app.downloads)
                browser.showingRecorder = false
                app.show(message)
            } catch {
                app.show(error.localizedDescription, error: true)
            }
        }
    }

    /// Type a URL or search words; the field shows the current page when not editing
    private var addressBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(Color.ink3)
            TextField("Search or enter website", text: $address)
                .focused($addressFocused)
                .keyboardType(.webSearch)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.go)
                .onSubmit {
                    browser.navigate(address)
                    addressFocused = false
                }
            if addressFocused && !address.isEmpty {
                Button { address = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Color.ink3) }
                    .accessibilityLabel("Clear")
            }
            if !addressFocused {
                Button { browser.loading ? browser.stop() : browser.retry() } label: {
                    Image(systemName: browser.loading ? "xmark" : "arrow.clockwise")
                        .frame(width: 32, height: 38)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(browser.loading ? "Stop Loading" : "Reload")
            }
        }
        .font(.subheadline)
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(Color.ink.opacity(0.07), in: Capsule())
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .background(.bar)
        .onChange(of: addressFocused) { _, _ in address = browser.currentURL }
        .onChange(of: browser.currentURL, initial: true) { _, url in if !addressFocused { address = url } }
    }

    private var bottomBar: some View {
        HStack(spacing: 18) {
            Button { browser.webView.goBack() } label: { Image(systemName: "chevron.left") }
                .disabled(!browser.canGoBack)
                .accessibilityLabel("Back")
            Button { browser.webView.goForward() } label: { Image(systemName: "chevron.right") }
                .disabled(!browser.canGoForward)
                .accessibilityLabel("Forward")
            Spacer()
            Button { browser.showingList = true } label: {
                HStack(spacing: 6) {
                    if browser.loading { Spinner(size: 14) }
                    Text(browser.medias.isEmpty ? (browser.loading ? "Looking for videos…" : "Play a video to detect it") : "Media (\(browser.medias.count))")
                }
            }
            .buttonStyle(PillButtonStyle(kind: browser.medias.isEmpty ? .secondary : .primary, height: 36))
            .disabled(browser.medias.isEmpty)
        }
        .font(.body.weight(.medium))
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var mediaList: some View {
        let sorted = browser.medias.sorted { $0.weight > $1.weight }
        let main = sorted.filter { !$0.isPreview }
        let previews = sorted.filter { $0.isPreview }
        return NavigationStack {
            List {
                Section {
                    // The longest is usually the main video: mark it "Recommended"
                    ForEach(main) { mediaRow($0, recommended: sorted.count > 1 && $0.id == main.first?.id) }
                } footer: {
                    Text("Sorted by duration; the longest is usually the main video. If nothing's found, tap play on the page first.")
                }
                if !previews.isEmpty {
                    Section {
                        ForEach(previews) { mediaRow($0, recommended: false) }
                    } header: {
                        Text("Possibly previews or ads")
                    } footer: {
                        Text("Videos under 30 seconds or very small are most likely previews or ads.")
                    }
                }
            }
            .navigationTitle("Found Media")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    /// One media item: tap the row or the trailing download button to add it; once added the trailing shows progress / downloaded, and the panel stays open for more
    private func mediaRow(_ media: SniffedMedia, recommended: Bool) -> some View {
        HStack(spacing: 10) {
            Button { download(media) } label: {
                HStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 3) {
                        // Name and "Recommended" on one line, specs on their own: rows align and specs don't wrap because of the badge
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(media.label).font(.subheadline.weight(.semibold)).foregroundStyle(Color.ink)
                            if recommended {
                                Text("Recommended")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(Color.clayInk)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.claySoft, in: Capsule())
                            }
                        }
                        Text(media.detail).font(.figuresSmall).foregroundStyle(media.isPreview ? Color.ink3 : Color.clayInk)
                        Text(media.url).font(.monoSmall).foregroundStyle(Color.ink3).lineLimit(2)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            DownloadStateControl(item: controlItem(for: media),
                                 busy: enqueuing.contains(media.url)) { download(media) }
        }
        .contextMenu {
            Button {
                Clipboard.copy(media.url)
                app.show("URL copied")
            } label: { Label("Copy URL", glyph: .link) }
        }
    }

    private func controlItem(for media: SniffedMedia) -> DownloadItem? {
        let item = app.downloads.itemsByURL[media.url]
        // A re-detected URL can have new headers even if the path is unchanged.
        if media.kind == .hls, item?.status == .failed || item?.status == .paused { return nil }
        return item
    }

    private func download(_ media: SniffedMedia) {
        if media.kind != .hls && app.downloads.items.contains(where: { $0.request.url == media.url && $0.status != .failed }) {
            app.show("Already in the download list")
            return
        }
        guard enqueuing.insert(media.url).inserted else { return }
        Task {
            defer { enqueuing.remove(media.url) }
            let headers = await browser.headers(for: media)
            let base = FileNames.base(media.title, fallback: URL(string: media.page)?.host ?? "video")
            switch media.kind {
            case .hls:
                var request = DownloadRequest(url: media.url, headers: headers, fileName: base + ".mp4", kind: .hls, source: "Web Sniffer")
                if let height = media.info?.height, height > 0 { request.streamHeight = height }
                request.streamDuration = media.info?.duration
                switch await app.downloads.enqueueBrowserStream(request) {
                case .added: app.show("Added to downloads")
                case .resumed: app.show("Link updated. Resuming download")
                case .active: app.show("Already downloading")
                case .completed: app.show("Already downloaded")
                }
            case .video, .audio:
                let ext = URL(string: media.url)?.pathExtension.lowercased() ?? ""
                let fallback = media.kind == .audio ? "m4a" : "mp4"
                let name = base + "." + (ext.isEmpty || ext.count > 5 ? fallback : ext)
                let request = DownloadRequest(url: media.url, headers: headers, fileName: name, kind: .file, source: "Web Sniffer")
                if app.downloads.enqueue(request) { app.show("Added to downloads") }
            }
        }
    }
}

/// Browser state + WKWebView (the page script sends found media URLs back)
@MainActor
@Observable
final class SnifferBrowser: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    @ObservationIgnored let webView: WKWebView
    private(set) var medias: [SniffedMedia] = []
    private(set) var title = ""
    private(set) var currentURL: String
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    private(set) var loading = false
    private let settings = AppModel.shared.settings
    var blocksAds: Bool { settings.blocksAds }
    var adExceptions: Set<String> { settings.adExceptions }
    private(set) var updatingRules = false
    private(set) var blockerFailed = false
    @ObservationIgnored private var pendingPage: URL?
    /// Why the page couldn't open (shows an error card); cleared when a new navigation starts
    private(set) var loadError: String?
    /// Whether a page has ever displayed successfully: later navigation failures (a bad link) don't cover the shown page
    @ObservationIgnored private var committed = false
    var showingList = false
    @ObservationIgnored private var seen = Set<String>()
    /// Media waiting to be probed and the number probing: when the page requests dozens of URLs at once, at most maxProbes are probed at a time
    @ObservationIgnored private var probeQueue: [SniffedMedia] = []
    @ObservationIgnored private var activeProbes = 0
    @ObservationIgnored private var probeTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var sourceScanTask: Task<Void, Never>?
    @ObservationIgnored private var isShutDown = false
    private static let maxProbes = 4

    /// MSE tracks seen on the page: SourceBuffer number → MIME
    private(set) var mseTracks: [String: String] = [:]
    private(set) var recording = false
    private(set) var savingRecording = false
    private(set) var recordedBytes: Int64 = 0
    private(set) var recordedTracks = 0
    private(set) var recordCapped = false
    var showingRecorder = false
    @ObservationIgnored private var recorder: MSERecorder?
    /// Incremented on each recording start; the page script only sends data back when the number is non-zero
    @ObservationIgnored private var recordSession = 0
    /// The frame each SourceBuffer lives in (start / stop recording must reach iframes)
    @ObservationIgnored private var mseFrames: [String: WKFrameInfo] = [:]
    @ObservationIgnored private var recordPage = ""

    var mseDetected: Bool { !mseTracks.isEmpty }

    /// Detected track formats (codecs param removed, deduplicated)
    var mseSummary: String {
        var kinds: [String] = []
        for mime in mseTracks.values {
            let base = mime.split(separator: ";").first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? mime
            let name = base.isEmpty ? "Unknown format" : base
            if !kinds.contains(name) { kinds.append(name) }
        }
        return kinds.sorted().joined(separator: ", ")
    }

    init(url: String) {
        currentURL = url
        let config = WKWebViewConfiguration()
        // Use the default data store: sites signed into here stay signed in, and downloads can carry their cookies
        config.websiteDataStore = .default()
        config.websiteDataStore.useAppProxy()
        config.allowsInlineMediaPlayback = true
        config.applicationNameForUserAgent = "Version/\(LoginWebView.safariVersion) Mobile/15E148 Safari/604.1"
        let controller = WKUserContentController()
        controller.addUserScript(WKUserScript(source: Self.sniffScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        controller.addUserScript(WKUserScript(source: Self.mseScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        config.userContentController = controller
        webView = WKWebView(frame: .zero, configuration: config)
        webView.allowsBackForwardNavigationGestures = true
        super.init()
        controller.add(WeakMessageHandler(self), name: "cloudnSniff")
        controller.add(WeakMessageHandler(self), name: "cloudnMSE")
        webView.navigationDelegate = self
        pendingPage = URL(string: url)
        applyAdRules()
        sourceScanTask = Task { [weak self] in await self?.scanSource(url) }
    }

    func setBlocking(_ enabled: Bool) {
        guard !recording, !savingRecording, !updatingRules else { return }
        settings.blocksAds = enabled
        applyAdRules()
    }

    func setException(_ allowed: Bool, host: String) {
        guard !recording, !savingRecording, !updatingRules else { return }
        if allowed { settings.adExceptions.insert(host) } else { settings.adExceptions.remove(host) }
        applyAdRules()
    }

    @ObservationIgnored private var appliedBlocking = false
    @ObservationIgnored private var appliedExceptions = Set<String>()

    func syncAdRules() {
        if appliedBlocking != blocksAds || appliedExceptions != adExceptions { applyAdRules() }
    }

    // Install before the first request without replacing the web view or its handlers.
    private func applyAdRules() {
        appliedBlocking = blocksAds
        appliedExceptions = adExceptions
        updatingRules = true
        let startingURL = currentURL
        let finish: (WKContentRuleList?) -> Void = { [weak self] list in
            guard let self, !self.isShutDown else { return }
            let controller = self.webView.configuration.userContentController
            controller.removeAllContentRuleLists()
            if let list { controller.add(list) }
            self.blockerFailed = self.blocksAds && list == nil
            self.updatingRules = false
            guard !self.recording, !self.savingRecording else { return }
            if let url = self.pendingPage {
                self.pendingPage = nil
                self.webView.load(URLRequest(url: url))
            } else if !self.loading && self.currentURL == startingURL {
                self.retry()
            }
        }
        guard blocksAds, let json = try? BrowserAdBlock.rules(exceptions: adExceptions) else {
            finish(nil)
            return
        }
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "Cloudn.BrowserAds", encodedContentRuleList: json
        ) { list, _ in finish(list) }
    }

    /// Audio/video URLs written directly in the page source (og:video, <video> tags, .m3u8 / .mp4 in scripts): done alongside page loading,
    /// so found ones are listed without waiting for playback; not found, not a web page or a failed request doesn't affect in-page sniffing
    private func scanSource(_ url: String) async {
        guard let r = try? await HTTPClient.fetchPrefixResponse(url, headers: [("User-Agent", VideoHTTP.uaIPhone)], limit: 1_500_000, timeout: 15),
              r.isSuccess, (r.header("Content-Type") ?? "text/html").lowercased().contains("html") else { return }
        let scan = PageMediaScanner.scan(html: String(decoding: r.data, as: UTF8.self), baseURL: url)
        guard !scan.urls.isEmpty else { return }
        Log.info("Web sniffer: found \(scan.urls.count) media URLs in the page source")
        for media in scan.urls { add(url: media, page: url, title: scan.title) }
    }

    /// Request headers for downloading: the page UA, the page URL as Referer, and the site's cookies
    func headers(for media: SniffedMedia) async -> [String: String] {
        var headers = ["Referer": media.page]
        if let ua = try? await webView.evaluateJavaScript("navigator.userAgent") as? String { headers["User-Agent"] = ua }
        if let host = URL(string: media.url)?.host?.lowercased() {
            let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
            let matched = cookies.filter { cookie in
                let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                return host == domain || host.hasSuffix("." + domain)
            }
            if !matched.isEmpty { headers["Cookie"] = matched.map { "\($0.name)=\($0.value)" }.joined(separator: "; ") }
        }
        return headers
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "cloudnMSE" {
            if let body = message.body as? [String: Any] { handleMSE(body, frame: message.frameInfo) }
            return
        }
        guard let body = message.body as? [String: Any], let url = body["url"] as? String else { return }
        add(url: url, page: body["page"] as? String ?? "", title: body["title"] as? String ?? "")
    }

    private func add(url: String, page: String, title: String) {
        guard url.hasPrefix("http"), !seen.contains(url) else { return }
        seen.insert(url)
        let media = SniffedMedia(url: url, kind: SniffedMedia.classify(url), page: page.isEmpty ? currentURL : page,
                                 title: title.isEmpty ? self.title : title)
        medias.append(media)
        probeQueue.append(media)
        pumpProbes()
    }

    /// Take waiting media off the queue to probe, keeping at most maxProbes in progress
    private func pumpProbes() {
        while !isShutDown, activeProbes < Self.maxProbes, !probeQueue.isEmpty {
            let media = probeQueue.removeFirst()
            activeProbes += 1
            let taskID = UUID()
            probeTasks[taskID] = Task { [weak self] in
                guard let self else { return }
                await self.probe(media)
                self.probeTasks[taskID] = nil
                self.activeProbes = max(0, self.activeProbes - 1)
                self.pumpProbes()
            }
        }
    }

    /// Probe size / duration in the background and fill the results into the list
    private func probe(_ media: SniffedMedia) async {
        let headers = await headers(for: media)
        let info = await MediaProbe.probe(media.url, headers: headers, isHLS: media.kind == .hls)
        guard let i = medias.firstIndex(where: { $0.id == media.id }) else { return }
        medias[i].info = info
        medias[i].probing = false
    }

    // MARK: MSE recording

    /// Page script messages: sb = new SourceBuffer (or changed format), data = a chunk of data appended during recording (base64)
    private func handleMSE(_ body: [String: Any], frame: WKFrameInfo) {
        guard let type = body["type"] as? String, let id = body["sb"] as? String else { return }
        let mime = body["mime"] as? String ?? ""
        switch type {
        case "sb":
            if mseTracks[id] != mime { mseTracks[id] = mime }
            mseFrames[id] = frame
            if recording {
                recorder?.setMime(mime, track: id)
                // A new SourceBuffer appeared during recording (video changed / new iframe): have it send data back too
                if !recordCapped { setRecordFlag(recordSession, frames: [frame]) }
            }
        case "data":
            guard recording, !recordCapped, let recorder, let data = body["data"] as? String else { return }
            let part = body["part"] as? Int ?? 0
            recorder.append(track: id, mime: mime, part: part, base64: data)
        default:
            break
        }
    }

    /// Tell the page (main frame + iframes with MSE) to start / stop sending data back; 0 = stop
    private func setRecordFlag(_ session: Int, frames: [WKFrameInfo]? = nil) {
        let js = "window.__cloudnSetRecord && window.__cloudnSetRecord(\(session));"
        guard let frames else {
            webView.evaluateJavaScript(js, completionHandler: nil)
            for frame in mseFrames.values where !frame.isMainFrame {
                webView.evaluateJavaScript(js, in: frame, in: .page) { _ in }
            }
            return
        }
        for frame in frames {
            webView.evaluateJavaScript(js, in: frame, in: .page) { _ in }
        }
    }

    func startRecording() {
        guard !recording, !savingRecording else { return }
        recorder?.discard()
        let recorder = MSERecorder()
        recorder.onProgress = { [weak self] progress in
            Task { @MainActor [weak self] in self?.applyRecordProgress(progress) }
        }
        self.recorder = recorder
        recordSession += 1
        recording = true
        recordedBytes = 0
        recordedTracks = 0
        recordCapped = false
        recordPage = currentURL
        setRecordFlag(recordSession)
    }

    private func applyRecordProgress(_ progress: MSERecorder.Progress) {
        guard recording else { return }
        recordedBytes = progress.bytes
        recordedTracks = progress.tracks
        if progress.capped && !recordCapped {
            recordCapped = true
            setRecordFlag(0)
        }
    }

    /// Discard the recording (does nothing when not recording)
    func cancelRecording() {
        guard recording else { return }
        setRecordFlag(0)
        recording = false
        recorder?.discard()
        recorder = nil
        recordedBytes = 0
        recordedTracks = 0
        recordCapped = false
    }

    /// Fully release the WKWebView, script handlers and background probe tasks when leaving the sniffer
    func shutdown() {
        guard !isShutDown else { return }
        isShutDown = true
        cancelRecording()
        sourceScanTask?.cancel()
        sourceScanTask = nil
        for (_, task) in probeTasks { task.cancel() }
        probeTasks.removeAll()
        probeQueue.removeAll()
        activeProbes = 0
        webView.stopLoading()
        webView.navigationDelegate = nil
        let ucc = webView.configuration.userContentController
        ucc.removeScriptMessageHandler(forName: "cloudnSniff")
        ucc.removeScriptMessageHandler(forName: "cloudnMSE")
        ucc.removeAllUserScripts()
        webView.loadHTMLString("", baseURL: nil)
    }

    /// Stop recording and save it into the download list, returning a result description for the user
    func stopRecording(into downloads: DownloadStore) async throws -> String {
        guard recording, let recorder else { throw CloudnError("Not currently recording") }
        setRecordFlag(0)
        recording = false
        savingRecording = true
        defer {
            savingRecording = false
            recordedBytes = 0
            recordedTracks = 0
            recordCapped = false
            // Successfully saved files were moved into the downloads folder; delete the remaining temp files
            recorder.discard()
            if self.recorder === recorder { self.recorder = nil }
        }
        let results = await recorder.finish()
        let page = recordPage.isEmpty ? currentURL : recordPage
        let base = FileNames.base(title, fallback: URL(string: page)?.host ?? "video")
        let outcome = try await MSERecordingSaver.save(results, base: base, page: page, workDirectory: recorder.directory, downloads: downloads)
        return outcome.message
    }

    /// Open what was typed in the address bar (a URL, or a search); its source is scanned like the first page's
    func navigate(_ input: String) {
        guard let target = BrowserAddress.url(for: input) else { return }
        loadError = nil
        currentURL = target.absoluteString
        if updatingRules { pendingPage = target } else { webView.load(URLRequest(url: target)) }
        sourceScanTask?.cancel()
        sourceScanTask = Task { [weak self] in await self?.scanSource(target.absoluteString) }
    }

    func stop() {
        pendingPage = nil
        sourceScanTask?.cancel()
        webView.stopLoading()
        loading = false
        refreshState()
    }

    /// Reload; if the page never opened successfully, the webView has no URL and reload does nothing, so load the original URL again
    func retry() {
        guard !updatingRules else { return }
        loadError = nil
        if committed {
            webView.reload()
        } else if let target = URL(string: currentURL) {
            webView.load(URLRequest(url: target))
        }
    }

    private func refreshState() {
        title = webView.title ?? ""
        currentURL = webView.url?.absoluteString ?? currentURL
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        loading = true
        loadError = nil
        // Page changed: the old page's MSE tracks are void (kept while recording, cleared afterwards)
        if !recording && !mseTracks.isEmpty {
            mseTracks = [:]
            mseFrames = [:]
        }
        refreshState()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        committed = true
        loadError = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loading = false
        refreshState()
        if settings.saveBrowserHistory, !isShutDown, let url = webView.url {
            AppModel.shared.browserHistory.record(url.absoluteString, title: title)
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loading = false
        refreshState()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        loading = false
        refreshState()
        // Being superseded by a new navigation (-999), or the page being handed to another app / download (WebKit 102) isn't a failure; a page already shown isn't covered either
        let ns = error as NSError
        let ignored = (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled) || (ns.domain == "WebKitErrorDomain" && ns.code == 102)
        if !ignored && !committed { loadError = ns.localizedDescription }
    }

    /// In every page (including iframes): watch resource loading, fetch / XHR requests and video / audio elements,
    /// and send back URLs that look like audio/video (by extension or m3u8); blob: / data: URLs can't be downloaded and are skipped
    static let sniffScript = """
    (function(){
      if (window.__cloudnSniff) return; window.__cloudnSniff = true;
      var seen = {};
      var rx = /\\.(m3u8|mp4|m4v|mov|webm|flv|mkv|mp3|m4a|aac|wav|ogg|flac|opus)(\\?|#|$)/i;
      function report(u, fromMedia){
        try {
          if (!u || typeof u !== 'string') return;
          if (u.indexOf('blob:') === 0 || u.indexOf('data:') === 0) return;
          u = new URL(u, location.href).href;
          if (seen[u]) return;
          if (!fromMedia && !rx.test(u) && !/mime_type=video|mime_type=application\\/x-mpegurl/i.test(u)) return;
          seen[u] = 1;
          window.webkit.messageHandlers.cloudnSniff.postMessage({url: u, page: location.href, title: document.title || ''});
        } catch (e) {}
      }
      try { new PerformanceObserver(function(list){ list.getEntries().forEach(function(e){ report(e.name, false); }); })
              .observe({entryTypes: ['resource']}); } catch (e) {}
      try { (performance.getEntriesByType('resource') || []).forEach(function(e){ report(e.name, false); }); } catch (e) {}
      var originalFetch = window.fetch;
      if (originalFetch) {
        window.fetch = function(input){
          try { report(typeof input === 'string' ? input : (input && input.url), false); } catch (e) {}
          return originalFetch.apply(this, arguments);
        };
      }
      var originalOpen = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function(method, url){
        try { report(String(url), false); } catch (e) {}
        return originalOpen.apply(this, arguments);
      };
      setInterval(function(){
        try {
          document.querySelectorAll('video, audio, source').forEach(function(el){ report(el.currentSrc || el.src, true); });
        } catch (e) {}
      }, 1500);
      // The main video URL is often written in the page source / embedded data (including JSON-escaped slashes); scan it periodically
      var scans = 0;
      function scanPage(){
        try {
          var html = document.documentElement ? document.documentElement.outerHTML : '';
          if (html.length > 6000000) return;
          var re = /https?:(?:\\\\?\\/){2}[^"'\\s<>]+?\\.(?:m3u8|mp4|m4v)(?:\\?[^"'\\s<>]*)?/gi, m;
          while ((m = re.exec(html)) !== null) {
            report(m[0].replace(/\\\\\\//g, '/').replace(/\\\\u0026/gi, '&').replace(/&amp;/g, '&'), false);
          }
        } catch (e) {}
      }
      var scanTimer = setInterval(function(){ scanPage(); if (++scans >= 10) clearInterval(scanTimer); }, 3000);
      // Many sites only load the main video after play is tapped: once the page loads, play the largest video muted for a moment
      window.addEventListener('load', function(){
        setTimeout(function(){
          try {
            if (window.top !== window) return;
            var best = null, area = 0;
            document.querySelectorAll('video').forEach(function(v){
              var r = v.getBoundingClientRect(); var a = r.width * r.height;
              if (a > area) { area = a; best = v; }
            });
            if (best && best.paused && area > 40000) {
              best.muted = true;
              var p = best.play(); if (p && p.catch) p.catch(function(){});
            }
          } catch (e) {}
          scanPage();
        }, 1500);
      });
    })();
    """

    /// Recording MSE streams: hooks MediaSource.addSourceBuffer / SourceBuffer.appendBuffer.
    /// Normally it only reports which SourceBuffers appeared (remembering each one's latest init segment); once the app starts recording,
    /// each appended chunk is sent back as base64 in pieces of ≤512KB (when recording starts midway, the init segment is sent first).
    /// Raw string: backslashes in the script don't need escaping
    static let mseScript = #"""
    (function(){
      if (window.__cloudnMSE) return; window.__cloudnMSE = true;
      var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.cloudnMSE;
      if (!handler) return;
      var PIECE = 512 * 1024;
      var frameKey = Math.random().toString(36).slice(2, 10);
      var nextId = 1;
      var session = 0;
      function post(msg){ try { handler.postMessage(msg); } catch (e) {} }
      function owner(proto, name){
        while (proto && !Object.prototype.hasOwnProperty.call(proto, name)) proto = Object.getPrototypeOf(proto);
        return proto;
      }
      function bytesOf(data){
        try {
          if (data instanceof ArrayBuffer) return new Uint8Array(data);
          if (ArrayBuffer.isView(data)) return new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
        } catch (e) {}
        return null;
      }
      function isInit(u8){
        if (u8.length >= 8) {
          var t = String.fromCharCode(u8[4], u8[5], u8[6], u8[7]);
          if (t === 'ftyp' || t === 'moov') return true;
        }
        return u8.length >= 4 && u8[0] === 0x1A && u8[1] === 0x45 && u8[2] === 0xDF && u8[3] === 0xA3;
      }
      function b64(u8){
        var s = '', step = 0x8000;
        for (var i = 0; i < u8.length; i += step) s += String.fromCharCode.apply(null, u8.subarray(i, Math.min(u8.length, i + step)));
        return btoa(s);
      }
      function announce(info){
        post({type: 'sb', sb: info.id, mime: info.mime, page: location.href, title: document.title || ''});
      }
      function send(info, u8){
        var parts = Math.max(1, Math.ceil(u8.length / PIECE));
        for (var p = 0; p < parts; p++) {
          var piece = u8.subarray(p * PIECE, Math.min(u8.length, (p + 1) * PIECE));
          post({type: 'data', sb: info.id, mime: info.mime, seq: info.seq++, part: p, parts: parts, data: b64(piece)});
        }
      }
      function onAppend(sb, data){
        var info = sb.__cloudnInfo;
        if (!info) return;
        var u8 = bytesOf(data);
        if (!u8 || !u8.length) return;
        var init = isInit(u8);
        // Remember the latest init segment: when recording starts midway, send it first, otherwise the recorded media segments can't play
        if (init && u8.length <= 4 * 1024 * 1024) info.init = u8.slice();
        if (!session) return;
        if (info.session !== session) {
          info.session = session;
          if (!init && info.init) send(info, info.init);
        }
        send(info, u8);
      }
      function track(sb, mime){
        if (!sb || sb.__cloudnInfo) return;
        var info = {id: frameKey + '-' + (nextId++), mime: String(mime || ''), seq: 0, session: 0, init: null};
        try { Object.defineProperty(sb, '__cloudnInfo', {value: info, enumerable: false}); } catch (e) { sb.__cloudnInfo = info; }
        announce(info);
      }
      function patchAppend(proto){
        if (!proto || typeof proto.appendBuffer !== 'function' || proto.appendBuffer.__cloudn) return;
        var orig = proto.appendBuffer;
        var wrapped = function(data){
          // Hand off to the original method first: if it throws (like buffer full) the page retries, so this one mustn't be recorded
          var result = orig.apply(this, arguments);
          try { onAppend(this, data); } catch (e) {}
          return result;
        };
        wrapped.__cloudn = true;
        proto.appendBuffer = wrapped;
      }
      function patchChangeType(proto){
        if (!proto || typeof proto.changeType !== 'function' || proto.changeType.__cloudn) return;
        var orig = proto.changeType;
        var wrapped = function(type){
          var result = orig.apply(this, arguments);
          try {
            var info = this.__cloudnInfo;
            if (info) { info.mime = String(type || ''); info.init = null; announce(info); }
          } catch (e) {}
          return result;
        };
        wrapped.__cloudn = true;
        proto.changeType = wrapped;
      }
      function patchBuffer(proto){
        patchAppend(owner(proto, 'appendBuffer'));
        patchChangeType(owner(proto, 'changeType'));
      }
      function patchSource(proto){
        proto = owner(proto, 'addSourceBuffer');
        if (!proto || typeof proto.addSourceBuffer !== 'function' || proto.addSourceBuffer.__cloudn) return;
        var orig = proto.addSourceBuffer;
        var wrapped = function(mime){
          var sb = orig.apply(this, arguments);
          try { patchBuffer(Object.getPrototypeOf(sb)); track(sb, mime); } catch (e) {}
          return sb;
        };
        wrapped.__cloudn = true;
        proto.addSourceBuffer = wrapped;
      }
      ['MediaSource', 'ManagedMediaSource', 'WebKitMediaSource'].forEach(function(name){
        try { if (window[name] && window[name].prototype) patchSource(window[name].prototype); } catch (e) {}
      });
      ['SourceBuffer', 'ManagedSourceBuffer'].forEach(function(name){
        try { if (window[name] && window[name].prototype) patchBuffer(window[name].prototype); } catch (e) {}
      });
      // The app starts (recording number) / stops (0) recording through this
      window.__cloudnSetRecord = function(n){ session = Number(n) || 0; };
    })();
    """#
}

#if DEBUG
extension SnifferBrowser {
    /// Screenshot mode: put in demo media and MSE tracks directly (already probed), without waiting for the page to actually play
    func loadDemo(_ list: [(url: String, kind: SniffedMedia.Kind, info: MediaProbeResult)], mse: [String: String] = [:]) {
        for entry in list where !seen.contains(entry.url) {
            seen.insert(entry.url)
            var media = SniffedMedia(url: entry.url, kind: entry.kind, page: currentURL, title: title)
            media.info = entry.info
            media.probing = false
            medias.append(media)
        }
        mseTracks.merge(mse) { $1 }
    }
}
#endif

/// WKUserContentController strongly retains message handlers: a weak reference in between keeps the browser state from never being released
private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?

    init(_ target: WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

private struct SnifferWebView: UIViewRepresentable {
    let browser: SnifferBrowser

    func makeUIView(context: Context) -> WKWebView { browser.webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
