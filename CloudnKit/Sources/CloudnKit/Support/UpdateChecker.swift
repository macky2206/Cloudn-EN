// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// New version info (from GitHub Releases)
public struct AppRelease: Equatable, Sendable, Identifiable {
    public var id: String { tag }
    /// Numeric version (1.3.0)
    public let version: String
    /// Full tag (v prefix removed, suffixes like -beta.1 kept): "Ignore This Version" records this, so prereleases and releases don't block each other
    public let tag: String
    public let name: String
    public let notes: String
    public let pageURL: String
    /// Download URL of the unsigned IPA (empty if there's no asset)
    public let ipaURL: String
    public let publishedAt: String
    /// Prerelease (beta)
    public let isPrerelease: Bool
    /// IPA asset size (bytes); 0 if there's no asset
    public var ipaSize: Int64 = 0
}

/// Check for updates: read the GitHub repo's latest release and compare with the current version
public enum UpdateChecker {
    public static let repository = "macky2206/Cloudn-EN"

    /// Returns the new version if there's an update, nil if already up to date. When includePrerelease is true, prereleases count too
    public static func check(current: String, includePrerelease: Bool = false, client: HTTPClient = .shared,
                             apiBase: String = "https://api.github.com") async throws -> AppRelease? {
        let headers = [("Accept", "application/vnd.github+json"), ("User-Agent", "Cloudn-iOS")]
        // releases/latest only returns the latest stable release; to include prereleases, fetch the list and pick
        let path = includePrerelease ? "releases?per_page=20" : "releases/latest"
        let r = try await client.send(.get("\(apiBase)/repos/\(repository)/\(path)", headers: headers))
        if r.status == 404 { return nil }   // no stable release published yet
        guard r.isSuccess, let json = r.json else { throw CloudnError("Failed to check for updates (HTTP \(r.status))") }
        let release: AppRelease?
        if json.isArray {
            release = newest(json.array.filter { !$0["draft"].bool }.map(parse), includePrerelease: includePrerelease)
        } else if json.isObject {
            release = parse(json)
        } else {
            throw CloudnError("Failed to check for updates: unexpected response format")
        }
        guard let release, isNewer(release.version, than: current) else { return nil }
        return release
    }

    /// The one with the highest version (prereleases filtered out first when excluded)
    static func newest(_ releases: [AppRelease], includePrerelease: Bool) -> AppRelease? {
        releases.filter { includePrerelease || !$0.isPrerelease }
            .filter { !$0.version.isEmpty }
            .max { isNewer($1.version, than: $0.version) }
    }

    static func parse(_ json: JSON) -> AppRelease {
        let tag = json["tag_name"].string
        let asset = json["assets"].array.first { $0["name"].string.lowercased().hasSuffix(".ipa") }
        let ipa = asset?["browser_download_url"].string ?? ""
        var full = tag.trimmed
        if full.first == "v" || full.first == "V" { full.removeFirst() }
        return AppRelease(version: normalize(tag), tag: full, name: json["name"].string.nilIfBlank ?? tag, notes: json["body"].string,
                          pageURL: json["html_url"].string, ipaURL: ipa, publishedAt: json["published_at"].string,
                          isPrerelease: json["prerelease"].bool, ipaSize: asset?["size"].int64 ?? 0)
    }

    /// Remove the v prefix and suffixes like -beta
    static func normalize(_ tag: String) -> String {
        var s = tag.trimmed
        if s.first == "v" || s.first == "V" { s.removeFirst() }
        return String(s.prefix { $0.isNumber || $0 == "." })
    }

    /// Compare numeric components one by one (1.10.0 > 1.9.3, missing components count as 0); with equal numbers, a release beats a prerelease,
    /// and two prereleases compare by the number in the suffix (1.3.0-beta.2 > 1.3.0-beta.1)
    public static func isNewer(_ candidate: String, than current: String) -> Bool {
        let a = normalize(candidate).split(separator: ".").map { Int($0) ?? 0 }
        let b = normalize(current).split(separator: ".").map { Int($0) ?? 0 }
        guard !a.isEmpty else { return false }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        let sa = suffix(candidate), sb = suffix(current)
        switch (sa.isEmpty, sb.isEmpty) {
        case (true, false): return true
        case (false, true), (true, true): return false
        case (false, false):
            let na = sa.split { !$0.isNumber }.compactMap { Int($0) }
            let nb = sb.split { !$0.isNumber }.compactMap { Int($0) }
            return nb.lexicographicallyPrecedes(na)
        }
    }

    /// The prerelease suffix after the version (-beta.1), empty if none
    static func suffix(_ tag: String) -> String {
        var s = tag.trimmed
        if s.first == "v" || s.first == "V" { s.removeFirst() }
        return String(s.drop { $0.isNumber || $0 == "." })
    }
}
