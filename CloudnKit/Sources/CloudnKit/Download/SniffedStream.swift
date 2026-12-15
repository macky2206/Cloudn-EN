// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// Compare browser streams without treating a generic title or "master.m3u8"
/// as a video ID. Keep quality, language and unknown query parameters intact.
struct SniffedStream {
    private static let signingFields: Set<String> = [
        "sig", "signature", "expires", "exp", "token", "policy", "key-pair-id", "hdnts", "hdnea"
    ]

    private static func unsigned(_ url: URL) -> String {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        let keep = parts.queryItems?.filter { !signingFields.contains($0.name.lowercased()) } ?? []
        parts.queryItems = keep.isEmpty ? nil : keep
        parts.fragment = nil
        return parts.string ?? url.absoluteString
    }

    // A rotating stream directory has a signature and expiry before a stable
    // asset number. Preserve the remaining path, including the rendition.
    private static func asset(_ url: URL) -> [String]? {
        let path = url.path.split(separator: "/").map(String.init)
        guard path.count >= 6, path[0] == "stream", path[1].count >= 12,
              path[3].count == 10, UInt64(path[3]) != nil,
              path[4].count >= 5, UInt64(path[4]) != nil else { return nil }
        return [path[2]] + Array(path.dropFirst(4))
    }

    static func matches(_ old: DownloadRequest, _ new: DownloadRequest) -> Bool {
        guard old.source == "Web Sniffer", new.source == old.source, old.folder == new.folder,
              case .hls = old.kind, case .hls = new.kind,
              let a = BrowserAddress.webURL(old.url), let b = BrowserAddress.webURL(new.url) else { return false }
        if let x = old.streamHeight, let y = new.streamHeight, x != y { return false }
        if let x = old.streamDuration, let y = new.streamDuration, abs(x - y) > 1 { return false }
        if old.url == new.url { return true }
        guard let page = old.headers["Referer"].flatMap(BrowserAddress.webURL),
              let fresh = new.headers["Referer"].flatMap(BrowserAddress.webURL) else { return false }
        let samePage = page == fresh && (page.path.count > 1 || page.query != nil)
        if samePage && unsigned(a) == unsigned(b) { return true }
        guard let id = asset(a), id == asset(b),
              URLComponents(string: unsigned(a))?.query == URLComponents(string: unsigned(b))?.query else { return false }
        if samePage { return true }
        // Mirror hosts may change together. Require both the embed ID and the
        // asset ID to agree, even when the display names are identical.
        return page.host == a.host && fresh.host == b.host && page.path.hasPrefix("/e/")
            && page.path.count > 3 && page.path == fresh.path && page.query == fresh.query
    }

    /// Reconstruct a previous resource address solely to compare a stored hash.
    /// No request is sent to the old address. Paths outside this playlist's
    /// directory and unrelated query values are never rewritten.
    static func previousResource(_ resource: String, from current: URL, to previous: URL) -> String {
        func directory(_ url: URL) -> String {
            var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
            parts?.query = nil
            parts?.fragment = nil
            return (parts?.url ?? url).deletingLastPathComponent().absoluteString
        }
        let base = directory(current)
        guard resource.hasPrefix(base), let url = URL(string: resource) else { return resource }
        let oldBase = directory(previous)
        let rebased = oldBase + String(resource.dropFirst(base.count))
        if let query = current.query, query == url.query, let oldQuery = previous.query,
           let mark = rebased.firstIndex(of: "?") {
            return String(rebased[..<mark]) + "?" + oldQuery
        }
        return rebased
    }
}
