// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on yt-dlp's (Unlicense) bluesky parser.
import Foundation

/// Bluesky: the public AppView API app.bsky.feed.getPostThread (anonymous is fine).
/// Images take feed_fullsize; videos prefer the original blob on the author's PDS (whole mp4; look up the PDS address via plc.directory / did:web first),
/// falling back to video.bsky.app's HLS. If the post has no media of its own, take the quoted post's; Tenor GIFs download as images.
struct BlueskyParser: VideoParser {
    let platform = VideoPlatform.bluesky

    static let postRx = Rx(#"bsky\.app/profile/([^/\s?#]+)/post/([A-Za-z0-9]+)"#, ignoreCase: true)
    static let referer = "https://bsky.app/"

    struct Item: Equatable {
        let kind: MediaKind
        /// Image direct link; HLS playlist for videos
        let url: String
        var did = ""
        var cid = ""
        var mimeType = ""
    }

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        guard let target = Self.handleAndID(link.url) else {
            throw VideoParseError(.unsupported, "Couldn't recognize a Bluesky post in the link")
        }
        let post = try await fetchPost(handle: target.handle, id: target.id)
        let items = Self.items(post)
        if items.isEmpty { throw VideoParseError(.unsupported, "This content has no downloadable images or videos") }

        let headers = ["User-Agent": VideoHTTP.uaChrome, "Referer": Self.referer]
        let text = post["record"]["text"].string
        let title = text.isEmpty ? "Bluesky \(target.id)" : String(text.replacingOccurrences(of: "\n", with: " ").prefix(40))
        let base = FileNames.base(title, fallback: "bluesky_\(target.id)")
        let single = items.count == 1
        var endpoints: [String: String] = [:]
        var medias: [VideoMedia] = []
        for (i, item) in items.enumerated() {
            let stem = single ? base : "\(base)_\(i + 1)"
            if item.kind == .image {
                let ext = Self.imageExtension(item.url)
                medias.append(VideoMedia(url: item.url, kind: .image, fileName: "\(stem).\(ext)", headers: headers, quality: "Original"))
                continue
            }
            var blob = ""
            if !item.did.isEmpty && !item.cid.isEmpty && Self.blobExtension(item.mimeType) != nil {
                if endpoints[item.did] == nil { endpoints[item.did] = await pdsEndpoint(did: item.did) }
                let endpoint = endpoints[item.did] ?? ""
                if !endpoint.isEmpty { blob = Self.blobURL(endpoint: endpoint, did: item.did, cid: item.cid) }
            }
            if !blob.isEmpty {
                let ext = Self.blobExtension(item.mimeType) ?? "mp4"
                medias.append(VideoMedia(url: blob, kind: .video, fileName: "\(stem).\(ext)", headers: headers, quality: "Original file"))
            } else if !item.url.isEmpty {
                medias.append(VideoMedia(url: item.url, kind: .video, fileName: "\(stem).mp4", isHLS: true, headers: headers, quality: "HLS"))
            }
        }
        if medias.isEmpty { throw VideoParseError(.unsupported, "This content has no downloadable images or videos") }
        let author = post["author"]
        let handle = author["handle"].string
        let url = "https://bsky.app/profile/\(handle.isEmpty ? target.handle : handle)/post/\(target.id)"
        let cover = items.first(where: { $0.kind == .image })?.url ?? post["embed"]["thumbnail"].string
        var name = author["displayName"].string
        if name.isEmpty { name = handle }
        return VideoParseResult(platform: platform, title: title, author: name, avatar: author["avatar"].string, cover: cover,
                                text: text, timestamp: ImgurParser.parseTime(post["record"]["createdAt"].string),
                                url: url, medias: medias)
    }

    private func fetchPost(handle: String, id: String) async throws -> JSON {
        let uri = "at://\(handle)/app.bsky.feed.post/\(id)"
        let url = "https://public.api.bsky.app/xrpc/app.bsky.feed.getPostThread?uri=\(uri.urlQueryEncoded)&depth=0&parentHeight=0"
        let headers: [(String, String)] = [("Accept", "application/json"), ("User-Agent", VideoHTTP.uaChrome)]
        let r = try await OverseasHTTP.send(.get(url, headers: headers), site: "Bluesky")
        let json = r.json ?? JSON(nil)
        if !r.isSuccess {
            let error = json["error"].string
            if r.status == 400 && (error == "NotFound" || error == "InvalidRequest") {
                throw VideoParseError(.notFound, "The post or user doesn't exist")
            }
            if r.status == 429 { throw VideoParseError(.blocked, "Too many requests to Bluesky (HTTP 429); try again later") }
            let suffix = error.isEmpty ? "" : ": " + error
            throw VideoParseError(.unknown, "Bluesky API request failed (HTTP \(r.status))" + suffix)
        }
        return try Self.threadPost(json)
    }

    /// did:plc → plc.directory; did:web → /.well-known/did.json; take AtprotoPersonalDataServer
    private func pdsEndpoint(did: String) async -> String {
        let docURL: String
        if did.hasPrefix("did:web:") {
            docURL = "https://\(did.dropFirst("did:web:".count))/.well-known/did.json"
        } else {
            docURL = "https://plc.directory/\(did)"
        }
        let request = HTTPRequest.get(docURL, headers: [("Accept", "application/json"), ("User-Agent", VideoHTTP.uaChrome)])
        guard let r = try? await OverseasHTTP.send(request, site: "Bluesky"), r.isSuccess, let doc = r.json else { return "" }
        return Self.pdsEndpoint(fromDIDDocument: doc)
    }

    // MARK: Pure logic

    static func handleAndID(_ url: String) -> (handle: String, id: String)? {
        guard let m = postRx.firstMatch(in: url) else { return nil }
        let handle = m[1].removingPercentEncoding ?? m[1]
        return (handle, m[2])
    }

    static func threadPost(_ json: JSON) throws -> JSON {
        let thread = json["thread"]
        let type = thread["$type"].string
        if type.hasSuffix("#notFoundPost") { throw VideoParseError(.notFound, "The post doesn't exist or was deleted") }
        if type.hasSuffix("#blockedPost") { throw VideoParseError(.unknown, "The author has blocked viewing this post") }
        let post = thread["post"]
        guard post.isObject else { throw VideoParseError(.notFound, "The post doesn't exist or isn't visible") }
        return post
    }

    /// Post view → media; if it has none of its own, take the quoted post's (embedded in record / recordWithMedia)
    static func items(_ post: JSON) -> [Item] {
        let did = post["author"]["did"].string
        let own = embedItems(post["embed"], did: did, record: post["record"]["embed"])
        if !own.isEmpty { return own }
        let recordView = post["embed"]["record"]
        let quoted = recordView["record"].isObject ? recordView["record"] : recordView
        guard quoted.isObject else { return [] }
        let quotedDID = quoted["author"]["did"].string
        var out: [Item] = []
        for (i, embed) in quoted["embeds"].array.enumerated() {
            let record = i == 0 ? quoted["value"]["embed"] : JSON(nil)
            out.append(contentsOf: embedItems(embed, did: quotedDID, record: record))
        }
        return out
    }

    /// A single embed view; record is the same embed's raw record (for the video blob's cid and mimeType)
    static func embedItems(_ embed: JSON, did: String, record: JSON) -> [Item] {
        let type = embed["$type"].string
        if type.hasPrefix("app.bsky.embed.images") {
            var out: [Item] = []
            for image in embed["images"].array {
                var url = image["fullsize"].string
                if url.isEmpty { url = image["thumb"].string }
                if !url.isEmpty { out.append(Item(kind: .image, url: url)) }
            }
            return out
        }
        if type.hasPrefix("app.bsky.embed.video") {
            var cid = embed["cid"].string
            if cid.isEmpty { cid = record["video"]["ref"]["$link"].string }
            let playlist = embed["playlist"].string
            if playlist.isEmpty && cid.isEmpty { return [] }
            var mime = record["video"]["mimeType"].string
            if mime.isEmpty { mime = "video/mp4" }
            return [Item(kind: .video, url: playlist, did: did, cid: cid, mimeType: mime)]
        }
        if type.hasPrefix("app.bsky.embed.recordWithMedia") {
            return embedItems(embed["media"], did: did, record: record["media"])
        }
        if type.hasPrefix("app.bsky.embed.external") {
            let uri = embed["external"]["uri"].string
            let host = URL(string: uri)?.host?.lowercased() ?? ""
            let path = (URL(string: uri)?.path ?? "").lowercased()
            if host == "media.tenor.com" && path.hasSuffix(".gif") { return [Item(kind: .image, url: uri)] }
        }
        return []
    }

    static func pdsEndpoint(fromDIDDocument doc: JSON) -> String {
        for service in doc["service"].array where service["type"].string == "AtprotoPersonalDataServer" {
            let endpoint = service["serviceEndpoint"].string
            if endpoint.hasPrefix("https://") { return endpoint.hasSuffix("/") ? String(endpoint.dropLast()) : endpoint }
        }
        return "https://bsky.social"
    }

    static func blobURL(endpoint: String, did: String, cid: String) -> String {
        "\(endpoint)/xrpc/com.atproto.sync.getBlob?did=\(did.urlQueryEncoded)&cid=\(cid.urlQueryEncoded)"
    }

    /// Download the original blob only for containers iOS can play directly; others (e.g. webm) use HLS
    static func blobExtension(_ mime: String) -> String? {
        switch mime.lowercased() {
        case "video/mp4": return "mp4"
        case "video/quicktime": return "mov"
        default: return nil
        }
    }

    /// `.../feed_fullsize/plain/<did>/<cid>@jpeg` → jpg
    static func imageExtension(_ url: String) -> String {
        let fmt = url.substringAfterLast("@", default: "").lowercased()
        switch fmt {
        case "jpeg", "jpg": return "jpg"
        case "png", "webp", "gif": return fmt
        default: return DomesticHTML.imageExtension(url)
        }
    }
}
