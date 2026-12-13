// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on ParseHub's (MIT, z-mio/ParseHub) wxchannels parser.
import Foundation

/// WeChat Channels: uses Tencent Yuanbao's (yuanbao.tencent.com) "parse Channels link" capability.
///
/// 1. POST `/api/weixin/get_parse_result` with the Yuanbao login cookie to get `playable_url`
///    (the web playback URL of channels.weixin.qq.com/finder-preview, with `token` and `eid` in the query string);
/// 2. Call finder-preview's `get_feed_info` with token / eid (no cookie needed) to get the direct video link in feedInfo;
/// 3. Video prefers H.264, then videoUrl, then H.265. Image posts (picInfo) are returned as galleries (ParseHub only takes videos; added here).
///
/// This path gives plaintext streams playable directly on the web, without decodeKey, so no decryption is needed (see WxChannelsCrypto).
struct WxChannelsParser: VideoParser {
    let platform = VideoPlatform.wxchannels

    static let ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/144.0.0.0 Safari/537.36"
    static let loginURL = "https://yuanbao.tencent.com/"
    static let yuanbaoAPI = "https://yuanbao.tencent.com/api/weixin/get_parse_result"
    static let feedAPI = "https://channels.weixin.qq.com/finder-preview/api/feed/get_feed_info"
    static let feedPage = "https://channels.weixin.qq.com/finder-preview/pages/feed"
    static let needLogin = "Resolving WeChat Channels requires signing in to Tencent Yuanbao: sign in to Tencent Yuanbao on the \"Me\" tab first"
    static let expired = "Tencent Yuanbao login expired: sign in to Tencent Yuanbao again on the \"Me\" tab"

    // MARK: Entry

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        guard !cookie.trimmed.isEmpty else { throw VideoParseError(.unsupported, Self.needLogin) }
        let fromLink: String? = link.id.nilIfBlank
        guard let shareID = fromLink ?? Self.shareID(in: link.url) else {
            throw VideoParseError(.unsupported, "Unsupported WeChat Channels link")
        }

        // 1. Yuanbao parses the share link
        let yr = try await VideoHTTP.send(.postJSON(Self.yuanbaoAPI, Self.yuanbaoBody(shareID: shareID),
                                                     headers: Self.yuanbaoHeaders(cookie: cookie)))
        let data = try Self.yuanbaoData(status: yr.status, json: yr.json)
        let playable = data["playable_url"].string
        guard !data["wx_export_id"].string.isEmpty, !playable.isEmpty else {
            throw VideoParseError(.notFound, "The WeChat Channels video doesn't exist or was deleted")
        }
        guard let params = Self.playableParams(playable) else {
            throw VideoParseError(.unknown, "Couldn't get the Channels video info")
        }

        // 2. finder-preview gets the video details
        let feedURL = Self.feedURL(rid: Self.makeRid())
        let body: [String: Any] = ["baseReq": ["generalToken": params.token], "exportId": params.exportID]
        let headers: [(String, String)] = [
            ("User-Agent", Self.ua),
            ("Origin", "https://channels.weixin.qq.com"),
            ("Referer", playable)
        ]
        let fr = try await VideoHTTP.send(.postJSON(feedURL, body, headers: headers))
        try VideoHTTP.requireSuccess(fr, "Channels details")
        guard let feedJSON = fr.json else { throw VideoParseError(.unknown, "Channels details didn't return valid JSON") }
        let feed = try Self.feedData(feedJSON)
        return try Self.buildResult(feed: feed, yuanbao: data, shareID: shareID)
    }

    // MARK: Requests

    static func yuanbaoBody(shareID: String) -> [String: Any] {
        ["type": "video_channel_url", "url": shareURL(shareID), "scene": 1]
    }

    static func yuanbaoHeaders(cookie: String) -> [(String, String)] {
        [
            ("User-Agent", ua),
            ("Origin", "https://yuanbao.tencent.com"),
            ("Referer", "https://yuanbao.tencent.com/"),
            ("Cookie", cookie)
        ]
    }

    static func shareURL(_ id: String) -> String { "https://weixin.qq.com/sph/\(id)" }

    static func feedURL(rid: String) -> String {
        "\(feedAPI)?_rid=\(rid)&_pageUrl=\(feedPage.urlQueryEncoded)"
    }

    /// `_rid`: second-level timestamp in hex + "-" + 8 random hex characters
    static func makeRid(now: Date = Date()) -> String {
        let ts = String(Int(now.timeIntervalSince1970), radix: 16)
        let digits = Array("0123456789abcdef")
        var tail = ""
        for _ in 0..<8 { tail.append(digits[Int.random(in: 0..<16)]) }
        return "\(ts)-\(tail)"
    }

    // MARK: Links

    /// Channels id in the share link: `weixin.qq.com/sph/<id>` or `channels.weixin.qq.com/finder-preview/pages/sph?...id=<id>`
    static func shareID(in url: String) -> String? {
        if let id = Rx(#"weixin\.qq\.com/sph/([A-Za-z0-9_]+)"#, ignoreCase: true).first(in: url), !id.isEmpty { return id }
        let rx = Rx(#"channels\.weixin\.qq\.com/finder-preview/pages/sph\?[^#\s]*?\bid=([A-Za-z0-9_]+)"#, ignoreCase: true)
        if let id = rx.first(in: url), !id.isEmpty { return id }
        return nil
    }

    /// token / eid in the playable_url query string
    static func playableParams(_ playable: String) -> (token: String, exportID: String)? {
        guard let items = URLComponents(string: playable)?.queryItems else { return nil }
        let token = items.first(where: { $0.name == "token" })?.value ?? ""
        let eid = items.first(where: { $0.name == "eid" })?.value ?? ""
        guard !token.isEmpty, !eid.isEmpty else { return nil }
        return (token, eid)
    }

    // MARK: Responses

    /// Yuanbao API: 401 / error.code 20000 means login expired; any other error or code ≠ 0 is a failure
    static func yuanbaoData(status: Int, json: JSON?) throws -> JSON {
        if status == 401 { throw VideoParseError(.unsupported, expired) }
        guard let json, json.isObject else {
            if !(200..<300).contains(status) { throw VideoParseError(.unknown, "Tencent Yuanbao parse request failed (HTTP \(status))") }
            throw VideoParseError(.unknown, "Tencent Yuanbao didn't return valid JSON")
        }
        let error = json["error"]
        // Same as Python truthiness: null / empty object / empty string all count as no error
        let hasError = (error.isObject && !error.keys.isEmpty) || !error.string.isEmpty
        if hasError {
            if error["code"].string == "20000" { throw VideoParseError(.unsupported, expired) }
            let message = error["message"].string
            let detail = message.isEmpty ? error.string : message
            throw VideoParseError(.unknown, "Tencent Yuanbao parse failed: \(detail.isEmpty ? "unknown error" : detail)")
        }
        if !(200..<300).contains(status) { throw VideoParseError(.unknown, "Tencent Yuanbao parse request failed (HTTP \(status))") }
        if !json.has("code") || json["code"].int != 0 {
            let message = json.string("message", "msg")
            throw VideoParseError(.unknown, message.isEmpty ? "WeChat Channels parse failed" : "WeChat Channels parse failed: \(message)")
        }
        return json["data"]
    }

    /// finder-preview API: errCode ≠ 0 or a title/content in data.errMsg counts as failure
    static func feedData(_ json: JSON) throws -> JSON {
        let data = json["data"]
        let errObj = data["errMsg"]
        let parts = [stripHTML(errObj["title"].string), stripHTML(errObj["content"].string)]
        let errorText = parts.joined(separator: " ").trimmed
        if !json.has("errCode") || json["errCode"].int != 0 {
            let message = json["errMsg"].string
            throw VideoParseError(.unknown, message.isEmpty ? "WeChat Channels parse failed" : "WeChat Channels parse failed: \(stripHTML(message))")
        }
        if !errorText.isEmpty { throw VideoParseError(.unknown, "WeChat Channels: \(errorText)") }
        return data
    }

    static func stripHTML(_ s: String) -> String {
        DomesticHTML.unescape(Rx(#"<[^>]*>"#).replacing(in: s, with: "")).trimmed
    }

    /// Direct video link: H.264 → videoUrl → H.265
    static func videoURL(_ feedInfo: JSON) -> (url: String, quality: String)? {
        let h264 = feedInfo["h264VideoInfo"]["videoUrl"].string
        if !h264.isEmpty { return (h264, "H.264") }
        let plain = feedInfo["videoUrl"].string
        if !plain.isEmpty { return (plain, "") }
        let h265 = feedInfo["h265VideoInfo"]["videoUrl"].string
        if !h265.isEmpty { return (h265, "H.265") }
        return nil
    }

    /// Video qualities: the default is the same as videoURL (H.264 first); when H.265 is also given, it's another option (same quality, smaller size)
    static func videoVariants(_ feedInfo: JSON) -> [DomesticVariant] {
        guard let picked = videoURL(feedInfo) else { return [] }
        func size(_ info: JSON) -> Int64 {
            let n = info["fileSize"].int64
            return n > 0 ? n : info["file_size"].int64
        }
        let h264 = feedInfo["h264VideoInfo"]
        let h265 = feedInfo["h265VideoInfo"]
        let first: DomesticVariant
        switch picked.quality {
        case "H.264": first = DomesticVariant(url: picked.url, label: picked.quality, size: size(h264))
        case "H.265": first = DomesticVariant(url: picked.url, label: picked.quality, size: size(h265))
        default: first = DomesticVariant(url: picked.url, label: picked.quality)
        }
        var list = [first]
        let alt = h265["videoUrl"].string
        if picked.quality != "H.265" && !alt.isEmpty && alt != picked.url {
            if list[0].label.isEmpty { list[0].label = "Default" }
            list.append(DomesticVariant(url: alt, label: "H.265", size: size(h265)))
        }
        return DomesticVariant.normalized(list)
    }

    /// Originals of an image post (picInfo[].url)
    static func imageURLs(_ feedInfo: JSON) -> [String] {
        feedInfo["picInfo"].array.map { $0["url"].string.trimmed }.filter { !$0.isEmpty }
    }

    /// Defensive: if the API ever includes decodeKey, the direct link is an encrypted stream (needs WxChannelsCrypto to decrypt)
    static func decodeKey(_ feedInfo: JSON) -> String {
        let holders = [feedInfo, feedInfo["h264VideoInfo"], feedInfo["h265VideoInfo"]]
        for h in holders {
            let k = h.string("decodeKey", "decode_key")
            if !k.isEmpty { return k }
        }
        return ""
    }

    static func buildResult(feed: JSON, yuanbao: JSON, shareID: String) throws -> VideoParseResult {
        let info = feed["feedInfo"]
        let authorInfo = feed["authorInfo"]
        let desc = info["description"].string
        let title = desc.isEmpty ? yuanbao["desc"].string : desc
        let nickname = authorInfo["nickname"].string
        let author = nickname.isEmpty ? yuanbao["author"].string : nickname
        let headImg = authorInfo["headImgUrl"].string
        let avatar = headImg.isEmpty ? yuanbao["author_icon"].string : headImg
        let coverURL = info["coverUrl"].string
        let cover = coverURL.isEmpty ? yuanbao["cover_url"].string : coverURL
        let base = FileNames.base(title, fallback: "wxchannels_\(shareID)")
        let headers = ["User-Agent": ua]

        var medias: [VideoMedia] = []
        var notice = ""
        let variants = videoVariants(info)
        if !variants.isEmpty {
            medias += DomesticVariant.medias(variants, base: base, headers: headers)
            if !decodeKey(info).isEmpty {
                notice = "This Channels video returned an encryption key; the downloaded file may need decrypting before it plays"
            }
        } else {
            let images = imageURLs(info)
            for (i, u) in images.enumerated() {
                let ext = DomesticHTML.imageExtension(u)
                let name = images.count == 1 ? "\(base).\(ext)" : "\(base)_\(i + 1).\(ext)"
                medias.append(VideoMedia(url: u, kind: .image, fileName: name, headers: headers))
            }
        }
        guard !medias.isEmpty else { throw VideoParseError(.unsupported, "This type of Channels content isn't supported yet (no downloadable images or videos)") }

        return VideoParseResult(platform: .wxchannels, title: title.isEmpty ? "WeChat Channels_\(shareID)" : title, author: author,
                                avatar: avatar, cover: cover, text: desc, timestamp: info["createtime"].int64,
                                url: shareURL(shareID), medias: medias, notice: notice)
    }

    // MARK: Login state

    /// Yuanbao login cookie names: hy_user (user ID) + hy_token (login token), both under .tencent.com / yuanbao.tencent.com
    static let loginCookieNames = ["hy_user", "hy_token"]

    /// Only checks whether the cookies are complete (for WebView login completion)
    static func looksLoggedIn(cookie: String) -> Bool {
        for name in loginCookieNames {
            guard let v = CookieUtil.value(of: name, in: cookie), !v.isEmpty else { return false }
        }
        return true
    }

    /// Display name: "Tencent Yuanbao user · last four of hy_user" (to tell multiple accounts apart)
    static func displayName(cookie: String) -> String {
        let user = CookieUtil.value(of: "hy_user", in: cookie) ?? ""
        return user.count >= 4 ? "Tencent Yuanbao user · \(user.suffix(4))" : "Tencent Yuanbao user"
    }

    /// Login validation. Yuanbao has no known public lightweight user info API: first require hy_user / hy_token,
    /// then probe the parse API with an empty link; only an explicit 401 / error.code 20000 (what ParseHub treats as login expired) counts as invalid;
    /// if the probe itself fails or returns another business error, let it pass (parsing will report a clear error)
    static func validate(cookie: String) async -> String? {
        guard looksLoggedIn(cookie: cookie) else { return nil }
        let body: [String: Any] = ["type": "video_channel_url", "url": "", "scene": 1]
        let request = HTTPRequest.postJSON(yuanbaoAPI, body, headers: yuanbaoHeaders(cookie: cookie))
        guard let r = try? await HTTPClient.shared.send(request) else { return displayName(cookie: cookie) }
        return isLoginExpired(status: r.status, json: r.json) ? nil : displayName(cookie: cookie)
    }

    static func isLoginExpired(status: Int, json: JSON?) -> Bool {
        if status == 401 { return true }
        guard let json else { return false }
        return json["error"]["code"].string == "20000"
    }
}

/// Tencent Yuanbao account (for resolving Channels): used by the app's login page
public enum YuanbaoAccount {
    public static var loginURL: String { WxChannelsParser.loginURL }

    public static func looksLoggedIn(cookie: String) -> Bool {
        WxChannelsParser.looksLoggedIn(cookie: cookie)
    }
}
