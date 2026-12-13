// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on yt-dlp's (Unlicense) snapchat parser.
import Foundation

/// Snapchat Spotlight: the page's __NEXT_DATA__ → the entry in pageProps.spotlightFeed.spotlightStories matching the link ID,
/// taking videoMetadata.contentUrl (watermark-free mp4). Short share links (t.snapchat.com) are expanded in the parser;
/// if it lands on a public story page, take each segment in story.snapList; failing both, check the page's JSON-LD contentUrl.
struct SnapchatParser: VideoParser {
    let platform = VideoPlatform.snapchat

    static let spotlightRx = Rx(#"snapchat\.com/(?:@[\w.\-]+/)?spotlight/([\w\-]+)"#, ignoreCase: true)

    struct Item: Equatable {
        let kind: MediaKind
        let url: String
    }

    /// The parsed post (plain data, for offline testing)
    struct Snap: Equatable {
        var title = ""
        var text = ""
        var author = ""
        var cover = ""
        var timestamp: Int64 = 0
        var items: [Item] = []
    }

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        var pageURL = link.url
        var id = link.kind == "share" ? "" : link.id
        if link.kind == "share" {
            pageURL = try await OverseasHTTP.expandShareLink(link.url, until: Self.spotlightRx, site: "Snapchat")
            id = Self.spotlightRx.first(in: pageURL) ?? ""
        }
        let headers: [(String, String)] = [("Accept-Language", "en-US,en;q=0.9"), ("User-Agent", VideoHTTP.uaChrome)]
        let r = try await OverseasHTTP.send(.get(pageURL, headers: headers), site: "Snapchat")
        if r.status == 404 { throw VideoParseError(.notFound, "Content doesn't exist or was deleted (HTTP 404)") }
        guard r.isSuccess else { throw VideoParseError(.unknown, "Snapchat page request failed (HTTP \(r.status))") }
        let snap = Self.parsePage(r.text, id: id)
        if snap.items.isEmpty { throw VideoParseError(.unsupported, "This content has no downloadable images or videos") }

        let mediaHeaders = ["User-Agent": VideoHTTP.uaChrome, "Referer": "https://www.snapchat.com/"]
        let fallbackID = id.isEmpty ? "snap" : String(id.prefix(16))
        let title = snap.title.isEmpty ? (snap.text.isEmpty ? "Snapchat \(fallbackID)" : String(snap.text.prefix(40))) : snap.title
        let base = FileNames.base(title, fallback: "snapchat_\(fallbackID)")
        let single = snap.items.count == 1
        var medias: [VideoMedia] = []
        for (i, item) in snap.items.enumerated() {
            let ext = item.kind == .video ? "mp4" : "jpg"
            let name = single ? "\(base).\(ext)" : "\(base)_\(i + 1).\(ext)"
            medias.append(VideoMedia(url: item.url, kind: item.kind, fileName: name, headers: mediaHeaders))
        }
        let url = id.isEmpty ? r.url : "https://www.snapchat.com/spotlight/\(id)"
        return VideoParseResult(platform: platform, title: title, author: snap.author, cover: snap.cover, text: snap.text,
                                timestamp: snap.timestamp, url: url, medias: medias)
    }

    // MARK: Pure logic

    static func nextData(_ html: String) -> JSON? {
        guard let raw = Rx(#"<script[^>]*\bid="__NEXT_DATA__"[^>]*>(.*?)</script>"#, dotAll: true).first(in: html) else { return nil }
        return JSON(text: raw)
    }

    static func parsePage(_ html: String, id: String) -> Snap {
        if let data = nextData(html) {
            let props = data["props"]["pageProps"]
            var snap = spotlight(props, id: id)
            if snap.items.isEmpty { snap = story(props) }
            if !snap.items.isEmpty { return snap }
        }
        // JSON-LD fallback
        var snap = Snap()
        if let url = Rx(#""contentUrl"\s*:\s*"(https:[^"]+)""#).first(in: html) {
            let clean = url.replacingOccurrences(of: "\\/", with: "/").replacingOccurrences(of: "\\u0026", with: "&")
            snap.items = [Item(kind: .video, url: clean)]
            snap.title = OverseasHTTP.metaContent("og:title", in: html).first ?? ""
            snap.cover = OverseasHTTP.metaContent("og:image", in: html).first ?? ""
        }
        return snap
    }

    /// spotlightFeed.spotlightStories: prefer the entry whose storyId matches the link ID, otherwise the first
    static func spotlight(_ props: JSON, id: String) -> Snap {
        let stories = props["spotlightFeed"]["spotlightStories"].array
        var chosen = stories.first(where: { !id.isEmpty && $0["story"]["storyId"]["value"].string == id })
        if chosen == nil { chosen = stories.first }
        guard let entry = chosen else { return Snap() }
        let meta = entry["metadata"]
        let video = meta["videoMetadata"]
        var snap = Snap()
        let url = video["contentUrl"].string
        if !url.isEmpty { snap.items = [Item(kind: .video, url: url)] }
        snap.title = video["name"].string
        snap.text = meta["description"].string.isEmpty ? video["description"].string : meta["description"].string
        snap.author = video["creator"]["personCreator"]["username"].string
        snap.cover = video["thumbnailUrl"].string
        snap.timestamp = Int64(saturating: video["uploadDateMs"].double / 1000)
        if snap.title == "Spotlight Snap" { snap.title = "" }
        return snap
    }

    /// Public story page: story.snapList[].snapUrls.mediaUrl (snapMediaType 1 is video)
    static func story(_ props: JSON) -> Snap {
        var snap = Snap()
        let story = props["story"]
        for item in story["snapList"].array {
            let url = item["snapUrls"]["mediaUrl"].string
            guard !url.isEmpty else { continue }
            let kind: MediaKind = item["snapMediaType"].int == 1 ? .video : .image
            snap.items.append(Item(kind: kind, url: url))
        }
        snap.title = story["storyTitle"]["value"].string
        snap.author = props["userProfile"]["publicProfileInfo"]["username"].string
        if snap.author.isEmpty { snap.author = props["userProfile"]["userInfo"]["username"].string }
        return snap
    }
}
