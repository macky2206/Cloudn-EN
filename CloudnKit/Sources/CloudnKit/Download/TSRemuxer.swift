// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// Lossless MPEG-TS → MP4 remux (no re-encoding, pure Swift, works on Linux / iOS / macOS).
///
/// Concatenated HLS TS segments form a `.ts` that Photos / Files mostly can't play; this moves its video (H.264 / HEVC) and audio (AAC ADTS)
/// unchanged into a standard (non-fragmented) MP4:
/// - Streams the TS (188-byte packets, synced on 0x47), parses PAT / PMT, reassembles PES by PID; handles 33-bit PTS / DTS wraparound.
/// - Video: splits NALs at Annex-B start codes, drops AUD / filler and parameter sets identical to the sample description, converting to 4-byte length-prefixed samples;
///   SPS / PPS (plus VPS for HEVC) go into avcC / hvcC, and width/height are parsed from the SPS.
/// - Audio: strips ADTS headers to get raw AAC frames, generates a 2-byte AudioSpecificConfig for esds; 1024 samples per frame.
/// - Output layout: ftyp → free(8) → mdat → moov. Samples are written to mdat while parsing; only sample tables and the current PES stay in memory,
///   so multi-GB TS files are never read whole into memory; when mdat exceeds 4GB the preceding free is rewritten into a 64-bit largesize header.
/// - Timeline: video timescale 90000, audio uses its sample rate. The earliest presentation time across all tracks is time 0;
///   when the first video PTS ≠ first DTS (B-frames), elst's media_time skips the CTS offset, and tracks starting after time 0 get an empty edit in front,
///   so audio and video align by PTS.
///
/// Limitations: only the first video and first AAC of the first program; PAT / PMT must fit in a single TS packet (always true for HLS);
/// when video DTS goes backwards or jumps more than 10 seconds (HLS discontinuity), it's placed right after the previous frame; audio is laid out continuously by frame count without filling gaps;
/// streams with multiple video access units in one PES, or multiple raw_data_blocks in one ADTS frame, aren't supported;
/// parameter sets for mid-stream resolution changes stay in the samples (strict avc1 / hvc1 players may reject them).
public enum TSRemuxer {
    /// Remux the video track of `ts` (and its own AAC when there's no separate audio file) into `output`.
    /// `audio` is the TS of a separate audio track from the master playlist; its AAC is taken and aligned with the video by each one's PTS relative to the earliest time.
    /// `shouldCancel` is checked before reading each batch of data; when it returns true, CancellationError is thrown and the unfinished output deleted (for pausing / deleting tasks).
    public static func remux(video ts: URL, audio: URL? = nil, to output: URL, shouldCancel: () -> Bool = { false }) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: output)
        guard fm.createFile(atPath: output.path, contents: nil) else { throw TransferError("Can't create the MP4 file") }
        let handle = try FileHandle(forWritingTo: output)
        var succeeded = false
        defer {
            try? handle.close()
            if !succeeded { try? fm.removeItem(at: output) }
        }

        let sink = MP4SampleSink(handle: handle)
        try sink.writeHeader()
        let clock = TSClock()
        let videoTrack = VideoTrackBuilder()
        let audioTrack = AudioTrackBuilder()
        let ownAudio: AudioTrackBuilder? = audio == nil ? audioTrack : nil
        try TSDemuxer(url: ts, video: videoTrack, audio: ownAudio, clock: clock, sink: sink).run(shouldCancel: shouldCancel)
        try videoTrack.finish(clock: clock, sink: sink)
        if let audio {
            try TSDemuxer(url: audio, video: nil, audio: audioTrack, clock: clock, sink: sink).run(shouldCancel: shouldCancel)
        }
        if shouldCancel() { throw CancellationError() }
        let hasVideo = videoTrack.sampleCount > 0
        let hasAudio = audioTrack.sampleCount > 0 && audioTrack.config != nil
        guard hasVideo || hasAudio else { throw TransferError("The TS has no H.264 / HEVC / AAC data to remux") }

        try sink.finishMdat()
        let moov = MP4Builder.moov(video: hasVideo ? videoTrack : nil, audio: hasAudio ? audioTrack : nil)
        try sink.handle.write(contentsOf: Data(moov))
        succeeded = true
    }
}

// MARK: - Timestamps

/// Wraparound handling for 33-bit 90kHz timestamps; `anchor` is the first timestamp seen in the whole remux, and every track unwraps relative to it,
/// so the video file and a separate audio file stay aligned across wraparound
final class TSClock {
    static let period: Int64 = 1 << 33
    private(set) var anchor: Int64?

    /// Reference for unwrapping a track's first timestamp: the anchor if there is one, otherwise itself as the anchor
    func reference(for raw: Int64) -> Int64 {
        if let anchor { return anchor }
        anchor = raw
        return raw
    }

    /// Unwrap the 33-bit raw value `raw` to the cycle closest to `ref`
    static func unwrap(_ raw: Int64, near ref: Int64) -> Int64 {
        let half = period / 2
        var value = raw + ((ref >> 33) << 33)
        if value - ref > half {
            value -= period
        } else if ref - value > half {
            value += period
        }
        return value
    }
}

// MARK: - Output

/// Sample table: each sample's size, and the file offsets of samples merged into chunks. Consecutive samples written by the same track go into one chunk
struct MP4SampleTable {
    var sizes: [UInt32] = []
    var chunkOffsets: [UInt64] = []
    var chunkCounts: [UInt32] = []
    private var nextOffset: UInt64 = .max

    var count: Int { sizes.count }

    mutating func add(offset: UInt64, size: Int) {
        if offset == nextOffset, !chunkCounts.isEmpty {
            chunkCounts[chunkCounts.count - 1] += 1
        } else {
            chunkOffsets.append(offset)
            chunkCounts.append(1)
        }
        sizes.append(UInt32(clamping: size))
        nextOffset = offset + UInt64(size)
    }
}

/// Writes the MP4 sequentially: ftyp + free + mdat header → sample data (with a 1MB write buffer) → backfill the mdat size
final class MP4SampleSink {
    let handle: FileHandle
    private var buffer: [UInt8] = []
    /// Total bytes written (including the buffer), i.e. the file offset of the next byte
    private(set) var offset: UInt64 = 0
    /// ftyp is 32 bytes, followed by an 8-byte free, then the 8-byte mdat header
    static let ftypSize: UInt64 = 32
    static let payloadStart: UInt64 = 48
    private static let flushThreshold = 1 << 20

    init(handle: FileHandle) {
        self.handle = handle
        buffer.reserveCapacity(Self.flushThreshold + 65536)
    }

    func writeHeader() throws {
        var w = ByteWriter()
        let s = w.begin("ftyp")
        w.fourcc("isom")
        w.u32(512)
        w.fourcc("isom")
        w.fourcc("iso2")
        w.fourcc("avc1")
        w.fourcc("mp41")
        w.end(s)
        // Placeholder: when mdat is at most 4GB, free stays and mdat uses a 32-bit size; when larger, these 16 bytes are rewritten into a 64-bit mdat header
        w.u32(8)
        w.fourcc("free")
        w.u32(0)
        w.fourcc("mdat")
        try write(w.bytes)
    }

    func write(_ bytes: [UInt8]) throws {
        buffer.append(contentsOf: bytes)
        offset += UInt64(bytes.count)
        if buffer.count >= Self.flushThreshold { try flush() }
    }

    func write(_ bytes: ArraySlice<UInt8>) throws {
        buffer.append(contentsOf: bytes)
        offset += UInt64(bytes.count)
        if buffer.count >= Self.flushThreshold { try flush() }
    }

    func flush() throws {
        guard !buffer.isEmpty else { return }
        try handle.write(contentsOf: Data(buffer))
        buffer.removeAll(keepingCapacity: true)
    }

    /// Backfill the mdat size and move the file pointer back to the end to append moov
    func finishMdat() throws {
        try flush()
        let payload = offset - Self.payloadStart
        var w = ByteWriter()
        if payload + 8 <= UInt64(UInt32.max) {
            w.u32(UInt32(payload + 8))
            try handle.seek(toOffset: Self.ftypSize + 8)
        } else {
            w.u32(1)
            w.fourcc("mdat")
            w.u64(payload + 16)
            try handle.seek(toOffset: Self.ftypSize)
        }
        try handle.write(contentsOf: Data(w.bytes))
        _ = try handle.seekToEnd()
    }
}

/// Big-endian byte writer; boxes backfill their length via begin / end
struct ByteWriter {
    var bytes: [UInt8] = []

    mutating func u8(_ v: UInt8) { bytes.append(v) }

    mutating func u16(_ v: UInt16) {
        bytes.append(UInt8(truncatingIfNeeded: v >> 8))
        bytes.append(UInt8(truncatingIfNeeded: v))
    }

    mutating func u24(_ v: UInt32) {
        bytes.append(UInt8(truncatingIfNeeded: v >> 16))
        bytes.append(UInt8(truncatingIfNeeded: v >> 8))
        bytes.append(UInt8(truncatingIfNeeded: v))
    }

    mutating func u32(_ v: UInt32) {
        bytes.append(UInt8(truncatingIfNeeded: v >> 24))
        bytes.append(UInt8(truncatingIfNeeded: v >> 16))
        bytes.append(UInt8(truncatingIfNeeded: v >> 8))
        bytes.append(UInt8(truncatingIfNeeded: v))
    }

    mutating func u64(_ v: UInt64) {
        u32(UInt32(truncatingIfNeeded: v >> 32))
        u32(UInt32(truncatingIfNeeded: v))
    }

    mutating func i32(_ v: Int32) { u32(UInt32(bitPattern: v)) }

    mutating func zeros(_ n: Int) { bytes.append(contentsOf: [UInt8](repeating: 0, count: n)) }

    mutating func append(_ b: [UInt8]) { bytes.append(contentsOf: b) }

    mutating func fourcc(_ s: String) {
        let code = Array(s.utf8)
        precondition(code.count == 4, "fourcc must be 4 bytes")
        bytes.append(contentsOf: code)
    }

    /// Start a box, returning its start position
    mutating func begin(_ type: String) -> Int {
        let start = bytes.count
        u32(0)
        fourcc(type)
        return start
    }

    /// Start a FullBox (version + flags)
    mutating func beginFull(_ type: String, version: UInt8 = 0, flags: UInt32 = 0) -> Int {
        let start = begin(type)
        u8(version)
        u24(flags)
        return start
    }

    /// End a box: backfill its length
    mutating func end(_ start: Int) {
        let size = UInt32(clamping: bytes.count - start)
        bytes[start] = UInt8(truncatingIfNeeded: size >> 24)
        bytes[start + 1] = UInt8(truncatingIfNeeded: size >> 16)
        bytes[start + 2] = UInt8(truncatingIfNeeded: size >> 8)
        bytes[start + 3] = UInt8(truncatingIfNeeded: size)
    }
}

// MARK: - TS demuxing

/// A PES being assembled on one PID
final class PESBuffer {
    var data: [UInt8] = []
    var active = false
}

/// Streams a TS file, handing the selected video / audio PES to the matching tracks
final class TSDemuxer {
    private let url: URL
    private let video: VideoTrackBuilder?
    private let audio: AudioTrackBuilder?
    private let clock: TSClock
    private let sink: MP4SampleSink
    private var pmtPID: Int?
    private var pmtParsed = false
    private var videoPID: Int?
    private var audioPID: Int?
    private let videoPES = PESBuffer()
    private let audioPES = PESBuffer()

    static let packetSize = 188

    init(url: URL, video: VideoTrackBuilder?, audio: AudioTrackBuilder?, clock: TSClock, sink: MP4SampleSink) {
        self.url = url
        self.video = video
        self.audio = audio
        self.clock = clock
        self.sink = sink
    }

    func run(shouldCancel: () -> Bool = { false }) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = Self.packetSize
        let chunk = size * 4096
        var buf: [UInt8] = []
        var pos = 0
        var eof = false
        while true {
            if buf.count - pos < size + 1 && !eof {
                // Check for cancellation once per batch read (about 770KB)
                if shouldCancel() { throw CancellationError() }
                let data = try file.read(upToCount: chunk) ?? Data()
                if data.isEmpty {
                    eof = true
                } else {
                    buf.removeSubrange(0..<pos)
                    pos = 0
                    buf.append(contentsOf: data)
                }
                continue
            }
            if buf.count - pos < size { break }
            // Lost sync: search byte by byte for 0x47, and the next packet must also start with 0x47 (except at end of file)
            if buf[pos] != 0x47 || (pos + size < buf.count && buf[pos + size] != 0x47) {
                pos += 1
                continue
            }
            try packet(buf, at: pos)
            pos += size
        }
        try complete(videoPES, isVideo: true)
        try complete(audioPES, isVideo: false)
    }

    private func packet(_ b: [UInt8], at s: Int) throws {
        let b1 = b[s + 1]
        if b1 & 0x80 != 0 { return }  // transport_error_indicator
        let pusi = b1 & 0x40 != 0
        let pid = (Int(b1 & 0x1F) << 8) | Int(b[s + 2])
        let control = (b[s + 3] >> 4) & 0x03
        guard control == 1 || control == 3 else { return }  // no payload
        var start = s + 4
        if control == 3 { start += 1 + Int(b[s + 4]) }
        let end = s + Self.packetSize
        guard start < end else { return }
        let payload = b[start..<end]

        if pid == 0 {
            if pusi && pmtPID == nil { parsePAT(Array(payload)) }
            return
        }
        if let pmt = pmtPID, pid == pmt {
            if pusi && !pmtParsed { parsePMT(Array(payload)) }
            return
        }
        if let v = videoPID, pid == v {
            try feed(videoPES, payload, pusi: pusi, isVideo: true)
        } else if let a = audioPID, pid == a {
            try feed(audioPES, payload, pusi: pusi, isVideo: false)
        }
    }

    /// PAT: take the first program's PMT PID
    private func parsePAT(_ p: [UInt8]) {
        guard !p.isEmpty else { return }
        let i = 1 + Int(p[0])
        guard i + 8 <= p.count, p[i] == 0x00 else { return }
        let sectionLength = (Int(p[i + 1] & 0x0F) << 8) | Int(p[i + 2])
        let end = min(i + 3 + sectionLength - 4, p.count)
        var j = i + 8
        while j + 4 <= end {
            let program = (Int(p[j]) << 8) | Int(p[j + 1])
            let pid = (Int(p[j + 2] & 0x1F) << 8) | Int(p[j + 3])
            if program != 0 {
                pmtPID = pid
                return
            }
            j += 4
        }
    }

    /// PMT: the first H.264 (0x1B) / HEVC (0x24) video and first AAC ADTS (0x0F) audio; others (ID3 0x15 etc.) ignored
    private func parsePMT(_ p: [UInt8]) {
        guard !p.isEmpty else { return }
        let i = 1 + Int(p[0])
        guard i + 12 <= p.count, p[i] == 0x02 else { return }
        let sectionLength = (Int(p[i + 1] & 0x0F) << 8) | Int(p[i + 2])
        let end = min(i + 3 + sectionLength - 4, p.count)
        let programInfoLength = (Int(p[i + 10] & 0x0F) << 8) | Int(p[i + 11])
        var j = i + 12 + programInfoLength
        while j + 5 <= end {
            let type = p[j]
            let pid = (Int(p[j + 1] & 0x1F) << 8) | Int(p[j + 2])
            let infoLength = (Int(p[j + 3] & 0x0F) << 8) | Int(p[j + 4])
            if let video, videoPID == nil, type == 0x1B || type == 0x24 {
                videoPID = pid
                video.setCodec(type == 0x1B ? .h264 : .hevc)
            } else if audio != nil, audioPID == nil, type == 0x0F {
                audioPID = pid
            }
            j += 5 + infoLength
        }
        pmtParsed = true
    }

    private func feed(_ buf: PESBuffer, _ payload: ArraySlice<UInt8>, pusi: Bool, isVideo: Bool) throws {
        if pusi {
            if buf.active { try complete(buf, isVideo: isVideo) }
            buf.data.removeAll(keepingCapacity: true)
            buf.active = true
        }
        guard buf.active else { return }
        buf.data.append(contentsOf: payload)
        // A PES with a declared length (usually audio) is delivered once complete, without waiting for the next PUSI
        if buf.data.count >= 6 {
            let length = (Int(buf.data[4]) << 8) | Int(buf.data[5])
            if length > 0 && buf.data.count >= 6 + length { try complete(buf, isVideo: isVideo) }
        }
    }

    private func complete(_ buf: PESBuffer, isVideo: Bool) throws {
        guard buf.active else { return }
        buf.active = false
        let d = buf.data
        guard d.count >= 9, d[0] == 0, d[1] == 0, d[2] == 1 else { return }
        let length = (Int(d[4]) << 8) | Int(d[5])
        var end = d.count
        if length > 0 { end = min(end, 6 + length) }
        let flags = d[7] >> 6
        let start = 9 + Int(d[8])
        guard start <= end else { return }
        var pts: Int64?
        var dts: Int64?
        if flags & 0x02 != 0, d.count >= 14 { pts = Self.timestamp(d, 9) }
        if flags == 0x03, d.count >= 19 { dts = Self.timestamp(d, 14) }
        let payload = d[start..<end]
        if isVideo {
            try video?.handlePES(payload, pts: pts, dts: dts, clock: clock, sink: sink)
        } else {
            try audio?.handlePES(payload, pts: pts, clock: clock, sink: sink)
        }
    }

    /// The 33-bit timestamp in 5 bytes of the PES header
    static func timestamp(_ d: [UInt8], _ i: Int) -> Int64 {
        let a = Int64((d[i] >> 1) & 0x07) << 30
        let b = Int64(d[i + 1]) << 22
        let c = Int64(d[i + 2] >> 1) << 15
        let e = Int64(d[i + 3]) << 7
        let f = Int64(d[i + 4] >> 1)
        return a | b | c | e | f
    }
}

// MARK: - Video

/// Video track: PES → access units → length-prefixed samples
final class VideoTrackBuilder {
    enum Codec { case h264, hevc }

    private(set) var codec: Codec = .h264
    var table = MP4SampleTable()
    /// DTS of each sample (90kHz, unwrapped and with discontinuities joined)
    private(set) var decodeTimes: [Int64] = []
    /// PTS - DTS of each sample (not less than 0)
    private(set) var compositionOffsets: [Int64] = []
    /// Keyframe sample numbers (starting at 1)
    private(set) var syncSamples: [UInt32] = []
    private(set) var vps: [[UInt8]] = []
    private(set) var sps: [[UInt8]] = []
    private(set) var pps: [[UInt8]] = []
    /// Smallest PTS among written samples
    private(set) var minPTS: Int64?

    private var pending: [UInt8] = []
    private var pendingPTS: Int64?
    private var pendingDTS: Int64?
    private var started = false
    private var lastRawDTS: Int64?
    private var shift: Int64 = 0
    /// A DTS jump larger than this counts as a discontinuity (10 seconds)
    private let maxGap: Int64 = 90_000 * 10

    var sampleCount: Int { table.count }

    func setCodec(_ c: Codec) { codec = c }

    /// A PES with PTS starts a new access unit; one without PTS continues the previous access unit
    func handlePES(_ payload: ArraySlice<UInt8>, pts: Int64?, dts: Int64?, clock: TSClock, sink: MP4SampleSink) throws {
        if let pts {
            try flush(clock: clock, sink: sink)
            pending.removeAll(keepingCapacity: true)
            pendingPTS = pts
            pendingDTS = dts ?? pts
            pending.append(contentsOf: payload)
        } else if pendingPTS != nil {
            pending.append(contentsOf: payload)
        }
    }

    /// File fully read: deliver the last access unit
    func finish(clock: TSClock, sink: MP4SampleSink) throws {
        try flush(clock: clock, sink: sink)
    }

    private enum NALRole { case drop, keep, parameterSet(Int) }

    private func flush(clock: TSClock, sink: MP4SampleSink) throws {
        guard let ptsRaw = pendingPTS, let dtsRaw = pendingDTS else { return }
        pendingPTS = nil
        pendingDTS = nil

        var kept: [Range<Int>] = []
        var keyframe = false
        for r in AnnexB.nalRanges(pending) {
            let role = classify(pending[r.lowerBound])
            switch role {
            case .drop:
                continue
            case .keep:
                if isKeyframe(pending[r.lowerBound]) { keyframe = true }
                kept.append(r)
            case .parameterSet(let kind):
                if !storeParameterSet(kind, Array(pending[r])) {
                    // New settings midway (often inserted ads at another resolution): one MP4 sample description can't hold them, and players show garbage after that point; the engine keeps the original TS instead
                    if started { throw TransferError("The video changes its encoding settings midway; keeping the original TS so it plays correctly") }
                    kept.append(r)
                }
            }
        }
        if !started {
            // Frames before the first keyframe (with parameter sets in hand) can't be decoded; drop them
            guard keyframe, !sps.isEmpty, !pps.isEmpty else { return }
            started = true
        }
        guard !kept.isEmpty else { return }

        // Timestamps: unwrap → handle discontinuities
        let ref = lastRawDTS ?? clock.reference(for: dtsRaw)
        let rawDTS = TSClock.unwrap(dtsRaw, near: ref)
        lastRawDTS = rawDTS
        let rawPTS = TSClock.unwrap(ptsRaw, near: rawDTS)
        var dts = rawDTS + shift
        if let last = decodeTimes.last {
            let diff = dts - last
            if diff <= 0 || diff > maxGap {
                var step: Int64 = 3000
                let n = decodeTimes.count
                if n >= 2 {
                    let previous = decodeTimes[n - 1] - decodeTimes[n - 2]
                    if previous > 0 { step = previous }
                }
                let fixed = last + step
                shift += fixed - dts
                dts = fixed
            }
        }
        let pts = rawPTS + shift

        var total = 0
        for r in kept { total += 4 + r.count }
        var sample: [UInt8] = []
        sample.reserveCapacity(total)
        for r in kept {
            let n = UInt32(r.count)
            sample.append(UInt8(truncatingIfNeeded: n >> 24))
            sample.append(UInt8(truncatingIfNeeded: n >> 16))
            sample.append(UInt8(truncatingIfNeeded: n >> 8))
            sample.append(UInt8(truncatingIfNeeded: n))
            sample.append(contentsOf: pending[r])
        }
        let offset = sink.offset
        try sink.write(sample)
        table.add(offset: offset, size: sample.count)
        decodeTimes.append(dts)
        compositionOffsets.append(max(0, pts - dts))
        if keyframe { syncSamples.append(UInt32(table.count)) }
        if let m = minPTS {
            if pts < m { minPTS = pts }
        } else {
            minPTS = pts
        }
    }

    private func classify(_ header: UInt8) -> NALRole {
        switch codec {
        case .h264:
            let type = Int(header & 0x1F)
            switch type {
            case 9, 12: return .drop            // AUD, filler
            case 7: return .parameterSet(1)     // SPS
            case 8: return .parameterSet(2)     // PPS
            default: return .keep
            }
        case .hevc:
            let type = Int((header >> 1) & 0x3F)
            switch type {
            case 35, 38: return .drop           // AUD, filler
            case 32: return .parameterSet(0)    // VPS
            case 33: return .parameterSet(1)    // SPS
            case 34: return .parameterSet(2)    // PPS
            default: return .keep
            }
        }
    }

    private func isKeyframe(_ header: UInt8) -> Bool {
        switch codec {
        case .h264:
            return header & 0x1F == 5
        case .hevc:
            let type = (header >> 1) & 0x3F
            return type >= 16 && type <= 21
        }
    }

    /// Returns true when taken into the sample description (removed from samples); new parameter sets appearing after samples started return false (kept in samples)
    private func storeParameterSet(_ kind: Int, _ nal: [UInt8]) -> Bool {
        switch kind {
        case 0:
            if vps.contains(nal) { return true }
            if started || vps.count >= 16 { return false }
            vps.append(nal)
        case 1:
            if sps.contains(nal) { return true }
            if started || sps.count >= 31 { return false }
            sps.append(nal)
        default:
            if pps.contains(nal) { return true }
            if started || pps.count >= 255 { return false }
            pps.append(nal)
        }
        return true
    }
}

/// Annex-B byte stream utilities
enum AnnexB {
    /// Split NALs at 00 00 01 start codes (without the start code, trailing zeros removed)
    static func nalRanges(_ d: [UInt8]) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        let n = d.count
        var start = -1
        var i = 0
        while i + 2 < n {
            if d[i + 2] > 1 {
                i += 3
            } else if d[i] == 0 && d[i + 1] == 0 && d[i + 2] == 1 {
                if start >= 0 { appendRange(&ranges, d, start, i) }
                i += 3
                start = i
            } else {
                i += 1
            }
        }
        if start >= 0 { appendRange(&ranges, d, start, n) }
        return ranges
    }

    private static func appendRange(_ ranges: inout [Range<Int>], _ d: [UInt8], _ start: Int, _ end: Int) {
        var e = end
        while e > start && d[e - 1] == 0 { e -= 1 }
        if e > start { ranges.append(start..<e) }
    }

    /// Remove emulation prevention bytes (00 00 03 → 00 00) to get the RBSP
    static func unescape(_ d: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(d.count)
        var zeros = 0
        for b in d {
            if zeros >= 2 && b == 0x03 {
                zeros = 0
                continue
            }
            out.append(b)
            zeros = b == 0 ? zeros + 1 : 0
        }
        return out
    }
}

/// Bit reader (including Exp-Golomb codes)
struct BitReader {
    struct OutOfData: Error {}

    private let bytes: [UInt8]
    private(set) var position = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    mutating func bit() throws -> Int {
        let index = position >> 3
        guard index < bytes.count else { throw OutOfData() }
        let shift = 7 - (position & 7)
        position += 1
        return Int((bytes[index] >> UInt8(shift)) & 1)
    }

    mutating func bits(_ n: Int) throws -> Int {
        var v = 0
        for _ in 0..<n {
            let b = try bit()
            v = (v << 1) | b
        }
        return v
    }

    mutating func skip(_ n: Int) throws {
        guard position + n <= bytes.count * 8 else { throw OutOfData() }
        position += n
    }

    /// Unsigned Exp-Golomb code ue(v)
    mutating func ue() throws -> Int {
        var zeros = 0
        while true {
            let b = try bit()
            if b == 1 { break }
            zeros += 1
            if zeros > 31 { throw OutOfData() }
        }
        if zeros == 0 { return 0 }
        let rest = try bits(zeros)
        return (1 << zeros) - 1 + rest
    }

    /// Signed Exp-Golomb code se(v)
    mutating func se() throws -> Int {
        let k = try ue()
        return k % 2 == 1 ? (k + 1) / 2 : -(k / 2)
    }
}

/// Fields from an H.264 SPS needed to write avcC / tkhd
struct H264SPSInfo: Equatable {
    var profile: Int
    var compatibility: Int
    var level: Int
    var chromaFormat: Int
    var bitDepthLumaMinus8: Int
    var bitDepthChromaMinus8: Int
    var width: Int
    var height: Int

    /// Parse an SPS NAL (including the 1-byte NAL header, may contain emulation prevention bytes)
    static func parse(_ nal: [UInt8]) -> H264SPSInfo? {
        let rbsp = AnnexB.unescape(nal)
        guard rbsp.count >= 4 else { return nil }
        var r = BitReader(Array(rbsp.dropFirst()))
        do {
            let profile = try r.bits(8)
            let compatibility = try r.bits(8)
            let level = try r.bits(8)
            _ = try r.ue()  // seq_parameter_set_id
            var chromaFormat = 1
            var separateColourPlane = 0
            var lumaDepth = 0
            var chromaDepth = 0
            let highProfiles: Set<Int> = [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135]
            if highProfiles.contains(profile) {
                chromaFormat = try r.ue()
                if chromaFormat == 3 { separateColourPlane = try r.bit() }
                lumaDepth = try r.ue()
                chromaDepth = try r.ue()
                _ = try r.bit()  // qpprime_y_zero_transform_bypass_flag
                let scalingMatrixPresent = try r.bit()
                if scalingMatrixPresent == 1 {
                    let lists = chromaFormat == 3 ? 12 : 8
                    for i in 0..<lists {
                        let present = try r.bit()
                        if present == 1 { try skipScalingList(&r, size: i < 6 ? 16 : 64) }
                    }
                }
            }
            _ = try r.ue()  // log2_max_frame_num_minus4
            let pocType = try r.ue()
            if pocType == 0 {
                _ = try r.ue()  // log2_max_pic_order_cnt_lsb_minus4
            } else if pocType == 1 {
                _ = try r.bit()  // delta_pic_order_always_zero_flag
                _ = try r.se()   // offset_for_non_ref_pic
                _ = try r.se()   // offset_for_top_to_bottom_field
                let cycle = try r.ue()
                guard cycle <= 255 else { return nil }
                for _ in 0..<cycle { _ = try r.se() }
            }
            _ = try r.ue()   // max_num_ref_frames
            _ = try r.bit()  // gaps_in_frame_num_value_allowed_flag
            let widthInMbs = try r.ue() + 1
            let heightInMapUnits = try r.ue() + 1
            let frameMbsOnly = try r.bit()
            if frameMbsOnly == 0 { _ = try r.bit() }  // mb_adaptive_frame_field_flag
            _ = try r.bit()  // direct_8x8_inference_flag
            var cropLeft = 0, cropRight = 0, cropTop = 0, cropBottom = 0
            if try r.bit() == 1 {
                cropLeft = try r.ue()
                cropRight = try r.ue()
                cropTop = try r.ue()
                cropBottom = try r.ue()
            }
            let chromaArrayType = separateColourPlane == 1 ? 0 : chromaFormat
            var cropUnitX = 1
            var cropUnitY = 2 - frameMbsOnly
            if chromaArrayType != 0 {
                let subWidth = chromaFormat == 3 ? 1 : 2
                let subHeight = chromaFormat == 1 ? 2 : 1
                cropUnitX = subWidth
                cropUnitY = subHeight * (2 - frameMbsOnly)
            }
            let width = widthInMbs * 16 - cropUnitX * (cropLeft + cropRight)
            let height = (2 - frameMbsOnly) * heightInMapUnits * 16 - cropUnitY * (cropTop + cropBottom)
            return H264SPSInfo(profile: profile, compatibility: compatibility, level: level, chromaFormat: chromaFormat,
                               bitDepthLumaMinus8: lumaDepth, bitDepthChromaMinus8: chromaDepth,
                               width: max(0, width), height: max(0, height))
        } catch {
            return nil
        }
    }

    private static func skipScalingList(_ r: inout BitReader, size: Int) throws {
        var last = 8
        var next = 8
        for _ in 0..<size {
            if next != 0 {
                let delta = try r.se()
                next = (last + delta + 256) % 256
            }
            if next != 0 { last = next }
        }
    }
}

/// Fields from an HEVC SPS needed to write hvcC / tkhd
struct HEVCSPSInfo: Equatable {
    var profileSpace = 0
    var tier = 0
    var profileIdc = 1
    var compatibilityFlags: UInt32 = 0x6000_0000
    var constraintFlags: [UInt8] = [0x90, 0, 0, 0, 0, 0]
    var level = 93
    var chromaFormat = 1
    var bitDepthLumaMinus8 = 0
    var bitDepthChromaMinus8 = 0
    var width = 0
    var height = 0
    var temporalLayers = 1
    var temporalIdNested = true

    /// Parse an SPS NAL (including the 2-byte NAL header). Returns nil if profile_tier_level fails to parse; if the width/height part fails they're 0
    static func parse(_ nal: [UInt8]) -> HEVCSPSInfo? {
        let rbsp = AnnexB.unescape(nal)
        guard rbsp.count >= 15 else { return nil }
        var r = BitReader(Array(rbsp.dropFirst(2)))
        var info = HEVCSPSInfo()
        var maxSubLayersMinus1 = 0
        do {
            _ = try r.bits(4)  // sps_video_parameter_set_id
            maxSubLayersMinus1 = try r.bits(3)
            info.temporalIdNested = try r.bit() == 1
            info.temporalLayers = maxSubLayersMinus1 + 1
            info.profileSpace = try r.bits(2)
            info.tier = try r.bit()
            info.profileIdc = try r.bits(5)
            let compatibility = try r.bits(32)
            info.compatibilityFlags = UInt32(truncatingIfNeeded: compatibility)
            var constraint: [UInt8] = []
            for _ in 0..<6 {
                let byte = try r.bits(8)
                constraint.append(UInt8(truncatingIfNeeded: byte))
            }
            info.constraintFlags = constraint
            info.level = try r.bits(8)
        } catch {
            return nil
        }
        do {
            var profilePresent: [Int] = []
            var levelPresent: [Int] = []
            for _ in 0..<maxSubLayersMinus1 {
                let profileFlag = try r.bit()
                let levelFlag = try r.bit()
                profilePresent.append(profileFlag)
                levelPresent.append(levelFlag)
            }
            if maxSubLayersMinus1 > 0 {
                for _ in maxSubLayersMinus1..<8 { try r.skip(2) }
            }
            for i in 0..<maxSubLayersMinus1 {
                if profilePresent[i] == 1 { try r.skip(88) }
                if levelPresent[i] == 1 { try r.skip(8) }
            }
            _ = try r.ue()  // sps_seq_parameter_set_id
            let chroma = try r.ue()
            var separateColourPlane = 0
            if chroma == 3 { separateColourPlane = try r.bit() }
            let width = try r.ue()
            let height = try r.ue()
            var left = 0, right = 0, top = 0, bottom = 0
            if try r.bit() == 1 {
                left = try r.ue()
                right = try r.ue()
                top = try r.ue()
                bottom = try r.ue()
            }
            info.chromaFormat = chroma
            info.bitDepthLumaMinus8 = try r.ue()
            info.bitDepthChromaMinus8 = try r.ue()
            var subWidth = 1
            var subHeight = 1
            if separateColourPlane == 0 {
                if chroma == 1 || chroma == 2 { subWidth = 2 }
                if chroma == 1 { subHeight = 2 }
            }
            info.width = max(0, width - subWidth * (left + right))
            info.height = max(0, height - subHeight * (top + bottom))
        } catch {
            info.width = 0
            info.height = 0
        }
        return info
    }
}

// MARK: - Audio

/// ADTS frame header
struct ADTSHeader: Equatable {
    static let sampleRates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]

    let headerLength: Int
    let frameLength: Int
    /// AAC object type (profile + 1, LC = 2)
    let objectType: Int
    let frequencyIndex: Int
    let channelConfig: Int

    var sampleRate: Int { Self.sampleRates[frequencyIndex] }

    /// 2-byte AudioSpecificConfig
    var audioSpecificConfig: [UInt8] {
        let ot = UInt8(objectType & 0x1F)
        let fi = UInt8(frequencyIndex & 0x0F)
        let ch = UInt8(channelConfig & 0x0F)
        return [(ot << 3) | (fi >> 1), ((fi & 1) << 7) | (ch << 3)]
    }

    init?(_ b: [UInt8], at i: Int) {
        guard i + 7 <= b.count, b[i] == 0xFF, b[i + 1] & 0xF6 == 0xF0 else { return nil }
        let protectionAbsent = b[i + 1] & 0x01
        let profile = Int(b[i + 2] >> 6)
        let frequency = Int((b[i + 2] >> 2) & 0x0F)
        let channelHigh = Int(b[i + 2] & 0x01) << 2
        let channel = channelHigh | Int(b[i + 3] >> 6)
        let lengthHigh = Int(b[i + 3] & 0x03) << 11
        let length = lengthHigh | (Int(b[i + 4]) << 3) | Int(b[i + 5] >> 5)
        let header = protectionAbsent == 1 ? 7 : 9
        guard frequency < Self.sampleRates.count, length > header else { return nil }
        headerLength = header
        frameLength = length
        objectType = profile + 1
        frequencyIndex = frequency
        channelConfig = channel
    }
}

/// Audio track: PES → ADTS frames (can span PES) → raw AAC samples
final class AudioTrackBuilder {
    var table = MP4SampleTable()
    /// The first frame's config (sample rate, channels and ASC all come from it)
    private(set) var config: ADTSHeader?
    /// The first frame's PTS (90kHz, unwrapped)
    private(set) var firstPTS: Int64?
    private var candidatePTS: Int64?
    private var lastRawPTS: Int64?
    private var buffer: [UInt8] = []

    var sampleCount: Int { table.count }

    func handlePES(_ payload: ArraySlice<UInt8>, pts: Int64?, clock: TSClock, sink: MP4SampleSink) throws {
        if let pts, firstPTS == nil {
            let ref = lastRawPTS ?? clock.reference(for: pts)
            let value = TSClock.unwrap(pts, near: ref)
            lastRawPTS = value
            if buffer.isEmpty { candidatePTS = value }
            if candidatePTS == nil { candidatePTS = value }
        }
        buffer.append(contentsOf: payload)
        var i = 0
        let n = buffer.count
        while i + 7 <= n {
            guard let header = ADTSHeader(buffer, at: i) else {
                i += 1
                continue
            }
            let end = i + header.frameLength
            if end > n { break }
            // The next frame must also start with the ADTS sync word, otherwise it was a false sync
            if end + 1 < n && !(buffer[end] == 0xFF && buffer[end + 1] & 0xF6 == 0xF0) {
                i += 1
                continue
            }
            if config == nil {
                config = header
                firstPTS = candidatePTS
            }
            let offset = sink.offset
            try sink.write(buffer[(i + header.headerLength)..<end])
            table.add(offset: offset, size: header.frameLength - header.headerLength)
            i = end
        }
        if i > 0 { buffer.removeFirst(i) }
    }
}

// MARK: - moov

enum MP4Builder {
    static let movieTimescale: Int64 = 1000
    static let videoTimescale: Int64 = 90000

    struct Edit {
        var duration: Int64   // movie timescale
        var mediaTime: Int64  // media timescale, -1 means empty
    }

    /// Everything needed to write one track's trak
    struct TrackPlan {
        var id: UInt32
        var isVideo: Bool
        var timescale: Int64
        var mediaDuration: Int64
        var edits: [Edit]
        var trackDuration: Int64
        var width: Int
        var height: Int
        var sampleEntry: [UInt8]
        var deltas: [UInt32]
        var compositionOffsets: [Int64]
        var syncSamples: [UInt32]?
        var table: MP4SampleTable
        /// ISO 639-2 language code in mdhd (three lowercase letters; other values write und)
        var language: String = "und"
    }

    static func moov(video: VideoTrackBuilder?, audio: AudioTrackBuilder?) -> [UInt8] {
        // Time 0: the earliest presentation time across all tracks
        var starts: [Int64] = []
        if let video, let p = video.minPTS { starts.append(p) }
        if let audio, let a = audio.firstPTS { starts.append(a) }
        let origin = starts.min() ?? 0

        var plans: [TrackPlan] = []
        if let video, let plan = videoPlan(video, id: UInt32(plans.count + 1), origin: origin) { plans.append(plan) }
        if let audio, let plan = audioPlan(audio, id: UInt32(plans.count + 1), origin: origin) { plans.append(plan) }
        return moov(plans: plans)
    }

    /// Write moov (mvhd + each trak) from the precomputed track plans
    static func moov(plans: [TrackPlan]) -> [UInt8] {
        var w = ByteWriter()
        let moov = w.begin("moov")
        let movieDuration = plans.map(\.trackDuration).max() ?? 0
        let mvhd = w.beginFull("mvhd")
        w.u32(0)
        w.u32(0)
        w.u32(UInt32(movieTimescale))
        w.u32(UInt32(clamping: movieDuration))
        w.u32(0x0001_0000)  // rate 1.0
        w.u16(0x0100)       // volume 1.0
        w.zeros(10)
        matrix(&w)
        w.zeros(24)
        w.u32(UInt32(plans.count + 1))
        w.end(mvhd)
        for plan in plans { trak(&w, plan) }
        w.end(moov)
        return w.bytes
    }

    static func videoPlan(_ v: VideoTrackBuilder, id: UInt32, origin: Int64) -> TrackPlan? {
        let times = v.decodeTimes
        guard !times.isEmpty, let firstSPS = v.sps.first else { return nil }
        var deltas: [UInt32] = []
        deltas.reserveCapacity(times.count)
        for i in 1..<max(1, times.count) {
            deltas.append(UInt32(clamping: max(1, times[i] - times[i - 1])))
        }
        deltas.append(deltas.last ?? 3000)
        var mediaDuration: Int64 = 0
        for d in deltas { mediaDuration += Int64(d) }

        let firstDTS = times[0]
        let firstPTS = v.minPTS ?? firstDTS
        let mediaTime = max(0, firstPTS - firstDTS)
        // Presentation end (media time): with B-frames the last displayed frame isn't necessarily the last decoded one
        let offsets = v.compositionOffsets
        var presentationEnd: Int64 = 0
        for i in times.indices {
            let end = times[i] - firstDTS + offsets[i] + Int64(deltas[i])
            if end > presentationEnd { presentationEnd = end }
        }
        let (edits, trackDuration) = makeEdits(startOffset: firstPTS - origin, mediaTime: mediaTime,
                                               mediaEnd: presentationEnd, timescale: videoTimescale)

        var width = 0
        var height = 0
        let entry: [UInt8]
        switch v.codec {
        case .h264:
            let info = H264SPSInfo.parse(firstSPS)
            width = info?.width ?? 0
            height = info?.height ?? 0
            entry = visualEntry("avc1", width: width, height: height, config: avcC(sps: v.sps, pps: v.pps, info: info))
        case .hevc:
            let info = HEVCSPSInfo.parse(firstSPS) ?? HEVCSPSInfo()
            width = info.width
            height = info.height
            entry = visualEntry("hvc1", width: width, height: height,
                                config: hvcC(vps: v.vps, sps: v.sps, pps: v.pps, info: info))
        }
        return TrackPlan(id: id, isVideo: true, timescale: videoTimescale, mediaDuration: mediaDuration, edits: edits,
                         trackDuration: trackDuration, width: width, height: height, sampleEntry: entry, deltas: deltas,
                         compositionOffsets: v.compositionOffsets, syncSamples: v.syncSamples, table: v.table)
    }

    static func audioPlan(_ a: AudioTrackBuilder, id: UInt32, origin: Int64) -> TrackPlan? {
        guard let config = a.config, a.sampleCount > 0 else { return nil }
        let rate = Int64(config.sampleRate)
        let mediaDuration = Int64(a.sampleCount) * 1024
        let start = a.firstPTS ?? origin
        let (edits, trackDuration) = makeEdits(startOffset: start - origin, mediaTime: 0,
                                               mediaEnd: mediaDuration, timescale: rate)
        let entry = audioEntry(config, esId: UInt16(clamping: Int(id)))
        let deltas = [UInt32](repeating: 1024, count: a.sampleCount)
        return TrackPlan(id: id, isVideo: false, timescale: rate, mediaDuration: mediaDuration, edits: edits,
                         trackDuration: trackDuration, width: 0, height: 0, sampleEntry: entry, deltas: deltas,
                         compositionOffsets: [], syncSamples: nil, table: a.table)
    }

    /// Edit list: `startOffset` (90kHz) is how much the track's first presentation is later than time 0, `mediaTime` / `mediaEnd` are
    /// the first presentation and presentation end in media time. When the first two are both 0 no elst is needed and an empty list is returned; the second value is the track duration (movie timescale)
    static func makeEdits(startOffset: Int64, mediaTime: Int64, mediaEnd: Int64, timescale: Int64) -> ([Edit], Int64) {
        let main = max(0, mediaEnd - mediaTime) * movieTimescale / timescale
        var edits: [Edit] = []
        if startOffset > 0 {
            let empty = startOffset * movieTimescale / videoTimescale
            if empty > 0 { edits.append(Edit(duration: empty, mediaTime: -1)) }
        }
        if edits.isEmpty && mediaTime == 0 { return ([], main) }
        edits.append(Edit(duration: main, mediaTime: mediaTime))
        var total: Int64 = 0
        for e in edits { total += e.duration }
        return (edits, total)
    }

    static func matrix(_ w: inout ByteWriter) {
        let values: [UInt32] = [0x0001_0000, 0, 0, 0, 0x0001_0000, 0, 0, 0, 0x4000_0000]
        for v in values { w.u32(v) }
    }

    static func trak(_ w: inout ByteWriter, _ p: TrackPlan) {
        let trak = w.begin("trak")

        let tkhd = w.beginFull("tkhd", flags: 0x000003)
        w.u32(0)
        w.u32(0)
        w.u32(p.id)
        w.u32(0)
        w.u32(UInt32(clamping: p.trackDuration))
        w.zeros(8)
        w.u16(0)  // layer
        w.u16(0)  // alternate_group
        w.u16(p.isVideo ? 0 : 0x0100)
        w.u16(0)
        matrix(&w)
        w.u32(UInt32(clamping: p.width) << 16)
        w.u32(UInt32(clamping: p.height) << 16)
        w.end(tkhd)

        if !p.edits.isEmpty {
            let edts = w.begin("edts")
            let elst = w.beginFull("elst")
            w.u32(UInt32(p.edits.count))
            for e in p.edits {
                w.u32(UInt32(clamping: e.duration))
                w.i32(Int32(clamping: e.mediaTime))
                w.u16(1)
                w.u16(0)
            }
            w.end(elst)
            w.end(edts)
        }

        let mdia = w.begin("mdia")
        let mdhd = w.beginFull("mdhd")
        w.u32(0)
        w.u32(0)
        w.u32(UInt32(clamping: p.timescale))
        w.u32(UInt32(clamping: p.mediaDuration))
        w.u16(packedLanguage(p.language))
        w.u16(0)
        w.end(mdhd)

        let hdlr = w.beginFull("hdlr")
        w.u32(0)
        w.fourcc(p.isVideo ? "vide" : "soun")
        w.zeros(12)
        w.append(Array((p.isVideo ? "VideoHandler" : "SoundHandler").utf8))
        w.u8(0)
        w.end(hdlr)

        let minf = w.begin("minf")
        if p.isVideo {
            let vmhd = w.beginFull("vmhd", flags: 1)
            w.zeros(8)
            w.end(vmhd)
        } else {
            let smhd = w.beginFull("smhd")
            w.zeros(4)
            w.end(smhd)
        }
        let dinf = w.begin("dinf")
        let dref = w.beginFull("dref")
        w.u32(1)
        let url = w.beginFull("url ", flags: 1)
        w.end(url)
        w.end(dref)
        w.end(dinf)
        stbl(&w, p)
        w.end(minf)
        w.end(mdia)
        w.end(trak)
    }

    static func stbl(_ w: inout ByteWriter, _ p: TrackPlan) {
        let stbl = w.begin("stbl")

        let stsd = w.beginFull("stsd")
        w.u32(1)
        w.append(p.sampleEntry)
        w.end(stsd)

        // stts: merge equal deltas
        var stts: [(UInt32, UInt32)] = []
        for d in p.deltas {
            if let last = stts.last, last.1 == d {
                stts[stts.count - 1].0 += 1
            } else {
                stts.append((1, d))
            }
        }
        let sttsBox = w.beginFull("stts")
        w.u32(UInt32(stts.count))
        for e in stts {
            w.u32(e.0)
            w.u32(e.1)
        }
        w.end(sttsBox)

        // ctts: only written when some PTS ≠ DTS
        if p.compositionOffsets.contains(where: { $0 != 0 }) {
            var ctts: [(UInt32, UInt32)] = []
            for o in p.compositionOffsets {
                let v = UInt32(clamping: o)
                if let last = ctts.last, last.1 == v {
                    ctts[ctts.count - 1].0 += 1
                } else {
                    ctts.append((1, v))
                }
            }
            let cttsBox = w.beginFull("ctts")
            w.u32(UInt32(ctts.count))
            for e in ctts {
                w.u32(e.0)
                w.u32(e.1)
            }
            w.end(cttsBox)
        }

        if let sync = p.syncSamples {
            let stss = w.beginFull("stss")
            w.u32(UInt32(sync.count))
            for s in sync { w.u32(s) }
            w.end(stss)
        }

        // stsc: one entry whenever the samples per chunk change
        var stsc: [(UInt32, UInt32)] = []
        for (i, c) in p.table.chunkCounts.enumerated() where stsc.last?.1 != c {
            stsc.append((UInt32(i + 1), c))
        }
        let stscBox = w.beginFull("stsc")
        w.u32(UInt32(stsc.count))
        for e in stsc {
            w.u32(e.0)
            w.u32(e.1)
            w.u32(1)
        }
        w.end(stscBox)

        let stsz = w.beginFull("stsz")
        w.u32(0)
        w.u32(UInt32(p.table.sizes.count))
        for s in p.table.sizes { w.u32(s) }
        w.end(stsz)

        let maxOffset = p.table.chunkOffsets.max() ?? 0
        if maxOffset > UInt64(UInt32.max) {
            let co64 = w.beginFull("co64")
            w.u32(UInt32(p.table.chunkOffsets.count))
            for o in p.table.chunkOffsets { w.u64(o) }
            w.end(co64)
        } else {
            let stco = w.beginFull("stco")
            w.u32(UInt32(p.table.chunkOffsets.count))
            for o in p.table.chunkOffsets { w.u32(UInt32(o)) }
            w.end(stco)
        }

        w.end(stbl)
    }

    static func visualEntry(_ type: String, width: Int, height: Int, config: [UInt8]) -> [UInt8] {
        var w = ByteWriter()
        let s = w.begin(type)
        w.zeros(6)
        w.u16(1)        // data_reference_index
        w.zeros(16)     // pre_defined / reserved
        w.u16(UInt16(clamping: width))
        w.u16(UInt16(clamping: height))
        w.u32(0x0048_0000)
        w.u32(0x0048_0000)
        w.u32(0)
        w.u16(1)        // frame_count
        w.zeros(32)     // compressorname
        w.u16(0x0018)   // depth
        w.u16(0xFFFF)   // pre_defined = -1
        w.append(config)
        w.end(s)
        return w.bytes
    }

    static func avcC(sps: [[UInt8]], pps: [[UInt8]], info: H264SPSInfo?) -> [UInt8] {
        var w = ByteWriter()
        let s = w.begin("avcC")
        let first = sps.first ?? []
        w.u8(1)
        w.u8(first.count > 1 ? first[1] : 66)
        w.u8(first.count > 2 ? first[2] : 0)
        w.u8(first.count > 3 ? first[3] : 30)
        w.u8(0xFF)  // lengthSizeMinusOne = 3
        let spsList = Array(sps.prefix(31))
        w.u8(0xE0 | UInt8(spsList.count))
        for x in spsList {
            w.u16(UInt16(clamping: x.count))
            w.append(x)
        }
        let ppsList = Array(pps.prefix(255))
        w.u8(UInt8(ppsList.count))
        for x in ppsList {
            w.u16(UInt16(clamping: x.count))
            w.append(x)
        }
        if let info, [100, 110, 122, 144].contains(info.profile) {
            w.u8(0xFC | UInt8(info.chromaFormat & 0x03))
            w.u8(0xF8 | UInt8(info.bitDepthLumaMinus8 & 0x07))
            w.u8(0xF8 | UInt8(info.bitDepthChromaMinus8 & 0x07))
            w.u8(0)  // numOfSequenceParameterSetExt
        }
        w.end(s)
        return w.bytes
    }

    static func hvcC(vps: [[UInt8]], sps: [[UInt8]], pps: [[UInt8]], info: HEVCSPSInfo) -> [UInt8] {
        var w = ByteWriter()
        let s = w.begin("hvcC")
        w.u8(1)
        let space = UInt8(info.profileSpace & 0x03) << 6
        let tier = UInt8(info.tier & 0x01) << 5
        let idc = UInt8(info.profileIdc & 0x1F)
        w.u8(space | tier | idc)
        w.u32(info.compatibilityFlags)
        var constraint = info.constraintFlags
        while constraint.count < 6 { constraint.append(0) }
        w.append(Array(constraint.prefix(6)))
        w.u8(UInt8(clamping: info.level))
        w.u16(0xF000)  // min_spatial_segmentation_idc = 0
        w.u8(0xFC)     // parallelismType = 0
        w.u8(0xFC | UInt8(info.chromaFormat & 0x03))
        w.u8(0xF8 | UInt8(info.bitDepthLumaMinus8 & 0x07))
        w.u8(0xF8 | UInt8(info.bitDepthChromaMinus8 & 0x07))
        w.u16(0)       // avgFrameRate
        let layers = UInt8(info.temporalLayers & 0x07) << 3
        let nested: UInt8 = info.temporalIdNested ? 0x04 : 0
        w.u8(layers | nested | 0x03)  // constantFrameRate = 0, lengthSizeMinusOne = 3
        let arrays: [(UInt8, [[UInt8]])] = [(32, vps), (33, sps), (34, pps)]
        let present = arrays.filter { !$0.1.isEmpty }
        w.u8(UInt8(present.count))
        for (type, list) in present {
            w.u8(0x80 | type)  // array_completeness = 1
            w.u16(UInt16(clamping: list.count))
            for x in list {
                w.u16(UInt16(clamping: x.count))
                w.append(x)
            }
        }
        w.end(s)
        return w.bytes
    }

    static func audioEntry(_ config: ADTSHeader, esId: UInt16) -> [UInt8] {
        var channels = config.channelConfig
        if channels == 0 { channels = 2 }
        if channels == 7 { channels = 8 }
        return audioSampleEntry("mp4a", channels: channels, sampleRate: config.sampleRate,
                                config: esds(config.audioSpecificConfig, esId: esId))
    }

    /// Generic AudioSampleEntry (mp4a / ac-3 / ec-3 / Opus); `config` is the config box right after it (esds / dac3 / dec3 / dOps)
    static func audioSampleEntry(_ type: String, channels: Int, sampleRate: Int, config: [UInt8]) -> [UInt8] {
        var w = ByteWriter()
        let s = w.begin(type)
        w.zeros(6)
        w.u16(1)  // data_reference_index
        w.zeros(8)
        w.u16(UInt16(clamping: channels))
        w.u16(16)  // samplesize
        w.u16(0)
        w.u16(0)
        w.u32(sampleRate > 0 && sampleRate <= 0xFFFF ? UInt32(sampleRate) << 16 : 0)
        w.append(config)
        w.end(s)
        return w.bytes
    }

    /// Wrap an existing payload into a box
    static func box(_ type: String, _ payload: [UInt8]) -> [UInt8] {
        var w = ByteWriter()
        let s = w.begin(type)
        w.append(payload)
        w.end(s)
        return w.bytes
    }

    /// Pack a three-letter ISO 639-2 code into mdhd's 15-bit language field; und when invalid
    static func packedLanguage(_ code: String) -> UInt16 {
        let c = Array(code.lowercased().utf8)
        guard c.count == 3, c.allSatisfy({ $0 >= 0x61 && $0 <= 0x7A }) else { return 0x55C4 }
        return (UInt16(c[0] - 0x60) << 10) | (UInt16(c[1] - 0x60) << 5) | UInt16(c[2] - 0x60)
    }

    /// `objectType`: 0x40 = AAC (ISO/IEC 14496-3), 0x6B = MP3 (ISO/IEC 11172-3); DecoderSpecificInfo is omitted when `asc` is empty
    static func esds(_ asc: [UInt8], esId: UInt16, objectType: UInt8 = 0x40) -> [UInt8] {
        var w = ByteWriter()
        let s = w.beginFull("esds")
        let decoderSpecific = asc.isEmpty ? 0 : 2 + asc.count
        let decoderConfig = 13 + decoderSpecific
        let es = 3 + (2 + decoderConfig) + 3
        w.u8(0x03)  // ES_Descriptor
        w.u8(UInt8(clamping: es))
        w.u16(esId)
        w.u8(0)
        w.u8(0x04)  // DecoderConfigDescriptor
        w.u8(UInt8(clamping: decoderConfig))
        w.u8(objectType)
        w.u8(0x15)  // streamType = audio(5) << 2 | upStream 0 | reserved 1
        w.u24(0)    // bufferSizeDB
        w.u32(0)    // maxBitrate
        w.u32(0)    // avgBitrate
        if !asc.isEmpty {
            w.u8(0x05)  // DecoderSpecificInfo
            w.u8(UInt8(clamping: asc.count))
            w.append(asc)
        }
        w.u8(0x06)  // SLConfigDescriptor
        w.u8(1)
        w.u8(0x02)
        w.end(s)
        return w.bytes
    }
}
