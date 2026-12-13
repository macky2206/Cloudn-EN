// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import SwiftUI
import UIKit
import WebKit

/// Web login: a separate non-persistent WKWebView session; after login, read the cookies under the platform's domains, validate and save to the keychain
struct WebLoginView: View {
    let kind: AccountKind
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var store = WebLoginStore()
    @State private var verifying = false
    @State private var hint: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ProgressLine(value: store.progress)
                    .opacity(store.progress < 1 ? 1 : 0)
                    .animation(.easeOut(duration: 0.3), value: store.progress < 1)
                LoginWebView(kind: kind, store: store)
                    .overlay {
                        if store.loadError == nil && !store.committed {
                            VStack(spacing: 10) {
                                Spinner()
                                Text("Opening \(kind.loginURL.host ?? "the login page")…").font(.footnote).foregroundStyle(Color.ink3)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color.surface)
                            .allowsHitTesting(false)
                        }
                        if store.blank && store.loadError == nil {
                            VStack(spacing: 12) {
                                IconView(.warning, size: 28).foregroundStyle(Color.clayInk)
                                Text("The Login Page Shows Nothing").font(.headline).foregroundStyle(Color.ink)
                                Text(store.blankHint).font(.footnote).foregroundStyle(Color.ink2).multilineTextAlignment(.center)
                                Button("Retry") { store.reload(kind.loginURL) }
                                    .buttonStyle(PillButtonStyle(kind: .primary, height: 42))
                                if !store.desktop && store.lastStatus != 429 && store.lastStatus != 403 {
                                    Button("Use Desktop Page") { store.switchToDesktop(kind.loginURL) }
                                        .buttonStyle(PillButtonStyle(kind: .secondary, height: 42))
                                }
                                Button("Copy Diagnostic Info") {
                                    Task {
                                        let info = await store.diagnostics()
                                        Clipboard.copy(info)
                                        app.show("Diagnostic info copied; you can paste it to the developer")
                                    }
                                }
                                .font(.footnote.weight(.medium))
                            }
                            .padding(24)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color.surface)
                        }
                        if let error = store.loadError {
                            VStack(spacing: 12) {
                                IconView(.warning, size: 28).foregroundStyle(Color.clayInk)
                                Text("Failed to Open the Login Page").font(.headline).foregroundStyle(Color.ink)
                                Text(error).font(.footnote).foregroundStyle(Color.ink2).multilineTextAlignment(.center)
                                Button("Retry") { store.reload(kind.loginURL) }
                                    .buttonStyle(PillButtonStyle(kind: .primary, height: 42))
                            }
                            .padding(24)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color.surface)
                        }
                    }
                if let hint {
                    VStack(spacing: 0) {
                        Rectangle().fill(Color.hairline).frame(height: 1)
                        Text(hint)
                            .font(.footnote)
                            .foregroundStyle(Color.ink2)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .frame(maxWidth: .infinity)
                    }
                    .background(Color.surface)
                }
            }
            .navigationTitle("Sign In to \(kind.displayName)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if verifying { Spinner() } else {
                        Button("Done") { Task { await finish(manual: true) } }
                    }
                }
            }
        }
        .task(id: store.attempt) {
            // When connections are silently dropped the page neither errors nor shows: treat it as a timeout if no page arrives in 20 seconds
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            if !store.committed && store.loadError == nil { store.timedOut(kind.loginURL) }
        }
        .task {
            hint = switch kind {
            case .quark: "You can sign in with a phone verification code; if only a QR code shows, switch the sign-in method on the page"
            case .xunlei, .pan123: "Detected automatically after signing in; if not, tap \"Done\""
            case .aliyun: "Switch to SMS code or password sign-in (the QR code needs another device to scan); detected automatically after signing in"
            case .douyin: "Tap \"登录\" (Log in) at the top right and sign in with a phone verification code; detected automatically after signing in"
            case .pixiv: "Sign in with your pixiv account and password; Google / Apple sign-in doesn't work in an embedded web page"
            case .tiktok: "Choose \"Use phone / email / username\"; Google / Apple sign-in doesn't work in an embedded web page"
            case .twitter, .instagram, .threads, .reddit, .facebook: "Sign in with your account and password; Google / Apple sign-in doesn't work in an embedded web page"
            default: nil
            }
            // Poll login state: validate and save automatically once key credentials appear; don't re-request for credentials that already failed validation
            var tried = ""
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if verifying { continue }
                let credential = await store.credential(for: kind)
                guard kind.looksLoggedIn(credential), credential != tried else { continue }
                tried = credential
                if await finish(manual: false) { return }
            }
        }
    }

    @discardableResult
    private func finish(manual: Bool) async -> Bool {
        verifying = true
        defer { verifying = false }
        let credential = await store.credential(for: kind)
        guard kind.looksLoggedIn(credential) else {
            if manual {
                let msg = "No login detected yet; finish signing in on the page first"
                hint = msg
                app.show(msg, error: true)
            }
            return false
        }
        if let name = await app.accounts.login(kind, cookie: credential, webLogin: true) {
            app.show("Signed in: \(name)")
            dismiss()
            return true
        }
        if manual {
            let msg = "Login validation failed; make sure you finished signing in on the page, then tap \"Done\""
            hint = msg
            app.show(msg, error: true)
        }
        return false
    }
}

@MainActor
@Observable
final class WebLoginStore {
    var progress: Double = 0
    /// Explanation of a page load failure (a failed embedded web page is just blank, so we have to show it ourselves)
    var loadError: String?
    /// A page has been received (rendering started); before that "Opening" is shown
    var committed = false
    /// Incremented on each retry, to restart the timer
    var attempt = 0
    /// The page opened but is blank (scripts / resources didn't load)
    var blank = false
    var blankHint = ""
    /// Switched to the desktop page (desktop UA)
    var desktop = false
    /// HTTP status code and site of the latest main page (used to explain blank pages)
    @ObservationIgnored var lastStatus = 0
    @ObservationIgnored var lastHost = ""
    /// Overseas platforms: suggest a VPN / proxy when unreachable; Chinese sites only suggest checking the network
    @ObservationIgnored var overseas = false
    @ObservationIgnored var blankCheck: Task<Void, Never>?
    @ObservationIgnored let dataStore: WKWebsiteDataStore = {
        let store = WKWebsiteDataStore.nonPersistent()
        store.useAppProxy()
        return store
    }()
    @ObservationIgnored weak var webView: WKWebView?

    /// Switch to the desktop page when blank: some sites' mobile scripts can't run in an embedded web page
    func switchToDesktop(_ url: URL) {
        desktop = true
        webView?.customUserAgent = VideoHTTP.uaChrome
        Log.info("Web login: switched to the desktop page")
        reload(url)
    }

    /// A few seconds after the page loads, check whether it has content: if blank, record failed resources and show a hint
    func scheduleBlankCheck() {
        blankCheck?.cancel()
        blankCheck = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled, let self, let webView = self.webView, self.loadError == nil else { return }
            let script = "(function(){var b=document.body;var t=b?(b.innerText||'').trim().length:0;"
                + "var n=document.querySelectorAll('input,button,a').length;"
                + "var e=(window.__cloudnErrors||[]).slice(0,8).join(' | ');return t+'|'+n+'|'+e;})()"
            guard let value = try? await webView.evaluateJavaScript(script) as? String else { return }
            let parts = value.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            let text = Int(parts.first ?? "") ?? 0
            let controls = parts.count > 1 ? Int(parts[1]) ?? 0 : 0
            let errors = parts.count > 2 ? parts[2] : ""
            // Content appeared (late single-page app rendering): dismiss the earlier blank hint
            guard text < 5 && controls == 0 else { self.blank = false; return }
            Log.error("Web login: blank page \(webView.url?.host ?? "") (failed resources: \(errors.isEmpty ? "none recorded" : errors))")
            let site = self.lastHost.replacingOccurrences(of: "www.", with: "")
            if self.lastStatus == 429 || self.lastStatus == 403 {
                // Instagram and others return 429 / 403 with an empty page to IPs they consider suspicious (data centers, VPN exits): only a different network helps, not a different page version
                self.blankHint = "\(site) refused access (HTTP \(self.lastStatus)). Usually the current network's exit IP (VPN / data center node) is restricted; it's unrelated to the app.\n\n"
                    + "Switch to another node (preferably a residential IP) or another network and retry, or try again later."
                self.blank = true
                return
            }
            self.blankHint = self.overseas
                ? "The page's resources didn't load, often because the VPN doesn't proxy its resource domains (like cdninstagram.com, fbcdn.net).\n\nSwitch the VPN to global mode and retry, or use the desktop page."
                : "The page opened but its content didn't load; retry or use the desktop page."
            self.blank = true
        }
    }

    /// Diagnostic info (page structure summary, failing scripts / resources, UA), also written to the diagnostic log
    func diagnostics() async -> String {
        guard let webView else { return "No web page" }
        let value = (try? await webView.evaluateJavaScript(LoginWebView.diagnosticsScript) as? String) ?? "Read failed"
        let text = "Cloudn web login diagnostics\niOS \(UIDevice.current.systemVersion) · desktop page \(desktop ? "yes" : "no")\n\(value)"
        Log.info("Web login: diagnostic info \(value)")
        return text
    }

    func reload(_ url: URL) {
        loadError = nil
        blank = false
        lastStatus = 0
        committed = false
        attempt += 1
        Log.info("Web login: retrying \(url.absoluteString)")
        webView?.load(URLRequest(url: url))
    }

    func timedOut(_ url: URL) {
        Log.error("Web login: opening \(url.host ?? "") timed out (no page received in 20 seconds)")
        webView?.stopLoading()
        loadError = overseas
            ? "Connecting to \(url.host ?? "the login page") timed out.\n\nOverseas platforms need a VPN, or a proxy entered in \"Settings › Network Proxy\""
            : "The network connection timed out; check your network and retry"
    }

    func failed(_ error: Error) {
        let e = error as NSError
        // Deliberate cancellation and interruption by a new navigation don't count as failures
        if e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled { return }
        if e.domain == "WebKitErrorDomain" && e.code == 102 { return }
        Log.error("Web login: page failed to load \(e.domain) \(e.code) \(e.localizedDescription)")
        var message = e.localizedDescription
        if e.domain == NSURLErrorDomain, [NSURLErrorTimedOut, NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost,
                                          NSURLErrorCannotFindHost, NSURLErrorSecureConnectionFailed].contains(e.code), overseas {
            message += "\n\nOverseas platforms need a VPN, or a proxy entered in \"Settings › Network Proxy\""
        }
        loadError = message
    }

    /// Read the current login credentials the platform's way (empty or incomplete when not signed in)
    func credential(for kind: AccountKind) async -> String {
        switch kind.capture {
        case .cookies(let domains):
            return await cookies(domains: domains)
        case .script(let script):
            guard let webView, let value = try? await webView.evaluateJavaScript(script) as? String else { return "" }
            return value
        }
    }

    /// Join all cookies under these domains (including subdomains); for same-named cookies, the earlier domain wins
    func cookies(domains: [String]) async -> String {
        let all = await dataStore.httpCookieStore.allCookies()
        var seen = Set<String>()
        var pairs: [String] = []
        for domain in domains {
            for c in all {
                let d = c.domain.hasPrefix(".") ? String(c.domain.dropFirst()) : c.domain
                guard d == domain || d.hasSuffix("." + domain), seen.insert(c.name).inserted else { continue }
                pairs.append("\(c.name)=\(c.value)")
            }
        }
        if let webView, let host = webView.url?.host?.lowercased(),
           domains.contains(where: { host == $0 || host.hasSuffix("." + $0) }),
           let raw = try? await webView.evaluateJavaScript("document.cookie") as? String, !raw.isEmpty {
            // Right after a JS / XHR login WKHTTPCookieStore may not have synced yet, so add the current page's document.cookie
            for item in raw.split(separator: ";") {
                let parts = item.split(separator: "=", maxSplits: 1)
                guard parts.count == 2 else { continue }
                let name = String(parts[0]).trimmingCharacters(in: .whitespaces)
                let value = String(parts[1]).trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty, seen.insert(name).inserted else { continue }
                pairs.append("\(name)=\(value)")
            }
        }
        return pairs.joined(separator: "; ")
    }
}

struct LoginWebView: UIViewRepresentable {
    let kind: AccountKind
    let store: WebLoginStore

    func makeUIView(context: Context) -> WKWebView {
        store.overseas = OverseasAccount.kinds.contains(kind)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store.dataStore
        let mobileSafari = kind.loginUserAgent == VideoHTTP.uaIPhone
        if mobileSafari {
            // Use WebKit's own UA (system version matching the engine), then add the Safari identifier:
            // when a hard-coded old version doesn't match the real engine, some sites (like Instagram) serve a blank page
            config.applicationNameForUserAgent = "Version/\(Self.safariVersion) Mobile/15E148 Safari/604.1"
        }
        // Record failed scripts / images and other resources, written to the diagnostic log when the page is blank
        config.userContentController.addUserScript(WKUserScript(source: Self.resourceErrorScript, injectionTime: .atDocumentStart,
                                                                forMainFrameOnly: true))
        if let script = kind.loginPageScript {
            config.userContentController.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        }
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.scrollView.isScrollEnabled = true
        webView.scrollView.bouncesZoom = true
        if !mobileSafari { webView.customUserAgent = kind.loginUserAgent }
        webView.navigationDelegate = context.coordinator
        context.coordinator.store = store
        store.webView = webView
        webView.allowsBackForwardNavigationGestures = true
        context.coordinator.observation = webView.observe(\.estimatedProgress, options: [.new]) { view, _ in
            Task { @MainActor in store.progress = view.estimatedProgress }
        }
        webView.load(URLRequest(url: kind.loginURL))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        coordinator.observation?.invalidate()
        coordinator.observation = nil
        coordinator.store?.blankCheck?.cancel()
        coordinator.store?.blankCheck = nil
        uiView.stopLoading()
        uiView.navigationDelegate = nil
    }

    static let resourceErrorScript = """
    (function(){try{window.__cloudnErrors=[];var push=function(m){if(window.__cloudnErrors.length<30)window.__cloudnErrors.push(m);};
      window.addEventListener('error',function(e){var t=e.target;
      var s=t&&(t.src||t.href);if(s){push('res:'+String(s).split('?')[0]);}
      else if(e.message){push('js:'+String(e.message).slice(0,160)+' @'+String(e.filename||'').split('?')[0].slice(-60)+':'+e.lineno);}},true);
      window.addEventListener('unhandledrejection',function(e){var r=e.reason;push('promise:'+String((r&&(r.message||r))||'').slice(0,160));});
      var ce=console.error;console.error=function(){try{push('console:'+Array.prototype.slice.call(arguments).map(String).join(' ').slice(0,160));}catch(x){}
        return ce.apply(console,arguments);};}catch(x){}})()
    """

    /// Diagnostic info collected when the page is blank: URL, title, load state, page structure summary, failing resources / scripts, UA
    static let diagnosticsScript = """
    (function(){var b=document.body;var h=b?b.innerHTML:'';
      return JSON.stringify({url:location.href,title:document.title,ready:document.readyState,
        bodyChars:h.length,text:b?(b.innerText||'').trim().slice(0,200):'',
        html:h.replace(/\\s+/g,' ').slice(0,600),scripts:document.scripts.length,
        sw:('serviceWorker' in navigator),errors:window.__cloudnErrors||[],ua:navigator.userAgent});})()
    """

    /// Force rendering at desktop width
    static func viewportScript(width: Int) -> String {
        """
        (function(){try{
          var m=document.querySelector('meta[name="viewport"]');
          if(!m){m=document.createElement('meta');m.setAttribute('name','viewport');(document.head||document.documentElement).appendChild(m);}
          m.setAttribute('content','width=\(width)');
        }catch(e){}})()
        """
    }

    /// Scale the desktop page to one screen width: the viewport width is the page's actual content width (at least 1024), scrolling on; single-page apps render late, so measure twice more after a while
    static let fitToWidthScript = """
    (function(){function fit(){try{
      var d=document.documentElement,b=document.body;
      var w=Math.max(d?d.scrollWidth:0,b?b.scrollWidth:0,1024);
      var m=document.querySelector('meta[name="viewport"]');
      if(!m){m=document.createElement('meta');m.setAttribute('name','viewport');(document.head||d).appendChild(m);}
      var c='width='+w+', user-scalable=yes';
      if(m.getAttribute('content')!==c)m.setAttribute('content',c);
      if(!document.getElementById('__cloudn_fit')){var s=document.createElement('style');s.id='__cloudn_fit';
        s.textContent='html,body{overflow:auto !important;-webkit-overflow-scrolling:touch;}'+
          'input,select,textarea{font-size:16px !important;}';(document.head||d).appendChild(s);}
    }catch(e){}}
    fit();setTimeout(fit,800);setTimeout(fit,2500);})()
    """

    /// Fix a narrower desktop viewport, hide promo images, loosen OAuth iframes (based on YunX's DESKTOP_RENDER_FIX_JS)
    static let xunleiRenderFix = """
    (function(){try{
      var m=document.querySelector('meta[name="viewport"]');
      if(!m){m=document.createElement('meta');m.setAttribute('name','viewport');(document.head||document.documentElement).appendChild(m);}
      m.setAttribute('content','width=520');
      var s=document.createElement('style');
      s.textContent=['html,body{height:auto !important;overflow:visible !important;}',
        '#__nuxt,#__layout,.wrapper,.login-page{height:auto !important;overflow:visible !important;}',
        '.pan-share-web-content .banner-wrap{display:none !important;}',
        '.pan-share-web-content .login-web{width:100% !important;max-width:100% !important;}',
        '.login-web iframe,iframe{width:400px !important;max-width:100% !important;}'].join('');
      (document.head||document.documentElement).appendChild(s);
      window.dispatchEvent(new Event('resize'));
    }catch(e){}})()
    """

    /// System major.minor version like "18.5", matching the Safari of the same version
    static var safariVersion: String {
        UIDevice.current.systemVersion.split(separator: ".").prefix(2).joined(separator: ".")
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var observation: NSKeyValueObservation?
        weak var store: WebLoginStore?

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            Log.info("Web login: started opening \(webView.url?.absoluteString ?? "")")
            Task { @MainActor in store?.loadError = nil }
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            if navigationResponse.isForMainFrame, let http = navigationResponse.response as? HTTPURLResponse {
                Log.info("Web login: HTTP \(http.statusCode) \(http.url?.absoluteString ?? "")")
                let status = http.statusCode
                let host = http.url?.host ?? ""
                Task { @MainActor in
                    store?.lastStatus = status
                    store?.lastHost = host
                }
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            // When resources are blocked the connection hangs without breaking and didFinish may take forever: also time the blank check from when rendering starts
            Task { @MainActor in
                store?.committed = true
                store?.scheduleBlankCheck()
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            Task { @MainActor in
                store?.committed = true
                store?.scheduleBlankCheck()
            }
            // The page finished loading but has no content (script error, blocked): record it for troubleshooting
            let probe = "(document.body ? document.body.innerText.length + ' chars / ' + document.body.children.length + ' elements' : 'no body') + ' · ' + navigator.userAgent"
            webView.evaluateJavaScript(probe) { value, _ in
                Log.info("Web login: finished loading \(webView.url?.host ?? "") content \((value as? String) ?? "?")")
            }
        }

        /// The web process was reclaimed by the system: it would go white, so reload automatically
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            Log.error("Web login: web process exited unexpectedly; reloading")
            webView.reload()
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            Task { @MainActor in store?.failed(error) }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            Task { @MainActor in store?.failed(error) }
        }
    }
}
