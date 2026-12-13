// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on ParseHub's (MIT, z-mio/ParseHub) tieba parser.
import Foundation

/// Baidu Tieba: get a guest tbs first, then request `c/f/pb/page_pc` with the PC client protocol (form + MD5 signature) for the first post.
/// If the first post has images take origin_thread_info.media[].big_pic, otherwise the thread.video_info video.
struct TiebaParser: VideoParser {
    let platform = VideoPlatform.tieba

    static let salt = "36770b1f34c9bbf2e7d1a99d2b82fa9e"

    private var headers: [String: String] { ["User-Agent": VideoHTTP.uaChrome] }

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        let kz = link.id
        let tbsJSON = try await VideoHTTP.getJSON("https://tieba.baidu.com/dc/common/tbs", headers: headers, what: "Tieba tbs")
        let tbs = tbsJSON["tbs"].string
        guard !tbs.isEmpty else { throw VideoParseError(.blocked, "Failed to get Tieba tbs; try again later") }

        let form = Self.signedForm(kz: kz, tbs: tbs)
        let r = try await VideoHTTP.send(.postForm("https://tieba.baidu.com/c/f/pb/page_pc", form, headers: headers.sortedPairs))
        try VideoHTTP.requireSuccess(r, "Tieba post")
        guard let json = r.json else { throw VideoParseError(.unknown, "Tieba post didn't return valid JSON") }
        if json["error_code"].int != 0 {
            let msg = json["error_msg"].string
            throw VideoParseError(.notFound, msg.isEmpty ? "Failed to get post content" : "Tieba: \(msg)")
        }
        return try build(json, kz: kz)
    }

    private func build(_ json: JSON, kz: String) throws -> VideoParseResult {
        let thread = json["thread"]
        let origin = thread["origin_thread_info"]
        let title = origin["title"].string
        let text = Self.contentText(origin["content"])
        let base = FileNames.base(title, fallback: "tieba_\(kz)")
        var medias: [VideoMedia] = []
        var cover = ""
        let photos = Self.photos(origin)
        if !photos.isEmpty {
            for (i, url) in photos.enumerated() {
                medias.append(VideoMedia(url: url, kind: .image, fileName: "\(base)_\(i + 1).\(DomesticHTML.imageExtension(url))",
                                         headers: headers, quality: "Original"))
            }
            cover = photos[0]
        } else if let video = Self.video(thread) {
            medias.append(VideoMedia(url: video.url, kind: .video, fileName: "\(base).mp4", headers: headers))
            cover = video.cover
        }
        guard !medias.isEmpty else { throw VideoParseError(.unsupported, "This content has no downloadable images or videos") }
        let author = thread["author"].string("name_show", "name")
        return VideoParseResult(platform: platform, title: title, author: author, cover: cover, text: text,
                                url: "https://tieba.baidu.com/p/\(kz)", medias: medias)
    }

    // MARK: Pure logic

    /// Sort keys by byte order, join as `k=v` (no separator) + salt, take lowercase MD5
    static func sign(_ params: [(String, String)]) -> String {
        let sorted = params.sorted { Array($0.0.utf8).lexicographicallyPrecedes(Array($1.0.utf8)) }
        let base = sorted.map { "\($0.0)=\($0.1)" }.joined()
        return Crypto.md5Hex(base + salt)
    }

    static func signedForm(kz: String, tbs: String) -> [(String, String)] {
        var form: [(String, String)] = [
            ("pn", "1"), ("lz", "0"), ("r", "2"), ("mark_type", "0"), ("back", "0"), ("fr", "personalize_page"),
            ("kz", kz), ("session_request_times", "1"), ("tbs", tbs), ("subapp_type", "pc"), ("_client_type", "20")
        ]
        form.append(("sign", sign(form)))
        return form
    }

    /// Text segments in content with type == 0, joined with newlines
    static func contentText(_ content: JSON) -> String {
        content.array.filter { $0["type"].int == 0 }.map { $0["text"].string }.joined(separator: "\n")
    }

    static func photos(_ origin: JSON) -> [String] {
        origin["media"].array.map { $0.string("big_pic", "small_pic") }.filter { !$0.isEmpty }
    }

    static func video(_ thread: JSON) -> (url: String, cover: String)? {
        let info = thread["video_info"]
        let url = info["video_url"].string
        guard !url.isEmpty else { return nil }
        return (url, info["thumbnail_url"].string)
    }
}
