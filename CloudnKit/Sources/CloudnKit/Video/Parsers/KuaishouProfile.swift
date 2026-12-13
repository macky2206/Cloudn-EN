// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on ParseHub's (MIT, z-mio/ParseHub) kuaishou parser (www.kuaishou.com/graphql and web guest cookies).
import Foundation

/// Kuaishou profile (www.kuaishou.com/profile/{principalId}) batches:
/// 1. call the website's GraphQL visionProfilePhotoList directly, paging by pcursor (guest cookies suffice, but verification is often required);
/// 2. if that fails, open the profile in the hidden browser, hook the page's own GraphQL responses of the same name and auto-scroll to page.
extension KuaishouParser {
    struct ProfilePosts {
        let entries: [VideoEntry]
        let author: String
        /// The last page still has more (cut off by limit / timeout / verification)
        let hasMore: Bool
    }

    struct ProfilePage {
        /// The API returned a list normally
        let ok: Bool
        let pcursor: String
        let feedCount: Int
        /// Post ids on this page (for counting fetched items after dedupe)
        let photoIDs: [String]
        /// Verification (captcha) required
        let needsVerify: Bool

        var hasMore: Bool { !pcursor.isEmpty && pcursor != "no_more" }
    }

    static let graphqlURL = "https://www.kuaishou.com/graphql"
    /// The website's guest device identifier part from ParseHub (without its login-state fields)
    static let guestCookie = "kpf=PC_WEB; clientid=3; kpn=KUAISHOU_VISION; did=web_bfbcdb2f5b3dc663a745deabafcf61e6"

    func parseProfile(_ userId: String, cookie: String) async throws -> VideoParseResult {
        let pageURL = Self.profileURL(userId)
        let httpPages = await fetchProfilePages(userId, cookie: cookie)
        var posts = Self.profilePosts(httpPages)
        if posts.entries.isEmpty, !CollectionProgress.isStopRequested, let extractor {
            let hook = ProfileCollectionJS.hookScript(urlMarker: "/graphql", handler: Self.profileHandlerJS,
                                                      cardSelector: Self.profileCardSelector)
            let raw = await extractor.extract(url: pageURL, userAgent: VideoHTTP.uaChrome, cookie: cookie,
                                              documentStartScripts: [hook], readyScript: ProfileCollectionJS.readyScript,
                                              progressScript: ProfileCollectionJS.progressScript,
                                              extractScript: Self.profileExtractJS, timeout: ProfileCollectionJS.extractorTimeout)
            if let text = raw, let payload = JSON(text: text), payload["error"].string.isEmpty {
                posts = Self.profilePosts([payload])
            }
        }
        guard !posts.entries.isEmpty else {
            if extractor == nil {
                throw VideoParseError(.unsupported, "The Kuaishou profile API requires verification, and no web engine is available here to load the post list")
            }
            throw VideoParseError(.blocked, "Couldn't get this Kuaishou user's posts (the profile may be private, have no posts, or Kuaishou requires verification); try again later")
        }
        let title = posts.author.isEmpty ? "Kuaishou user's posts" : "\(posts.author)'s posts"
        CollectionProgress.report(fetched: posts.entries.count)
        var notice = ""
        if CollectionProgress.isStopRequested && posts.hasMore {
            notice = ProfileCollectionJS.stoppedNotice(posts.entries.count)
        } else if posts.entries.count >= ProfileCollectionJS.maxItems {
            notice = "Many posts; only the first \(posts.entries.count) are listed"
        } else if posts.hasMore {
            notice = "Only the first \(posts.entries.count) posts loaded (Kuaishou required verification or loading timed out); try again later"
        }
        return VideoParseResult(platform: platform, title: title, author: posts.author, cover: posts.entries.first?.cover ?? "",
                                url: pageURL, notice: notice, entries: posts.entries)
    }

    /// Fetch page by page via direct GraphQL, returning the raw text of pages fetched
    private func fetchProfilePages(_ userId: String, cookie: String) async -> [JSON] {
        let headers: [(String, String)] = [
            ("User-Agent", VideoHTTP.uaChrome),
            ("Accept", "*/*"),
            ("Origin", "https://www.kuaishou.com"),
            ("Referer", Self.profileURL(userId)),
            ("Cookie", cookie.isEmpty ? Self.guestCookie : cookie)
        ]
        return await Self.collectProfilePages { cursor in
            let request = HTTPRequest.postJSON(Self.graphqlURL, Self.profileQueryBody(userId: userId, pcursor: cursor), headers: headers)
            guard let r = try? await VideoHTTP.send(request), r.isSuccess else { return nil }
            return JSON(text: r.text)
        }
    }

    /// Fetch page by page by pcursor (fetch returning nil means the request failed), stopping on error / verification / no more / limit / timeout / user stop;
    /// reports the deduped fetched count after each page
    static func collectProfilePages(timeLimit: TimeInterval = 40, fetch: (_ pcursor: String) async -> JSON?) async -> [JSON] {
        var pages: [JSON] = []
        var cursor = ""
        var seen = Set<String>()
        let deadline = Date().addingTimeInterval(timeLimit)
        for _ in 0..<40 {
            guard let json = await fetch(cursor) else { break }
            let page = profilePage(json)
            guard page.ok else { break }
            pages.append(json)
            seen.formUnion(page.photoIDs)
            CollectionProgress.report(fetched: seen.count)
            if !page.hasMore || page.feedCount == 0 || seen.count >= ProfileCollectionJS.maxItems || Date() > deadline
                || CollectionProgress.isStopRequested { break }
            cursor = page.pcursor
        }
        return pages
    }

    static func profileURL(_ userId: String) -> String { "https://www.kuaishou.com/profile/\(userId)" }

    static func photoURL(_ photoId: String) -> String { "https://www.kuaishou.com/short-video/\(photoId)" }

    /// User id in a profile link (including the mobile /fw/user/ after short-link expansion)
    static func profileID(in url: String) -> String? {
        Rx(#"^https?://[^/?#\s]+/(?:profile|fw/user)/([A-Za-z\d_\-]+)"#, ignoreCase: true).first(in: url)
    }

    static func profileQueryBody(userId: String, pcursor: String) -> [String: Any] {
        [
            "operationName": "visionProfilePhotoList",
            "variables": ["userId": userId, "pcursor": pcursor, "page": "profile"] as [String: Any],
            "query": profileQuery
        ]
    }

    static func profilePage(_ root: JSON) -> ProfilePage {
        let messages = root["errors"].array.map { $0["message"].string }
        let verify = messages.contains(where: { $0.lowercased().contains("captcha") })
        let list = root["data"]["visionProfilePhotoList"]
        let feeds = list["feeds"].array
        let ok = messages.isEmpty && list.isObject && (list["result"].int == 1 || !feeds.isEmpty)
        let ids = feeds.map { $0["photo"]["id"].string }.filter { !$0.isEmpty }
        return ProfilePage(ok: ok, pcursor: list["pcursor"].string, feedCount: feeds.count, photoIDs: ids, needsVerify: verify)
    }

    /// One or more pages of visionProfilePhotoList (also accepts the same-shaped JSON aggregated by the hook script) → post entries, deduped by photo.id in order
    static func profilePosts(_ pages: [JSON]) -> ProfilePosts {
        var entries: [VideoEntry] = []
        var seen = Set<String>()
        var author = ""
        var hasMore = false
        for page in pages {
            let list = page["data"]["visionProfilePhotoList"]
            for feed in list["feeds"].array {
                let photo = feed["photo"]
                let id = photo["id"].string
                guard !id.isEmpty else { continue }
                if author.isEmpty { author = feed["author"]["name"].string }
                guard seen.insert(id).inserted else { continue }
                entries.append(profileEntry(photo, id: id))
            }
            if list.isObject {
                let cursor = list["pcursor"].string
                hasMore = !cursor.isEmpty && cursor != "no_more"
            }
        }
        let cleaned = author.replacingOccurrences(of: "\u{3164}", with: "").trimmed
        return ProfilePosts(entries: entries, author: cleaned, hasMore: hasMore)
    }

    static func profileEntry(_ photo: JSON, id: String) -> VideoEntry {
        let caption = photo["caption"].string.trimmed
        let title = caption.isEmpty ? "Post \(id)" : caption
        let ms = photo["duration"].double
        let duration: Double? = ms > 0 ? ms / 1000 : nil
        return VideoEntry(title: title, url: photoURL(id), duration: duration, cover: photo["coverUrl"].string)
    }

    /// Only the fields the list needs (field names match the same photo / author types in ParseHub's visionVideoDetail query)
    static let profileQuery = """
    query visionProfilePhotoList($pcursor: String, $userId: String, $page: String, $webPageArea: String) {
      visionProfilePhotoList(pcursor: $pcursor, userId: $userId, page: $page, webPageArea: $webPageArea) {
        result
        llsid
        webPageArea
        feeds {
          type
          author {
            id
            name
            following
            headerUrl
            __typename
          }
          photo {
            id
            duration
            caption
            likeCount
            realLikeCount
            coverUrl
            photoUrl
            timestamp
            expTag
            viewCount
            videoRatio
            __typename
          }
          __typename
        }
        hostName
        pcursor
        __typename
      }
    }
    """

    static let profileCardSelector = #".video-card, [class*="video-card"], .card-link"#

    /// Hook handler body (see ProfileCollectionJS.hookScript): only recognizes visionProfilePhotoList, same shape as the raw API response
    static let profileHandlerJS = #"""
    var d = root.data && root.data.visionProfilePhotoList;
    if (!d || !d.feeds || typeof d.feeds.length !== 'number') return false;
    for (var i = 0; i < d.feeds.length; i++) {
      var f = d.feeds[i];
      var p = f && f.photo;
      if (!p || !p.id) continue;
      var id = String(p.id);
      if (!S.nickname && f.author && f.author.name) S.nickname = String(f.author.name);
      if (S.seen[id]) continue;
      S.seen[id] = 1;
      S.list.push({ photo: { id: id, caption: p.caption || '', duration: p.duration || 0, coverUrl: p.coverUrl || '' },
                    author: { name: (f.author && f.author.name) || '' } });
    }
    S.hasMore = !!(d.pcursor && d.pcursor !== 'no_more');
    return true;
    """#

    static let profileExtractJS = #"""
    (function () {
      try {
        var S = window.__cloudnProfile || { list: [], pages: 0, hasMore: true, nickname: '' };
        return JSON.stringify({ data: { visionProfilePhotoList: { result: 1, feeds: S.list, pcursor: S.hasMore ? 'more' : 'no_more' } },
                                pages: S.pages, nickname: S.nickname, pageTitle: document.title || '' });
      } catch (e) { return JSON.stringify({ error: 'js: ' + e }); }
    })()
    """#
}
