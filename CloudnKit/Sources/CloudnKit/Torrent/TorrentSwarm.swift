// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// Shared state of one BT download: metadata assembly, piece allocation, peer address pool. Each peer connection runs its own task, coordinated only here
actor TorrentSwarm {
    struct BlockRequest: Hashable, Sendable {
        let index: Int
        let begin: Int
        let length: Int
    }

    private struct ActivePiece {
        /// 0 not requested / 1 requested / 2 received
        var state: [UInt8]
        var requesters: [[Int]]
        var blocks: [Int: Data] = [:]
        var received = 0
        let size: Int
    }

    /// Cap on pieces being assembled at once (controls memory: each piece stays whole in memory until verified)
    static let maxActivePieces = 48
    static let maxMetadataSize = 64 * 1024 * 1024

    let infoHash: [UInt8]
    private let selection: [Int]?
    private let workRoot: URL
    private let stateURL: URL
    private let cacheDir: URL
    private let progress: TransferProgress
    private let metadataOnly: Bool

    private(set) var info: TorrentInfo?
    private(set) var storage: TorrentStorage?
    private var have = Bitfield(count: 0)
    private var needed: [Bool] = []
    private var remaining = 0
    private var order: [Int] = []
    private var orderPos = 0
    private var retry: [Int] = []
    private var active: [Int: ActivePiece] = [:]
    private var verifying = Set<Int>()
    private var verifiedBytes: Int64 = 0
    private var inflightBytes: Int64 = 0
    private(set) var neededBytes: Int64 = 0
    private var lastStateSave = Date.distantPast

    private var metadataSize = 0
    private var metadataPieces: [Int: Data] = [:]
    private var metadataRequested: [Int: Date] = [:]

    private var queue: [PeerAddress] = []
    private var seen = Set<PeerAddress>()
    private var connected = Set<PeerAddress>()
    private var failures: [PeerAddress: Int] = [:]
    private var nextPeer = 0
    // Diagnostics: which step can't find peers, visible in the UI and logs
    private var trackerOK = 0
    private var trackerFailed = 0
    private var dhtResponded = 0
    private var dhtLookups = 0
    private var handshakes = 0
    private(set) var trackers: [String]
    /// Errors re-downloading can't fix, such as disk write failures: once set, the whole download stops and reports this error
    private(set) var failure: String?

    init(infoHash: [UInt8], selection: [Int]?, trackers: [String], workRoot: URL, stateURL: URL,
         cacheDir: URL, progress: TransferProgress, metadataOnly: Bool) {
        self.infoHash = infoHash
        self.selection = selection
        self.trackers = trackers
        self.workRoot = workRoot
        self.stateURL = stateURL
        self.cacheDir = cacheDir
        self.progress = progress
        self.metadataOnly = metadataOnly
    }

    /// With metadata already available (cache / torrent file), set up the download plan directly
    func begin(with info: TorrentInfo?) throws {
        guard let info, self.info == nil else { return }
        do {
            try setupDownload(info)
        } catch {
            throw TransferError(TorrentStorage.writeFailureMessage(error), permanent: true)
        }
    }

    var isComplete: Bool {
        guard info != nil else { return false }
        return metadataOnly || remaining == 0
    }

    var pieceCount: Int? { info?.pieceCount }
    var connectedCount: Int { connected.count }
    var knownCount: Int { seen.count }
    var leftBytes: Int64 { info == nil ? 1 << 30 : max(0, neededBytes - verifiedBytes) }
    var downloadedBytes: Int64 { verifiedBytes }
    var metadataSizeIfKnown: Int? { info.map { $0.rawInfo.count } ?? (metadataSize > 0 ? metadataSize : nil) }

    // MARK: Set up the download plan once metadata is ready

    private func setupDownload(_ info: TorrentInfo) throws {
        self.info = info
        progress.setTitle(info.name)
        guard !metadataOnly else { return }
        let all = Set(info.files.map(\.id))
        let chosen = selection.map { Set($0).intersection(all) } ?? all
        needed = info.pieces(for: chosen)
        have = Bitfield(count: info.pieceCount)
        if let saved = TorrentResumeState.load(stateURL), Set(saved.selected) == chosen {
            have = Bitfield(data: saved.have, count: info.pieceCount)
        }
        neededBytes = 0
        verifiedBytes = 0
        remaining = 0
        var pending: [Int] = []
        for i in 0..<info.pieceCount where needed[i] {
            let size = Int64(info.pieceSize(i))
            neededBytes += size
            if have[i] { verifiedBytes += size } else { remaining += 1; pending.append(i) }
        }
        // Random order: different clients download different pieces, spreading the torrent's pieces more evenly and avoiding crowding on rare pieces
        order = pending.shuffled()
        orderPos = 0
        let storage = TorrentStorage(info: info, root: workRoot, selected: chosen)
        try storage.prepare()
        self.storage = storage
        progress.reset(chunks: [DownloadChunk(start: 0, end: max(0, neededBytes) - 1, received: verifiedBytes)], total: neededBytes)
        saveState(force: true)
    }

    // MARK: Metadata (BEP 9)

    func setMetadataSize(_ size: Int) {
        guard info == nil, metadataSize == 0, size > 0, size <= Self.maxMetadataSize else { return }
        metadataSize = size
    }

    /// Metadata pieces not yet received and not requested from anyone in the last 15 seconds
    func nextMetadataPiece(now: Date = Date()) -> Int? {
        guard info == nil, metadataSize > 0 else { return nil }
        let count = (metadataSize + PeerWire.metadataPieceSize - 1) / PeerWire.metadataPieceSize
        for i in 0..<count where metadataPieces[i] == nil {
            if let at = metadataRequested[i], now.timeIntervalSince(at) < 15 { continue }
            metadataRequested[i] = now
            return i
        }
        return nil
    }

    func metadataRejected(_ piece: Int) { metadataRequested[piece] = nil }

    func metadataReceived(_ piece: Int, _ data: Data) {
        guard info == nil, metadataSize > 0 else { return }
        let count = (metadataSize + PeerWire.metadataPieceSize - 1) / PeerWire.metadataPieceSize
        guard piece >= 0, piece < count else { return }
        let expected = piece == count - 1 ? metadataSize - piece * PeerWire.metadataPieceSize : PeerWire.metadataPieceSize
        guard data.count == expected else { metadataRequested[piece] = nil; return }
        metadataPieces[piece] = data
        guard metadataPieces.count == count else { return }
        let raw = (0..<count).reduce(into: Data()) { $0.append(metadataPieces[$1]!) }
        metadataPieces = [:]
        metadataRequested = [:]
        let parsed: TorrentInfo
        do {
            parsed = try TorrentInfo.parse(info: raw, expectedHash: infoHash)
        } catch {
            // Verification failed (someone sent bad data): request the whole thing again
            Log.error("BT metadata invalid: \(error.localizedDescription)")
            metadataSize = 0
            return
        }
        TorrentMetadataCache.save(parsed, in: cacheDir)
        Log.info("BT metadata ready: \(parsed.name), \(parsed.pieceCount) pieces, \(parsed.files.count) files")
        do {
            try setupDownload(parsed)
        } catch {
            // Failing to create files is a local storage problem (not bad metadata), so requesting metadata again won't help
            Log.error("BT failed to create files: \(error.localizedDescription)")
            failure = failure ?? TorrentStorage.writeFailureMessage(error)
        }
    }

    // MARK: Piece allocation

    func assign(peer: Int, has: Bitfield, max limit: Int) -> [BlockRequest] {
        guard let info, limit > 0 else { return [] }
        var out: [BlockRequest] = []
        // Fill in pieces being assembled first, to complete whole pieces for verification as soon as possible
        for index in active.keys.sorted() where has[index] {
            take(index, peer: peer, into: &out, limit: limit, info: info)
            if out.count >= limit { return out }
        }
        while out.count < limit, active.count < Self.maxActivePieces, let index = nextNewPiece(has) {
            let size = info.pieceSize(index)
            let blocks = (size + PeerWire.blockSize - 1) / PeerWire.blockSize
            active[index] = ActivePiece(state: [UInt8](repeating: 0, count: blocks), requesters: Array(repeating: [], count: blocks), size: size)
            take(index, peer: peer, into: &out, limit: limit, info: info)
        }
        if out.isEmpty {
            // Endgame: all remaining blocks are already being downloaded, so allow requesting the same block from another peer; whichever arrives first wins
            for index in active.keys.sorted() where has[index] {
                guard var p = active[index] else { continue }
                for b in p.state.indices where p.state[b] == 1 && !p.requesters[b].contains(peer) && p.requesters[b].count < 2 {
                    p.requesters[b].append(peer)
                    out.append(block(index, b, size: p.size))
                    if out.count >= limit { break }
                }
                active[index] = p
                if out.count >= limit { break }
            }
        }
        return out
    }

    private func take(_ index: Int, peer: Int, into out: inout [BlockRequest], limit: Int, info: TorrentInfo) {
        guard var p = active[index] else { return }
        for b in p.state.indices where p.state[b] == 0 {
            p.state[b] = 1
            p.requesters[b] = [peer]
            out.append(block(index, b, size: p.size))
            if out.count >= limit { break }
        }
        active[index] = p
    }

    private func block(_ index: Int, _ b: Int, size: Int) -> BlockRequest {
        let begin = b * PeerWire.blockSize
        return BlockRequest(index: index, begin: begin, length: min(PeerWire.blockSize, size - begin))
    }

    private func isFree(_ i: Int) -> Bool { !have[i] && active[i] == nil && !verifying.contains(i) }

    private func nextNewPiece(_ has: Bitfield) -> Int? {
        if let k = retry.firstIndex(where: { has[$0] && isFree($0) }) { return retry.remove(at: k) }
        while orderPos < order.count, !isFree(order[orderPos]) { orderPos += 1 }
        var j = orderPos
        while j < order.count {
            let i = order[j]
            if has[i] && isFree(i) { return i }
            j += 1
        }
        return nil
    }

    /// Connection dropped / choked: blocks not received go back to be allocated
    func release(peer: Int, _ blocks: [BlockRequest]) {
        for r in blocks {
            guard var p = active[r.index] else { continue }
            let b = r.begin / PeerWire.blockSize
            guard b < p.state.count, p.state[b] == 1 else { continue }
            p.requesters[b].removeAll { $0 == peer }
            if p.requesters[b].isEmpty { p.state[b] = 0 }
            active[r.index] = p
        }
    }

    /// Received a block; returns the full data when the whole piece is complete (the caller verifies and writes it outside the actor, then reports pieceResult)
    func deliver(peer: Int, index: Int, begin: Int, block data: Data) -> Data? {
        guard var p = active[index], begin % PeerWire.blockSize == 0 else { return nil }
        let b = begin / PeerWire.blockSize
        guard b < p.state.count, p.state[b] != 2, data.count == min(PeerWire.blockSize, p.size - begin) else { return nil }
        p.state[b] = 2
        p.requesters[b] = []
        p.blocks[b] = data
        p.received += 1
        inflightBytes += Int64(data.count)
        if p.received < p.state.count {
            active[index] = p
            reportProgress()
            return nil
        }
        active[index] = nil
        verifying.insert(index)
        var full = Data(capacity: p.size)
        for i in 0..<p.state.count { full.append(p.blocks[i]!) }
        inflightBytes -= Int64(p.size)
        return full
    }

    func pieceHash(_ index: Int) -> Data? { info?.pieceHashes[index] }

    func pieceResult(_ index: Int, ok: Bool) {
        verifying.remove(index)
        guard let info else { return }
        if ok {
            if !have[index] {
                have[index] = true
                remaining -= 1
                verifiedBytes += Int64(info.pieceSize(index))
            }
            saveState(force: remaining == 0)
        } else {
            Log.error("BT piece \(index) failed verification, re-downloading")
            retry.append(index)
        }
        reportProgress()
    }

    /// Verified but the disk write failed: the piece goes back to be downloaded, and the error is recorded so the whole download stops (most likely full storage, so re-downloading can't write either)
    func pieceWriteFailed(_ index: Int, message: String) {
        verifying.remove(index)
        if !have[index] { retry.append(index) }
        failure = failure ?? message
        reportProgress()
    }

    private func reportProgress() {
        progress.setReceived(0, min(neededBytes, verifiedBytes + inflightBytes))
    }

    private func saveState(force: Bool) {
        let now = Date()
        guard force || now.timeIntervalSince(lastStateSave) > 1 else { return }
        lastStateSave = now
        guard let info else { return }
        let all = Set(info.files.map(\.id))
        let chosen = selection.map { Set($0).intersection(all) } ?? all
        TorrentResumeState(have: have.data, selected: chosen.sorted()).save(stateURL)
    }

    func flush() { saveState(force: true) }

    // MARK: Peer address pool

    func addPeers(_ peers: [PeerAddress]) {
        for p in peers where !seen.contains(p) && seen.count < 5000 {
            seen.insert(p)
            queue.append(p)
        }
        progress.setPeers(connected.count, known: seen.count)
    }

    func addTrackers(_ list: [String]) {
        for t in list where !trackers.contains(t) { trackers.append(t) }
    }

    func takeConnectable(limit: Int) -> [PeerAddress] {
        var out: [PeerAddress] = []
        while connected.count < limit, !queue.isEmpty {
            let p = queue.removeFirst()
            guard !connected.contains(p) else { continue }
            connected.insert(p)
            out.append(p)
        }
        if !out.isEmpty { progress.setPeers(connected.count, known: seen.count) }
        return out
    }

    func recordTracker(ok: Bool) {
        if ok { trackerOK += 1 } else { trackerFailed += 1 }
        publishNote()
    }

    func recordDHT(_ responded: Int) {
        dhtResponded = max(dhtResponded, responded)
        dhtLookups += 1
        publishNote()
    }

    func recordHandshake() {
        handshakes += 1
        publishNote()
    }

    /// "Trackers 2/9 responding · DHT 35 nodes responded · 120 discovered · 8 handshaken"
    var statusNote: String {
        var parts: [String] = []
        if trackerOK + trackerFailed > 0 { parts.append("Trackers \(trackerOK)/\(trackerOK + trackerFailed) responding") }
        parts.append("DHT \(dhtResponded) nodes responded")
        parts.append("\(seen.count) discovered")
        parts.append("\(handshakes) handshaken")
        var note = parts.joined(separator: " · ")
        // Not even the bootstrap nodes responded: most likely the network or proxy (VPN) doesn't forward UDP
        if dhtLookups > 0 && dhtResponded == 0 { note += ". No DHT response; the network or proxy may not forward UDP. Try again with the proxy off" }
        return note
    }

    private func publishNote() { progress.setNote(statusNote) }

    func registerPeer() -> Int {
        nextPeer += 1
        return nextPeer
    }

    /// Connection ended: peers that contributed go back to the end of the queue to reconnect later; unreachable ones get at most one more try
    func peerEnded(_ address: PeerAddress, useful: Bool) {
        connected.remove(address)
        if useful {
            failures[address] = 0
            queue.append(address)
        } else {
            let n = (failures[address] ?? 0) + 1
            failures[address] = n
            if n < 2 { queue.append(address) }
        }
        progress.setPeers(connected.count, known: seen.count)
    }
}
