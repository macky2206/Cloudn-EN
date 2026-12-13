// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import SwiftUI

@main
struct CloudnApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel.shared
    @Environment(\.scenePhase) private var scenePhase

    init() {
        Typeface.applyNavigationBarFonts()
        // Clean up the MKV conversion cache: old files not viewed for over 7 days, or beyond 2GB total
        Task.detached(priority: .background) { ConvertedCache.trim() }
    }

    var body: some Scene {
        WindowGroup {
            Group {
                #if DEBUG
                // Screenshot mode (-CloudnScreenshot, Debug builds only): go straight to the given page with no notice / update prompts. See ScreenshotMode.swift
                if let screen = ScreenshotMode.screen {
                    ScreenshotRootView(screen: screen)
                } else {
                    RootView()
                }
                #else
                RootView()
                #endif
            }
            .environment(model)
            .onOpenURL { model.handle(url: $0) }
            .preferredColorScheme(model.settings.appearance.colorScheme)
            .tint(model.settings.accentColor)
            .environment(\.accentTint, model.settings.accentUIColor)
        }
        .onChange(of: scenePhase) { _, phase in
            model.scenePhaseChanged(phase)
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        AppTabView { ResolveView() } me: { AccountsView() }
        .acceptsLinkDrop()
        .background(Color.paper)
        .background(WindowSceneReader { ToastWindowPresenter.shared.install(in: $0, model: model) })
        .background(WindowTint(color: model.settings.accentUIColor))
        .sheet(isPresented: Binding(get: { !model.settings.acceptedNotice }, set: { _ in })) {
            NoticeSheet { model.settings.acceptedNotice = true }
                .interactiveDismissDisabled()
        }
        // On first launch, read the notice first, then prompt for updates (two sheets can't show at once)
        .sheet(item: Binding(get: { model.settings.acceptedNotice ? model.availableUpdate : nil },
                             set: { model.availableUpdate = $0 })) {
            UpdateSheet(release: $0).presentationDetents([.medium, .large])
        }
        .alert("Already in Downloads", isPresented: Binding(get: { !model.downloads.duplicates.isEmpty }, set: { _ in })) {
            Button("Update Link") { model.downloads.resolveDuplicates(updateLink: true) }
            Button("Download Again") { model.downloads.resolveDuplicates(updateLink: false, downloadAgain: true) }
            Button("Cancel", role: .cancel) { model.downloads.resolveDuplicates(updateLink: false) }
        } message: {
            let list = model.downloads.duplicates
            Text(list.count == 1
                 ? "\"\(list[0].existing.displayName)\" is already in the list and not finished. Continue it with the new link, keeping what's downloaded?"
                 : "\(list.count) files are already in the list and not finished. Continue them with the new links, keeping what's downloaded?")
        }
    }
}

/// The three tabs. From iOS 18, a tab bar that can switch to a sidebar: expandable into a sidebar on iPad, same as before on iPhone; iOS 17 stays as is
struct AppTabView<Resolve: View, Me: View>: View {
    @ViewBuilder var resolve: Resolve
    @ViewBuilder var me: Me
    @Environment(AppModel.self) private var model

    var body: some View {
        let selection = Bindable(model).selectedTab
        if #available(iOS 18.0, *) {
            TabView(selection: selection) {
                Tab(value: AppTab.resolve) { resolve } label: { resolveLabel }
                Tab(value: AppTab.downloads) { DownloadsView() } label: { downloadsLabel }
                    .badge(model.downloads.activeCount)
                Tab(value: AppTab.me) { me } label: { meLabel }
            }
            .tabViewStyle(.sidebarAdaptable)
        } else {
            TabView(selection: selection) {
                resolve
                    .tabItem { resolveLabel }
                    .tag(AppTab.resolve)
                DownloadsView()
                    .tabItem { downloadsLabel }
                    .badge(model.downloads.activeCount)
                    .tag(AppTab.downloads)
                me
                    .tabItem { meLabel }
                    .tag(AppTab.me)
            }
        }
    }

    private var resolveLabel: some View { Label { Text("Resolve") } icon: { Image(icon: .link) } }
    private var downloadsLabel: some View { Label { Text("Downloads") } icon: { Image(icon: .download) } }
    private var meLabel: some View { Label { Text("Me") } icon: { Image(icon: .user) } }
}

/// First-launch usage notice
struct NoticeSheet: View {
    let onAccept: () -> Void

    var body: some View {
        // Content goes in a scroll view so it can scroll to the end with large text, in landscape or on small screens; "I Understand" is pinned to the bottom and always tappable
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                Image("Logo")
                    .resizable()
                    .frame(width: 64, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                    .overlay { RoundedRectangle(cornerRadius: 15, style: .continuous).strokeBorder(Color.hairline, lineWidth: 1) }
                    .padding(.top, 48)
                Text("Before You Start")
                    .font(.pageTitle)
                    .foregroundStyle(Color.ink)
                VStack(alignment: .leading, spacing: 0) {
                    NoticeRow(icon: .link, title: "What it does", text: "Paste a cloud-drive share, short video or GitHub link to browse the content and download it directly.")
                    RowDivider(leading: 50)
                    NoticeRow(icon: .lock, title: "Where credentials live", text: "Login credentials are stored only in this device's Keychain and sent only to the matching platform, never through any third-party server.")
                    RowDivider(leading: 50)
                    NoticeRow(icon: .warning, title: "Usage limits", text: "For personal learning and technical exchange only. Only parse content you have the right to access, and comply with each platform's terms of service and local laws.")
                }
                .card()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.bottom, 16)
            .readableWidth()
        }
        .safeAreaInset(edge: .bottom) {
            Button(action: onAccept) {
                Text("I Understand").frame(maxWidth: .infinity)
            }
            .buttonStyle(PillButtonStyle(kind: .primary))
            .padding(.horizontal, 24)
            .padding(.top, 8)
            .padding(.bottom, 16)
            .readableWidth()
            .background(Color.paper)
        }
        .background(Color.paper)
        .presentationDetents([.large])
    }
}

private struct NoticeRow: View {
    let icon: Icon
    let title: String
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            IconView(icon, size: 20)
                .foregroundStyle(Color.clayInk)
                .frame(width: 22)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(Color.ink)
                Text(text)
                    .font(.footnote)
                    .foregroundStyle(Color.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
    }
}
