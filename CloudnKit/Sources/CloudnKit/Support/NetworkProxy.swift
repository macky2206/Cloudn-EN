// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Network)
import Network
#endif

/// In-app network proxy (Settings › Network Proxy). When unset, follows the system (including VPN / system proxy).
///
/// After a change, each session switches to the new config on its next request; in-flight requests keep their original connection until they finish.
public struct NetworkProxy: Equatable, Sendable {
    public enum Kind: String, Sendable, CaseIterable, Identifiable {
        case http, socks5
        public var id: String { rawValue }
        public var title: String { self == .http ? "HTTP" : "SOCKS5" }
    }

    public var kind: Kind
    public var host: String
    public var port: Int

    public init(kind: Kind, host: String, port: Int) {
        self.kind = kind
        self.host = host
        self.port = port
    }

    public var isValid: Bool { !host.trimmingCharacters(in: .whitespaces).isEmpty && (1...65535).contains(port) }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var _current: NetworkProxy?
    nonisolated(unsafe) private static var _generation = 0

    /// The proxy currently in effect; nil means follow the system
    public static var current: NetworkProxy? {
        get { lock.lock(); defer { lock.unlock() }; return _current }
        set {
            let value = newValue?.isValid == true ? newValue : nil
            lock.lock(); defer { lock.unlock() }
            guard value != _current else { return }
            _current = value
            _generation += 1
        }
    }

    /// Incremented on every proxy change; long-lived URLSession holders use it to rebuild their session
    static var generation: Int {
        lock.lock(); defer { lock.unlock() }
        return _generation
    }

    /// Write the current proxy into a session configuration
    public static func apply(to config: URLSessionConfiguration) {
        current?.apply(to: config)
    }

    public func apply(to config: URLSessionConfiguration) {
        #if canImport(Network)
        if let proxy = proxyConfiguration { config.proxyConfigurations = [proxy] }
        #endif
    }

    #if canImport(Network)
    /// The same proxy config is also used for WKWebView's data store (login pages, sniffing, hidden web views)
    public var proxyConfiguration: ProxyConfiguration? {
        guard let p = NWEndpoint.Port(rawValue: UInt16(port)) else { return nil }
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host.trimmingCharacters(in: .whitespaces)), port: p)
        switch kind {
        case .http: return ProxyConfiguration(httpCONNECTProxy: endpoint)
        case .socks5: return ProxyConfiguration(socksv5Proxy: endpoint)
        }
    }
    #endif
}

/// A URLSession rebuilt with proxy settings: when the proxy changes, the next fetch gets a new session, and the old one is released once its requests finish
final class ProxyAwareSession: @unchecked Sendable {
    private let lock = NSLock()
    private let make: () -> URLSession
    private var session: URLSession?
    private var generation = -1

    init(_ make: @escaping () -> URLSession) {
        self.make = make
    }

    var current: URLSession {
        lock.lock(); defer { lock.unlock() }
        let gen = NetworkProxy.generation
        if let session, gen == generation { return session }
        session?.finishTasksAndInvalidate()
        let fresh = make()
        session = fresh
        generation = gen
        return fresh
    }
}
