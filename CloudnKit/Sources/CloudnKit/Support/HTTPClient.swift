// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct HTTPRequest: Sendable {
    public var url: String
    public var method: String
    public var headers: [(String, String)]
    public var body: Data?
    public var followRedirects: Bool
    public var timeout: TimeInterval

    public init(
        url: String,
        method: String = "GET",
        headers: [(String, String)] = [],
        body: Data? = nil,
        followRedirects: Bool = true,
        timeout: TimeInterval = 30
    ) {
        self.url = url
        self.method = method
        self.headers = headers
        self.body = body
        self.followRedirects = followRedirects
        self.timeout = timeout
    }

    public static func get(_ url: String, headers: [(String, String)] = [], followRedirects: Bool = true) -> HTTPRequest {
        HTTPRequest(url: url, headers: headers, followRedirects: followRedirects)
    }

    /// JSON POST; adds application/json when Content-Type isn't given explicitly
    public static func postJSON(_ url: String, _ object: Any, headers: [(String, String)] = []) -> HTTPRequest {
        var h = headers
        if !h.contains(where: { $0.0.lowercased() == "content-type" }) { h.append(("Content-Type", "application/json")) }
        return HTTPRequest(url: url, method: "POST", headers: h, body: JSON.serialize(object))
    }

    /// Form POST (application/x-www-form-urlencoded), keeping fields in the given order
    public static func postForm(_ url: String, _ fields: [(String, String)], headers: [(String, String)] = [], followRedirects: Bool = true) -> HTTPRequest {
        var h = headers
        h.append(("Content-Type", "application/x-www-form-urlencoded; charset=UTF-8"))
        let body = fields.map { "\($0.0.formEncoded)=\($0.1.formEncoded)" }.joined(separator: "&")
        return HTTPRequest(url: url, method: "POST", headers: h, body: Data(body.utf8), followRedirects: followRedirects)
    }
}

public struct HTTPResponse: Sendable {
    public let status: Int
    /// Response headers (keys lowercased)
    public let headers: [String: String]
    /// name=value pairs from Set-Cookie (key-value only, attributes removed), in order of appearance
    public let cookies: [(name: String, value: String)]
    public let body: Data
    public let url: String

    public var text: String { String(decoding: body, as: UTF8.self) }
    public var json: JSON? { JSON(data: body) }
    public var isSuccess: Bool { (200..<300).contains(status) }
    public func header(_ name: String) -> String? { headers[name.lowercased()] }
    public func cookie(_ name: String) -> String? { cookies.last(where: { $0.name == name })?.value }
}

public enum HTTPError: Error, LocalizedError, Sendable {
    case invalidURL(String)
    case network(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let u): return "Invalid address: \(u)"
        case .network(let m): return "Network request failed: \(m)"
        }
    }

    /// URLSession errors → short descriptions (the system's own descriptions vary with device language, and some are long)
    static func from(_ error: Error) -> HTTPError {
        let ns = error as NSError
        guard ns.domain == NSURLErrorDomain else { return .network(error.localizedDescription) }
        switch ns.code {
        case NSURLErrorTimedOut: return .network("the request timed out")
        case NSURLErrorNotConnectedToInternet, NSURLErrorDataNotAllowed: return .network("not connected to the internet")
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: return .network("server not found")
        case NSURLErrorCannotConnectToHost: return .network("couldn't connect to the server")
        case NSURLErrorNetworkConnectionLost: return .network("connection lost")
        case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasBadDate,
             NSURLErrorServerCertificateNotYetValid, NSURLErrorServerCertificateHasUnknownRoot:
            return .network("secure connection failed")
        default: return .network(error.localizedDescription)
        }
    }
}

/// Unified HTTP client.
///
/// ★ URLSession's automatic cookie handling is deliberately off: each drive's cookies are put into request headers explicitly by the account system,
///   and letting the system cookie jar merge them would mix guest and signed-in cookies, and different accounts' cookies (direct link signatures then fail with 412/403).
public final class HTTPClient: @unchecked Sendable {
    public static let shared = HTTPClient()

    private let following = ProxyAwareSession { URLSession(configuration: HTTPClient.makeConfiguration()) }
    private let nonFollowing = ProxyAwareSession {
        URLSession(configuration: HTTPClient.makeConfiguration(), delegate: NoRedirectDelegate(), delegateQueue: nil)
    }

    public init() {}

    static func makeConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        config.httpMaximumConnectionsPerHost = 16
        NetworkProxy.apply(to: config)
        return config
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        guard let url = URL(string: request.url) else { throw HTTPError.invalidURL(request.url) }
        var urlRequest = URLRequest(url: url, timeoutInterval: request.timeout)
        urlRequest.httpMethod = request.method
        urlRequest.httpShouldHandleCookies = false
        for (k, v) in request.headers { urlRequest.setValue(v, forHTTPHeaderField: k) }
        urlRequest.httpBody = request.body
        let session = (request.followRedirects ? following : nonFollowing).current

        // When the caller's Task is cancelled (left the page, tapped cancel), cancel the network request too instead of waiting for the timeout
        let box = TaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let task = session.dataTask(with: urlRequest) { data, response, error in
                    if let error {
                        if (error as NSError).code == NSURLErrorCancelled {
                            cont.resume(throwing: CancellationError())
                        } else {
                            cont.resume(throwing: HTTPError.from(error))
                        }
                        return
                    }
                    guard let http = response as? HTTPURLResponse else {
                        cont.resume(throwing: HTTPError.network("no response"))
                        return
                    }
                    cont.resume(returning: HTTPClient.makeResponse(http, data: data ?? Data(), fallbackURL: url))
                }
                box.task = task
                if Task.isCancelled { task.cancel() }
                task.resume()
            }
        } onCancel: {
            box.task?.cancel()
        }
    }

    static func makeResponse(_ http: HTTPURLResponse, data: Data, fallbackURL: URL) -> HTTPResponse {
        var headers: [String: String] = [:]
        var rawFields: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            let key = String(describing: k)
            let value = String(describing: v)
            headers[key.lowercased()] = value
            rawFields[key] = value
        }
        let responseURL = http.url ?? fallbackURL
        let cookies = parseSetCookies(rawFields, url: responseURL)
        return HTTPResponse(status: http.statusCode, headers: headers, cookies: cookies, body: data, url: responseURL.absoluteString)
    }

    /// Parse Set-Cookie. Apple platforms join multiple Set-Cookie headers with commas, and Expires contains commas too,
    /// so HTTPCookie does the parsing; entries it drops for domain mismatch are recovered by manual splitting.
    static func parseSetCookies(_ fields: [String: String], url: URL) -> [(name: String, value: String)] {
        guard let raw = fields.first(where: { $0.key.lowercased() == "set-cookie" })?.value, !raw.isEmpty else { return [] }
        var result: [(String, String)] = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": raw], for: url)
            .map { ($0.name, $0.value) }
        for (name, value) in CookieUtil.splitSetCookieHeader(raw) where !result.contains(where: { $0.0 == name }) {
            result.append((name, value))
        }
        return result
    }
}

private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

extension String {
    /// application/x-www-form-urlencoded encoding (spaces encoded as %20, accepted by all servers)
    var formEncoded: String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._*")
        return addingPercentEncoding(withAllowedCharacters: allowed) ?? self
    }
}
