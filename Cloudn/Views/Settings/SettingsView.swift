// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(AppModel.self) private var app
    @State private var cacheCleared = false
    @State private var pickingFolder = false
    @State private var logCleared = false
    @State private var checking = false
    @State private var showingLayout = false
    /// Diagnostic log file: checked once when entering the page, so the disk isn't hit on every UI refresh (toggling switches)
    @State private var logFile: URL?

    var body: some View {
        @Bindable var settings = app.settings
        Form {
            Group {
                    Section {
                        AdaptiveStepper(title: "Concurrent Downloads", value: "\(settings.maxConcurrentTasks)",
                                        number: $settings.maxConcurrentTasks, range: 1...5)
                        AdaptiveStepper(title: "Auto Retry on Failure", value: "\(settings.retryCount)×",
                                        number: $settings.retryCount, range: 0...10)
                        Picker("Speed Limit", selection: $settings.speedLimitKB) {
                            ForEach(SpeedLimitOption.allCases) { Text($0.title).tag($0.rawValue) }
                        }
                        NavigationLink("Connections (per Platform)") { PlatformConnectionsView() }
                        Toggle("Save to Photos When Done", isOn: $settings.autoSaveToPhotos)
                        Toggle("Download Finished Notifications", isOn: $settings.notifyOnFinish)
                        Toggle("Progress on Lock Screen & Dynamic Island", isOn: $settings.liveActivity)
                    } header: {
                        Text("Downloads")
                    } footer: {
                        Text("In the background, regular files keep downloading via the system; m3u8 and separate-track videos resume when you return. Files are in the Files app → On My iPhone → Cloudn.")
                    }

                    Section {
                        Toggle("Suggest Clipboard Links on Return", isOn: $settings.clipboardHint)
                        Toggle("Quark Save-Free Download", isOn: $settings.directFirst)
                        Toggle("Multi-Account Download", isOn: $settings.multiAccountDownload)
                        if settings.multiAccountDownload {
                            Toggle("Multi-Source Segments per File (Experimental)", isOn: $settings.multiSourceDownload)
                        }
                        Toggle("Quark / UC Chinese Passcode Parsing", isOn: $settings.allowCommandService)
                        Toggle("Name Douyin Files \"Nickname_DouyinID_PublishTime\"", isOn: $settings.authorStyledNames)
                    } header: {
                        Text("Resolve")
                    } footer: {
                        Text("Quark save-free: fetch the link directly first, saving temporarily only on failure; when off, always save first and delete after downloading. Multi-account download: with several accounts on one drive, batch downloads rotate accounts per file; multi-source segments make large files download via every account's direct link at once. Quark / UC passcodes must be sent to the third-party \"\(QuarkKouling.serviceName)\" to get a share ID (only the passcode text is sent); when off, you're asked before each use.")
                    }

                    Section {
                        Toggle("Block Ads", isOn: $settings.blocksAds)
                        NavigationLink {
                            AdExceptionsView()
                        } label: {
                            LabeledContent("Website Exceptions", value: "\(settings.adExceptions.count)")
                        }
                    } header: {
                        Text("Ad Blocker")
                    } footer: {
                        Text("Blocks ads in the built-in browser. If a video won’t play, try adding the website to the exceptions.")
                    }

                    Section {
                        Toggle("Add Public Trackers", isOn: $settings.useExtraTrackers)
                    } header: {
                        Text("Magnet / BT")
                    } footer: {
                        Text("Trackers bundled with magnet links are often dead; adding public trackers finds peers faster. BT only downloads, never uploads, and pauses about half a minute after going to the background.")
                    }

                    Section {
                        LabeledContent("Save Finished Files To", value: app.settings.exportFolder?.lastPathComponent ?? "App Downloads Folder")
                        Button("Choose Folder…") { pickingFolder = true }
                        if app.settings.exportFolderBookmark != nil {
                            Button("Reset to App Downloads Folder") { app.settings.setExportFolder(nil) }.foregroundStyle(Color.clayInk)
                        }
                    } header: {
                        Text("Download Location")
                    } footer: {
                        Text("After choosing a folder in the Files app (like iCloud Drive), finished files are moved there, keeping their folder structure.\n\nIf tapping \"Open\" does nothing after choosing, the current signing method doesn't allow access to external folders: multi-select files on the Downloads page and save them to Files with the folder button.")
                    }

                    Section("Appearance") {
                        Picker("Theme", selection: $settings.appearance) {
                            ForEach(Appearance.allCases) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        AccentPicker()
                        PlatformIconStylePicker()
                        Button { showingLayout = true } label: {
                            HStack {
                                Text("\"Me\" Tab Order & Visibility").foregroundStyle(Color.ink)
                                Spacer()
                                IconView(.chevronRight, size: 13).foregroundStyle(Color.ink3)
                            }
                        }
                    }

                    Section {
                        Button {
                            checkUpdate()
                        } label: {
                            HStack {
                                Text("Check for Updates")
                                Spacer()
                                if checking { Spinner(size: 18) } else { Text("Current \(AppModel.currentVersion)").font(.figures).foregroundStyle(Color.ink2) }
                            }
                        }
                        .disabled(checking)
                        Toggle("Automatically Check for Updates", isOn: $settings.autoCheckUpdates)
                        Toggle("Accept Pre-release Updates", isOn: $settings.acceptPrerelease)
                        Menu {
                            Button("Add to SideStore") { addSideloadSource(scheme: "sidestore://source?url=", name: "SideStore") }
                            Button("Add to AltStore") { addSideloadSource(scheme: "altstore://source?url=", name: "AltStore") }
                            Button("Copy Source URL") {
                                Clipboard.copy(sourceURLString())
                                app.show("Source URL copied")
                            }
                        } label: {
                            HStack {
                                Text("Add Sideloading Source").foregroundStyle(Color.ink)
                                Spacer()
                                IconView(.chevronRight, size: 13).foregroundStyle(Color.ink3)
                            }
                        }
                    } header: {
                        Text("Updates")
                    } footer: {
                        Text("Checks GitHub Releases (\(UpdateChecker.repository)), automatically at most once a day; you can also add the source to SideStore / AltStore to receive updates automatically.")
                    }

                    Section {
                        NavigationLink("GitHub Token & Download Mirrors") { GitHubSettingsView() }
                        NavigationLink {
                            NetworkProxyView()
                        } label: {
                            LabeledContent("Network Proxy") {
                                Text(settings.proxy.map { "\($0.kind.title) \($0.host):\($0.port)" } ?? "System")
                                    .foregroundStyle(Color.ink2)
                            }
                        }
                    } header: {
                        Text("Network & GitHub")
                    } footer: {
                        Text("When GitHub is slow, choose a download mirror or set a network proxy.")
                    }

                    Section("Diagnostics") {
                        if let logFile {
                            ShareLink(item: logFile) { Label("Export Diagnostic Log", glyph: .share) }
                        }
                        Button(logCleared ? "Log Cleared" : "Clear Log") {
                            Log.clear()
                            logCleared = true
                        }
                        .disabled(logCleared)
                    }

                    Section("Storage") {
                        Button("Open Downloads Folder") {
                            // Open this app's documents folder in the Files app
                            let path = app.downloads.engine.downloadsDirectory.path
                            if let url = URL(string: "shareddocuments://" + path) { UIApplication.shared.open(url) }
                        }
                        Button(cacheCleared ? "Image Cache Cleared" : "Clear Image Cache") {
                            ImageLoader.shared.clear()
                            cacheCleared = true
                        }
                        .disabled(cacheCleared)
                    }

                    Section {
                        NavigationLink("About Cloudn") { AboutView() }
                        NavigationLink("Open Source Licenses") { LicenseView() }
                        Link(destination: URL(string: "https://github.com/mengangs/Cloudn/blob/main/PRIVACY.md")!) {
                            HStack {
                                Text("Privacy Policy").foregroundStyle(Color.ink)
                                Spacer()
                                IconView(.share, size: 14).foregroundStyle(Color.ink3)
                            }
                        }
                    }
            }
            .listRowBackground(Color.surface)
        }
        .scrollContentBackground(.hidden)
        .readableWidth()
        .background(Color.paper)
        .navigationTitle("Settings")
        .sheet(isPresented: $showingLayout) { PlatformLayoutView() }
        .navigationBarTitleDisplayMode(.inline)
        .documentPicker(isPresented: $pickingFolder, types: [.folder], asCopy: false) { urls in
            if let url = urls.first { app.settings.setExportFolder(url) }
        }
        .task {
            if let log = Log.fileURL, FileManager.default.fileExists(atPath: log.path) { logFile = log }
        }
    }
}

extension SettingsView {
    private static let rawSourceURL = "https://raw.githubusercontent.com/\(UpdateChecker.repository)/main/altstore.json"

    private func sourceURLString() -> String {
        GitHubMirror.apply(Self.rawSourceURL, prefix: app.settings.githubMirror)
    }

    private func addSideloadSource(scheme: String, name: String) {
        guard let encoded = sourceURLString().addingPercentEncoding(withAllowedCharacters: .alphanumerics),
              let url = URL(string: scheme + encoded) else { return }
        UIApplication.shared.open(url) { opened in
            if !opened { app.show("\(name) not found; install it first or copy the source URL and add it manually", error: true) }
        }
    }

    private func checkUpdate() {
        checking = true
        Task {
            defer { checking = false }
            do {
                app.settings.lastUpdateCheck = Date()
                if let release = try await UpdateChecker.check(current: AppModel.currentVersion, includePrerelease: app.settings.acceptPrerelease) {
                    app.availableUpdate = release
                } else {
                    app.show("You're on the latest version")
                }
            } catch {
                app.show(error.localizedDescription, error: true)
            }
        }
    }
}

/// New version prompt: version comparison, release notes, download (GitHub / drive) or hand off to a sideloading tool to install directly
/// Stepper: at accessibility sizes the title and value go on top with the +/- buttons below, so the title isn't squeezed into one character per line
private struct AdaptiveStepper: View {
    let title: String
    let value: String
    @Binding var number: Int
    let range: ClosedRange<Int>
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 8) {
                Text(title)
                Text(value).foregroundStyle(Color.ink2)
                Stepper(title, value: $number, in: range).labelsHidden()
            }
            .accessibilityElement(children: .combine)
        } else {
            Stepper(value: $number, in: range) {
                LabeledContent(title, value: value)
            }
        }
    }
}

struct UpdateSheet: View {
    let release: AppRelease
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var busy: String?

    private var shares: [ParsedShare] { UpdatePackage.shares(in: release.notes) }

    /// The sideloading tool's "install from link": hands it the IPA URL to download and install itself
    private static let installers: [(name: String, scheme: String)] = [
        ("TrollStore", "apple-magnifier://install?url="), ("SideStore", "sidestore://install?url="), ("AltStore", "altstore://install?url=")
    ]

    var body: some View {
        NavigationStack {
            List {
                Group {
                    Section { summary }
                    if !release.notes.isEmpty {
                        Section("Release Notes") {
                            MarkdownText(source: release.notes)
                                .textSelection(.enabled)
                                .padding(.vertical, 4)
                        }
                    }
                    if !release.ipaURL.isEmpty || !shares.isEmpty {
                        Section {
                            if !release.ipaURL.isEmpty { installMenu }
                            ForEach(shares, id: \.url) { share in
                                Button {
                                    guard busy == nil else { return }
                                    busy = share.url
                                    Task {
                                        await app.startUpdateDownload(share)
                                        busy = nil
                                        dismiss()
                                    }
                                } label: {
                                    HStack {
                                        Label("Drive Download · \(share.platform.displayName)", glyph: .cloud)
                                        Spacer()
                                        if busy == share.url { Spinner(size: 16) }
                                    }
                                }
                                .disabled(busy != nil)
                            }
                        } header: {
                            Text("Other Options")
                        } footer: {
                            Text("After downloading, long-press the package on the Downloads page and use \"Share\" to hand it to a tool like TrollStore or SideStore to install. When GitHub is slow, use the drive download instead.")
                        }
                    }
                    Section {
                        if let url = URL(string: release.pageURL) {
                            Button { openURL(url) } label: { Label("Go to Release Page", glyph: .share) }
                        }
                        Button("Ignore This Version") {
                            app.settings.skippedVersion = release.tag
                            dismiss()
                        }
                        .foregroundStyle(Color.clayInk)
                    }
                }
                .listRowBackground(Color.surface)
            }
            .paperList()
            .safeAreaInset(edge: .bottom) {
                if !release.ipaURL.isEmpty {
                    Button(action: downloadFromGitHub) {
                        Label(release.ipaSize > 0 ? "Download Update · \(ByteFormat.string(release.ipaSize))" : "Download Update", glyph: .download)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(PillButtonStyle(kind: .primary, height: 50))
                    .floatingShadow()
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .padding(.bottom, 8)
                    .bottomBarBackdrop()
                }
            }
            .navigationTitle("New Version Available")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Later") { dismiss() } }
            }
        }
    }

    /// 1.0.0 → 1.1.0, release date and package size
    private var summary: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(AppModel.currentVersion).font(.cardTitle).foregroundStyle(Color.ink3)
                IconView(.chevronRight, size: 14).foregroundStyle(Color.ink3)
                Text(release.tag).font(.pageTitle).foregroundStyle(Color.ink)
                if release.isPrerelease {
                    Text("Pre-release")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Color.claySoft, in: Capsule())
                        .foregroundStyle(Color.clayInk)
                }
            }
            let details = [Self.dateText(release.publishedAt).map { "Released \($0)" },
                           release.ipaSize > 0 ? "Package \(ByteFormat.string(release.ipaSize))" : nil].compactMap { $0 }
            if !details.isEmpty {
                Text(details.joined(separator: " · ")).font(.footnote).foregroundStyle(Color.ink3)
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }

    /// Hand off to a sideloading tool to install directly from the link
    private var installMenu: some View {
        Menu {
            ForEach(Self.installers, id: \.name) { installer in
                Button("Install with \(installer.name)") { install(with: installer) }
            }
        } label: {
            Label("Install Directly with a Sideloading Tool", glyph: .share)
        }
    }

    private func downloadFromGitHub() {
        let name = URL(string: release.ipaURL)?.lastPathComponent ?? "Cloudn.ipa"
        app.downloadGitHubFile(url: release.ipaURL, name: name.isEmpty ? "Cloudn.ipa" : name, size: release.ipaSize > 0 ? release.ipaSize : -1)
        app.selectedTab = .downloads
        dismiss()
    }

    private func install(with installer: (name: String, scheme: String)) {
        let ipa = GitHubMirror.apply(release.ipaURL, prefix: app.settings.githubMirror)
        guard let encoded = ipa.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
              let url = URL(string: installer.scheme + encoded) else { return }
        UIApplication.shared.open(url) { opened in
            if !opened { app.show("\(installer.name) not found; install it first, or use \"Download Update\" instead", error: true) }
        }
    }

    static func dateText(_ iso: String) -> String? {
        guard let date = ISO8601DateFormatter().date(from: iso) else { return nil }
        return date.formatted(.dateTime.year().month().day())
    }
}

struct AboutView: View {
    private var version: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(v) (\(b))"
    }

    var body: some View {
        List {
            Section {
                VStack(spacing: 12) {
                    Image("Logo")
                        .resizable()
                        .frame(width: 96, height: 96)
                        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                        .overlay { RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Color.hairline, lineWidth: 1) }
                    Text("Cloudn").font(.pageTitle).foregroundStyle(Color.ink)
                    Text("Version \(version)").font(.figures).foregroundStyle(Color.ink3)
                    Text("Paste share links to browse and download drive files and short videos at high speed.")
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(Color.ink2)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .listRowBackground(Color.clear)
            }
            Group {
                Section("Features") {
                    LabeledContent("Drives", value: SharePlatform.allCases.filter(\.isResolvable).map(\.displayName).joined(separator: ", "))
                    LabeledContent("Video", value: VideoPlatform.allCases.map(\.displayName).joined(separator: ", "))
                    LabeledContent("Downloads", value: "Multi-connection segments · Resume · m3u8 · Audio/video merging")
                }
                Section {
                    Text("This app is independently developed by an individual, for learning and technical exchange only. Only parse content you have the right to access, and follow each platform's terms of service and local laws.")
                        .font(.footnote)
                        .foregroundStyle(Color.ink2)
                }
            }
            .listRowBackground(Color.surface)
        }
        .paperList()
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct LicenseView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Cloudn is released under the GNU Affero General Public License v3.0 (AGPL-3.0).")
                    .font(.cardTitle)
                    .foregroundStyle(Color.ink)
                Text("""
                The protocol implementations of some drives and video platforms are based on the open-source project YunX (https://github.com/CYQawa/YunX, AGPL-3.0); \
                under that license, Cloudn's complete source code is likewise available under AGPL-3.0.

                Parsing for other video platforms is based on: ParseHub (https://github.com/z-mio/ParseHub, MIT License, Copyright (c) 2024 梓澪), \
                parse-video (https://github.com/wujunwei928/parse-video, MIT License, Copyright (c) 2022 wujunwei928), \
                and yt-dlp (https://github.com/yt-dlp/yt-dlp, Unlicense / public domain). \
                The YouTube signature solver scripts come from yt-dlp-ejs (Unlicense), which bundles meriyah (ISC License) and astring (MIT License).

                Platform icons are adapted from Arcticons (https://github.com/Arcticons-Team/Arcticons, CC BY-SA 4.0); \
                icons for 115, GuangYa Drive, Lanzou Cloud, Lanzou Cloud Plus, AcFun and later-added platforms were drawn by this project to the same spec and are likewise provided under CC BY-SA 4.0. \
                Among the filled platform icons, Baidu, Bilibili, Douyin, Kuaishou, Weibo, Xiaohongshu, Pixiv and GitHub come from Simple Icons (https://simpleicons.org, CC0 1.0); \
                the rest were drawn by this project based on the outline icons above (CC BY-SA 4.0); \
                platform names and logos belong to their owners and are used only to identify the source.

                The title font is a subset of Source Han Serif (Noto Serif SC, SIL Open Font License 1.1); its license text is distributed with the app.

                This program comes with no warranty. See the LICENSE file in the source repository or https://www.gnu.org/licenses/agpl-3.0.html.
                """)
                .font(.callout)
                .foregroundStyle(Color.ink2)
                .textSelection(.enabled)
            }
            .padding()
        }
        .background(Color.paper)
        .navigationTitle("Open Source Licenses")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Platform icon style: outline / filled, each with a row of previews; tap a row to choose it
struct PlatformIconStylePicker: View {
    @Environment(AppModel.self) private var app
    private let samples: [PlatformMark] = [.share(.quark), .share(.baidu), .share(.xunlei), .share(.pan115), .video(.bilibili), .video(.douyin), .github]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Platform Icons")
            ForEach(PlatformIconStyle.allCases) { style in
                let on = app.settings.platformIconStyle == style
                Button {
                    withAnimation(.snappy) { app.settings.platformIconStyle = style }
                } label: {
                    HStack(spacing: 12) {
                        SelectMark(on: on, size: 20)
                        Text(style.title).font(.subheadline).foregroundStyle(Color.ink).frame(width: 34, alignment: .leading)
                        HStack(spacing: 10) {
                            ForEach(samples, id: \.name) { mark in
                                Image(mark.asset(style))
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 18, height: 18)
                                    .foregroundStyle(mark.isVideo ? Color.clayInk : Color.ink)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(style.title) platform icons")
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(.vertical, 4)
        .sensoryFeedback(.selection, trigger: app.settings.platformIconStyle)
    }
}

