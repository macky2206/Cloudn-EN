// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// GitHub repo browsing and downloads; UI based on YunX (AGPL-3.0).
import CloudnKit
import SwiftUI

extension AppModel {
    var github: GitHubClient { GitHubClient(token: settings.githubToken) }

    /// Download a GitHub file: through the mirror when configured; direct with auth when a token is set (needed for raw files of private repos)
    func downloadGitHubFile(url: String, name: String, size: Int64 = -1, folder: String = "", group: DownloadGroup? = nil) {
        let mirrored = GitHubMirror.apply(url, prefix: settings.githubMirror)
        var headers = ["User-Agent": "Cloudn-iOS"]
        if mirrored == url, !settings.githubToken.isEmpty, URL(string: url)?.host == "raw.githubusercontent.com" {
            headers["Authorization"] = "Bearer " + settings.githubToken
        }
        downloads.enqueue(DownloadRequest(url: mirrored, headers: headers, fileName: name, folder: folder,
                                          expectedSize: size, source: "GitHub", group: group))
        show("Added to downloads")
    }

    /// Release assets: private repos use the API URL with the token (the browser download URL is 404 for private repos); public repos as usual (mirror allowed)
    func downloadGitHubAsset(_ asset: GitHubAsset, folder: String, isPrivate: Bool) {
        let token = settings.githubToken
        guard isPrivate, !token.isEmpty, !asset.apiURL.isEmpty else {
            return downloadGitHubFile(url: asset.url, name: asset.name, size: asset.size, folder: folder)
        }
        downloads.enqueue(DownloadRequest(url: asset.apiURL, headers: asset.privateDownloadHeaders(token: token), fileName: asset.name,
                                          folder: folder, expectedSize: asset.size, source: "GitHub"))
        show("Added to downloads")
    }

    /// The latest download task of a GitHub file (matched by file name and folder)
    func gitHubDownload(name: String, folder: String) -> DownloadItem? {
        downloads.items.last { $0.request.source == "GitHub" && $0.request.fileName == name && $0.request.folder == folder }
    }
}

/// A user's / organization's repo list
struct GitHubAccountView: View {
    let owner: String
    @Environment(AppModel.self) private var app
    @State private var repos: [GitHubRepo] = []
    @State private var loading = true
    @State private var error: String?
    @State private var query = ""

    var body: some View {
        let shown = query.isEmpty ? repos : repos.filter { $0.name.localizedCaseInsensitiveContains(query) }
        List {
            if let error {
                EmptyStateCard(icon: .warning, title: "Failed to Load", detail: error, actionTitle: "Retry") {
                    Task { await load() }
                }
                .inList()
            } else if !loading && repos.isEmpty {
                EmptyStateCard(icon: .folder, title: "No Repositories Yet").inList()
            } else if !query.isEmpty && shown.isEmpty {
                EmptyStateCard(icon: .search, title: "No Matching Repositories", detail: "No repositories with names containing \"\(query)\"").inList()
            }
            ForEach(shown) { repo in
                NavigationLink {
                    GitHubRepoView(owner: repo.owner.isEmpty ? owner : repo.owner, repo: repo.name, subPath: nil)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(repo.name).font(.body.weight(.medium)).foregroundStyle(Color.ink)
                        if !repo.description.isEmpty {
                            Text(repo.description).font(.caption).foregroundStyle(Color.ink2).lineLimit(2)
                        }
                        HStack(spacing: 4) {
                            IconView(.star, size: 12)
                            Text("\(repo.stars)").font(.figuresSmall)
                        }
                        .foregroundStyle(Color.ink3)
                    }
                    .padding(.vertical, 2)
                }
                .paperRow()
            }
        }
        .paperList()
        // Narrowed and centered on iPad, with paper color on both sides
        .readableWidth()
        .background(Color.paper)
        .overlay { if loading { Spinner(size: 28) } }
        .searchable(text: $query, prompt: "Search Repositories")
        .navigationTitle(owner)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            // Don't re-request when returning from a repo page (without a token the GitHub API allows only 60 requests per hour)
            guard repos.isEmpty else { return }
            await load()
        }
    }

    private func load() async {
        loading = true
        error = nil
        defer { loading = false }
        do { repos = try await app.github.repositories(of: owner) } catch { self.error = error.localizedDescription }
    }
}

/// Repo: file browsing + Releases
struct GitHubRepoView: View {
    let owner: String
    let repo: String
    let subPath: String?
    @Environment(AppModel.self) private var app
    @State private var info: GitHubRepo?
    @State private var tab: Tab = .files
    @State private var error: String?

    enum Tab: String, CaseIterable, Identifiable {
        case files = "Files", releases = "Releases"
        var id: String { rawValue }
    }

    /// tree/<branch>/<path>, blob/<branch>/<file> → (branch, folder); releases → open Releases directly
    private var initial: (ref: String?, path: String) {
        guard let sub = subPath else { return (nil, "") }
        let parts = sub.split(separator: "/").map(String.init)
        guard parts.count >= 2, parts[0] == "tree" || parts[0] == "blob" else { return (nil, "") }
        var rest = Array(parts.dropFirst(2))
        if parts[0] == "blob" { rest = Array(rest.dropLast()) }
        return (parts[1], rest.joined(separator: "/"))
    }

    var body: some View {
        Group {
            if let info {
                VStack(spacing: 0) {
                    Picker("", selection: $tab) {
                        ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    .readableWidth()
                    switch tab {
                    case .files:
                        GitHubDirectoryView(owner: owner, repo: repo, ref: initial.ref ?? info.defaultBranch, path: initial.path, description: info.description)
                    case .releases:
                        GitHubReleasesView(owner: owner, repo: repo, isPrivate: info.isPrivate)
                    }
                }
            } else if let error {
                ScrollView {
                    VStack(spacing: 12) {
                        EmptyStateCard(icon: .warning, title: "Couldn't Open Repository", detail: error, actionTitle: "Retry") {
                            self.error = nil
                            Task { await loadInfo() }
                        }
                        // For errors that suggest adding a token (API limits, private repos): offer the entry directly
                        if error.contains("Token") {
                            NavigationLink { GitHubSettingsView() } label: {
                                Label { Text("Add GitHub Token") } icon: { Image(icon: .gear) }
                            }
                            .buttonStyle(PillButtonStyle(kind: .secondary, height: 38))
                        }
                    }
                    .padding(16)
                    .readableWidth()
                }
            } else {
                Spinner(size: 28).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color.paper)
        .navigationTitle("\(owner)/\(repo)")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            // .task runs again when returning from a subfolder: if repo info is already fetched, don't re-request or switch tabs back
            guard info == nil else { return }
            if subPath?.hasPrefix("releases") == true { tab = .releases }
            await loadInfo()
        }
    }

    private func loadInfo() async {
        do { info = try await app.github.repository(owner, repo) } catch { self.error = error.localizedDescription }
    }
}

/// A folder in the repo
struct GitHubDirectoryView: View {
    let owner: String
    let repo: String
    let ref: String
    let path: String
    var description = ""
    @Environment(AppModel.self) private var app
    @State private var entries: [GitHubEntry] = []
    @State private var loading = true
    @State private var loaded = false
    @State private var error: String?

    var body: some View {
        List {
            if path.isEmpty && !description.isEmpty {
                Section { Text(description).font(.callout).foregroundStyle(Color.ink2) }
                    .listRowBackground(Color.clear)
            }
            if let error {
                EmptyStateCard(icon: .warning, title: "Failed to Load", detail: error, actionTitle: "Retry") {
                    Task { await load() }
                }
                .inList()
            }
            Section {
                ForEach(entries) { entry in
                    Group {
                        if entry.isDirectory {
                            NavigationLink {
                                GitHubDirectoryView(owner: owner, repo: repo, ref: ref, path: entry.path)
                                    .navigationTitle(entry.name)
                            } label: { row(entry) }
                        } else {
                            row(entry)
                        }
                    }
                    .paperRow()
                }
            } header: {
                HStack(spacing: 6) {
                    IconView(.branch, size: 13)
                    Text(path.isEmpty ? ref : "\(ref) · \(path)").font(.monoSmall).lineLimit(1).truncationMode(.middle)
                }
                .foregroundStyle(Color.ink2)
                .textCase(nil)
            }
        }
        .paperList()
        // Narrowed and centered on iPad, with paper color on both sides
        .readableWidth()
        .background(Color.paper)
        .overlay { if loading { Spinner(size: 28) } }
        .refreshable { await load() }
        .task {
            // Don't re-request when returning from a subfolder (pull to refresh)
            guard !loaded else { return }
            await load()
        }
    }

    private func row(_ entry: GitHubEntry) -> some View {
        HStack(spacing: 12) {
            FileIcon(name: entry.name, isDirectory: entry.isDirectory)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name).lineLimit(2).truncationMode(.middle).foregroundStyle(Color.ink)
                if !entry.isDirectory { Text(ByteFormat.string(entry.size)).font(.caption).foregroundStyle(Color.ink3) }
            }
            Spacer(minLength: 0)
            if !entry.isDirectory {
                DownloadStateControl(item: app.gitHubDownload(name: entry.name, folder: repo)) { download(entry) }
            }
        }
        .contentShape(Rectangle())
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            entries = try await app.github.contents(owner, repo, path: path, ref: ref)
            error = nil
            loaded = true
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func download(_ entry: GitHubEntry) {
        guard !entry.downloadURL.isEmpty else { return app.show("This file has no download URL (it may be a submodule or symlink)", error: true) }
        app.downloadGitHubFile(url: entry.downloadURL, name: entry.name, size: entry.size, folder: repo)
    }
}

/// Releases and assets
struct GitHubReleasesView: View {
    let owner: String
    let repo: String
    var isPrivate = false
    @Environment(AppModel.self) private var app
    @State private var releases: [GitHubRelease] = []
    @State private var loading = true
    @State private var loaded = false
    @State private var error: String?

    var body: some View {
        List {
            if let error {
                EmptyStateCard(icon: .warning, title: "Failed to Load", detail: error, actionTitle: "Retry") {
                    Task { await load() }
                }
                .inList()
            } else if releases.isEmpty && !loading {
                EmptyStateCard(icon: .tag, title: "No Releases").inList()
            }
            ForEach(releases) { release in
                Section {
                    if release.assets.isEmpty {
                        Text("No assets").foregroundStyle(Color.ink3).paperRow()
                    }
                    ForEach(release.assets) { asset in
                        HStack(spacing: 12) {
                            FileIcon(name: asset.name)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(asset.name).lineLimit(2).truncationMode(.middle).foregroundStyle(Color.ink)
                                Text("\(ByteFormat.string(asset.size)) · \(asset.downloads) downloads").font(.caption).foregroundStyle(Color.ink3)
                            }
                            Spacer(minLength: 0)
                            DownloadStateControl(item: app.gitHubDownload(name: asset.name, folder: repo)) {
                                app.downloadGitHubAsset(asset, folder: repo, isPrivate: isPrivate)
                            }
                        }
                        .paperRow()
                    }
                    if !release.notes.isEmpty {
                        DisclosureGroup("Release Notes") {
                            Text(release.notes).font(.callout).foregroundStyle(Color.ink2).textSelection(.enabled)
                        }
                        .paperRow()
                    }
                } header: {
                    HStack(spacing: 8) {
                        Text(release.name).font(.serif(16, relativeTo: .headline)).foregroundStyle(Color.ink).textCase(nil)
                        if release.isPrerelease {
                            Text("Pre-release").font(.caption2.weight(.medium)).foregroundStyle(Color.clayInk)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Color.claySoft, in: Capsule())
                        }
                        Spacer()
                        Text(String(release.publishedAt.prefix(10))).font(.figuresSmall).foregroundStyle(Color.ink3).textCase(nil)
                    }
                }
            }
        }
        .paperList()
        // Narrowed and centered on iPad, with paper color on both sides
        .readableWidth()
        .background(Color.paper)
        .overlay { if loading { Spinner(size: 28) } }
        .task {
            // .task runs again when the page reappears: don't re-request if already fetched (without a token the API allows only 60 requests per hour)
            guard !loaded else { return }
            await load()
        }
    }

    private func load() async {
        loading = true
        error = nil
        defer { loading = false }
        do {
            releases = try await app.github.releases(owner, repo)
            loaded = true
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Settings page: GitHub Token and download mirror
struct GitHubSettingsView: View {
    @Environment(AppModel.self) private var app
    @State private var token = ""
    @State private var checking = false
    @State private var probing = false
    /// Speed test results: key is the mirror prefix (empty string for direct), value in milliseconds, nil means unavailable
    @State private var latency: [String: Int?] = [:]

    var body: some View {
        @Bindable var settings = app.settings
        Form {
            Group {
                Section {
                    SecureField("ghp_… / github_pat_…", text: $token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button(checking ? "Verifying…" : "Save and Verify") { save() }
                        .disabled(checking || token == app.settings.githubToken)
                    if !app.settings.githubToken.isEmpty {
                        Button("Clear Token") {
                            app.settings.githubToken = ""
                            token = ""
                            app.show("Token cleared")
                        }
                        .foregroundStyle(Color.clayInk)
                    }
                } header: {
                    Text("GitHub Token (Optional)")
                } footer: {
                    Text("Without a token you can make only 60 API calls per hour; with one, 5000, and you can browse private repos. The token is stored only in this device's keychain; read-only permissions are recommended.")
                }
                Section {
                    mirrorRow(name: "Direct to GitHub", prefix: "")
                    ForEach(GitHubMirrorPresets.all, id: \.prefix) { mirrorRow(name: $0.name, prefix: $0.prefix) }
                    TextField("Custom prefix, e.g. https://example.com/", text: $settings.githubMirror)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .font(.mono)
                } header: {
                    HStack {
                        Text("Download Mirror")
                        Spacer()
                        Button(probing ? "Testing…" : "Speed Test") { Task { await probe() } }
                            .font(.footnote)
                            .disabled(probing)
                            .textCase(nil)
                    }
                } footer: {
                    Text("When selected, GitHub files and Release assets download via \"prefix + original URL\". Mirrors are run by third parties and may break or be throttled; don't use mirrors for private repos.")
                }
            }
            .listRowBackground(Color.surface)
        }
        .paperList()
        // Narrowed and centered on iPad, with paper color on both sides
        .readableWidth()
        .background(Color.paper)
        .navigationTitle("GitHub")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { token = app.settings.githubToken }
    }

    private func mirrorRow(name: String, prefix: String) -> some View {
        let on = app.settings.githubMirror.trimmingCharacters(in: .whitespaces) == prefix
        return Button {
            app.settings.githubMirror = prefix
        } label: {
            HStack(spacing: 12) {
                SelectMark(on: on, size: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).foregroundStyle(Color.ink)
                    if !prefix.isEmpty {
                        Text(URL(string: prefix)?.host ?? prefix).font(.monoSmall).foregroundStyle(Color.ink3)
                    }
                }
                Spacer()
                if let result = latency[prefix] {
                    Text(result.map { "\($0) ms" } ?? "Unavailable")
                        .font(.monoSmall)
                        .foregroundStyle(result == nil ? Color.clayInk : (result! < 800 ? Color.success : Color.ink2))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Time each mirror takes to download the same small file (milliseconds), nil on failure
    private func probe() async {
        probing = true
        defer { probing = false }
        let target = "https://raw.githubusercontent.com/github/gitignore/main/README.md"
        let prefixes = [""] + GitHubMirrorPresets.all.map(\.prefix)
        latency = [:]
        await withTaskGroup(of: (String, Int?).self) { group in
            for prefix in prefixes {
                group.addTask {
                    guard let url = URL(string: GitHubMirror.apply(target, prefix: prefix)) else { return (prefix, nil) }
                    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
                    request.setValue("Cloudn-iOS", forHTTPHeaderField: "User-Agent")
                    let start = Date()
                    guard let (data, response) = try? await URLSession.shared.data(for: request),
                          (response as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty else { return (prefix, nil) }
                    return (prefix, Int(Date().timeIntervalSince(start) * 1000))
                }
            }
            for await (prefix, ms) in group { latency[prefix] = .some(ms) }
        }
    }

    private func save() {
        let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
            app.settings.githubToken = ""
            return
        }
        checking = true
        Task {
            defer { checking = false }
            do {
                let login = try await GitHubClient(token: value).validate()
                app.settings.githubToken = value
                app.show("Saved; GitHub account: \(login)")
            } catch {
                app.show(error.localizedDescription, error: true)
            }
        }
    }
}

/// Optional public download mirrors (only used when the user selects one; direct by default)
enum GitHubMirrorPresets {
    static let all: [(name: String, prefix: String)] = [
        ("ghfast.top", "https://ghfast.top/"),
        ("gh-proxy.com", "https://gh-proxy.com/"),
        ("ghproxy.net", "https://ghproxy.net/"),
        ("gh.llkk.cc", "https://gh.llkk.cc/"),
    ]
}
