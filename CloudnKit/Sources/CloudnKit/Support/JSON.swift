// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// Dynamic JSON access (semantics aligned with org.json's opt* family: missing values give defaults instead of throwing).
/// Platform APIs have many fields and structures drift between versions, so modeling each with Codable costs too much.
public struct JSON: @unchecked Sendable {
    public let raw: Any?

    public init(_ raw: Any?) { self.raw = raw is NSNull ? nil : raw }

    public init?(data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return nil }
        self.init(obj)
    }

    public init?(text: String) {
        guard let data = text.data(using: .utf8) else { return nil }
        self.init(data: data)
    }

    public static func object(_ dict: [String: Any]) -> JSON { JSON(dict) }

    public subscript(key: String) -> JSON {
        JSON((raw as? [String: Any])?[key])
    }

    public subscript(index: Int) -> JSON {
        guard let arr = raw as? [Any], index >= 0, index < arr.count else { return JSON(nil) }
        return JSON(arr[index])
    }

    public var isNull: Bool { raw == nil }
    public var dictionary: [String: Any]? { raw as? [String: Any] }
    public var isObject: Bool { raw is [String: Any] }
    public var array: [JSON] { (raw as? [Any])?.map { JSON($0) } ?? [] }
    public var isArray: Bool { raw is [Any] }
    public var keys: [String] { dictionary.map { Array($0.keys) } ?? [] }

    /// String value; numbers/booleans are converted to strings, missing and JSON null return an empty string (so "null" isn't treated as content)
    public var string: String {
        switch raw {
        case let s as String: return s
        case let n as NSNumber:
            if CFGetTypeIDCompat.isBool(n) { return n.boolValue ? "true" : "false" }
            if n.doubleValue == n.doubleValue.rounded(), abs(n.doubleValue) < 9.0e15 { return String(n.int64Value) }
            return n.stringValue
        default: return ""
        }
    }

    public var int: Int { Int(int64) }

    /// Numbers beyond Int64 range (e.g. 1e30) and strings "nan" / "inf" can't convert to Int64 directly (it would crash): clamp to range, non-finite values give 0
    public var int64: Int64 {
        switch raw {
        case let n as NSNumber:
            let d = n.doubleValue
            if d.isFinite, abs(d) < 9.0e18 { return n.int64Value }
            return Int64(saturating: d)
        case let s as String: return Int64(s.trimmed) ?? Int64(saturating: Double(s.trimmed) ?? 0)
        default: return 0
        }
    }

    /// nan / inf (the string "inf", or Infinity from lenient JS parsing) are treated as 0: downstream code often converts durations etc. to integers, and non-finite values would crash the conversion
    public var double: Double {
        let d: Double
        switch raw {
        case let n as NSNumber: d = n.doubleValue
        case let s as String: d = Double(s.trimmed) ?? 0
        default: return 0
        }
        return d.isFinite ? d : 0
    }

    public var bool: Bool {
        switch raw {
        case let n as NSNumber: return n.boolValue
        case let s as String: return s == "true" || s == "1"
        default: return false
        }
    }

    /// Whether the key exists (a null value counts as existing)
    public func has(_ key: String) -> Bool { (raw as? [String: Any])?.keys.contains(key) ?? false }

    /// Try several candidate keys in order, returning the first non-empty string
    public func string(_ keys: String...) -> String {
        for k in keys { let v = self[k].string; if !v.isEmpty { return v } }
        return ""
    }

    /// Try several candidate keys in order, returning the first object
    public func object(_ keys: String...) -> JSON {
        for k in keys where self[k].isObject { return self[k] }
        return JSON(nil)
    }

    /// Try several candidate keys in order, returning the first array
    public func arrayValue(_ keys: String...) -> [JSON] {
        for k in keys where self[k].isArray { return self[k].array }
        return []
    }

    public static func serialize(_ value: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: value, options: [])) ?? Data("{}".utf8)
    }
}

public extension Int64 {
    /// Double → Int64 without crashing: clamp out-of-range values to min / max, NaN gives 0 (Int64(Double) crashes on these)
    init(saturating value: Double) {
        if value.isNaN {
            self = 0
        } else if value >= 9.223372036854775e18 {
            self = .max
        } else if value <= -9.223372036854775e18 {
            self = .min
        } else {
            self = Int64(value)
        }
    }
}

public extension Int {
    /// Double → Int without crashing: clamp out of range, NaN gives 0
    init(saturating value: Double) { self = Int(truncatingIfNeeded: Int64(saturating: value)) }
}

/// Whether an NSNumber is a boolean (Linux has no CFBooleanGetTypeID, so check objCType)
enum CFGetTypeIDCompat {
    static func isBool(_ n: NSNumber) -> Bool {
        #if canImport(Darwin)
        return CFGetTypeID(n) == CFBooleanGetTypeID()
        #else
        return String(cString: n.objCType) == "c" && (n.int8Value == 0 || n.int8Value == 1) && n is Bool
        #endif
    }
}

/// Key-order-preserving compact JSON encoding (aligned with org.json's toString): some platforms sign the "plain-text body string",
/// and JSONSerialization doesn't guarantee key order, so signatures wouldn't match.
public indirect enum OrderedJSON: Sendable {
    case object([(String, OrderedJSON)])
    case array([OrderedJSON])
    case string(String)
    case int(Int64)
    case bool(Bool)
    case null

    public var text: String {
        switch self {
        case .null: return "null"
        case .object(let pairs): return "{" + pairs.map { OrderedJSON.quote($0.0) + ":" + $0.1.text }.joined(separator: ",") + "}"
        case .array(let items): return "[" + items.map(\.text).joined(separator: ",") + "]"
        case .string(let s): return OrderedJSON.quote(s)
        case .int(let n): return String(n)
        case .bool(let b): return b ? "true" : "false"
        }
    }

    static func quote(_ s: String) -> String {
        var out = "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if scalar.value < 0x20 {
                    let hex = String(scalar.value, radix: 16)
                    out += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }
}
