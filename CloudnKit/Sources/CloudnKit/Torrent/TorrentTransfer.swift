// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// Built-in public trackers (trackers in magnet links are often dead; can be turned off in Settings)
public enum TorrentDefaults {
    public static let publicTrackers = [
        "udp://tracker.opentrackr.org:1337/announce",
        "udp://open.stealth.si:80/announce",
        "udp://tracker.torrent.eu.org:451/announce",
        "udp://exodus.desync.com:6969/announce",
        "udp://open.demonii.com:1337/announce",
        "udp://tracker.tiny-vps.com:6969/announce",
        "https://tracker.tamersunion.org:443/announce",
        // Some networks block UDP: HTTP(S) endpoints of the same trackers
        "http://tracker.opentrackr.org:1337/announce",
        "https://tracker.gbitt.info:443/announce"
    ]
}

/// BT download: find peers via DHT + trackers, fetch metadata via ut_metadata first (magnet links), then download from many peers in parallel with per-piece SHA1 verification.
/// Download only, no upload (doesn't listen on a port or seed); resuming relies on the verified-piece bitmap in the work directory.
struct TorrentTransfer {
    let magnet: MagnetLink
    let selection: [Int]?
    let workDir: URL
    let cacheDir: URL
    let progress: TransferProgress
    let network: TorrentNetwork
    let client: HTTPClient
    var limiter: RateLimiter?
    var extraTrackers: [String] = []
    var metadataOnly = false

    static let maxPeers = 40
    static let pipeline = 32
    /// Give up when no peers can be found at all
    static let noPeerTimeout: TimeInterval = 120
    /// Give up when a magnet link can't get metadata for a long time
    static let metadataTimeout: TimeInterval = 600

    /// Returns the output (single file or directory) when done, under workDir/bt
    func run() async throws -> URL {
        let swarm = try await start()
        guard let storage = await swarm.storage else { throw TransferError("Incomplete torrent info") }
        await swarm.flush()
        return storage.outputURL
    }

    /// Only fetch metadata (for listing files on the Resolve page)
    func fetchMetadata() async throws -> TorrentInfo {
        let swarm = try await start()
        guard let info = await swarm.info else { throw TransferError("Couldn't get torrent info") }
        return info
    }

    private func start() async throws -> TorrentSwarm {
        let root = workDir.appendingPathComponent("bt", isDirectory: true)
        if !metadataOnly { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
        let cached = TorrentMetadataCache.load(in: cacheDir, infoHash: magnet.infoHash)
        let swarm = TorrentSwarm(infoHash: magnet.infoHash, selection: selection, trackers: Self.unique(magnet.trackers + extraTrackers),
                                 workRoot: root, stateURL: workDir.appendingPathComponent("bt-state.json"), cacheDir: cacheDir,
                                 progress: progress, metadataOnly: metadataOnly)
        try await swarm.begin(with: cached)
        if await swarm.isComplete { return swarm }
        let peerId = PeerWire.makePeerId()
        let began = Date()
        try await withThrowingDiscardingTaskGroup { group in
            group.addTask { await discover(swarm, peerId: peerId) }
            while !(await swarm.isComplete) {
                try Task.checkCancellation()
                // Re-downloading won't fix a disk write failure (full storage, etc.): the whole download fails with the reason
                if let failure = await swarm.failure { throw TransferError(failure, permanent: true) }
                for address in await swarm.takeConnectable(limit: Self.maxPeers) {
                    group.addTask { await runPeer(address, swarm: swarm, peerId: peerId) }
                }
                let elapsed = Date().timeIntervalSince(began)
                if await swarm.knownCount == 0, elapsed > Self.noPeerTimeout {
                    throw TransferError("No usable peers found (there may be no seeders left, or the network blocks BT)")
                }
                if await swarm.info == nil, elapsed > Self.metadataTimeout {
                    throw TransferError("Couldn't get torrent info for a long time; try again later")
                }
                try await Task.sleep(nanoseconds: 500_000_000)
            }
            group.cancelAll()
        }
        return swarm
    }

    // MARK: Finding peers

    private func discover(_ swarm: TorrentSwarm, peerId: [UInt8]) async {
        let dht = DHTLookup(network: network, infoHash: magnet.infoHash)
        var lastTracker = Date.distantPast
        var lastDHT = Date.distantPast
        while !Task.isCancelled {
            let now = Date()
            let connected = await swarm.connectedCount
            let trackerDue = now.timeIntervalSince(lastTracker) > (connected < 5 ? 90 : 300)
            let dhtDue = now.timeIntervalSince(lastDHT) > (connected < 10 ? 45 : 300)
            if trackerDue || dhtDue {
                var trackers: [String] = []
                if trackerDue { trackers = await swarm.trackers }
                if trackerDue { lastTracker = now }
                if dhtDue { lastDHT = now }
                let announce = TrackerClient.Announce(infoHash: magnet.infoHash, peerId: peerId, downloaded: await swarm.downloadedBytes,
                                                      left: await swarm.leftBytes)
                await withDiscardingTaskGroup { group in
                    for t in trackers {
                        group.addTask { [network, client] in
                            do {
                                let peers = try await TrackerClient.announce(t, announce, network: network, client: client)
                                await swarm.recordTracker(ok: true)
                                await swarm.addPeers(peers)
                                Log.info("Tracker returned \(peers.count) peers: \(t)")
                            } catch {
                                await swarm.recordTracker(ok: false)
                                Log.info("Tracker no response: \(t) (\(error.localizedDescription))")
                            }
                        }
                    }
                    if dhtDue {
                        group.addTask {
                            let responded = await dht.findPeers { await swarm.addPeers($0) }
                            await swarm.recordDHT(responded)
                            Log.info("DHT lookup: \(responded) nodes responded")
                        }
                    }
                }
                let note = await swarm.statusNote
                Log.info("BT peer search: \(note)")
            }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
        }
    }

    // MARK: Single peer

    private func runPeer(_ address: PeerAddress, swarm: TorrentSwarm, peerId: [UInt8]) async {
        let pid = await swarm.registerPeer()
        var useful = false
        var outstanding: [TorrentSwarm.BlockRequest] = []
        var metadataPiece: Int?
        do {
            let stream = try await network.connect(address, timeout: 10)
            defer { stream.close() }
            try await stream.send(PeerWire.handshake(infoHash: magnet.infoHash, peerId: peerId))
            let supportsExtensions = try PeerWire.parseHandshake(try await stream.receive(exactly: 68, timeout: 15), infoHash: magnet.infoHash)
            await swarm.recordHandshake()
            if supportsExtensions {
                let size = await swarm.metadataSizeIfKnown
                try await stream.send(PeerMessage.extended(id: 0, payload: PeerWire.extendedHandshake(metadataSize: size)).encoded())
            }
            try await stream.send(PeerMessage.interested.encoded())
            var choked = true
            var rawBits: Data?
            var haves: [Int] = []
            var bits: Bitfield?
            var metadataId: UInt8?
            var info: TorrentInfo?
            var lastUseful = Date()
            var lastSent = Date()
            while !Task.isCancelled {
                if await swarm.isComplete { break }
                if info == nil, let ready = await swarm.info {
                    info = ready
                    var b = Bitfield(data: rawBits ?? Data(), count: ready.pieceCount)
                    for h in haves { b[h] = true }
                    bits = b
                    haves = []
                }
                if let current = bits, info != nil {
                    if !choked, outstanding.count <= Self.pipeline / 2 {
                        let more = await swarm.assign(peer: pid, has: current, max: Self.pipeline - outstanding.count)
                        if !more.isEmpty {
                            var batch = Data()
                            for r in more { batch.append(PeerMessage.request(index: r.index, begin: r.begin, length: r.length).encoded()) }
                            try await stream.send(batch)
                            outstanding += more
                            lastSent = Date()
                        }
                    }
                } else if let id = metadataId, metadataPiece == nil, let piece = await swarm.nextMetadataPiece() {
                    metadataPiece = piece
                    try await stream.send(PeerMessage.extended(id: id, payload: PeerWire.metadataRequest(piece: piece)).encoded())
                    lastSent = Date()
                }
                // Connections that never give data (choking, lacking the pieces we want, not supporting metadata) make way for others
                if Date().timeIntervalSince(lastUseful) > (info == nil ? 45 : 75) { break }
                if Date().timeIntervalSince(lastSent) > 90 {
                    try await stream.send(PeerMessage.keepAlive.encoded())
                    lastSent = Date()
                }
                let length = Int(PeerWire.readBE32([UInt8](try await stream.receive(exactly: 4, timeout: 60)), 0))
                if length == 0 { continue }
                guard length <= PeerMessage.maxLength else { break }
                let message = try PeerMessage.decode(try await stream.receive(exactly: length, timeout: 60))
                switch message {
                case .choke:
                    choked = true
                    await swarm.release(peer: pid, outstanding)
                    outstanding = []
                case .unchoke:
                    choked = false
                case .have(let i):
                    if bits != nil { bits![i] = true } else { haves.append(i) }
                case .bitfield(let d):
                    if let count = bits?.count { bits = Bitfield(data: d, count: count) } else { rawBits = d }
                case .piece(let index, let begin, let block):
                    if let k = outstanding.firstIndex(where: { $0.index == index && $0.begin == begin }) { outstanding.remove(at: k) }
                    try await limiter?.throttleAsync(block.count)
                    lastUseful = Date()
                    useful = true
                    if let full = await swarm.deliver(peer: pid, index: index, begin: begin, block: block) {
                        guard await swarm.pieceHash(index) == TorrentInfo.sha1(full) else {
                            // Verification failed: the data is bad, re-download this piece
                            await swarm.pieceResult(index, ok: false)
                            continue
                        }
                        if let storage = await swarm.storage {
                            do {
                                try storage.write(piece: index, data: full)
                            } catch {
                                // A disk write failure isn't a data problem, and re-downloading would just fail repeatedly: record the error and stop the whole download
                                Log.error("BT write failed: \(error.localizedDescription)")
                                await swarm.pieceWriteFailed(index, message: TorrentStorage.writeFailureMessage(error))
                                throw error
                            }
                        }
                        await swarm.pieceResult(index, ok: true)
                    }
                case .extended(0, let payload):
                    if let (head, _) = try? Bencode.decodePrefix(payload) {
                        if let id = head["m"]?["ut_metadata"]?.int, id > 0, id < 256 { metadataId = UInt8(id) }
                        if let size = head["metadata_size"]?.int { await swarm.setMetadataSize(Int(size)) }
                        if info == nil {
                            Log.info("BT peer \(address): \(head["v"]?.string ?? "unknown client"), ut_metadata=\(metadataId.map { "\($0)" } ?? "none"), " +
                                     "metadata_size=\(head["metadata_size"]?.int ?? 0)")
                        }
                    }
                case .extended(PeerWire.localPexId, let payload):
                    let found = PeerWire.parsePex(payload)
                    if !found.isEmpty { await swarm.addPeers(found) }
                case .extended(PeerWire.localMetadataId, let payload):
                    switch try PeerWire.parseMetadataMessage(payload) {
                    case .data(let piece, let total, let data):
                        if total > 0 { await swarm.setMetadataSize(total) }
                        await swarm.metadataReceived(piece, data)
                        metadataPiece = nil
                        lastUseful = Date()
                        useful = true
                    case .reject(let piece):
                        Log.info("BT peer \(address) refused to provide torrent info (piece \(piece))")
                        await swarm.metadataRejected(piece)
                        metadataPiece = nil
                        metadataId = nil
                    case .request(let piece):
                        // We don't serve metadata
                        if let id = metadataId { try await stream.send(PeerMessage.extended(id: id, payload: PeerWire.metadataReject(piece: piece)).encoded()) }
                    }
                default:
                    break
                }
            }
        } catch {
            // Connection failed / dropped / timed out: switch to another peer
        }
        await swarm.release(peer: pid, outstanding)
        if let metadataPiece { await swarm.metadataRejected(metadataPiece) }
        await swarm.peerEnded(address, useful: useful)
    }

    static func unique(_ list: [String]) -> [String] {
        var seen = Set<String>()
        return list.filter { seen.insert($0).inserted }
    }
}

/// For the Resolve page: get torrent info and list files
public enum TorrentMetadata {
    /// onStatus reports connected / known peer counts, and peer-search diagnostics
    public static func fetch(_ magnet: MagnetLink, cacheDirectory: URL, extraTrackers: [String] = [],
                             network: TorrentNetwork = TorrentNetworks.system, client: HTTPClient = .shared,
                             onStatus: (@Sendable (Int, Int, String) -> Void)? = nil) async throws -> TorrentInfo {
        if let cached = TorrentMetadataCache.load(in: cacheDirectory, infoHash: magnet.infoHash) { return cached }
        let progress = TransferProgress(chunks: [], total: -1)
        let transfer = TorrentTransfer(magnet: magnet, selection: nil, workDir: cacheDirectory, cacheDir: cacheDirectory, progress: progress,
                                       network: network, client: client, extraTrackers: extraTrackers, metadataOnly: true)
        let reporter = Task {
            while !Task.isCancelled {
                let p = progress.peers
                onStatus?(p.connected, p.known, progress.note ?? "")
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        defer { reporter.cancel() }
        return try await transfer.fetchMetadata()
    }
}
