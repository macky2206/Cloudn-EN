// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// For web MSE recording: detect whether data a page appends to a SourceBuffer starts with an initialization segment, and how long it is.
/// fMP4: init segment = leading ftyp + moov (and free / skip boxes in between), followed by styp / sidx / moof / mdat media segments;
/// WebM: init segment = EBML header + Segment header + elements before the first Cluster (Info, Tracks, etc.).
public enum MSESegments {
    /// Looks like it starts with an init segment: fMP4's first box is ftyp / moov, or a WebM EBML header
    public static func startsWithInit(_ data: Data) -> Bool {
        let b = [UInt8](data.prefix(8))
        if b.count >= 8 {
            let type = String(decoding: b[4..<8], as: UTF8.self)
            if type == "ftyp" || type == "moov" { return true }
        }
        return b.count >= 4 && b[0] == 0x1A && b[1] == 0x45 && b[2] == 0xDF && b[3] == 0xA3
    }

    /// Byte length of the leading init segment; nil if it isn't one or can't be parsed
    public static func initLength(_ data: Data) -> Int? {
        let bytes = [UInt8](data)
        guard startsWithInit(data) else { return nil }
        if bytes[0] == 0x1A && bytes[1] == 0x45 && bytes[2] == 0xDF && bytes[3] == 0xA3 {
            return webmInitLength(bytes)
        }
        return mp4InitLength(bytes)
    }

    // MARK: fMP4

    static func mp4InitLength(_ b: [UInt8]) -> Int? {
        let header: Set<String> = ["ftyp", "moov", "free", "skip", "pdin", "uuid", "udta", "meta", "wide"]
        var offset = 0
        var sawMoov = false
        while offset + 8 <= b.count {
            let size32 = readUInt(b, offset, 4)
            let type = String(decoding: b[(offset + 4)..<(offset + 8)], as: UTF8.self)
            guard header.contains(type) else { break }
            var size = Int(size32)
            if size32 == 1 {
                guard offset + 16 <= b.count else { return nil }
                let large = readUInt(b, offset + 8, 8)
                guard large <= UInt64(Int.max) else { return nil }
                size = Int(large)
            } else if size32 == 0 {
                size = b.count - offset
            }
            guard size >= 8, offset + size <= b.count else { return nil }
            if type == "moov" { sawMoov = true }
            offset += size
        }
        return sawMoov ? offset : nil
    }

    static func readUInt(_ b: [UInt8], _ offset: Int, _ count: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<count { value = value << 8 | UInt64(b[offset + i]) }
        return value
    }

    // MARK: WebM

    /// Length before the first Cluster; if the data has no Cluster, the whole thing is the init segment
    static func webmInitLength(_ b: [UInt8]) -> Int? {
        // EBML header
        guard let headId = readId(b, 0), let headSize = readSize(b, headId.next) else { return nil }
        guard let headLength = headSize.value else { return nil }
        var offset = headSize.next + headLength
        guard offset <= b.count else { return nil }
        if offset == b.count { return offset }
        // Segment (size is usually "unknown")
        guard let segId = readId(b, offset), segId.id == 0x1853_8067, let segSize = readSize(b, segId.next) else { return nil }
        offset = segSize.next
        while offset < b.count {
            guard let child = readId(b, offset) else { return nil }
            if child.id == 0x1F43_B675 { return offset }
            guard let size = readSize(b, child.next), let length = size.value else { return nil }
            offset = size.next + length
        }
        return offset == b.count ? offset : nil
    }

    /// EBML element ID (length marker bits kept)
    static func readId(_ b: [UInt8], _ offset: Int) -> (id: UInt32, next: Int)? {
        guard offset < b.count else { return nil }
        let first = b[offset]
        guard first != 0 else { return nil }
        let length = first.leadingZeroBitCount + 1
        guard length <= 4, offset + length <= b.count else { return nil }
        var id: UInt32 = 0
        for i in 0..<length { id = id << 8 | UInt32(b[offset + i]) }
        return (id, offset + length)
    }

    /// EBML variable-length size; all 1s means unknown size (value is nil)
    static func readSize(_ b: [UInt8], _ offset: Int) -> (value: Int?, next: Int)? {
        guard offset < b.count else { return nil }
        let first = b[offset]
        guard first != 0 else { return nil }
        let length = first.leadingZeroBitCount + 1
        guard offset + length <= b.count else { return nil }
        let mask: UInt8 = length >= 8 ? 0 : UInt8(0xFF >> length)
        var value = UInt64(first & mask)
        var allOnes = (first & mask) == mask
        for i in 1..<length {
            let byte = b[offset + i]
            if byte != 0xFF { allOnes = false }
            value = value << 8 | UInt64(byte)
        }
        if allOnes { return (nil, offset + length) }
        guard value <= UInt64(Int.max / 2) else { return nil }
        return (Int(value), offset + length)
    }
}
