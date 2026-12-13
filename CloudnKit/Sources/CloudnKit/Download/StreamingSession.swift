// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Streaming download built on URLSessionDataDelegate: writes to disk as data arrives, never holding the whole file in memory.
final class StreamingSession: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct Response {
        let status: Int
        let headers: [String: String]
    }

    /// Cancel the request when onResponse returns false
    final class Handler {
        let onResponse: (Response) -> Bool
        let onData: (Data) throws -> Void
        let completion: (Error?) -> Void
        var failure: Error?

        init(onResponse: @escaping (Response) -> Bool, onData: @escaping (Data) throws -> Void, completion: @escaping (Error?) -> Void) {
            self.onResponse = onResponse
            self.onData = onData
            self.completion = completion
        }
    }

    struct Rejected: Error {}

    private var sessions: ProxyAwareSession!
    private let lock = NSLock()
    /// Keyed by task object: after a proxy change, task identifiers from the old and new sessions can collide
    private var handlers: [ObjectIdentifier: Handler] = [:]
    /// Requests already cancelled: queued data callbacks may still arrive after cancellation; drop them all so they don't write the same range as the next round
    private var cancelled: Set<ObjectIdentifier> = []
    private let limiter: RateLimiter?

    init(limiter: RateLimiter? = nil) {
        self.limiter = limiter
        super.init()
        sessions = ProxyAwareSession { [unowned self] in
            let config = HTTPClient.makeConfiguration()
            config.timeoutIntervalForRequest = 60
            config.timeoutIntervalForResource = 7 * 24 * 3600
            config.httpMaximumConnectionsPerHost = 64
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 1
            return URLSession(configuration: config, delegate: self, delegateQueue: queue)
        }
    }

    /// Start the request and return when it completes (or fails / is cancelled)
    func run(_ request: URLRequest, onResponse: @escaping (Response) -> Bool, onData: @escaping (Data) throws -> Void) async throws {
        let box = TaskBox()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let task = sessions.current.dataTask(with: request)
                let handler = Handler(onResponse: onResponse, onData: onData) { error in
                    if let error { cont.resume(throwing: error) } else { cont.resume() }
                }
                lock.lock()
                handlers[ObjectIdentifier(task)] = handler
                lock.unlock()
                box.task = task
                if Task.isCancelled { task.cancel() }
                task.resume()
            }
        } onCancel: {
            guard let task = box.task else { return }
            self.lock.lock()
            self.cancelled.insert(ObjectIdentifier(task))
            self.lock.unlock()
            task.cancel()
        }
    }

    /// Callbacks for requests still in progress (not cancelled, no error)
    private func handler(for task: URLSessionTask) -> Handler? {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled.contains(ObjectIdentifier(task)), let h = handlers[ObjectIdentifier(task)], h.failure == nil else { return nil }
        return h
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let h = handler(for: dataTask), let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        var headers: [String: String] = [:]
        for (k, v) in http.allHeaderFields { headers[String(describing: k).lowercased()] = String(describing: v) }
        if h.onResponse(Response(status: http.statusCode, headers: headers)) {
            completionHandler(.allow)
        } else {
            lock.lock()
            h.failure = h.failure ?? Rejected()
            lock.unlock()
            completionHandler(.cancel)
        }
    }

    /// Drop Authorization when redirected to another host: GitHub private assets 302 to a signed storage URL, which rejects a token as well (only one auth method allowed)
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(Self.strippingAuthorizationAcrossHosts(request, from: task.originalRequest))
    }

    static func strippingAuthorizationAcrossHosts(_ request: URLRequest, from original: URLRequest?) -> URLRequest {
        guard let newHost = request.url?.host?.lowercased(), newHost != original?.url?.host?.lowercased(),
              request.value(forHTTPHeaderField: "Authorization") != nil else { return request }
        var copy = request
        copy.setValue(nil, forHTTPHeaderField: "Authorization")
        return copy
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let h = handler(for: dataTask) else { return }
        limiter?.throttle(data.count)
        // May have been cancelled while waiting on the speed limit
        guard handler(for: dataTask) != nil else { return }
        do {
            try h.onData(data)
        } catch {
            lock.lock()
            h.failure = error
            lock.unlock()
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let h = handlers.removeValue(forKey: ObjectIdentifier(task))
        cancelled.remove(ObjectIdentifier(task))
        lock.unlock()
        guard let h else { return }
        if let failure = h.failure { h.completion(failure) } else { h.completion(error) }
    }

}

/// The URLSessionTask the cancellation handler needs
/// Written inside the continuation, read in the cancellation handler (on another thread): both need the lock, or it's a data race (interleaved strong-reference reads/writes can crash outright)
final class TaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: URLSessionTask?

    var task: URLSessionTask? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

extension HTTPClient {
    private static let prefixStreamer = StreamingSession()

    /// Fetch only the first limit bytes: requests with Range, and if the server ignores Range it disconnects once enough has arrived, never reading the whole file into memory.
    /// partial is true when the file is longer than limit (only the start was fetched)
    public static func fetchPrefix(_ url: String, headers: [(String, String)], limit: Int) async throws -> (status: Int, data: Data, partial: Bool) {
        let r = try await fetchPrefixResponse(url, headers: headers, limit: limit)
        return (r.status, r.data, r.partial)
    }

    /// Same as fetchPrefix, also returning response headers (read Content-Range / Content-Length when probing size)
    public static func fetchPrefixResponse(_ url: String, headers: [(String, String)], limit: Int,
                                           timeout: TimeInterval = 60) async throws -> PrefixResponse {
        guard let u = URL(string: url) else { throw HTTPError.invalidURL(url) }
        var request = URLRequest(url: u, timeoutInterval: timeout)
        request.httpShouldHandleCookies = false
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        request.setValue("bytes=0-\(max(0, limit - 1))", forHTTPHeaderField: "Range")
        let buffer = PrefixBuffer()
        do {
            try await prefixStreamer.run(request, onResponse: { response in
                buffer.set(status: response.status, headers: response.headers)
                return true
            }, onData: { data in
                if buffer.append(data) >= limit { throw PrefixBuffer.Enough() }
            })
        } catch is PrefixBuffer.Enough {
            // Got enough
        }
        let (status, responseHeaders, data) = buffer.snapshot()
        return PrefixResponse(status: status, headers: responseHeaders, data: data.prefix(limit),
                              partial: status == 206 || data.count > limit)
    }
}

/// Result of fetchPrefixResponse: response header keys are lowercased
public struct PrefixResponse: Sendable {
    public let status: Int
    public let headers: [String: String]
    public let data: Data
    /// The file is longer than limit (only the start was fetched)
    public let partial: Bool

    public var isSuccess: Bool { (200..<300).contains(status) }
    public func header(_ name: String) -> String? { headers[name.lowercased()] }
}

private final class PrefixBuffer: @unchecked Sendable {
    struct Enough: Error {}
    private let lock = NSLock()
    private var status = 0
    private var headers: [String: String] = [:]
    private var data = Data()

    func set(status: Int, headers: [String: String]) {
        lock.lock()
        self.status = status
        self.headers = headers
        lock.unlock()
    }

    func append(_ chunk: Data) -> Int {
        lock.lock()
        defer { lock.unlock() }
        data.append(chunk)
        return data.count
    }

    func snapshot() -> (Int, [String: String], Data) {
        lock.lock()
        defer { lock.unlock() }
        return (status, headers, data)
    }
}
