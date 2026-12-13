// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// Shared HTTP helpers for video parsing: status code → VideoParseError, short-link expansion, extracting embedded JSON.
public enum VideoHTTP {
    public static let uaChrome =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
    public static let uaIPhone =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    /// Cancellation is rethrown as-is (when a batch is "Stopped", the item being parsed should go back to waiting rather than be recorded as a network failure); other errors keep the original text in detail
    static func send(_ request: HTTPRequest, client: HTTPClient = .shared) async throws -> HTTPResponse {
        do {
            return try await client.send(request)
        } catch let error as CancellationError {
            throw error
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw VideoParseError(.network, "Request failed: \(request.url) (\(error.localizedDescription))")
        }
    }

    static func requireSuccess(_ r: HTTPResponse, _ what: String) throws {
        if r.isSuccess { return }
        switch r.status {
        case 403, 418, 429: throw VideoParseError(.blocked, "\(what) was blocked by risk control (HTTP \(r.status))")
        case 404, 410: throw VideoParseError(.notFound, "\(what) doesn't exist (HTTP \(r.status))")
        default: throw VideoParseError(.unknown, "\(what) request failed (HTTP \(r.status))")
        }
    }

    static func getText(_ url: String, headers: [String: String], what: String) async throws -> String {
        let r = try await send(.get(url, headers: headers.sortedPairs))
        try requireSuccess(r, what)
        return r.text
    }

    static func getJSON(_ url: String, headers: [String: String], what: String) async throws -> JSON {
        let text = try await getText(url, headers: headers, what: what)
        guard let json = JSON(text: text) else { throw VideoParseError(.unknown, "\(what) didn't return valid JSON") }
        return json
    }

    /// Expand one redirect; returns Location for 3xx, nil if unavailable
    static func expandRedirect(_ url: String, headers: [String: String]) async throws -> String? {
        let r = try await send(.get(url, headers: headers.sortedPairs, followRedirects: false))
        if (300..<400).contains(r.status), let loc = r.header("Location") {
            return absolutize(base: url, loc)
        }
        return r.url != url ? r.url : nil
    }

    /// Extract embedded JSON text like `window.XXX = {...}</script>`
    static func extractInlineJSON(_ html: String, key: String, stopAt: String = "</script>") -> String? {
        let rx = Rx(Rx.escape(key) + #"\s*=\s*(.*?)"# + Rx.escape(stopAt), dotAll: true)
        guard var text = rx.first(in: html)?.trimmed else { return nil }
        if text.hasSuffix(";") { text.removeLast() }
        return text
    }

    /// Force https on direct links (Xiaohongshu/Weibo give plain-http or protocol-relative URLs, and iOS ATS rejects http outright)
    public static func secureURL(_ url: String) -> String {
        if url.hasPrefix("//") { return "https:" + url }
        if url.hasPrefix("http://") { return "https://" + url.dropFirst("http://".count) }
        return url
    }

    static func absolutize(base: String, _ target: String) -> String {
        if target.hasPrefix("http://") || target.hasPrefix("https://") { return target }
        if target.hasPrefix("//") { return "https:" + target }
        guard let b = URL(string: base), let u = URL(string: target, relativeTo: b) else { return target }
        return u.absoluteString
    }
}

extension Dictionary where Key == String, Value == String {
    var sortedPairs: [(String, String)] { sorted { $0.key < $1.key }.map { ($0.key, $0.value) } }
}
