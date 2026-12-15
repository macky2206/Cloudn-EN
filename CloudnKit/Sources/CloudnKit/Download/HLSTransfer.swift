// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CommonCrypto)
import CommonCrypto
#endif

/// m3u8 playlist (only the parts needed for downloading are parsed)
struct M3U8 {
    struct Key: Equatable {
        let method: String
        let uri: String
        let iv: Data?
    }

    /// EXT-X-BYTERANGE: the segment is just part of a resource
    struct ByteRange: Equatable {
        let offset: Int64
        let length: Int64

        var header: String { "bytes=\(offset)-\(offset + length - 1)" }

        /// `n[@o]`; without o, continues from previousEnd (right after the previous segment of the same resource)
        static func parse(_ spec: String, previousEnd: Int64) -> ByteRange? {
            let parts = spec.trimmed.split(separator: "@", maxSplits: 1).map { String($0).trimmed }
            guard let length = parts.first.flatMap({ Int64($0) }), length > 0 else { return nil }
            let offset = parts.count > 1 ? Int64(parts[1]) : previousEnd
            // offset + length feed into calculations (Range header, next start): out-of-range numbers are treated as invalid to avoid overflow crashes
            guard let offset, offset >= 0, offset <= Int64.max - length else { return nil }
            return ByteRange(offset: offset, length: length)
        }
    }

    struct Segment {
        let url: String
        let key: Key?
        let sequence: Int
        var range: ByteRange? = nil
    }

    var variants: [(bandwidth: Int, url: String)] = []
    /// One-to-one with variants: the separate audio group this quality references (AUDIO attribute of EXT-X-STREAM-INF)
    var variantAudioGroups: [String?] = []
    /// Separate audio: group name → audio playlist URL (the DEFAULT=YES one when a group has several)
    var audioRenditions: [String: String] = [:]
    /// One-to-one with variants: the short side of RESOLUTION (e.g. 1280x720 → 720), 0 if absent
    var variantHeights: [Int] = []
    var segments: [Segment] = []
    var mapURL: String?
    /// BYTERANGE of the init segment (EXT-X-MAP)
    var mapRange: ByteRange?
    /// Sum of all segments' EXTINF durations (seconds)
    var totalDuration: Double = 0
    /// Has EXT-X-ENDLIST (VOD / ended)
    var hasEndList = false
    /// EXT-X-PLAYLIST-TYPE (VOD / EVENT), nil if absent
    var playlistType: String?
    /// Uses DRM like FairPlay (SAMPLE-AES, skd:// keys): no plaintext available, can't download
    var isDRMProtected = false

    var isMaster: Bool { !variants.isEmpty }
    /// Live: the media playlist has no end tag and doesn't declare VOD (only segments currently available can be downloaded)
    var isLive: Bool { !isMaster && !segments.isEmpty && !hasEndList && playlistType?.uppercased() != "VOD" }

    static let drmMessage = "This video uses DRM encryption and can't be downloaded"

    /// Whether this EXT-X-KEY / EXT-X-SESSION-KEY is DRM (FairPlay / Widevine / PlayReady, or SAMPLE-AES we can't decrypt)
    static func isDRMKey(_ line: String) -> Bool {
        let method = (attribute("METHOD", in: line) ?? "NONE").uppercased()
        if method == "NONE" { return false }
        let uri = (attribute("URI", in: line) ?? "").lowercased()
        let format = (attribute("KEYFORMAT", in: line) ?? "identity").lowercased()
        return method.hasPrefix("SAMPLE-AES") || method == "ISO-23001-7" || uri.hasPrefix("skd://")
            || (format != "identity" && !format.isEmpty)
    }

    static func parse(_ text: String, baseURL: String) -> M3U8 {
        var playlist = M3U8()
        var key: Key?
        var sequence = 0
        var pendingBandwidth: Int?
        var pendingAudio: String?
        var pendingHeight = 0
        var defaultAudio = Set<String>()
        var pendingRange: String?
        // The previous segment with BYTERANGE: (resource URL, position after its end)
        var lastRange: (url: String, end: Int64)?
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmed
            if line.isEmpty { continue }
            if line.hasPrefix("#EXT-X-STREAM-INF") {
                pendingBandwidth = Int(attribute("BANDWIDTH", in: line) ?? "") ?? 0
                pendingAudio = attribute("AUDIO", in: line)
                let size = (attribute("RESOLUTION", in: line) ?? "").lowercased().split(separator: "x").compactMap { Int($0) }
                pendingHeight = size.count == 2 ? min(size[0], size[1]) : 0
            } else if line.hasPrefix("#EXTINF:") {
                let value = line.dropFirst("#EXTINF:".count).split(separator: ",").first.map(String.init) ?? ""
                // "inf" / "nan" / huge numbers would crash later integer conversion: only accumulate finite non-negative durations
                if let d = Double(value.trimmed), d.isFinite, d >= 0, d < 1e9 { playlist.totalDuration += d }
            } else if line.hasPrefix("#EXT-X-MEDIA:") {
                guard attribute("TYPE", in: line) == "AUDIO", let group = attribute("GROUP-ID", in: line),
                      let uri = attribute("URI", in: line) else { continue }
                let isDefault = attribute("DEFAULT", in: line) == "YES"
                if playlist.audioRenditions[group] == nil || (isDefault && !defaultAudio.contains(group)) {
                    playlist.audioRenditions[group] = resolve(uri, base: baseURL)
                }
                if isDefault { defaultAudio.insert(group) }
            } else if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                sequence = max(0, Int(String(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)).trimmed) ?? 0)
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                pendingRange = String(line.dropFirst("#EXT-X-BYTERANGE:".count))
            } else if line.hasPrefix("#EXT-X-ENDLIST") {
                playlist.hasEndList = true
            } else if line.hasPrefix("#EXT-X-PLAYLIST-TYPE:") {
                playlist.playlistType = String(line.dropFirst("#EXT-X-PLAYLIST-TYPE:".count)).trimmed
            } else if line.hasPrefix("#EXT-X-SESSION-KEY") {
                if isDRMKey(line) { playlist.isDRMProtected = true }
            } else if line.hasPrefix("#EXT-X-KEY") {
                if isDRMKey(line) { playlist.isDRMProtected = true }
                let method = attribute("METHOD", in: line) ?? "NONE"
                if method == "NONE" {
                    key = nil
                } else {
                    let iv = attribute("IV", in: line).flatMap { hexData($0) }
                    key = Key(method: method, uri: resolve(attribute("URI", in: line) ?? "", base: baseURL), iv: iv)
                }
            } else if line.hasPrefix("#EXT-X-MAP") {
                if let uri = attribute("URI", in: line) { playlist.mapURL = resolve(uri, base: baseURL) }
                playlist.mapRange = attribute("BYTERANGE", in: line).flatMap { ByteRange.parse($0, previousEnd: 0) }
            } else if line.hasPrefix("#") {
                continue
            } else if let bw = pendingBandwidth {
                playlist.variants.append((bw, resolve(line, base: baseURL)))
                playlist.variantAudioGroups.append(pendingAudio)
                playlist.variantHeights.append(pendingHeight)
                pendingHeight = 0
                pendingBandwidth = nil
                pendingAudio = nil
            } else {
                let url = resolve(line, base: baseURL)
                var range: ByteRange?
                if let spec = pendingRange {
                    // Without a start, continue right after the previous segment of the same resource
                    let previousEnd = lastRange.flatMap { $0.url == url ? $0.end : nil } ?? 0
                    range = ByteRange.parse(spec, previousEnd: previousEnd)
                    if let range { lastRange = (url, range.offset + range.length) }
                }
                pendingRange = nil
                playlist.segments.append(Segment(url: url, key: key, sequence: sequence, range: range))
                sequence &+= 1
            }
        }
        return playlist
    }

    /// The highest-bitrate quality and the separate audio it references (nil if none)
    var bestVariant: (url: String, audio: String?)? {
        guard let i = variants.indices.max(by: { variants[$0].bandwidth < variants[$1].bandwidth }) else { return nil }
        let group = i < variantAudioGroups.count ? variantAudioGroups[i] : nil
        return (variants[i].url, group.flatMap { audioRenditions[$0] })
    }

    static func attribute(_ name: String, in line: String) -> String? {
        if let quoted = Rx(Rx.escape(name) + #"="([^"]*)""#).first(in: line) { return quoted }
        return Rx(#"(?:^|[:,])"# + Rx.escape(name) + #"=([^,]*)"#).first(in: line)
    }

    static func resolve(_ uri: String, base: String) -> String {
        VideoHTTP.absolutize(base: base, uri)
    }

    static func hexData(_ hex: String) -> Data? {
        var s = hex.lowercased()
        if s.hasPrefix("0x") { s.removeFirst(2) }
        guard s.count % 2 == 0 else { return nil }
        var data = Data()
        var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            guard let b = UInt8(s[i..<j], radix: 16) else { return nil }
            data.append(b)
            i = j
        }
        return data
    }
}

/// HLS download: segments downloaded concurrently into the work directory, concatenated in order when done; fMP4 (with EXT-X-MAP) outputs .mp4, otherwise .ts
struct HLSTransfer {
    let url: String
    let headers: [String: String]
    let workDir: URL
    let progress: TransferProgress
    let connections: Int
    let retryCount: Int
    let client: HTTPClient
    var limiter: RateLimiter?

    /// Download result: the video (or muxed audio/video) file, plus the separate audio file (if any)
    struct Output {
        let video: URL
        let audio: URL?
    }

    /// Returns the concatenated file. When the master playlist's highest quality has separate audio (Reddit, Vimeo, etc.), the audio is downloaded too and handed to the caller to merge
    func run() async throws -> Output {
        var playlist = try await load(url)
        var audioURL: String?
        if playlist.isMaster {
            if playlist.isDRMProtected { throw TransferError(M3U8.drmMessage, permanent: true) }
            guard let best = playlist.bestVariant else { throw TransferError("The playlist is empty") }
            audioURL = best.audio
            playlist = try await load(best.url)
        }
        guard !playlist.segments.isEmpty else { throw TransferError("The playlist has no segments") }
        if playlist.isDRMProtected { throw TransferError(M3U8.drmMessage, permanent: true) }
        var audioPlaylist: M3U8?
        if let audioURL, let list = try? await load(audioURL), !list.segments.isEmpty {
            if list.isDRMProtected { throw TransferError(M3U8.drmMessage, permanent: true) }
            audioPlaylist = list
        }
        if playlist.isLive {
            // Live streams have no end: only segments in the current playlist can be downloaded
            Log.info("m3u8 has no EXT-X-ENDLIST; treating as a live stream and downloading only the \(playlist.segments.count) segments currently available")
            progress.setNote("Live stream: downloading only the currently available segments (about \(Int(saturating: playlist.totalDuration)) s)")
        }

        let fm = FileManager.default
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        let audioDir = workDir.appendingPathComponent("audio", isDirectory: true)
        if audioPlaylist != nil { try fm.createDirectory(at: audioDir, withIntermediateDirectories: true) }
        let total = playlist.segments.count + (audioPlaylist?.segments.count ?? 0)
        // Resume: downloaded segments (including those already concatenated into the output) count toward number and bytes
        let videoDone = existing(playlist, in: workDir, name: "output")
        let audioDone = audioPlaylist.map { existing($0, in: audioDir, name: "audio") } ?? (count: 0, bytes: 0)
        progress.setSegments(done: videoDone.count + audioDone.count, total: total, bytes: videoDone.bytes + audioDone.bytes)

        let video = try await download(playlist, in: workDir, name: "output")
        guard let audioPlaylist else { return Output(video: video, audio: nil) }
        let audio = try await download(audioPlaylist, in: audioDir, name: "audio")
        return Output(video: video, audio: audio)
    }

    /// Progress concatenated into the output file: the first count segments, the first length bytes of the output. After pausing, concatenation continues from here next time
    struct AppendState: Equatable {
        var count = 0
        var length: Int64 = 0

        static func url(in dir: URL, name: String) -> URL { dir.appendingPathComponent(name + ".appended") }

        static func load(in dir: URL, name: String) -> AppendState {
            guard let text = try? String(contentsOf: url(in: dir, name: name), encoding: .utf8) else { return AppendState() }
            let parts = text.split(separator: " ").compactMap { Int64(String($0).trimmed) }
            guard parts.count == 2, parts[0] >= 0, parts[1] >= 0 else { return AppendState() }
            return AppendState(count: Int(parts[0]), length: parts[1])
        }

        func save(in dir: URL, name: String) throws {
            try Data("\(count) \(length)".utf8).write(to: Self.url(in: dir, name: name), options: .atomic)
        }
    }

    private func outputURL(_ playlist: M3U8, in dir: URL, name: String) -> URL {
        dir.appendingPathComponent(name + (playlist.mapURL != nil ? ".mp4" : ".ts"))
    }

    /// Last concatenation progress; discarded and restarted if the output file is shorter than recorded (deleted / modified) or the segment count doesn't match
    private func appendState(_ playlist: M3U8, in dir: URL, name: String) -> AppendState {
        let state = AppendState.load(in: dir, name: name)
        guard state.count > 0 else { return AppendState() }
        let size = DownloadEngine.size(of: outputURL(playlist, in: dir, name: name)) ?? -1
        guard state.count <= playlist.segments.count, size >= state.length else { return AppendState() }
        return state
    }

    /// Segments and bytes done when resuming (concatenated into the output + still in the work directory)
    private func existing(_ playlist: M3U8, in dir: URL, name: String) -> (count: Int, bytes: Int64) {
        let state = appendState(playlist, in: dir, name: name)
        var count = state.count
        var bytes = state.length
        for i in playlist.segments.indices where i >= state.count {
            if let size = DownloadEngine.size(of: segmentURL(i, in: dir)) {
                count += 1
                bytes += size
            }
        }
        return (count, bytes)
    }

    /// Download all segments of one media playlist concurrently and concatenate in order; fMP4 outputs .mp4, otherwise .ts.
    /// Segments concatenated into the output are deleted right away, so the whole process takes only about one video's worth of space
    private func download(_ playlist: M3U8, in dir: URL, name: String) async throws -> URL {
        let fm = FileManager.default
        let segments = playlist.segments
        let output = outputURL(playlist, in: dir, name: name)
        var state = appendState(playlist, in: dir, name: name)
        if state.count == segments.count { return output }

        var keys: [String: Data] = [:]
        for uri in Set(segments[state.count...].compactMap { $0.key?.uri }) {
            let r = try await client.send(.get(uri, headers: headers.sortedPairs))
            guard r.isSuccess, r.body.count == 16 else { throw TransferError("Failed to get the video key") }
            keys[uri] = r.body
        }

        // Plain TS segments (no fMP4 init segment, no audio-only / fMP4 file types): each one is checked and cleaned before it's kept
        let ts = playlist.mapURL == nil
        let pending = segments.indices.filter { $0 >= state.count && !fm.fileExists(atPath: segmentURL($0, in: dir).path) }
        try await withThrowingTaskGroup(of: Void.self) { group in
            var iterator = pending.makeIterator()
            for _ in 0..<max(1, min(connections, 6, pending.count)) {
                guard let i = iterator.next() else { break }
                group.addTask { try await self.fetchSegment(i, segments[i], keys: keys, dir: dir, ts: ts) }
            }
            while try await group.next() != nil {
                if let i = iterator.next() { group.addTask { try await self.fetchSegment(i, segments[i], keys: keys, dir: dir, ts: ts) } }
            }
        }

        if state.count == 0 {
            _ = fm.createFile(atPath: output.path, contents: nil)
        }
        let out = try FileHandle(forWritingTo: output)
        defer { try? out.close() }
        if state.count == 0 {
            if let map = playlist.mapURL {
                var mapHeaders = headers.sortedPairs
                if let range = playlist.mapRange { mapHeaders.append(("Range", range.header)) }
                let r = try await client.send(.get(map, headers: mapHeaders))
                guard r.isSuccess else { throw TransferError("Failed to get the init segment") }
                let body = try Self.slice(r.body, status: r.status, range: playlist.mapRange)
                try out.write(contentsOf: body)
                state.length = Int64(body.count)
            }
        } else {
            // Interrupted halfway through concatenating last time: truncate whatever was written beyond the record
            try out.truncate(atOffset: UInt64(state.length))
            try out.seek(toOffset: UInt64(state.length))
        }
        for i in state.count..<segments.count {
            // Stop concatenating after pausing (the next round continues; two rounds never write the same file at once)
            try Task.checkCancellation()
            let segment = segmentURL(i, in: dir)
            let data = try Data(contentsOf: segment)
            try out.write(contentsOf: data)
            state.count = i + 1
            state.length += Int64(data.count)
            try state.save(in: dir, name: name)
            try? fm.removeItem(at: segment)
        }
        return output
    }

    /// Segments with BYTERANGE: use 206 directly; when the server ignores Range and returns the whole resource (200), cut this part out of it
    static func slice(_ body: Data, status: Int, range: M3U8.ByteRange?) throws -> Data {
        guard let range else { return body }
        if status == 206 {
            guard Int64(body.count) >= range.length else { throw TransferError("Incomplete segment data") }
            return body.count == Int(range.length) ? body : body.prefix(Int(range.length))
        }
        guard Int64(body.count) >= range.offset + range.length else { throw TransferError("Incomplete segment data") }
        let start = body.startIndex + Int(range.offset)
        return body.subdata(in: start ..< start + Int(range.length))
    }

    private func load(_ url: String) async throws -> M3U8 {
        let r = try await client.send(.get(url, headers: headers.sortedPairs))
        guard r.isSuccess else { throw TransferError(RangeTransfer.statusMessage(r.status)) }
        let text = r.text
        guard text.contains("#EXTM3U") else { throw TransferError("Not a valid m3u8 playlist") }
        return M3U8.parse(text, baseURL: r.url)
    }

    private func segmentURL(_ i: Int, in dir: URL) -> URL {
        dir.appendingPathComponent(String(format: "seg_%05d.bin", i))
    }

    private func fetchSegment(_ index: Int, _ segment: M3U8.Segment, keys: [String: Data], dir: URL, ts: Bool) async throws {
        var attempt = 0
        var requestHeaders = headers.sortedPairs
        if let range = segment.range { requestHeaders.append(("Range", range.header)) }
        while true {
            do {
                let r = try await client.send(HTTPRequest(url: segment.url, headers: requestHeaders, timeout: 60))
                guard r.isSuccess else {
                    throw TransferError(status: r.status, retryAfter: RetryPolicy.parseRetryAfter(r.header("retry-after")))
                }
                try await limiter?.throttleAsync(r.body.count)
                var data = try Self.slice(r.body, status: r.status, range: segment.range)
                if let key = segment.key {
                    guard key.method == "AES-128", let k = keys[key.uri] else { throw TransferError("Unsupported encryption method \(key.method)") }
                    data = try Self.decrypt(data, key: k, iv: key.iv ?? Self.sequenceIV(segment.sequence))
                }
                if ts && Self.looksLikeTS(segment.url) {
                    // An error page, a cut-off body or a fake image header saved as a segment shows up as a broken spot in the video
                    guard let aligned = Self.alignTS(data) else { throw TransferError("A video segment isn't valid video data") }
                    if aligned.truncated && attempt < retryCount { throw TransferError("A video segment arrived incomplete") }
                    data = aligned.data
                }
                // A paused round doesn't write to disk anymore; atomic writes use their own unique temp file, so two rounds never write the same .tmp on quick pause / resume
                if Task.isCancelled { throw CancellationError() }
                try data.write(to: segmentURL(index, in: dir), options: .atomic)
                progress.segmentFinished(bytes: Int64(data.count))
                return
            } catch let e as TransferError where e.permanent {
                throw e
            } catch {
                if Task.isCancelled { throw CancellationError() }
                if DiskSpace.isOutOfSpace(error) { throw TransferError(DiskSpace.writeFailedMessage, permanent: true) }
                attempt += 1
                if attempt > retryCount { throw error }
                // Exponential backoff (capped at 30 seconds); follow Retry-After for 429 / 503 when present
                try await RetryPolicy.sleep(attempt: attempt, retryAfter: (error as? TransferError)?.retryAfter)
            }
        }
    }

    /// Segment file types that aren't TS (audio-only, fMP4, subtitles): left as they are
    static func looksLikeTS(_ url: String) -> Bool {
        let ext = ((URL(string: url)?.path ?? "") as NSString).pathExtension.lowercased()
        return !["aac", "mp3", "ac3", "ec3", "eac3", "m4s", "mp4", "m4a", "m4v", "cmfv", "cmfa", "vtt", "webvtt"].contains(ext)
    }

    /// Find where 188-byte TS packets start (some CDNs put a fake PNG/JPEG header in front) and drop a partial packet at the end.
    /// nil when no run of packets is found (an error page, not video); truncated when the end was cut off
    static func alignTS(_ data: Data) -> (data: Data, truncated: Bool)? {
        let bytes = [UInt8](data)
        let packet = 188
        for k in 0..<min(bytes.count, 64 * 1024) where bytes[k] == 0x47 {
            let packets = (bytes.count - k) / packet
            guard packets > 0, (0..<min(packets, 3)).allSatisfy({ bytes[k + $0 * packet] == 0x47 }) else { continue }
            let whole = packets * packet
            return (Data(bytes[k ..< k + whole]), bytes.count - k != whole)
        }
        return nil
    }

    static func sequenceIV(_ sequence: Int) -> Data {
        var iv = Data(count: 16)
        var n = UInt64(truncatingIfNeeded: sequence).bigEndian
        withUnsafeBytes(of: &n) { iv.replaceSubrange(8..<16, with: $0) }
        return iv
    }

    static func decrypt(_ data: Data, key: Data, iv: Data) throws -> Data {
        #if canImport(CommonCrypto)
        var out = Data(count: data.count + kCCBlockSizeAES128)
        var outLength = 0
        let outCapacity = out.count
        let status = out.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { inPtr in
                key.withUnsafeBytes { keyPtr in
                    iv.withUnsafeBytes { ivPtr in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                keyPtr.baseAddress, key.count, ivPtr.baseAddress, inPtr.baseAddress, data.count,
                                outPtr.baseAddress, outCapacity, &outLength)
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw TransferError("Failed to decrypt the video segment") }
        return out.prefix(outLength)
        #else
        throw TransferError("AES-128 decryption isn't supported on this platform")
        #endif
    }
}
