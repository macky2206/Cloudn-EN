// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on ParseHub's (MIT, z-mio/ParseHub) medium parser.
import Foundation

/// Medium articles: GraphQL (`medium.com/_/graphql`) fetches the body paragraphs by article ID; an IMG paragraph's metadata.id is the original image
/// (`miro.medium.com/v2/{id}`). Only images in the article are downloaded; member-only articles yield just the public part.
struct MediumParser: VideoParser {
    let platform = VideoPlatform.medium

    static let graphqlURL = "https://medium.com/_/graphql"
    /// Fetches author and publish time in addition to the reference implementation's paragraph fields; falls back to `minimalQuery` if the fields aren't accepted
    static let query = """
    query P($id: ID!) {
      post(id: $id) {
        title
        isLocked
        firstPublishedAt
        creator { name imageId }
        content { bodyModel { paragraphs { type text metadata { id originalWidth originalHeight } } } }
      }
    }
    """

    static let minimalQuery = """
    query P($id: ID!) {
      post(id: $id) {
        title
        isLocked
        content { bodyModel { paragraphs { type text metadata { id originalWidth originalHeight } } } }
      }
    }
    """

    struct Post {
        var title = ""
        var author = ""
        var avatar = ""
        var timestamp: Int64 = 0
        var isLocked = false
        var text = ""
        var images: [String] = []
    }

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        let id = link.id.isEmpty ? (Self.postID(from: link.url) ?? "") : link.id
        guard !id.isEmpty else { throw VideoParseError(.unsupported, "Unsupported Medium link") }

        var json = try await request(id: id, query: Self.query)
        if Self.hasErrors(json) { json = try await request(id: id, query: Self.minimalQuery) }
        let post = try Self.parsePost(json)
        guard !post.images.isEmpty else {
            if post.isLocked {
                throw VideoParseError(.unsupported, "This is a Medium member-only article; the public part has no downloadable images")
            }
            throw VideoParseError(.unsupported, "This content has no downloadable images or videos")
        }

        let base = FileNames.base(post.title, fallback: "medium_\(id)")
        let mediaHeaders = ["User-Agent": VideoHTTP.uaChrome, "Referer": "https://medium.com/"]
        var medias: [VideoMedia] = []
        for (i, url) in post.images.enumerated() {
            let name = post.images.count == 1 ? base : "\(base)_\(i + 1)"
            medias.append(VideoMedia(url: url, kind: .image, fileName: "\(name).\(DomesticHTML.imageExtension(url))",
                                     headers: mediaHeaders, quality: "Original"))
        }
        let notice = post.isLocked ? "This is a member-only article; only images from the public part were fetched" : ""
        return VideoParseResult(platform: platform, title: post.title, author: post.author, avatar: post.avatar,
                                cover: post.images.first ?? "", text: post.text, timestamp: post.timestamp,
                                url: Self.canonicalURL(link.url), medias: medias, notice: notice)
    }

    private func request(id: String, query: String) async throws -> JSON {
        let variables: [String: Any] = ["id": id]
        let operation: [String: Any] = ["operationName": "P", "variables": variables, "query": query]
        let headers: [(String, String)] = [
            ("User-Agent", VideoHTTP.uaChrome), ("Accept", "application/json"), ("Origin", "https://medium.com"),
            ("Referer", "https://medium.com/")
        ]
        let r = try await OverseasHTTP.send(.postJSON(Self.graphqlURL, [operation], headers: headers), site: "Medium")
        switch r.status {
        case 200..<300: break
        case 403, 429: throw VideoParseError(.blocked, "Medium rejected the request (HTTP \(r.status)); try again later")
        default: throw VideoParseError(.unknown, "Medium API request failed (HTTP \(r.status))")
        }
        guard let json = r.json else { throw VideoParseError(.unknown, "The Medium API didn't return valid JSON") }
        return json
    }

    // MARK: Pure logic

    static func hasErrors(_ json: JSON) -> Bool {
        let result = json.isArray ? json[0] : json
        return !result["errors"].array.isEmpty
    }

    /// The 8–12 hex digits at the end of the last path segment are the article ID (`/@user/some-title-1a2b3c4d5e6f`, `/p/1a2b3c4d5e6f`)
    static func postID(from url: String) -> String? {
        let path = (URL(string: url)?.path ?? url.substringBefore("?")).trimmingTrailing("/")
        let last = path.substringAfterLast("/")
        return Rx(#"(?:^|-)([0-9a-f]{8,12})$"#).first(in: last)
    }

    static func canonicalURL(_ url: String) -> String {
        url.substringBefore("?").substringBefore("#")
    }

    /// GraphQL response (an array; take the first) → article
    static func parsePost(_ json: JSON) throws -> Post {
        let result = json.isArray ? json[0] : json
        if let message = result["errors"][0]["message"].string.nilIfBlank {
            throw VideoParseError(.unknown, "Medium parsing failed: \(message)")
        }
        let node = result["data"]["post"]
        guard node.isObject else { throw VideoParseError(.notFound, "The Medium content doesn't exist or was deleted") }

        var post = Post()
        post.title = node["title"].string
        post.isLocked = node["isLocked"].bool
        post.author = node["creator"]["name"].string
        let avatarID = node["creator"]["imageId"].string
        if !avatarID.isEmpty { post.avatar = "https://miro.medium.com/v2/resize:fill:176:176/\(avatarID)" }
        post.timestamp = node["firstPublishedAt"].int64 / 1000

        var lines: [String] = []
        let paragraphs = node["content"]["bodyModel"]["paragraphs"].array
        for (index, p) in paragraphs.enumerated() {
            let type = p["type"].string
            let text = p["text"].string
            if type == "IMG" {
                let imageID = p["metadata"]["id"].string
                if !imageID.isEmpty {
                    let url = imageURL(imageID)
                    if !post.images.contains(url) { post.images.append(url) }
                }
                continue
            }
            // Skip leading H2/H3/H4 that duplicate the title
            if index == 0 && ["H2", "H3", "H4"].contains(type) && text.trimmed == post.title.trimmed { continue }
            if !text.trimmed.isEmpty { lines.append(text) }
        }
        post.text = lines.joined(separator: "\n\n")
        return post
    }

    static func imageURL(_ id: String) -> String {
        "https://miro.medium.com/v2/\(id)"
    }
}
