// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// Douyin profile (www.douyin.com/user/{sec_uid}) batches: the post-list API aweme/v1/web/aweme/post needs an a_bogus signature,
/// which isn't implemented here — the hidden browser opens the profile, hooks the page's own paging responses and auto-scrolls until no more / limit / timeout.
extension DouyinParser {
    struct UserPosts {
        let entries: [VideoEntry]
        let nickname: String
        /// The last page still has more (cut off by limit / timeout / signed-out restrictions)
        let hasMore: Bool
    }

    func parseUser(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        let pageURL = Self.userPageURL(link.id)
        guard let extractor else {
            throw VideoParseError(.unsupported, "Can't load Douyin profiles here (requires the app's built-in web engine)")
        }
        let hook = ProfileCollectionJS.hookScript(urlMarker: "aweme/v1/web/aweme/post", handler: Self.userPostHandlerJS,
                                                  cardSelector: Self.userCardSelector)
        let raw = await extractor.extract(url: pageURL, userAgent: VideoHTTP.uaChrome, cookie: cookie,
                                          documentStartScripts: [hook], readyScript: ProfileCollectionJS.readyScript,
                                          progressScript: ProfileCollectionJS.progressScript,
                                          extractScript: Self.userExtractJS, timeout: ProfileCollectionJS.extractorTimeout)
        guard let text = raw, let payload = JSON(text: text), payload["error"].string.isEmpty else {
            throw VideoParseError(.blocked, "Failed to load the Douyin profile (web verification may be required); try again later")
        }
        let posts = Self.userPosts([payload])
        guard !posts.entries.isEmpty else {
            throw VideoParseError(.notFound, "Couldn't get this Douyin user's posts (the profile may be private, have no posts, or Douyin requires verification)")
        }
        var nickname = posts.nickname
        if nickname.isEmpty { nickname = Self.nickname(fromPageTitle: payload["pageTitle"].string) }
        let title = nickname.isEmpty ? "Douyin user's posts" : "\(nickname)'s posts"
        CollectionProgress.report(fetched: posts.entries.count)
        var notice = ""
        if CollectionProgress.isStopRequested && posts.hasMore {
            notice = ProfileCollectionJS.stoppedNotice(posts.entries.count)
        } else if posts.entries.count >= ProfileCollectionJS.maxItems {
            notice = "Many posts; only the first \(posts.entries.count) are listed"
        } else if posts.hasMore || (!Self.isLoggedIn(cookie: cookie) && posts.entries.count <= Self.guestPageSize) {
            // When signed out, the website often gives only the first page (about 18) and reports "no more"
            notice = Self.isLoggedIn(cookie: cookie)
                ? "Only the first \(posts.entries.count) posts loaded (Douyin required verification or loading timed out); try again later"
                : "When not signed in to Douyin the website usually gives only the first page of posts; sign in to Douyin on the \"Me\" tab to get them all"
        }
        return VideoParseResult(platform: platform, title: title, author: nickname, cover: posts.entries.first?.cover ?? "",
                                url: pageURL, notice: notice, entries: posts.entries)
    }

    static func userPageURL(_ secUID: String) -> String { "https://www.douyin.com/user/\(secUID)" }

    /// Number of posts on a profile's first page when signed out
    static let guestPageSize = 20

    /// sessionid only exists after web login (guests don't have it)
    static func isLoggedIn(cookie: String) -> Bool {
        cookie.range(of: #"(^|;\s*)sessionid(_ss)?=[^;]+"#, options: .regularExpression) != nil
    }

    /// Account verification: the passport API gives the nickname; if the API doesn't recognize it, treat it as valid as long as there's a sessionid (judged by results when fetching profiles)
    static func validate(cookie: String) async -> String? {
        guard isLoggedIn(cookie: cookie) else { return nil }
        let headers = [("User-Agent", VideoHTTP.uaChrome), ("Cookie", cookie), ("Referer", "https://www.douyin.com/")]
        if let r = try? await VideoHTTP.send(.get("https://www.douyin.com/passport/web/account/info/", headers: headers)),
           let json = r.json, json["message"].string == "success" {
            return json["data"].string("screen_name", "name").nilIfBlank ?? "Douyin user"
        }
        return "Douyin user"
    }

    /// Post links: image posts go to /note/, the rest to /video/ (both recognized by VideoLinkParser)
    static func workURL(id: String, note: Bool) -> String {
        "https://www.douyin.com/\(note ? "note" : "video")/\(id)"
    }

    /// One or more pages of aweme/post (also accepts the same-shaped JSON aggregated by the hook script) → post entries, deduped by aweme_id in order
    static func userPosts(_ pages: [JSON]) -> UserPosts {
        var entries: [VideoEntry] = []
        var seen = Set<String>()
        var nickname = ""
        var hasMore = false
        for page in pages {
            for aweme in page["aweme_list"].array {
                let id = aweme["aweme_id"].string
                guard !id.isEmpty else { continue }
                if nickname.isEmpty { nickname = aweme["author"]["nickname"].string }
                guard seen.insert(id).inserted else { continue }
                entries.append(userEntry(aweme, id: id))
            }
            if page.has("has_more") { hasMore = page["has_more"].bool }
        }
        if nickname.isEmpty {
            nickname = pages.map { $0["nickname"].string }.first(where: { !$0.isEmpty }) ?? ""
        }
        return UserPosts(entries: entries, nickname: nickname.trimmed, hasMore: hasMore)
    }

    static func userEntry(_ aweme: JSON, id: String) -> VideoEntry {
        let note = isNote(aweme)
        let video = aweme["video"]
        var ms = aweme["duration"].double
        if ms <= 0 { ms = video["duration"].double }
        var cover = video["cover"]["url_list"][0].string
        if cover.isEmpty { cover = video["origin_cover"]["url_list"][0].string }
        if cover.isEmpty { cover = aweme["images"][0]["url_list"][0].string }
        let desc = aweme["desc"].string.trimmed
        let fallback = note ? "Image post \(id)" : "Video \(id)"
        let title = desc.isEmpty ? fallback : desc
        let duration: Double? = (!note && ms > 0) ? ms / 1000 : nil
        return VideoEntry(title: title, url: workURL(id: id, note: note), duration: duration, cover: cover)
    }

    /// Image post: has images (or image_post_info.images), or aweme_type is a gallery type (2 / 68 / 150)
    static func isNote(_ aweme: JSON) -> Bool {
        if !aweme["images"].array.isEmpty { return true }
        if !aweme["image_post_info"]["images"].array.isEmpty { return true }
        let type = aweme["aweme_type"].int
        return type == 2 || type == 68 || type == 150
    }

    /// Page title "某某的抖音 - 抖音" → "某某"
    static func nickname(fromPageTitle title: String) -> String {
        var t = title.trimmed
        if let r = t.range(of: " - 抖音", options: .backwards) { t = String(t[..<r.lowerBound]) }
        if t.hasSuffix("的抖音") { t = String(t.dropLast(3)) }
        return t == "抖音" ? "" : t.trimmed
    }

    static let userCardSelector = #"[data-e2e="user-post-list"] li, a[href*="/video/"], a[href*="/note/"]"#

    /// Hook handler body (see ProfileCollectionJS.hookScript): keeps only the fields the list needs, same shape as the raw API response
    static let userPostHandlerJS = #"""
    var list = root.aweme_list;
    if (!list || typeof list.length !== 'number') return false;
    var first = function (n) { return (n && n.url_list && n.url_list.length) ? String(n.url_list[0] || '') : ''; };
    for (var i = 0; i < list.length; i++) {
      var a = list[i];
      if (!a || !a.aweme_id) continue;
      var id = String(a.aweme_id);
      if (!S.nickname && a.author && a.author.nickname) S.nickname = String(a.author.nickname);
      if (S.seen[id]) continue;
      S.seen[id] = 1;
      var v = a.video || {};
      var cover = first(v.cover) || first(v.origin_cover);
      var imgs = a.images || (a.image_post_info && a.image_post_info.images) || null;
      var img0 = '';
      if (imgs && imgs.length) img0 = first(imgs[0]) || first(imgs[0].display_image);
      S.list.push({
        aweme_id: id, desc: a.desc || '', aweme_type: a.aweme_type || 0, duration: a.duration || v.duration || 0,
        video: { cover: { url_list: cover ? [cover] : [] } },
        images: (imgs && imgs.length) ? [{ url_list: img0 ? [img0] : [] }] : [],
        author: { nickname: (a.author && a.author.nickname) || '' }
      });
    }
    S.hasMore = !(root.has_more === 0 || root.has_more === false);
    return true;
    """#

    static let userExtractJS = #"""
    (function () {
      try {
        var S = window.__cloudnProfile || { list: [], pages: 0, hasMore: true, nickname: '' };
        return JSON.stringify({ aweme_list: S.list, has_more: S.hasMore ? 1 : 0, pages: S.pages,
                                nickname: S.nickname, pageTitle: document.title || '' });
      } catch (e) { return JSON.stringify({ error: 'js: ' + e }); }
    })()
    """#
}

/// Douyin login-state check for the app layer (the parser itself isn't public)
public enum DouyinAccount {
    public static func looksLoggedIn(cookie: String) -> Bool { DouyinParser.isLoggedIn(cookie: cookie) }
}
