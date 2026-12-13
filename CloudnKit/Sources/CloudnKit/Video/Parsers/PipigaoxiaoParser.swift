// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on parse-video's (MIT, wujunwei928/parse-video) pipigaoxiao parser.
import Foundation

/// Pipi Gaoxiao: share page h5.pipigx.com/pp/post/{pid}; post data comes from POST `share.ippzone.com/ppapi/share/fetch_content`
/// (body `{"pid":…,"type":"post","mid":null}`) → data.post. imgs holds each image/video slot in the post,
/// videos gives video URLs keyed by image id; image slots without a video use `file.ippzone.com/img/view/id/{id}` for the original.
struct PipigaoxiaoParser: VideoParser {
    let platform = VideoPlatform.pipigaoxiao

    private static let apiUA = "Mozilla/5.0 (Windows NT 10.0; WOW64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/74.0.3729.169 Safari/537.36"
    private static let endpoints = ["https://share.ippzone.com/ppapi/share/fetch_content", "https://h5.pipigx.com/ppapi/share/fetch_content"]

    private var mediaHeaders: [String: String] { ["User-Agent": VideoHTTP.uaChrome, "Referer": "https://h5.pipigx.com/"] }

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        let pid = link.id
        guard !pid.isEmpty, Int64(pid) != nil else { throw VideoParseError(.unsupported, "Unrecognized Pipi Gaoxiao link") }
        let post = try await fetchPost(pid)
        let content = post["content"].string
        let base = FileNames.base(String(content.prefix(40)), fallback: "pipigx_\(pid)")
        let items = Self.mediaItems(post)
        guard !items.isEmpty else { throw VideoParseError(.unsupported, "This content has no downloadable images or videos") }
        var medias: [VideoMedia] = []
        let videoCount = items.filter { $0.isVideo }.count
        let imageCount = items.count - videoCount
        var vi = 0
        var ii = 0
        for item in items {
            if item.isVideo {
                vi += 1
                let name = videoCount == 1 ? "\(base).mp4" : "\(base)_v\(vi).mp4"
                medias.append(VideoMedia(url: item.url, kind: .video, fileName: name, headers: mediaHeaders))
            } else {
                ii += 1
                let name = imageCount == 1 ? "\(base).jpg" : "\(base)_\(ii).jpg"
                medias.append(VideoMedia(url: item.url, kind: .image, fileName: name, headers: mediaHeaders, quality: "Original"))
            }
        }
        let firstImage = post["imgs"][0]["id"].string
        let cover = firstImage.isEmpty ? "" : Self.imageURL(firstImage)
        let member = post["member"]
        return VideoParseResult(platform: platform, title: String(content.prefix(60)), author: member["name"].string,
                                cover: cover, text: content, timestamp: post["ct"].int64,
                                url: "https://h5.pipigx.com/pp/post/\(pid)", medias: medias)
    }

    private func fetchPost(_ pid: String) async throws -> JSON {
        let body = Data("{\"pid\":\(pid),\"type\":\"post\",\"mid\":null}".utf8)
        var lastError: Error = VideoParseError(.notFound, "The Pipi Gaoxiao post doesn't exist or was deleted")
        for endpoint in Self.endpoints {
            let headers: [(String, String)] = [("User-Agent", Self.apiUA), ("Referer", endpoint), ("Content-Type", "application/json")]
            do {
                let r = try await VideoHTTP.send(HTTPRequest(url: endpoint, method: "POST", headers: headers, body: body))
                try VideoHTTP.requireSuccess(r, "Pipi Gaoxiao post")
                guard let json = r.json else { throw VideoParseError(.unknown, "Pipi Gaoxiao didn't return valid JSON") }
                return try Self.post(json)
            } catch let e as VideoParseError where e.kind == .notFound {
                throw e
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    // MARK: Pure logic

    static func post(_ payload: JSON) throws -> JSON {
        let msg = payload["msg"].string
        if payload.has("msg") && !msg.isEmpty {
            throw VideoParseError(.notFound, "Pipi Gaoxiao: \(msg)")
        }
        let post = payload["data"]["post"]
        guard post.isObject else { throw VideoParseError(.notFound, "The Pipi Gaoxiao post doesn't exist or was deleted") }
        return post
    }

    static func imageURL(_ id: String) -> String { "https://file.ippzone.com/img/view/id/\(id)" }

    /// In imgs order: slots with a matching video yield the video, otherwise the original image
    static func mediaItems(_ post: JSON) -> [(url: String, isVideo: Bool)] {
        var result: [(url: String, isVideo: Bool)] = []
        let videos = post["videos"]
        for img in post["imgs"].array {
            let id = img["id"].string
            guard !id.isEmpty else { continue }
            let video = videos[id]
            let url = video.string("url", "urlsrc", "urlext")
            if !url.isEmpty {
                result.append((url: url, isVideo: true))
            } else {
                result.append((url: imageURL(id), isVideo: false))
            }
        }
        return result
    }
}
