// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on YunX's (AGPL-3.0) PixivParser.
import Foundation

/// Pixiv illustrations / manga: ajax/illust/{id} for info, ajax/illust/{id}/pages for each page's original.
///
/// - Guests can parse public works; R18 / restricted works need a login cookie (PHPSESSID);
/// - the original image CDN (i.pximg.net) has hotlink protection, so downloads must carry Referer: https://www.pixiv.net/;
/// - animations (ugoira, zip + frame duration table) need compositing and aren't supported yet.
struct PixivParser: VideoParser {
    let platform = VideoPlatform.pixiv
    static let referer = "https://www.pixiv.net/"

    private func headers(_ cookie: String, json: Bool) -> [String: String] {
        var h = ["User-Agent": VideoHTTP.uaChrome, "Referer": Self.referer]
        if json { h["Accept"] = "application/json" }
        if !cookie.isEmpty { h["Cookie"] = cookie }
        return h
    }

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        let info = try await VideoHTTP.getJSON("https://www.pixiv.net/ajax/illust/\(link.id)", headers: headers(cookie, json: true), what: "Pixiv work info")
        if info["error"].bool { throw Self.mapError(info["message"].string, hasCookie: !cookie.isEmpty) }
        let body = info["body"]
        guard body.isObject else { throw VideoParseError(.unknown, "Pixiv work info is missing body") }
        // illustType: 0 illustration / 1 manga / 2 animation
        if body["illustType"].int == 2 { throw VideoParseError(.unsupported, "Pixiv animations (ugoira) need compositing into a GIF and aren't supported yet") }

        let pages = try await VideoHTTP.getJSON("https://www.pixiv.net/ajax/illust/\(link.id)/pages",
                                                headers: headers(cookie, json: true), what: "Pixiv original image list")["body"].array
        let title = body["title"].string
        let base = FileNames.base(title, fallback: "pixiv_\(link.id)")
        var originals = pages.map { $0["urls"]["original"].string }.filter { !$0.isEmpty }
        // When pages isn't available, at least use the first image from the work info
        if originals.isEmpty, case let first = body["urls"]["original"].string, !first.isEmpty { originals = [first] }
        guard !originals.isEmpty else { throw VideoParseError(.notFound, "Pixiv returned no downloadable originals") }

        let mediaHeaders = headers(cookie, json: false)
        let medias = originals.enumerated().map { i, url in
            let name = originals.count == 1 ? "\(base).\(Self.ext(url))" : "\(base)_\(i + 1).\(Self.ext(url))"
            return VideoMedia(url: url, kind: .image, fileName: name, headers: mediaHeaders, quality: "Original")
        }
        return VideoParseResult(platform: .pixiv, title: title, author: body["userName"].string, cover: medias[0].url,
                                text: Self.stripHTML(body["description"].string), timestamp: Self.timestamp(body["createDate"].string),
                                url: "https://www.pixiv.net/artworks/\(link.id)", medias: medias)
    }

    /// The server uses the same error for "not found", "login expired" and "restricted work", so roughly classify by text and give an actionable message
    static func mapError(_ message: String, hasCookie: Bool) -> VideoParseError {
        let lower = message.lowercased()
        if lower.contains("not found") || message.contains("削除") { return VideoParseError(.notFound, "The Pixiv work doesn't exist or was deleted") }
        if lower.contains("login") || lower.contains("session") {
            return VideoParseError(.unsupported, "Pixiv login expired; sign in to Pixiv again on the \"Me\" tab")
        }
        if !hasCookie {
            return VideoParseError(.unsupported, "This work requires login to parse (usually R18 or restricted); sign in to Pixiv on the \"Me\" tab")
        }
        return VideoParseError(.blocked, "Pixiv returned an error: \(message)")
    }

    /// Original image extension (jpg / png / gif)
    static func ext(_ url: String) -> String {
        let last = url.substringBefore("?").substringAfterLast("/")
        let e = last.contains(".") ? last.substringAfterLast(".").lowercased() : ""
        return !e.isEmpty && e.count <= 4 ? e : "jpg"
    }

    /// "2024-01-01T12:00:00+09:00" → seconds
    static func timestamp(_ text: String) -> Int64 {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: text).map { Int64($0.timeIntervalSince1970) } ?? 0
    }

    static func stripHTML(_ html: String) -> String {
        let withBreaks = Rx(#"<br\s*/?>"#, ignoreCase: true).replacing(in: html, with: "\n")
        return Rx(#"<[^>]+>"#).replacing(in: withBreaks, with: "")
            .replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'").trimmed
    }

    /// Login-state check: visiting /dashboard/works signed out 302s back to the home page (with return_to).
    /// Guests get a PHPSESSID just by opening the home page, so the cookie name can't be the criterion; if the probe itself fails, let it through and parsing will report a clear error
    static func validate(cookie: String) async -> String? {
        guard cookie.contains("PHPSESSID=") else { return nil }
        guard let r = try? await HTTPClient.shared.send(.get("https://www.pixiv.net/dashboard/works",
                                                             headers: [("User-Agent", VideoHTTP.uaChrome), ("Cookie", cookie)],
                                                             followRedirects: false)) else { return "Pixiv user" }
        guard (300..<400).contains(r.status) else { return "Pixiv user" }
        let location = r.header("Location") ?? ""
        let wall = location.contains("return_to=") || location.contains("/login") || location.contains("accounts.pixiv.net")
        return wall ? nil : "Pixiv user"
    }
}

public enum PixivSession {
    /// A signed-in PHPSESSID looks like "userID_random", while a guest's has no numeric prefix. Web login uses this to tell login is complete
    public static func isLoggedIn(cookie: String) -> Bool {
        cookie.range(of: #"(^|;\s*)PHPSESSID=\d+_"#, options: .regularExpression) != nil
    }
}
