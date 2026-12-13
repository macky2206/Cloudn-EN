// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation
#if canImport(Network)
import Network
#endif

/// TCP byte stream with one peer
public protocol PeerStream: AnyObject, Sendable {
    func send(_ data: Data) async throws
    /// Read exactly n bytes; throws on timeout or disconnect
    func receive(exactly n: Int, timeout: TimeInterval) async throws -> Data
    func close()
}

/// Network capabilities BT needs: connecting to peers (TCP) and request/response UDP (UDP trackers, DHT). Replaced with an in-memory implementation in tests
public protocol TorrentNetwork: Sendable {
    func connect(_ address: PeerAddress, timeout: TimeInterval) async throws -> PeerStream
    func udpRequest(_ address: PeerAddress, payload: Data, timeout: TimeInterval) async throws -> Data
}

enum TorrentTimeout {
    struct Expired: Error, LocalizedError {
        var errorDescription: String? { "Connection timed out" }
    }

    static func run<T: Sendable>(_ seconds: TimeInterval, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await body() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(0.05, seconds) * 1_000_000_000))
                throw Expired()
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw Expired() }
            return first
        }
    }
}

#if canImport(Network)
/// Network.framework implementation (wakes cellular as needed, consistent with system VPN / proxy settings)
public struct SystemTorrentNetwork: TorrentNetwork {
    public init() {}

    private static let queue = DispatchQueue(label: "cloudn.torrent.net", attributes: .concurrent)

    public func connect(_ address: PeerAddress, timeout: TimeInterval) async throws -> PeerStream {
        guard let port = NWEndpoint.Port(rawValue: address.port) else { throw TransferError("Invalid peer port") }
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = Int(max(1, timeout))
        tcp.noDelay = true
        let conn = NWConnection(host: NWEndpoint.Host(address.host), port: port, using: NWParameters(tls: nil, tcp: tcp))
        let stream = NWPeerStream(conn)
        do {
            try await TorrentTimeout.run(timeout) { try await stream.start(queue: Self.queue) }
        } catch {
            stream.close()
            throw error
        }
        return stream
    }

    public func udpRequest(_ address: PeerAddress, payload: Data, timeout: TimeInterval) async throws -> Data {
        guard let port = NWEndpoint.Port(rawValue: address.port) else { throw TransferError("Invalid port") }
        let conn = NWConnection(host: NWEndpoint.Host(address.host), port: port, using: .udp)
        defer { conn.cancel() }
        return try await TorrentTimeout.run(timeout) {
            // On timeout / cancellation the continuation must finish: cancelling the connection triggers .cancelled
            try await withTaskCancellationHandler { try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
                let once = OnceFlag()
                conn.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        conn.send(content: payload, completion: .contentProcessed { error in
                            if let error, once.claim() { cont.resume(throwing: error) }
                        })
                        conn.receiveMessage { data, _, _, error in
                            guard once.claim() else { return }
                            if let data, !data.isEmpty { cont.resume(returning: data) } else { cont.resume(throwing: error ?? TransferError("No UDP response")) }
                        }
                    case .failed(let error):
                        if once.claim() { cont.resume(throwing: error) }
                    case .cancelled:
                        if once.claim() { cont.resume(throwing: CancellationError()) }
                    default: break
                    }
                }
                conn.start(queue: Self.queue)
            } } onCancel: { conn.cancel() }
        }
    }
}

final class NWPeerStream: PeerStream, @unchecked Sendable {
    private let conn: NWConnection
    private let lock = NSLock()
    private var buffer = Data()

    init(_ conn: NWConnection) { self.conn = conn }

    func start(queue: DispatchQueue) async throws {
        try await withTaskCancellationHandler { try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let once = OnceFlag()
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready: if once.claim() { cont.resume() }
                case .failed(let e): if once.claim() { cont.resume(throwing: e) }
                case .waiting(let e): if once.claim() { cont.resume(throwing: e) }
                case .cancelled: if once.claim() { cont.resume(throwing: CancellationError()) }
                default: break
                }
            }
            conn.start(queue: queue)
        } } onCancel: { [conn] in conn.cancel() }
    }

    /// When the other side doesn't read (receive window full), send's callback may never come: time-limit it, and on cancellation close the connection so the callback returns with an error,
    /// otherwise this peer's task never finishes and pausing / cancelling the BT download hangs forever
    func send(_ data: Data) async throws {
        try await TorrentTimeout.run(60) { [conn] in
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    conn.send(content: data, completion: .contentProcessed { error in
                        if let error { cont.resume(throwing: error) } else { cont.resume() }
                    })
                }
            } onCancel: { [conn] in
                conn.cancel()
            }
        }
    }

    func receive(exactly n: Int, timeout: TimeInterval) async throws -> Data {
        while true {
            if let out = take(n) { return out }
            let chunk = try await TorrentTimeout.run(timeout) { try await self.readSome() }
            append(chunk)
        }
    }

    private func take(_ n: Int) -> Data? {
        lock.lock(); defer { lock.unlock() }
        guard buffer.count >= n else { return nil }
        let out = Data(buffer.prefix(n))
        buffer.removeFirst(n)
        return out
    }

    private func append(_ chunk: Data) { lock.lock(); buffer.append(chunk); lock.unlock() }

    private func readSome() async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
                conn.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { data, _, complete, error in
                    if let data, !data.isEmpty { cont.resume(returning: data) } else if let error { cont.resume(throwing: error) } else if complete {
                        cont.resume(throwing: TransferError("Peer closed the connection"))
                    } else {
                        cont.resume(returning: Data())
                    }
                }
            }
        } onCancel: { [conn] in
            conn.cancel()
        }
    }

    func close() { conn.cancel() }
}

/// Let the callback through only the first time
final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}
#endif

/// Platforms without Network.framework (Linux tests): BT downloads unavailable
public struct UnavailableTorrentNetwork: TorrentNetwork {
    public init() {}
    public func connect(_ address: PeerAddress, timeout: TimeInterval) async throws -> PeerStream {
        throw TransferError("BT downloads aren't supported on this platform")
    }
    public func udpRequest(_ address: PeerAddress, payload: Data, timeout: TimeInterval) async throws -> Data {
        throw TransferError("BT downloads aren't supported on this platform")
    }
}

public enum TorrentNetworks {
    public static var system: TorrentNetwork {
        #if canImport(Network)
        return SystemTorrentNetwork()
        #else
        return UnavailableTorrentNetwork()
        #endif
    }
}
