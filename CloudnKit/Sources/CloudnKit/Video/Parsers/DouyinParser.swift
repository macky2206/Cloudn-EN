// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on YunX's (AGPL-3.0) DouyinParser.
import Foundation

/// Douyin: plain HTTP gets the byted_acrawler JS challenge page; post data only appears after a real browser engine passes the challenge.
/// Main route: a hidden WKWebView opens www.douyin.com/{video|note}/{id}, hooking before document start the
/// aweme/detail response the page sends itself (the direct video link is there); image posts' images are taken from the DOM.
/// Fallback: window._ROUTER_DATA from the iesdouyin share page (Douyin occasionally lets it through).
struct DouyinParser: VideoParser {
    let platform = VideoPlatform.douyin
    let extractor: WebPageExtractor?

    func parse(_ link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        if link.kind == "user" { return try await parseUser(link, cookie: cookie) }
        let type = Rx(#"/(?:share/)?(note|slides)/"#).first(in: link.url) == nil ? "video" : "note"
        guard let extractor else { return try await parseSSR(link, type: type) }
        return try await Self.race(web: { await webRoute(link, type: type, cookie: cookie, extractor: extractor) },
                                   share: { try await parseSSR(link, type: type) })
    }

    private func webRoute(_ link: DetectedVideoLink, type: String, cookie: String, extractor: WebPageExtractor) async -> VideoParseResult? {
        guard let text = await extractor.extract(url: "https://www.douyin.com/\(type)/\(link.id)", userAgent: VideoHTTP.uaChrome, cookie: cookie,
                                                 documentStartScripts: [Self.detailHookJS], readyScript: Self.readyJS(type, id: link.id),
                                                 extractScript: Self.extractJS, timeout: 40),
              let payload = JSON(text: text), payload["error"].string.isEmpty else { return nil }
        return await build(link, payload)
    }

    /// Both routes run at once: the hidden browser has to pass the JS challenge, reliable but slow (waits up to 40 seconds); the share page needs one plain request and returns in about a second when Douyin lets it through.
    /// Whichever gets a result with media first wins, and the other is cancelled. When neither gets media, same as before: use the share page's result after the browser fails, or report the share page's error
    static func race(web: @escaping @Sendable () async -> VideoParseResult?,
                     share: @escaping @Sendable () async throws -> VideoParseResult) async throws -> VideoParseResult {
        enum Route: Sendable {
            case web(VideoParseResult?)
            case share(Result<VideoParseResult, Error>)
        }
        let start = Date()
        return try await withThrowingTaskGroup(of: Route.self) { group in
            group.addTask { .web(await web()) }
            group.addTask {
                do { return .share(.success(try await share())) } catch { return .share(.failure(error)) }
            }
            var shareOutcome: Result<VideoParseResult, Error>?
            var webFailed = false
            while let route = try await group.next() {
                switch route {
                case .web(let result?):
                    group.cancelAll()
                    Log.info("Douyin: hidden browser got the result first in \(String(format: "%.1f", Date().timeIntervalSince(start))) s")
                    return result
                case .web(nil):
                    webFailed = true
                case .share(let outcome):
                    if case .success(let result) = outcome, !result.medias.isEmpty {
                        group.cancelAll()
                        Log.info("Douyin: share page got the result first in \(String(format: "%.1f", Date().timeIntervalSince(start))) s")
                        return result
                    }
                    shareOutcome = outcome
                }
                if webFailed, let shareOutcome { return try shareOutcome.get() }
            }
            throw VideoParseError(.unknown, "Douyin parse failed")
        }
    }

    private var mediaHeaders: [String: String] {
        ["User-Agent": VideoHTTP.uaIPhone, "Referer": "https://www.douyin.com/"]
    }

    private func build(_ link: DetectedVideoLink, _ p: JSON) async -> VideoParseResult? {
        var images = p["images"].array.map { $0.string }.filter { !$0.isEmpty }
        // One-to-one with images: the video part of a live photo; empty string if none
        var lives = p["lives"].array.map { $0.string }
        if images.isEmpty {
            images = p["domImages"].array.map { $0.string }.filter { !$0.isEmpty }
            lives = []
        }
        let video = p["video"].string
        guard !images.isEmpty || !video.isEmpty else { return nil }
        let title = p["title"].string
        let base = FileNames.base(title, fallback: "douyin_\(link.id)")
        let medias: [VideoMedia]
        if !images.isEmpty {
            var list: [VideoMedia] = []
            for (i, url) in images.enumerated() {
                list.append(VideoMedia(url: url, kind: .image, fileName: "\(base)_\(i + 1)\(Self.imageExtension(url))", headers: mediaHeaders))
                if i < lives.count, let live = Self.liveMedia(lives[i], stem: "\(base)_\(i + 1)", headers: mediaHeaders) { list.append(live) }
            }
            medias = list
        } else {
            medias = await videoMedias(base: base, bitRates: p["bitRates"].array, fallback: video, uri: p["uri"].string,
                                       needCookie: p["needCookie"].bool)
        }
        let cover = p["cover"].string
        return VideoParseResult(platform: platform, title: title, author: p["author"].string,
                                cover: cover.isEmpty ? (images.first ?? "") : cover, timestamp: p["createTime"].int64,
                                url: link.url, medias: medias, authorID: p["authorID"].string, fileBase: base)
    }

    private func parseSSR(_ link: DetectedVideoLink, type: String) async throws -> VideoParseResult {
        let html = try await VideoHTTP.getText("https://www.iesdouyin.com/share/\(type)/\(link.id)/",
                                               headers: ["User-Agent": VideoHTTP.uaIPhone, "Referer": "https://www.iesdouyin.com/"],
                                               what: "Douyin share page")
        guard let routerText = VideoHTTP.extractInlineJSON(html, key: "window._ROUTER_DATA"), let router = JSON(text: routerText) else {
            throw VideoParseError(.blocked, "Douyin blocked this request (web verification required); try again later")
        }
        let loader = router["loaderData"]
        let page = loader["video_(id)/page"].isObject ? loader["video_(id)/page"] : loader["note_(id)/page"]
        let item = page.object("videoInfoRes", "video_info_res").arrayValue("item_list", "itemList").first ?? JSON(nil)
        guard item.isObject else { throw VideoParseError(.notFound, "Douyin returned no data for this post (it may be deleted or blocked by risk control)") }
        let title = item["desc"].string
        let base = FileNames.base(title, fallback: "douyin_\(link.id)")
        var medias: [VideoMedia] = []
        var cover = ""
        let images = item["images"].array
        if !images.isEmpty {
            for (i, img) in images.enumerated() {
                guard let url = img.arrayValue("url_list", "urlList").map({ $0.string }).first(where: { !$0.isEmpty }) else { continue }
                if cover.isEmpty { cover = url }
                medias.append(VideoMedia(url: url, kind: .image, fileName: "\(base)_\(i + 1).jpg", headers: mediaHeaders, quality: "Original"))
                let live = Self.liveVideoURL(in: img)
                if let media = Self.liveMedia(live, stem: "\(base)_\(i + 1)", headers: mediaHeaders) { medias.append(media) }
            }
        } else {
            let play = item["video"].object("play_addr", "playAddr")
            // playwm → play: the key step to remove the watermark
            let url = play.arrayValue("url_list", "urlList").map({ $0.string }).first(where: { !$0.isEmpty }) ?? ""
            let uri = [play["uri"].string, item["video"]["vid"].string, item["video"]["download_addr"]["uri"].string].first { !$0.isEmpty } ?? ""
            medias += await videoMedias(base: base, bitRates: item["video"].arrayValue("bit_rate", "bitRate"),
                                        fallback: url.replacingOccurrences(of: "playwm", with: "play"), uri: uri,
                                        needCookie: item["video"]["is_need_set_cookie"].bool)
            cover = item["video"]["cover"]["url_list"][0].string
        }
        let author = item["author"]
        return VideoParseResult(platform: platform, title: title, author: author["nickname"].string,
                                avatar: author.object("avatar_thumb", "avatar_medium")["url_list"][0].string,
                                cover: cover, timestamp: item["create_time"].int64, url: link.url, medias: medias,
                                authorID: [author["unique_id"].string, author["short_id"].string].first { !$0.isEmpty } ?? "",
                                fileBase: base)
    }

    /// Video URL in a live photo: field names vary across versions, so find the first video URL in this image's data
    static func liveVideoURL(in node: JSON, depth: Int = 0) -> String {
        guard depth <= 6 else { return "" }
        if let text = node.raw as? String { return isVideoURL(text) ? text : "" }
        if let dict = node.raw as? [String: Any] {
            let keys = dict.keys.sorted { ($0 == "video" ? 0 : 1, $0) < ($1 == "video" ? 0 : 1, $1) }
            for key in keys {
                let found = liveVideoURL(in: node[key], depth: depth + 1)
                if !found.isEmpty { return found }
            }
        } else if node.raw is [Any] {
            for item in node.array {
                let found = liveVideoURL(in: item, depth: depth + 1)
                if !found.isEmpty { return found }
            }
        }
        return ""
    }

    static func isVideoURL(_ url: String) -> Bool {
        guard url.hasPrefix("http") else { return false }
        let path = url.substringBefore("?").lowercased()
        if [".jpg", ".jpeg", ".png", ".webp", ".heic", ".image"].contains(where: { path.hasSuffix($0) }) || path.contains("~tplv") { return false }
        return ["douyinvod", "aweme/v1/play", "video_id=", "mime_type=video", ".mp4"].contains { url.contains($0) }
    }

    /// The video part of a live photo: same name as the image plus a _live suffix, which the app uses to pair them into one Live Photo in Photos
    static func liveMedia(_ url: String, stem: String, headers: [String: String]) -> VideoMedia? {
        guard !url.isEmpty else { return nil }
        return VideoMedia(url: url.replacingOccurrences(of: "/playwm/", with: "/play/").replacingOccurrences(of: "playwm", with: "play"),
                          kind: .video, fileName: "\(stem)_live.mp4", headers: headers, quality: "Live")
    }

    struct Quality: Equatable {
        let url: String
        let shortSide: Int
        let bitrate: Int
        let size: Int64
        let hevc: Bool

        var label: String { (shortSide > 0 ? "\(shortSide)P" : "Default") + (hevc ? " · HEVC" : "") }
    }

    /// bit_rate list in the post data → qualities (highest first). Only one per resolution: H.264 preferred (best compatibility), then the higher bitrate for the same codec
    static func qualities(_ bitRates: [JSON]) -> [Quality] {
        var best: [Int: Quality] = [:]
        for item in bitRates {
            let play = item.object("play_addr", "playAddr")
            // An image post's video is actually background music (mp3 / douyinstatic), not a quality
            guard let url = play.arrayValue("url_list", "urlList").map({ $0.string }).first(where: { !$0.isEmpty }),
                  !url.contains("douyinstatic"), !url.substringBefore("?").hasSuffix(".mp3") else { continue }
            let side = min(play["width"].int, play["height"].int)
            let hevc = item["is_bytevc1"].int == 1 || item["is_h265"].int == 1
            let q = Quality(url: url.replacingOccurrences(of: "playwm", with: "play"), shortSide: side,
                            bitrate: item.has("bit_rate") ? item["bit_rate"].int : item["bitRate"].int,
                            size: play.has("data_size") ? play["data_size"].int64 : play["dataSize"].int64, hevc: hevc)
            if let current = best[side] {
                let better = (!q.hevc && current.hevc) || (q.hevc == current.hevc && q.bitrate > current.bitrate)
                if !better { continue }
            }
            best[side] = q
        }
        return best.keys.sorted(by: >).compactMap { best[$0] }
    }

    /// Video qualities: list them all when there's a bit_rate list (highest selected by default);
    /// also probe the "Original" (the uploader's original file, see probeOriginal); if larger than the list's highest, it goes first and is selected by default.
    /// With an empty list, probe the playback API resolution by resolution and take the largest file (based on ParseHub)
    private func videoMedias(base: String, bitRates: [JSON], fallback: String, uri: String, needCookie: Bool = false) async -> [VideoMedia] {
        async let probedOriginal = Self.probeOriginal(uri: uri, needCookie: needCookie)
        var list = Self.qualities(bitRates)
        if list.isEmpty, !uri.isEmpty, let probed = await Self.probeBest(uri: uri) {
            list = [Quality(url: probed.url, shortSide: 0, bitrate: 0, size: probed.size, hevc: false)]
        }
        if list.isEmpty, !fallback.isEmpty {
            list = [Quality(url: fallback, shortSide: 0, bitrate: 0, size: -1, hevc: false)]
        }
        var labels = list.map(\.label)
        if list.count == 1 && list[0].shortSide == 0 { labels = [list[0].size > 0 ? "Highest quality" : ""] }
        if let original = await probedOriginal, Self.shouldPromote(original: original.size, top: list.first?.size ?? -1) {
            list.insert(Quality(url: original.url, shortSide: 0, bitrate: 0, size: original.size, hevc: original.hevc), at: 0)
            labels.insert("Original" + (original.hevc ? " · HEVC" : ""), at: 0)
        }
        let group = list.count > 1 ? "video" : ""
        return list.enumerated().map { i, q in
            let suffix = q.shortSide > 0 ? "\(q.shortSide)P" : "v\(i + 1)"
            return VideoMedia(url: q.url, kind: .video, fileName: i == 0 ? "\(base).mp4" : "\(base)_\(suffix).mp4",
                              size: q.size > 0 ? q.size : -1, headers: mediaHeaders, quality: labels[i], variantGroup: group)
        }
    }

    /// The original is moved first only when larger than the list's highest (or that one's size is unknown): some posts' "super resolution" quality is larger than the original file (based on jiji262/douyin-downloader)
    static func shouldPromote(original: Int64, top: Int64) -> Bool {
        original > 1024 && (top <= 0 || original > top)
    }

    /// Original: the playback API with ratio=default redirects to the uploader's original file (possibly 4K / 60fps HEVC), which isn't in the bit_rate list
    /// (based on zyipeng/video-downloader, jiji262/douyin-downloader, MIT). HEAD follows redirects, only video types count,
    /// taking the redirected CDN URL and size; no login needed
    static func probeOriginal(uri: String, needCookie: Bool) async -> (url: String, size: Int64, hevc: Bool)? {
        guard !uri.isEmpty else { return nil }
        var url = "https://aweme.snssdk.com/aweme/v1/play/?video_id=\(uri.formEncoded)&ratio=default&line=0&is_play_url=1"
            + "&watermark=0&source=PackSourceEnum_PUBLISH"
        if needCookie { url += "&ss_is_p_v_ss=1" }
        guard let r = try? await HTTPClient.shared.send(HTTPRequest(url: url, method: "HEAD", headers: [
            ("User-Agent", VideoHTTP.uaIPhone), ("Referer", "https://www.douyin.com/")
        ], timeout: 10)), r.isSuccess, (r.header("Content-Type") ?? "").lowercased().hasPrefix("video/") else { return nil }
        let size = Int64(r.header("Content-Length") ?? "") ?? 0
        guard size > 1024 else { return nil }
        let final = r.url.isEmpty ? url : r.url
        let lower = final.lowercased()
        return (final, size, lower.contains("bytevc1") || lower.contains("hevc") || lower.contains("h265"))
    }

    /// HEAD-probe the watermark-free playback API for all qualities at once, taking the largest Content-Length (ties take the higher quality, same result as the old one-by-one probing)
    static func probeBest(uri: String) async -> (url: String, size: Int64)? {
        let ratios = ["1080p", "720p", "540p"]
        let probed = await withTaskGroup(of: (index: Int, url: String, size: Int64).self) { group in
            for (i, ratio) in ratios.enumerated() {
                group.addTask {
                    let url = "https://aweme.snssdk.com/aweme/v1/play/?video_id=\(uri.formEncoded)&ratio=\(ratio)&line=0"
                    guard let r = try? await HTTPClient.shared.send(HTTPRequest(url: url, method: "HEAD", headers: [
                        ("User-Agent", VideoHTTP.uaChrome), ("Referer", "https://www.douyin.com/")
                    ], timeout: 10)), r.isSuccess else { return (i, url, 0) }
                    return (i, url, Int64(r.header("Content-Length") ?? "") ?? 0)
                }
            }
            var out: [(index: Int, url: String, size: Int64)] = []
            for await item in group { out.append(item) }
            return out.sorted { $0.index < $1.index }
        }
        var best: (url: String, size: Int64)?
        for item in probed where item.size > (best?.size ?? 0) { best = (item.url, item.size) }
        return best
    }

    static func imageExtension(_ url: String) -> String {
        if url.contains(".webp") { return ".webp" }
        if url.contains(".png") { return ".png" }
        return ".jpg"
    }

    /// Injected before document start: store the raw aweme/detail response the page sends itself in window.__cloudnAwemeDetail
    static let detailHookJS = #"""
    (function () {
      try {
        if (window.__cloudnHook) return;
        window.__cloudnHook = true;
        var keep = function (url, text) {
          if (url && url.indexOf('aweme/v1/web/aweme/detail') >= 0 && text) window.__cloudnAwemeDetail = text;
        };
        var rawOpen = XMLHttpRequest.prototype.open;
        var rawSend = XMLHttpRequest.prototype.send;
        XMLHttpRequest.prototype.open = function (method, url) {
          try { this.__cloudnUrl = String(url || ''); } catch (e) {}
          return rawOpen.apply(this, arguments);
        };
        XMLHttpRequest.prototype.send = function () {
          var xhr = this;
          try {
            xhr.addEventListener('load', function () {
              if (xhr.status !== 200) return;
              var text = '';
              try { text = xhr.responseText || ''; } catch (e) {}
              if (!text) { try { var r = xhr.response; if (r) text = (typeof r === 'string') ? r : JSON.stringify(r); } catch (e) {} }
              keep(xhr.__cloudnUrl, text);
            });
          } catch (e) {}
          return rawSend.apply(this, arguments);
        };
        if (window.fetch) {
          var rawFetch = window.fetch;
          window.fetch = function (input) {
            var url = (typeof input === 'string') ? input : (input && input.url) || '';
            return rawFetch.apply(this, arguments).then(function (resp) {
              try { if (url.indexOf('aweme/v1/web/aweme/detail') >= 0) resp.clone().text().then(function (t) { keep(url, t); }); } catch (e) {}
              return resp;
            });
          };
        }
      } catch (e) {}
    })();
    """#

    /// Video: wait until the post API response is hooked. Image post: done once the post API response arrives (live photo videos are only there);
    /// if the page doesn't request it itself, the page sends one 1.5 seconds after images appear (the page's security script adds the signature parameters),
    /// and if it still doesn't arrive, use only the page's images 8 seconds after they appear
    static func readyJS(_ type: String, id: String) -> String {
        if type == "video" {
            return "(function(){var r=window.__cloudnAwemeDetail;return (typeof r==='string'&&r.length>0);})()"
        }
        let safeID = id.filter { $0.isNumber }
        return #"""
        (function () {
          if (window.__cloudnAwemeDetail) return true;
          var now = Date.now();
          var has = false;
          var imgs = document.querySelectorAll('img');
          for (var i = 0; i < imgs.length; i++) {
            var s = imgs[i].src || '';
            if (s.indexOf('douyinpic.com') >= 0 && s.indexOf('WEBPC_RELATED') < 0 &&
                (s.indexOf('tplv-dy-aweme-images') >= 0 || s.indexOf('PackSourceEnum_AWEME_DETAIL') >= 0)) { has = true; break; }
          }
          if (!has) return false;
          if (!window.__cloudnImgAt) window.__cloudnImgAt = now;
          if (!window.__cloudnAsked && now - window.__cloudnImgAt > 1500) {
            window.__cloudnAsked = true;
            try {
              var x = new XMLHttpRequest();
              x.open('GET', '/aweme/v1/web/aweme/detail/?device_platform=webapp&aid=6383&channel=channel_pc_web&aweme_id=\#(safeID)');
              x.withCredentials = true;
              x.send();
            } catch (e) {}
          }
          return now - window.__cloudnImgAt > 8000;
        })()
        """#
    }

    /// Returns a JSON string (WKWebView returns objects as dictionaries; stringify for parsing on both sides)
    static let extractJS = #"""
    (function () {
      try {
        var raw = window.__cloudnAwemeDetail || '';
        var d = null;
        if (raw) { try { var root = JSON.parse(raw); d = root.aweme_detail || (root.data && root.data.aweme_detail) || null; } catch (e) {} }
        // When the API wasn't hooked, try the page's embedded RENDER_DATA (URL-encoded JSON) for a post object with images
        function findAweme(n, depth) {
          if (!n || typeof n !== 'object' || depth > 8) return null;
          if (!Array.isArray(n) && Array.isArray(n.images) && n.images.length && (n.awemeId || n.aweme_id || n.desc !== undefined)) return n;
          var list = Array.isArray(n) ? n : Object.keys(n).map(function (k) { return n[k]; });
          for (var i = 0; i < list.length; i++) { var r = findAweme(list[i], depth + 1); if (r) return r; }
          return null;
        }
        if (!d) {
          try {
            var rd = document.getElementById('RENDER_DATA');
            if (rd && rd.textContent) d = findAweme(JSON.parse(decodeURIComponent(rd.textContent)), 0);
          } catch (e) {}
        }
        function firstUrl(n) { if (!n) return ''; var l = n.url_list || n.urlList; return (l && l.length) ? String(l[0] || '') : ''; }
        // Live photo video: field names vary across versions (video.play_addr / playAddr / bit_rate…), find the first video URL in this image's data
        function isVideoUrl(u) { return /^https?:/.test(u) && /douyinvod|aweme\/v1\/play|video_id=|mime_type=video|\.mp4/.test(u) && !/\.(jpe?g|png|webp|heic|image)/.test(u.split('?')[0]); }
        function liveVideo(n, depth) {
          depth = depth || 0;
          if (n === null || n === undefined || depth > 6) return '';
          if (typeof n === 'string') return isVideoUrl(n) ? n : '';
          if (typeof n !== 'object') return '';
          var keys = Array.isArray(n) ? null : Object.keys(n);
          if (keys) { keys.sort(function (a, b) { return (b === 'video' ? 1 : 0) - (a === 'video' ? 1 : 0); }); }
          var list = keys ? keys.map(function (k) { return n[k]; }) : n;
          for (var i = 0; i < list.length; i++) { var r = liveVideo(list[i], depth + 1); if (r) return r; }
          return '';
        }
        var v = (d && d.video) || null, video = '';
        if (v) {
          video = firstUrl(v.play_addr) || firstUrl(v.playAddr) || firstUrl(v.play_addr_h264);
          if (!video && v.bit_rate) { for (var i = 0; i < v.bit_rate.length; i++) { var c = firstUrl(v.bit_rate[i].play_addr); if (c) { video = c; break; } } }
          video = video.replace('/playwm/', '/play/');
        }
        var images = [], lives = [];
        var src = (d && (d.images || (d.image_post_info && d.image_post_info.images))) || null;
        if (src) { for (var j = 0; j < src.length; j++) { var it = src[j]; var u = firstUrl(it) || firstUrl(it.display_image) || firstUrl(it.owner_watermark_image); if (u) {
          images.push(u);
          lives.push(liveVideo(it).replace('/playwm/', '/play/'));
        } } }
        var domImages = [];
        var all = document.querySelectorAll('img');
        for (var k = 0; k < all.length; k++) {
          var s = all[k].src || '';
          if (s.indexOf('douyinpic') < 0 || s.indexOf('WEBPC_RELATED') >= 0) continue;
          if ((s.indexOf('tplv-dy-aweme-images') >= 0 || s.indexOf('PackSourceEnum_AWEME_DETAIL') >= 0) && domImages.indexOf(s) < 0) domImages.push(s);
        }
        var title = (d && d.desc) || '';
        if (!title) { var t = document.title || ''; var p = t.lastIndexOf(' - 抖音'); title = p > 0 ? t.substring(0, p) : t; }
        return JSON.stringify({
          title: title, author: (d && d.author && (d.author.nickname || d.author.unique_id)) || '',
          authorID: (d && d.author && (d.author.unique_id || d.author.short_id || d.author.uniqueId || d.author.shortId)) || '',
          createTime: (d && (d.create_time || d.createTime)) || 0,
          video: video, images: images, lives: lives, domImages: domImages,
          cover: (v && (firstUrl(v.cover) || firstUrl(v.origin_cover))) || '',
          bitRates: (v && (v.bit_rate || v.bitRate)) || [],
          uri: (v && ((v.play_addr && v.play_addr.uri) || v.vid || (v.download_addr && v.download_addr.uri))) || '',
          needCookie: !!(v && v.is_need_set_cookie)
        });
      } catch (e) { return JSON.stringify({ error: 'js: ' + e }); }
    })()
    """#
}
