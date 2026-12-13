// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Douyin / Kuaishou profile batches: shared scripts for hooking the post-list API in a hidden browser + auto-scrolling to page.
import Foundation

/// The profile post-list paging APIs (Douyin's aweme/post needs an a_bogus signature, Kuaishou's GraphQL often requires verification) are left to the page itself:
/// hook XHR / fetch before the document starts, pass responses from matching APIs to each platform's JS handler to accumulate into window.__cloudnProfile,
/// while periodically scrolling the page to the bottom to trigger the next page; readyScript lets it through on "no more / limit reached / timeout / no new page for a long time".
enum ProfileCollectionJS {
    /// Maximum number of posts collected
    static let maxItems = 300
    /// Overall time budget (milliseconds, from document start)
    static let budgetMs = 40_000
    /// Stop after this long with no new page once there's data (milliseconds)
    static let stallMs = 10_000
    /// Maximum wait when not a single page has arrived (milliseconds)
    static let firstPageMs = 25_000
    /// Timeout passed to WebPageExtractor (seconds); must be looser than budgetMs
    static let extractorTimeout: TimeInterval = 60

    /// - Parameters:
    ///   - urlMarker: only handle requests whose URL contains this string
    ///   - handler: JS function body with variables `S` (state) and `root` (parsed response JSON); pushes trimmed entries to S.list,
    ///     and maintains S.hasMore / S.nickname; returns true if this was a valid page of data
    ///   - cardSelector: CSS selector for post cards, used to scroll the last card into view (the scroll container isn't necessarily window)
    static func hookScript(urlMarker: String, handler: String, cardSelector: String) -> String {
        """
        (function () {
          try {
            if (window.__cloudnProfileHook) return;
            window.__cloudnProfileHook = true;
            var S = window.__cloudnProfile = { list: [], seen: {}, pages: 0, hasMore: true, nickname: '', start: Date.now(), last: Date.now(), flip: 0 };
            var accept = function (text) {
              var root = null;
              try { root = JSON.parse(text); } catch (e) { return; }
              if (!root) return;
              var ok = false;
              try { ok = (function (S, root) { \(handler) })(S, root); } catch (e) {}
              if (ok) { S.pages += 1; S.last = Date.now(); }
            };
            var keep = function (url, text) {
              if (url && String(url).indexOf(\(Self.jsString(urlMarker))) >= 0 && text) accept(text);
            };
            var rawOpen = XMLHttpRequest.prototype.open;
            var rawSend = XMLHttpRequest.prototype.send;
            XMLHttpRequest.prototype.open = function (method, url) {
              try { this.__cloudnProfileUrl = String(url || ''); } catch (e) {}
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
                  keep(xhr.__cloudnProfileUrl, text);
                });
              } catch (e) {}
              return rawSend.apply(this, arguments);
            };
            if (window.fetch) {
              var rawFetch = window.fetch;
              window.fetch = function (input) {
                var url = (typeof input === 'string') ? input : (input && input.url) || '';
                return rawFetch.apply(this, arguments).then(function (resp) {
                  try { if (String(url).indexOf(\(Self.jsString(urlMarker))) >= 0) resp.clone().text().then(function (t) { keep(url, t); }); } catch (e) {}
                  return resp;
                });
              };
            }
            var scrollBox = function (el, bottom) {
              if (!el) return;
              var max = el.scrollHeight - el.clientHeight;
              if (max <= 0) return;
              el.scrollTop = bottom ? max : Math.max(0, max - 600);
            };
            var tick = function () {
              try {
                if (!document.body) return;
                if (!S.hasMore || S.list.length >= \(maxItems)) return;
                S.flip += 1;
                var bottom = (S.flip % 3) !== 0;
                scrollBox(document.scrollingElement || document.documentElement, bottom);
                window.scrollTo(0, bottom ? document.body.scrollHeight : Math.max(0, document.body.scrollHeight - 1200));
                var cards = document.querySelectorAll(\(Self.jsString(cardSelector)));
                if (cards.length) {
                  var lastCard = cards[cards.length - 1];
                  try { lastCard.scrollIntoView({ block: 'end' }); } catch (e) {}
                  var p = lastCard.parentElement;
                  while (p && p !== document.body) { scrollBox(p, bottom); p = p.parentElement; }
                }
                window.dispatchEvent(new Event('scroll'));
              } catch (e) {}
            };
            setInterval(tick, 1200);
          } catch (e) {}
        })();
        """
    }

    static let readyScript = """
    (function () {
      var S = window.__cloudnProfile;
      if (!S) return false;
      var now = Date.now();
      if (S.pages > 0 && !S.hasMore) return true;
      if (S.list.length >= \(maxItems)) return true;
      if (now - S.start > \(budgetMs)) return true;
      if (S.pages > 0 && now - S.last > \(stallMs)) return true;
      if (S.pages === 0 && now - S.start > \(firstPageMs)) return true;
      return false;
    })()
    """

    /// Progress: number of posts collected (passed to CollectionProgress.report(scriptValue:); see WebPageExtractor's extract with progressScript)
    static let progressScript = """
    (function () {
      var S = window.__cloudnProfile;
      return S ? S.list.length : 0;
    })()
    """

    /// Note in the result when the user stopped early
    static func stoppedNotice(_ count: Int) -> String {
        "Stopped loading; listing the \(count) posts fetched"
    }

    /// JS string literal (single-quoted, escaping backslashes / quotes / newlines)
    static func jsString(_ s: String) -> String {
        var out = "'"
        for ch in s {
            switch ch {
            case "\\": out += "\\\\"
            case "'": out += "\\'"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            default: out.append(ch)
            }
        }
        return out + "'"
    }
}
