// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import UIKit
import WebKit

/// Hidden WKWebView: actually run the page (passing JS challenges, triggering the page's own data requests), then bring the result back.
/// It must be attached to a window: outside the view hierarchy requestAnimationFrame doesn't fire and page init scripts may hang.
struct HeadlessWebExtractor: WebPageExtractor {
    func extract(url: String, userAgent: String, cookie: String, documentStartScripts: [String],
                 readyScript: String, extractScript: String, timeout: TimeInterval) async -> String? {
        await Self.perform(url: url, userAgent: userAgent, cookie: cookie, scripts: documentStartScripts,
                           readyScript: readyScript, progressScript: nil, extractScript: extractScript, timeout: timeout)
    }

    /// Batch paging: report progress while polling; when the user asks to stop early, return what's been collected right away
    func extract(url: String, userAgent: String, cookie: String, documentStartScripts: [String],
                 readyScript: String, progressScript: String, extractScript: String, timeout: TimeInterval) async -> String? {
        await Self.perform(url: url, userAgent: userAgent, cookie: cookie, scripts: documentStartScripts,
                           readyScript: readyScript, progressScript: progressScript, extractScript: extractScript, timeout: timeout)
    }

    @MainActor
    private static func perform(url: String, userAgent: String, cookie: String, scripts: [String], readyScript: String,
                                progressScript: String?, extractScript: String, timeout: TimeInterval) async -> String? {
        guard let session = HeadlessSession(url: url, userAgent: userAgent, scripts: scripts) else { return nil }
        defer { session.teardown() }
        await session.start(cookie: cookie)
        return await session.run(readyScript: readyScript, progressScript: progressScript, extractScript: extractScript, timeout: timeout)
    }
}

extension HeadlessWebExtractor {
    /// Links that need the hidden browser to resolve: Douyin posts and profiles, Facebook, Xiaoheihe, Kuaishou profiles
    static func needsWebPage(_ link: DetectedVideoLink) -> Bool {
        switch link.platform {
        case .douyin, .facebook, .xiaoheihe: return true
        case .kuaishou: return link.kind == "profile"
        default: return false
        }
    }

    /// Pre-warm: the first WKWebView has to launch the web processes (about 0.5–1 seconds). When the input box recognizes a link needing the hidden browser,
    /// open a blank page first to launch the processes, so tapping "Resolve" doesn't wait again; released after 30 seconds
    @MainActor static func prewarm() {
        guard warmer == nil else { return }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.loadHTMLString("<html></html>", baseURL: nil)
        warmer = webView
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            warmer = nil
        }
    }

    @MainActor private static var warmer: WKWebView?
}

@MainActor
final class HeadlessSession: NSObject, WKNavigationDelegate {
    private let webView: WKWebView
    private let target: URL
    /// The page already failed to load (couldn't open / web process crashed): stop waiting for the timeout so the parser can switch approaches sooner
    private var failed = false
    /// The main frame has committed at least one navigation (the page has content)
    private var committed = false
    private var tornDown = false

    init?(url: String, userAgent: String, scripts: [String]) {
        guard let target = URL(string: url),
              let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .flatMap({ $0.windows }).first(where: { $0.isKeyWindow }) ?? UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene }).first?.windows.first else { return nil }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.websiteDataStore.useAppProxy()
        config.mediaTypesRequiringUserActionForPlayback = .all
        let controller = WKUserContentController()
        // navigator.platform matching the desktop UA, so the page doesn't flag a UA/platform mismatch as a crawler
        if userAgent.contains("Windows") {
            controller.addUserScript(WKUserScript(
                source: "try{Object.defineProperty(navigator,'platform',{get:function(){return 'Win32';}});}catch(e){}",
                injectionTime: .atDocumentStart, forMainFrameOnly: false))
        }
        for script in scripts {
            controller.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        }
        config.userContentController = controller
        self.target = target
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
        webView.customUserAgent = userAgent
        webView.alpha = 0.01
        webView.isUserInteractionEnabled = false
        super.init()
        let holder = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        holder.clipsToBounds = true
        holder.isUserInteractionEnabled = false
        holder.addSubview(webView)
        window.addSubview(holder)
        webView.navigationDelegate = self
    }

    /// Write login cookies into this temporary data store first (valid only for this session), then start loading the page
    func start(cookie: String) async {
        if let host = target.host {
            let store = webView.configuration.websiteDataStore.httpCookieStore
            for cookie in Self.cookies(cookie, host: host) {
                await store.setCookie(cookie)
            }
        }
        webView.load(URLRequest(url: target))
    }

    /// `a=1; b=2` → cookies on the site's root domain (`.facebook.com`), so subdomain pages carry them too
    static func cookies(_ header: String, host: String) -> [HTTPCookie] {
        let labels = host.split(separator: ".")
        let domain = "." + (labels.count > 2 ? labels.suffix(2).joined(separator: ".") : host)
        return header.split(separator: ";").compactMap { pair in
            let parts = pair.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { return nil }
            let name = parts[0].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return nil }
            return HTTPCookie(properties: [
                .name: name, .value: parts[1].trimmingCharacters(in: .whitespaces),
                .domain: domain, .path: "/", .secure: "TRUE",
            ])
        }
    }

    func run(readyScript: String, progressScript: String? = nil, extractScript: String, timeout: TimeInterval) async -> String? {
        defer { teardown() }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 400_000_000)
            if Task.isCancelled { return nil }
            if failed {
                // The page may have brought the data back before failing: take one last look, and finish immediately if nothing
                guard committed, let ready = await evaluate(readyScript) as? Bool, ready else { return nil }
                return await evaluate(extractScript) as? String
            }
            if let ready = await evaluate(readyScript) as? Bool, ready {
                return await evaluate(extractScript) as? String
            }
            if let progressScript {
                CollectionProgress.report(scriptValue: await evaluate(progressScript))
                // The user tapped "Stop": don't wait for loading to finish; return what's been collected
                if CollectionProgress.isStopRequested { return await evaluate(extractScript) as? String }
            }
        }
        return nil
    }

    // MARK: Navigation failures

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        committed = true
    }

    /// Failed before committing: the page never opened (offline, blocked, certificate error). Navigation failures after a page exists (e.g. the page trying to open an app's custom scheme) don't count
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard Self.isFatal(error) else { return }
        if !committed {
            Log.info("Hidden browser: page failed to open \(error.localizedDescription)")
            failed = true
        }
    }

    /// Main frame failed mid-load
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard Self.isFatal(error) else { return }
        Log.info("Hidden browser: page failed to load \(error.localizedDescription)")
        failed = true
    }

    /// Web process crashed (out of memory, etc.): the page is gone, and waiting won't help
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Log.info("Hidden browser: web process terminated")
        committed = false
        failed = true
    }

    /// Being superseded by a new navigation (-999), handed to a download / external app (WebKit 102), and unsupported schemes aren't real failures
    private static func isFatal(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && (ns.code == NSURLErrorCancelled || ns.code == NSURLErrorUnsupportedURL) { return false }
        if ns.domain == "WebKitErrorDomain" && (ns.code == 102 || ns.code == 101 || ns.code == 204) { return false }
        return true
    }

    /// Callback-based evaluateJavaScript (the async version throws when the result is undefined), with a 3-second timeout
    private func evaluate(_ script: String) async -> Any? {
        await withCheckedContinuation { (cont: CheckedContinuation<Any?, Never>) in
            var finished = false
            let finish: (Any?) -> Void = { value in
                guard !finished else { return }
                finished = true
                cont.resume(returning: value)
            }
            webView.evaluateJavaScript(script) { value, _ in finish(value) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { finish(nil) }
        }
    }

    func teardown() {
        guard !tornDown else { return }
        tornDown = true
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.superview?.removeFromSuperview()
    }
}
