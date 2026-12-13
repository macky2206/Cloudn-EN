// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// In-app host for Xunlei's new-device security verification page, based on YunX's (AGPL-3.0) XunleiVerifyWebViewScreen.
import CloudnKit
import SwiftUI
import WebKit

/// Completes the platform's required web security verification in-app; calls back on success, and the login page retries automatically
struct LoginVerifyView: View {
    let challenge: LoginVerificationRequired
    let onFinish: (Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var loading = true

    var body: some View {
        NavigationStack {
            VerifyWebView(challenge: challenge, loading: $loading) { ok in
                onFinish(ok)
                dismiss()
            }
            .overlay(alignment: .top) { if loading { ProgressLine(value: nil) } }
            .navigationTitle("Xunlei Security Verification")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { onFinish(false); dismiss() }
                }
            }
        }
    }
}

private struct VerifyWebView: UIViewRepresentable {
    let challenge: LoginVerificationRequired
    @Binding var loading: Bool
    let onResult: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.websiteDataStore.useAppProxy()
        // The verification page returns its result via XLJSWebViewBridge: catch it with a message channel
        let bridge = """
        window.XLJSWebViewBridge = {
          onVerifyResult: function(s){ window.webkit.messageHandlers.xlverify.postMessage(String(s || '')); },
          close: function(){ window.webkit.messageHandlers.xlverify.postMessage('__close__'); }
        };
        """
        config.userContentController.addUserScript(WKUserScript(source: bridge, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        config.userContentController.add(context.coordinator, name: "xlverify")
        let web = WKWebView(frame: .zero, configuration: config)
        web.customUserAgent = challenge.userAgent
        web.navigationDelegate = context.coordinator
        if let url = URL(string: challenge.url) { web.load(URLRequest(url: url)) }
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "xlverify")
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        let parent: VerifyWebView
        private var done = false

        init(_ parent: VerifyWebView) { self.parent = parent }

        private func finish(_ ok: Bool) {
            guard !done else { return }
            done = true
            parent.onResult(ok)
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            // Only accept messages from trusted pages
            guard LoginVerificationPolicy.isTrustedPage(message.frameInfo.request.url?.absoluteString) else { return }
            finish((message.body as? String) != "__close__")
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let url = action.request.url?.absoluteString
            if LoginVerificationPolicy.isCallback(url) {
                decisionHandler(.cancel)
                finish(true)
                return
            }
            // Only allow staying on Xunlei's https pages
            decisionHandler(LoginVerificationPolicy.isTrustedPage(url) || url == "about:blank" ? .allow : .cancel)
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { parent.loading = true }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            parent.loading = false
            guard LoginVerificationPolicy.isTrustedPage(webView.url?.absoluteString) else { return }
            webView.evaluateJavaScript(parent.challenge.script)
        }
    }
}
