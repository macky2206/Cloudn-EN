// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// A bencoded value (used by BitTorrent metadata, tracker responses and DHT messages)
public indirect enum BValue: Equatable, Sendable {
    case int(Int64)
    case bytes(Data)
    case list([BValue])
    case dict([Data: BValue])

    public init(_ string: String) { self = .bytes(Data(string.utf8)) }

    public subscript(key: String) -> BValue? {
        guard case .dict(let d) = self else { return nil }
        return d[Data(key.utf8)]
    }

    public var int: Int64? { if case .int(let v) = self { return v }; return nil }
    public var data: Data? { if case .bytes(let v) = self { return v }; return nil }
    public var list: [BValue]? { if case .list(let v) = self { return v }; return nil }
    public var dict: [Data: BValue]? { if case .dict(let v) = self { return v }; return nil }

    /// Decode as UTF-8; if not valid UTF-8, fall back to Latin-1 (old torrents often have GBK file names; at least no characters are lost)
    public var string: String? {
        guard let d = data else { return nil }
        return String(data: d, encoding: .utf8) ?? String(data: d, encoding: .isoLatin1)
    }

    public static func dict(_ pairs: [(String, BValue)]) -> BValue {
        var d: [Data: BValue] = [:]
        for (k, v) in pairs { d[Data(k.utf8)] = v }
        return .dict(d)
    }
}

public struct BencodeError: Error, LocalizedError {
    public let message: String
    public var errorDescription: String? { message }
}

public enum Bencode {
    public static func decode(_ data: Data) throws -> BValue {
        var p = Parser(bytes: [UInt8](data))
        let v = try p.value(depth: 0)
        guard p.i == p.bytes.count else { throw BencodeError(message: "Extra data at the end of bencoded data") }
        return v
    }

    /// Decode the leading value, returning it and the bytes it used (ut_metadata data messages put raw data right after the dictionary)
    public static func decodePrefix(_ data: Data) throws -> (BValue, Int) {
        var p = Parser(bytes: [UInt8](data))
        let v = try p.value(depth: 0)
        return (v, p.i)
    }

    /// Raw bytes of a key's value in the top-level dictionary (a torrent's info dictionary must be SHA1-hashed as-is)
    public static func rawValue(forKey key: String, in data: Data) throws -> Data? {
        var p = Parser(bytes: [UInt8](data))
        p.capture = Array(key.utf8)
        _ = try p.value(depth: 0)
        guard let r = p.captured else { return nil }
        return Data(p.bytes[r])
    }

    public static func encode(_ value: BValue) -> Data {
        var out = [UInt8]()
        write(value, into: &out)
        return Data(out)
    }

    private static func write(_ value: BValue, into out: inout [UInt8]) {
        switch value {
        case .int(let v):
            out.append(UInt8(ascii: "i")); out += Array(String(v).utf8); out.append(UInt8(ascii: "e"))
        case .bytes(let d):
            out += Array(String(d.count).utf8); out.append(UInt8(ascii: ":")); out += d
        case .list(let l):
            out.append(UInt8(ascii: "l")); for v in l { write(v, into: &out) }; out.append(UInt8(ascii: "e"))
        case .dict(let d):
            out.append(UInt8(ascii: "d"))
            // Keys in ascending raw-byte order
            for k in d.keys.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
                write(.bytes(k), into: &out)
                write(d[k]!, into: &out)
            }
            out.append(UInt8(ascii: "e"))
        }
    }

    private struct Parser {
        let bytes: [UInt8]
        var i = 0
        var capture: [UInt8]?
        var captured: Range<Int>?

        init(bytes: [UInt8]) { self.bytes = bytes }

        mutating func value(depth: Int) throws -> BValue {
            guard depth < 64 else { throw BencodeError(message: "Bencoded data nested too deeply") }
            guard i < bytes.count else { throw BencodeError(message: "Incomplete bencoded data") }
            switch bytes[i] {
            case UInt8(ascii: "i"):
                i += 1
                let end = try find(UInt8(ascii: "e"))
                guard let s = String(bytes: bytes[i..<end], encoding: .ascii), let v = Int64(s) else {
                    throw BencodeError(message: "Invalid bencoded integer")
                }
                i = end + 1
                return .int(v)
            case UInt8(ascii: "l"):
                i += 1
                var list: [BValue] = []
                while true {
                    guard i < bytes.count else { throw BencodeError(message: "Unterminated bencoded list") }
                    if bytes[i] == UInt8(ascii: "e") { i += 1; break }
                    list.append(try value(depth: depth + 1))
                }
                return .list(list)
            case UInt8(ascii: "d"):
                i += 1
                var dict: [Data: BValue] = [:]
                while true {
                    guard i < bytes.count else { throw BencodeError(message: "Unterminated bencoded dictionary") }
                    if bytes[i] == UInt8(ascii: "e") { i += 1; break }
                    let key = try string()
                    let start = i
                    let v = try value(depth: depth + 1)
                    if depth == 0, let capture, captured == nil, key.elementsEqual(capture) { captured = start..<i }
                    dict[Data(key)] = v
                }
                return .dict(dict)
            default:
                return .bytes(Data(try string()))
            }
        }

        mutating func string() throws -> ArraySlice<UInt8> {
            let colon = try find(UInt8(ascii: ":"))
            guard colon > i, colon - i <= 12, let s = String(bytes: bytes[i..<colon], encoding: .ascii), let n = Int(s), n >= 0 else {
                throw BencodeError(message: "Invalid bencoded string length")
            }
            let start = colon + 1
            guard start + n <= bytes.count else { throw BencodeError(message: "Incomplete bencoded string") }
            i = start + n
            return bytes[start..<start + n]
        }

        func find(_ byte: UInt8) throws -> Int {
            var j = i
            while j < bytes.count {
                if bytes[j] == byte { return j }
                j += 1
            }
            throw BencodeError(message: "Incomplete bencoded data")
        }
    }
}
