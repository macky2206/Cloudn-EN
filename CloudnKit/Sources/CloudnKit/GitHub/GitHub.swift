// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// GitHub link parsing, repository browsing and release downloads, based on YunX's (AGPL-3.0) GitHubLinkParser / GitHubApi / UpdateChecker.mirrorUrl.
import Foundation

/// A recognized GitHub link
public enum GitHubLink: Hashable, Sendable {
    /// Direct file link (raw / releases/download / github.com/…/raw/…), downloaded directly
    case file(url: String, name: String)
    /// Repository (optionally with tree/blob/releases subpaths)
    case repository(owner: String, repo: String, subPath: String?)
    /// User or organization profile
    case account(owner: String)

    static let rawRx = Rx(#"raw\.githubusercontent\.com/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)/[^/]+/(.+)"#, ignoreCase: true)
    static let releaseRx = Rx(#"github\.com/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)/releases/download/[^/]+/(.+)"#, ignoreCase: true)
    static let githubRawRx = Rx(#"github\.com/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)/raw/[^/]+/(.+)"#, ignoreCase: true)
    static let repoRx = Rx(#"github\.com/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)(?:/([^\s]*))?"#, ignoreCase: true)
    static let accountRx = Rx(#"github\.com/([A-Za-z0-9_.-]+)/?(?:[?#]|$)"#, ignoreCase: true)
    /// github.com's own feature pages, not users / organizations
    static let specialPaths: Set<String> = [
        "features", "topics", "trending", "collections", "events", "sponsors", "about", "pricing", "login", "signup", "join",
        "marketplace", "explore", "notifications", "settings", "new", "orgs", "sites", "customer-stories", "team", "enterprise",
        "readme", "contact", "security", "resources", "search", "apps", "codespaces"
    ]

    /// Recognize a GitHub link in some text; priority: direct file link > repository > account
    public static func parse(_ text: String) -> GitHubLink? {
        guard var url = ShareLinkParser.firstURL(in: text) else { return nil }
        while let last = url.last, "。，,；;)]}\"'".contains(last) { url.removeLast() }
        guard let host = URL(string: url)?.host?.lowercased(),
              host == "github.com" || host == "www.github.com" || host == "raw.githubusercontent.com" else { return nil }
        for rx in [rawRx, releaseRx, githubRawRx] {
            if let m = rx.firstMatch(in: url), m.count > 3, let name = fileName(m[3]) { return .file(url: url, name: name) }
        }
        if let m = repoRx.firstMatch(in: url), m.count > 2, !specialPaths.contains(m[1].lowercased()) {
            let repoName = m[2].hasSuffix(".git") ? String(m[2].dropLast(4)) : m[2]
            let sub = m.count > 3 ? m[3].components(separatedBy: CharacterSet(charactersIn: "?#")).first ?? "" : ""
            return .repository(owner: m[1], repo: repoName, subPath: sub.isEmpty ? nil : sub)
        }
        if let owner = accountRx.first(in: url), !specialPaths.contains(owner.lowercased()) { return .account(owner: owner) }
        return nil
    }

    static func fileName(_ path: String) -> String? {
        let clean = path.components(separatedBy: CharacterSet(charactersIn: "?#")).first ?? path
        let name = (clean.split(separator: "/").last.map(String.init) ?? "").removingPercentEncoding ?? ""
        return name.isEmpty ? nil : name
    }
}

public struct GitHubRepo: Equatable, Sendable, Identifiable {
    public var id: String { fullName }
    public let owner: String
    public let name: String
    public let fullName: String
    public let description: String
    public let defaultBranch: String
    public let stars: Int
    public let updatedAt: String
    /// Private repos: assets must be downloaded via the API URL with a token
    public var isPrivate = false
}

/// Repository directory entry
public struct GitHubEntry: Equatable, Sendable, Identifiable {
    public var id: String { path }
    public let name: String
    public let path: String
    public let isDirectory: Bool
    public let size: Int64
    /// The file's raw download URL (empty for directories)
    public let downloadURL: String
}

public struct GitHubAsset: Equatable, Sendable, Identifiable {
    public var id: String { url }
    public let name: String
    public let size: Int64
    public let url: String
    public let downloads: Int
    /// API URL (/releases/assets/<id>): private repo assets can only be downloaded from here with a token
    public var apiURL: String = ""

    /// Download request for a private repo asset: with token, requesting raw bytes; the server 302s to a signed storage URL, and the download session drops Authorization on redirect
    public func privateDownloadHeaders(token: String) -> [String: String] {
        ["Authorization": "Bearer " + token, "Accept": "application/octet-stream", "User-Agent": "Cloudn-iOS"]
    }
}

public struct GitHubRelease: Equatable, Sendable, Identifiable {
    public var id: String { tag }
    public let tag: String
    public let name: String
    public let notes: String
    public let isPrerelease: Bool
    public let publishedAt: String
    public let assets: [GitHubAsset]
}

/// GitHub REST API (60 requests / hour anonymously; 5000 / hour with a token). The token only raises the limit and is never written to logs
public struct GitHubClient: Sendable {
    public let token: String
    let client: HTTPClient
    let apiBase: String

    public init(token: String = "", client: HTTPClient = .shared, apiBase: String = "https://api.github.com") {
        self.token = token.trimmed
        self.client = client
        self.apiBase = apiBase
    }

    public func repository(_ owner: String, _ repo: String) async throws -> GitHubRepo {
        Self.parseRepo(try await get("/repos/\(owner)/\(repo)"))
    }

    /// Directory contents (empty path means the repo root)
    public func contents(_ owner: String, _ repo: String, path: String, ref: String) async throws -> [GitHubEntry] {
        let encoded = path.split(separator: "/").map { String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
            .joined(separator: "/")
        let json = try await get("/repos/\(owner)/\(repo)/contents/\(encoded)?ref=\(ref.urlQueryEncoded)")
        // Returns a single object when pointing at a file
        let items = json.isArray ? json.array : [json]
        return items.map(Self.parseEntry).sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    public func releases(_ owner: String, _ repo: String) async throws -> [GitHubRelease] {
        try await get("/repos/\(owner)/\(repo)/releases?per_page=50").array.filter { !$0["draft"].bool }.map(Self.parseRelease)
    }

    /// Public repos of a user or organization (sorted by update time)
    public func repositories(of owner: String) async throws -> [GitHubRepo] {
        try await get("/users/\(owner)/repos?per_page=100&sort=updated").array.map(Self.parseRepo)
    }

    /// Verify a token: returns the login name
    public func validate() async throws -> String {
        let login = try await get("/user")["login"].string
        guard !login.isEmpty else { throw CloudnError("Invalid token") }
        return login
    }

    func get(_ path: String) async throws -> JSON {
        var headers = [("Accept", "application/vnd.github+json"), ("User-Agent", "Cloudn-iOS"), ("X-GitHub-Api-Version", "2022-11-28")]
        if !token.isEmpty { headers.append(("Authorization", "Bearer " + token)) }
        let r = try await client.send(.get(apiBase + path, headers: headers))
        guard r.isSuccess, let json = r.json else { throw Self.error(r) }
        return json
    }

    static func error(_ r: HTTPResponse) -> CloudnError {
        let msg = r.json?["message"].string ?? ""
        switch r.status {
        case 401: return CloudnError("GitHub token is invalid or expired")
        case 403 where msg.lowercased().contains("rate limit") || r.header("x-ratelimit-remaining") == "0":
            return CloudnError("GitHub API rate limit reached; try again later, or enter a GitHub token in Settings")
        case 404: return CloudnError("Repository or path not found on GitHub (private repos need a token with access)")
        default: return CloudnError(msg.isEmpty ? "GitHub request failed (HTTP \(r.status))" : "GitHub: \(msg)")
        }
    }

    static func parseRepo(_ o: JSON) -> GitHubRepo {
        GitHubRepo(owner: o["owner"]["login"].string, name: o["name"].string, fullName: o["full_name"].string,
                   description: o["description"].string, defaultBranch: o["default_branch"].string.nilIfBlank ?? "main",
                   stars: o["stargazers_count"].int, updatedAt: o["pushed_at"].string.nilIfBlank ?? o["updated_at"].string,
                   isPrivate: o["private"].bool)
    }

    static func parseEntry(_ o: JSON) -> GitHubEntry {
        GitHubEntry(name: o["name"].string, path: o["path"].string, isDirectory: o["type"].string == "dir",
                    size: o["size"].int64, downloadURL: o["download_url"].string)
    }

    static func parseRelease(_ o: JSON) -> GitHubRelease {
        GitHubRelease(tag: o["tag_name"].string, name: o["name"].string.nilIfBlank ?? o["tag_name"].string, notes: o["body"].string,
                      isPrerelease: o["prerelease"].bool, publishedAt: o["published_at"].string,
                      assets: o["assets"].array.map {
                          GitHubAsset(name: $0["name"].string, size: $0["size"].int64, url: $0["browser_download_url"].string,
                                      downloads: $0["download_count"].int, apiURL: $0["url"].string)
                      })
    }
}

/// GitHub download mirror (optional; only uses a prefix the user entered, no built-in third-party mirrors): prefixes GitHub download URLs
public enum GitHubMirror {
    /// Returned as-is when prefix is empty; only handles GitHub's own download URLs
    public static func apply(_ url: String, prefix: String) -> String {
        let p = prefix.trimmed
        guard !p.isEmpty, let host = URL(string: url)?.host?.lowercased(),
              host == "github.com" || host == "raw.githubusercontent.com" || host.hasSuffix(".githubusercontent.com") else { return url }
        return (p.hasSuffix("/") ? p : p + "/") + url
    }
}
