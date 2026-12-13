// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import SwiftUI

struct AccountsView: View {
    @Environment(AppModel.self) private var app
    @State private var loginKind: AccountKind?
    @State private var manualKind: AccountKind?
    @State private var passwordKind: AccountKind?
    @State private var drivePlatform: SharePlatform?
    @State private var listKind: AccountKind?
    /// "Add Account" was tapped in the account list: wait for the list to close (onDismiss) before showing the login page
    @State private var addAfterList: AccountKind?
    @State private var logoutKind: AccountKind?
    @State private var exporting = false
    @State private var importing = false
    @State private var importData: ImportData?
    /// Quota: show the last cached value first, replace when new values arrive in the background (keep the old value on failure), so the block doesn't vanish and reappear on entering the page
    @State private var quotas: [String: CachedQuota] = CachedQuota.load()
    /// Time and accounts of the last quota fetch: no repeat requests within 10 minutes when switching back to this page
    @State private var quotaLoaded: (at: Date, key: String)?

    /// Order and visibility are set by "Order & Visibility" (PlatformLayout); no more collapsing, hidden ones are reached via "More" at the end
    @AppStorage("accounts.driveOrder") private var driveOrder = ""
    @AppStorage("accounts.videoOrder") private var videoOrder = ""
    @AppStorage("accounts.drivePinned") private var drivePinned = ""
    @AppStorage("accounts.videoPinned") private var videoPinned = ""
    @AppStorage("accounts.drivePinnedSet") private var drivePinnedSet = false
    @AppStorage("accounts.videoPinnedSet") private var videoPinnedSet = false
    @State private var layoutGroup: PlatformLayout.Group?
    @Environment(\.dynamicTypeSize) private var typeSize

    private func hasAccount(_ kind: AccountKind) -> Bool { app.accounts.accounts[kind] != nil }

    private var allDrives: [AccountKind] { PlatformLayout.ordered(AccountKind.allCases.filter(\.isDrive), by: driveOrder) }
    private var videoKinds: [AccountKind] { PlatformLayout.ordered(AccountKind.allCases.filter { !$0.isDrive }, by: videoOrder) }

    private var shownDrives: [AccountKind] {
        drivePinnedSet ? allDrives.filter { PlatformLayout.split(drivePinned).contains($0.rawValue) }
            : PlatformLayout.defaultPinned(allDrives, drives: true, hidden: app.settings.hiddenDrives, hasAccount: hasAccount)
    }

    private var shownVideos: [AccountKind] {
        videoPinnedSet ? videoKinds.filter { PlatformLayout.split(videoPinned).contains($0.rawValue) }
            : PlatformLayout.defaultPinned(videoKinds, drives: false, hidden: [], hasAccount: hasAccount)
    }

    /// Re-fetch quota when accounts change (sign-in, sign-out, renewal)
    private var accountsKey: String {
        app.accounts.accounts.sorted { $0.key.rawValue < $1.key.rawValue }
            .map { "\($0.key.rawValue)@\($0.value.updatedAt.timeIntervalSince1970)" }.joined(separator: ",")
    }

    private var loggedInSummary: String {
        let n = AccountKind.allCases.filter { $0.isDrive && app.accounts.accounts[$0] != nil }.count
        return n == 0 ? "Not signed in" : "\(n) signed in"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if app.accounts.accounts.isEmpty { loginIntro }
                    VStack(alignment: .leading, spacing: 10) {
                        SectionLabel(title: "Drives", trailing: loggedInSummary)
                        // One card per row at accessibility sizes, so drive names and quotas aren't truncated
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: typeSize.isAccessibilitySize ? 1 : 2),
                                  spacing: 10) {
                            ForEach(shownDrives) { driveTile($0) }
                            moreTile(hidden: allDrives.count - shownDrives.count)
                        }
                        .animation(.snappy, value: shownDrives)
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        let loggedVideos = videoKinds.filter(hasAccount).count
                        SectionLabel(title: "Video Platforms", trailing: loggedVideos == 0 ? "Not signed in" : "\(loggedVideos) signed in")
                        VStack(spacing: 0) {
                            ForEach(shownVideos) { kind in
                                videoRow(kind)
                                RowDivider(leading: 60)
                            }
                            moreVideosRow(hidden: videoKinds.count - shownVideos.count)
                        }
                        .card()
                        .animation(.snappy, value: shownVideos)
                    }
                    VStack(spacing: 0) {
                        NavigationLink { SettingsView() } label: { linkRow(.gear, "Settings") }
                        RowDivider(leading: 52)
                        Button { exporting = true } label: { linkRow(.share, "Export Login Credentials (Encrypted Backup)") }
                            .disabled(app.accounts.accounts.isEmpty)
                            .opacity(app.accounts.accounts.isEmpty ? 0.4 : 1)
                        RowDivider(leading: 52)
                        Button { importing = true } label: { linkRow(.save, "Import from Backup") }
                    }
                    .buttonStyle(.plain)
                    .card()
                    HStack(alignment: .top, spacing: 8) {
                        IconView(.lock, size: 14)
                        Text("Login credentials are stored only in this device's keychain and only used for requests to the matching platforms.")
                    }
                    .font(.caption)
                    .foregroundStyle(Color.ink3)
                    .padding(.horizontal, 4)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
                .readableWidth()
            }
            .background(Color.paper)
            .onChange(of: loggedKinds) { old, new in
                // When visibility was customized: newly signed-in platforms are shown automatically, so they aren't lost after signing in
                let added = new.subtracting(old)
                guard !added.isEmpty else { return }
                if drivePinnedSet { drivePinned = (PlatformLayout.split(drivePinned) + added.filter(\.isDrive).map(\.rawValue)).joined(separator: ",") }
                if videoPinnedSet { videoPinned = (PlatformLayout.split(videoPinned) + added.filter { !$0.isDrive }.map(\.rawValue)).joined(separator: ",") }
            }
            .task(id: accountsKey) { await refreshStatus() }
            .navigationTitle("Me")
            .toolbar {
                // With many platforms the list is long: Settings goes to the top right instead of the bottom
                ToolbarItem(placement: .primaryAction) {
                    NavigationLink { SettingsView() } label: { IconView(.gear, size: 18).foregroundStyle(Color.ink) }
                        .accessibilityLabel("Settings")
                }
            }
            .sheet(item: $layoutGroup) { PlatformLayoutView(group: $0) }
            .sheet(isPresented: $exporting) { AuthExportView() }
            .sheet(item: $importData) { AuthImportView(data: $0.data) }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.data, .json]) { result in
                guard case .success(let url) = result else { return }
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                if let data = try? Data(contentsOf: url) {
                    importData = ImportData(data: data)
                } else {
                    app.show("Couldn't read the selected file", error: true)
                }
            }
            // Login page closed without signing in: clear the "add account" flag, so a later re-login elsewhere isn't treated as an extra account and the main account still updates
            .sheet(item: $loginKind, onDismiss: clearPendingAdd) { kind in
                if let provider = kind.oauth {
                    OAuthLoginView(kind: kind, provider: provider)
                } else {
                    WebLoginView(kind: kind)
                }
            }
            .sheet(item: $manualKind, onDismiss: clearPendingAdd) { kind in
                if kind == .webdav { WebDAVLoginView() } else { ManualCookieView(kind: kind) }
            }
            .sheet(item: $passwordKind, onDismiss: clearPendingAdd) { kind in
                PasswordLoginView(kind: kind)
            }
            .navigationDestination(item: $drivePlatform) { MyDriveView(platform: $0) }
            // Only one sheet can show at a time: show the login page after the list fully closes (a fixed delay can fire before it closes on slow devices, and the login page wouldn't appear)
            .sheet(item: $listKind, onDismiss: {
                guard let add = addAfterList else { return }
                addAfterList = nil
                app.accounts.pendingAdd = add
                startLogin(add)
            }) { kind in
                AccountListView(kind: kind) { add in
                    addAfterList = add
                    listKind = nil
                }
            }
        }
    }

    /// Drive card: tap to open My Drive (or sign in if not signed in), long press to manage accounts
    private func driveTile(_ kind: AccountKind) -> some View {
        let account = app.accounts.accounts[kind]
        let platform = kind.drivePlatform
        let quota = platform.flatMap { quotas[$0.rawValue] }.flatMap { $0.owner == account?.nickname ? $0.quota : nil }
        let expired = app.accounts.isExpired(kind)
        return Menu {
            accountMenu(kind)
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    PlatformTile(mark: .account(kind), size: 34, dimmed: account == nil)
                    Spacer()
                    if account != nil {
                        statusDot(kind)
                    }
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(kind.displayName).font(.subheadline.weight(.semibold)).foregroundStyle(Color.ink).lineLimit(1)
                    if account != nil, expired {
                        Text("Login expired; tap to sign in again").font(.caption).foregroundStyle(Color.clayInk).lineLimit(1)
                    } else if let account {
                        let count = app.accounts.count(for: kind)
                        Text(account.nickname + (count > 1 ? " + \(count - 1) more" : ""))
                            .font(.caption).foregroundStyle(Color.ink2).lineLimit(1)
                    } else {
                        Text("Not signed in").font(.caption).foregroundStyle(Color.ink3)
                    }
                }
                if let quota, quota.total > 0 {
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressLine(value: min(1, Double(quota.used) / Double(quota.total)))
                        Text("\(ByteFormat.string(quota.used)) / \(ByteFormat.string(quota.total))")
                            .font(.figuresSmall).foregroundStyle(Color.ink3).lineLimit(1).minimumScaleFactor(0.8)
                            .contentTransition(.numericText())
                    }
                    .animation(.snappy, value: quota)
                } else {
                    Text(account == nil ? "Tap to sign in" : " ").font(.caption).foregroundStyle(Color.ink3)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .card()
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 16, style: .continuous))
        } primaryAction: {
            if account == nil || expired {
                app.accounts.pendingAdd = nil
                startLogin(kind)
            } else if let platform, app.resolvers.manager(for: platform) != nil {
                drivePlatform = platform
            } else {
                listKind = kind
            }
        }
        .buttonStyle(.plain)
        .modifier(LogoutDialog(kind: kind, logoutKind: $logoutKind))
    }

    /// Video platforms: one per row, login status / sign-in button on the right
    private func videoRow(_ kind: AccountKind) -> some View {
        let account = app.accounts.accounts[kind]
        return HStack(spacing: 12) {
            PlatformTile(mark: .account(kind), size: 32, dimmed: account == nil)
            VStack(alignment: .leading, spacing: 2) {
                Text(kind.displayName).font(.subheadline.weight(.medium)).foregroundStyle(Color.ink)
                let expired = app.accounts.isExpired(kind)
                Text(account.map { expired ? "Login expired · \($0.nickname)" : "Signed in · \($0.nickname)" } ?? kind.benefit)
                    .font(.caption)
                    .foregroundStyle(account == nil ? Color.ink3 : (expired ? Color.clayInk : Color.success))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if account == nil {
                Menu { loginOptions(kind) } label: {
                    Text("Sign In")
                } primaryAction: {
                    app.accounts.pendingAdd = nil
                    startLogin(kind)
                }
                .buttonStyle(PillButtonStyle(kind: .secondary, height: 30))
                .font(.footnote)
            } else {
                Menu { accountMenu(kind) } label: {
                    IconView(.more, size: 20).foregroundStyle(Color.ink2).frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("\(kind.displayName) account actions")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .modifier(LogoutDialog(kind: kind, logoutKind: $logoutKind))
    }

    private var loggedKinds: Set<AccountKind> { Set(app.accounts.accounts.keys) }

    /// When no account is signed in: explain it works without signing in, and what signing in adds
    private var loginIntro: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Most public links work without signing in").font(.subheadline.weight(.semibold)).foregroundStyle(Color.ink)
            Text("Sign in to drives to download large files and save to your own drive; sign in to video platforms for higher quality and content that requires login. Credentials are stored only on this device.")
                .font(.footnote)
                .foregroundStyle(Color.ink2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
        .accessibilityElement(children: .combine)
    }

    /// "More Drives" at the end of the grid: dashed box, opens Order & Visibility
    private func moreTile(hidden: Int) -> some View {
        Button { layoutGroup = .drives } label: {
            VStack(spacing: 8) {
                Image(systemName: hidden > 0 ? "plus" : "arrow.up.arrow.down")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(Color.ink2)
                    .frame(width: 34, height: 34)
                    .background(Color.fillMuted, in: Circle())
                Text(hidden > 0 ? "More Drives" : "Order & Visibility").font(.subheadline.weight(.medium)).foregroundStyle(Color.ink2)
                if hidden > 0 {
                    Text("\(hidden) hidden").font(.caption).foregroundStyle(Color.ink3)
                }
            }
            .padding(14)
            // Same height as the drive cards next to it
            .frame(maxWidth: .infinity, minHeight: 140)
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.hairline, style: StrokeStyle(lineWidth: 1.2, dash: [5, 4]))
            }
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    /// Last row of the video platform cards: "More Video Platforms"
    private func moreVideosRow(hidden: Int) -> some View {
        Button { layoutGroup = .videos } label: {
            HStack(spacing: 12) {
                Image(systemName: hidden > 0 ? "plus" : "arrow.up.arrow.down")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Color.ink2)
                    .frame(width: 32, height: 32)
                    .background(Color.fillMuted, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                Text(hidden > 0 ? "More Video Platforms" : "Order & Visibility").font(.subheadline.weight(.medium)).foregroundStyle(Color.ink2)
                Spacer(minLength: 0)
                if hidden > 0 { Text("\(hidden) hidden").font(.caption).foregroundStyle(Color.ink3) }
                IconView(.chevronRight, size: 12).foregroundStyle(Color.ink3)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func linkRow(_ icon: Icon, _ title: String) -> some View {
        HStack(spacing: 12) {
            IconView(icon, size: 19).foregroundStyle(Color.ink).frame(width: 26)
            Text(title).foregroundStyle(Color.ink)
            Spacer()
            IconView(.chevronRight, size: 13).foregroundStyle(Color.ink3)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 50)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func accountMenu(_ kind: AccountKind) -> some View {
        if app.accounts.accounts[kind] == nil {
            loginOptions(kind)
            Divider()
            Button { layoutGroup = kind.isDrive ? .drives : .videos } label: { Label("Order & Visibility…", systemImage: "arrow.up.arrow.down") }
        } else {
            if let platform = kind.drivePlatform, app.resolvers.manager(for: platform) != nil {
                Button { drivePlatform = platform } label: { Label("My Drive", glyph: .cloud) }
            }
            Button { listKind = kind } label: { Label("Manage / Add Accounts", glyph: .user) }
            Button { layoutGroup = kind.isDrive ? .drives : .videos } label: { Label("Order & Visibility…", systemImage: "arrow.up.arrow.down") }
            Button { Task { await checkNow(kind) } } label: { Label("Check Login Status", glyph: .check) }
            Menu { loginOptions(kind) } label: { Label("Sign In Again", glyph: .refresh) }
            Button(role: .destructive) { logoutKind = kind } label: { Label("Sign Out", systemImage: "rectangle.portrait.and.arrow.right") }
        }
    }

    /// Status dot at the top right: green signed in, red login expired, gray while checking
    @ViewBuilder
    private func statusDot(_ kind: AccountKind) -> some View {
        let expired = app.accounts.isExpired(kind)
        Circle()
            .fill(app.accounts.checking.contains(kind) ? Color.ink3 : (expired ? Color.clayInk : Color.success))
            .frame(width: 7, height: 7)
            .accessibilityLabel(expired ? "Login expired" : "Signed in")
    }

    /// On entering this page: fetch quotas (not repeated within 10 minutes); drives whose quota was fetched count as validly signed in;
    /// other signed-in platforms have their login checked at most every 6 hours
    private func refreshStatus() async {
        let key = accountsKey
        if let loaded = quotaLoaded, loaded.key == key, Date().timeIntervalSince(loaded.at) < 600 {
            // Quota isn't re-fetched
        } else {
            let fresh = await loadQuotas()
            quotaLoaded = (Date(), key)
            for kind in AccountKind.allCases {
                if let platform = kind.drivePlatform, fresh.contains(platform) { app.accounts.recordHealth(kind, valid: true) }
            }
        }
        await app.accounts.checkHealth(AccountKind.allCases, resolvers: app.resolvers)
    }

    private func checkNow(_ kind: AccountKind) async {
        let result = await app.accounts.checkHealth([kind], resolvers: app.resolvers, force: true)[kind]
        switch result {
        case .valid: app.show("\(kind.displayName) login is valid")
        case .expired: app.show("\(kind.displayName) login expired; sign in again", error: true)
        case .unreachable: app.show("Can't reach \(kind.displayName); check your network and try again", error: true)
        case nil: break
        }
    }

    /// Quotas of signed-in drives (fetched concurrently); returns the platforms fetched this time. Failed ones keep their last value; signed-out ones are removed
    @discardableResult
    private func loadQuotas() async -> Set<SharePlatform> {
        let targets = AccountKind.allCases.compactMap { kind -> (SharePlatform, String, DriveManager)? in
            guard kind.isDrive, let account = app.accounts.accounts[kind], let platform = kind.drivePlatform,
                  let manager = app.resolvers.manager(for: platform) else { return nil }
            return (platform, account.nickname, manager)
        }
        var result = quotas.filter { key, _ in targets.contains { $0.0.rawValue == key } }
        var fresh = Set<SharePlatform>()
        await withTaskGroup(of: (SharePlatform, String, DriveQuota?).self) { group in
            for (platform, owner, manager) in targets {
                group.addTask { (platform, owner, await manager.quota()) }
            }
            for await (platform, owner, quota) in group {
                guard let quota else { continue }
                result[platform.rawValue] = CachedQuota(used: quota.used, total: quota.total, owner: owner)
                fresh.insert(platform)
            }
        }
        if result != quotas {
            quotas = result
            CachedQuota.save(result)
        }
        return fresh
    }

    @ViewBuilder
    private func loginOptions(_ kind: AccountKind) -> some View {
        if kind == .webdav {
            Button { app.accounts.pendingAdd = nil; manualKind = kind } label: { Label("Connect to Server", glyph: .link) }
        } else {
            if let provider = kind.passwordLogin {
                Button { app.accounts.pendingAdd = nil; passwordKind = kind } label: {
                    Label(provider.supportsSMS ? "Password / SMS Sign-In" : "Password Sign-In", glyph: .user)
                }
            }
            if kind.supportsWebLogin {
                Button { app.accounts.pendingAdd = nil; loginKind = kind } label: { Label("Web Sign-In", glyph: .link) }
            }
            Button { app.accounts.pendingAdd = nil; manualKind = kind } label: { Label("Paste Credentials Manually", glyph: .paste) }
        }
    }

    private func clearPendingAdd() {
        app.accounts.pendingAdd = nil
    }


    /// Preferred method: web sign-in → in-app password → manual paste
    private func startLogin(_ kind: AccountKind) {
        if kind == .webdav { manualKind = kind; return }
        if kind.oauth != nil { loginKind = kind; return }
        if kind.prefersPasswordLogin { passwordKind = kind; return }
        if kind.supportsWebLogin { loginKind = kind } else if kind.passwordLogin != nil { passwordKind = kind } else { manualKind = kind }
    }
}

/// Pick the preferred sign-in method per platform: web sign-in → in-app password → manual paste. Lets other pages show sign-in in place without jumping to "Me"
struct LoginSheet: View {
    let kind: AccountKind

    var body: some View {
        if kind == .webdav {
            WebDAVLoginView()
        } else if let provider = kind.oauth {
            OAuthLoginView(kind: kind, provider: provider)
        } else if kind.prefersPasswordLogin {
            PasswordLoginView(kind: kind)
        } else if kind.supportsWebLogin {
            WebLoginView(kind: kind)
        } else if kind.passwordLogin != nil {
            PasswordLoginView(kind: kind)
        } else {
            ManualCookieView(kind: kind)
        }
    }
}

/// Sign-out confirmation, attached to the platform's card / row
private struct LogoutDialog: ViewModifier {
    let kind: AccountKind
    @Binding var logoutKind: AccountKind?
    @Environment(AppModel.self) private var app

    func body(content: Content) -> some View {
        // Signing out deletes all accounts of the platform (including extra ones); say how many when there are several
        let count = app.accounts.count(for: kind)
        return content.rowDialog("Sign out of \(kind.displayName)?", isPresented: presenting($logoutKind) { $0 == kind },
                                 message: count > 1 ? "The login credentials of \(count) \(kind.displayName) accounts saved on this device will be deleted" : "The login credentials saved on this device will be deleted") {
            Button("Sign Out", role: .destructive) { Task { await app.accounts.logout(kind) } }
        }
    }
}

/// Paste cookies manually (fallback when web sign-in doesn't work)
struct ManualCookieView: View {
    let kind: AccountKind
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var cookie = ""
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Section {
                        TextField(kind.manualPlaceholder, text: $cookie, axis: .vertical)
                            .lineLimit(4...10)
                            .font(.mono)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } footer: {
                        Text(kind.manualHint)
                    }
                    if let error {
                        Section { Text(error).foregroundStyle(Color.clayInk) }
                    }
                }
                .listRowBackground(Color.surface)
            }
            .paperList()
            .navigationTitle("\(kind.displayName) Credentials")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if saving { Spinner() } else {
                        Button("Save") {
                            guard !saving else { return }
                            saving = true
                            error = nil
                            let value = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
                            Task {
                                defer { saving = false }
                                if let name = await app.accounts.login(kind, cookie: value) {
                                    app.show("Signed in: \(name)")
                                    dismiss()
                                } else {
                                    error = "Credentials are invalid or expired; copy them again"
                                }
                            }
                        }
                        .disabled(cookie.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
        }
        // Don't allow swiping down to close while validating (the page would be gone when the result returns)
        .interactiveDismissDisabled(saving)
    }
}

struct ImportData: Identifiable {
    let id = UUID()
    let data: Data
}

extension AccountKind {
    /// The matching drive platform (nil for video accounts)
    var drivePlatform: SharePlatform? { SharePlatform.allCases.first { $0.accountKind == self } }
}

/// Drive quota cache (per platform, recording which account it belongs to, so old values aren't shown after switching accounts)
struct CachedQuota: Codable, Equatable {
    var used: Int64
    var total: Int64
    var owner: String

    var quota: DriveQuota { DriveQuota(used: used, total: total) }

    private static let key = "accounts.quotaCache"

    static func load() -> [String: CachedQuota] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [:] }
        return (try? JSONDecoder().decode([String: CachedQuota].self, from: data)) ?? [:]
    }

    static func save(_ value: [String: CachedQuota]) {
        UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: key)
    }
}
