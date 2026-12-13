// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Small utilities shared by the Chinese platform parsers (Toutiao/Tieba/Official Accounts/Douban/Coolapk/Pipixia/Zuiyou), based on ParseHub (MIT, z-mio/ParseHub).
import Foundation

/// HTML utilities without a DOM library: entity decoding, tag stripping, getting elements by class, getting attributes.
enum DomesticHTML {
    private static let entityRegex = try! NSRegularExpression(pattern: "&(#[xX][0-9a-fA-F]+|#[0-9]+|[a-zA-Z]+);")

    /// HTML entity decoding (&amp; &lt; &#39; &#x3c; etc.)
    static func unescape(_ s: String) -> String {
        guard s.contains("&") else { return s }
        let ns = s as NSString
        var out = ""
        var last = 0
        for m in entityRegex.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            let body = ns.substring(with: m.range(at: 1))
            if let decoded = decodeEntity(body) {
                out += decoded
            } else {
                out += ns.substring(with: m.range)
            }
            last = m.range.location + m.range.length
        }
        out += ns.substring(from: last)
        return out
    }

    private static func decodeEntity(_ body: String) -> String? {
        if body.hasPrefix("#") {
            let digits = body.dropFirst()
            var value: UInt32?
            if digits.hasPrefix("x") || digits.hasPrefix("X") {
                value = UInt32(digits.dropFirst(), radix: 16)
            } else {
                value = UInt32(digits, radix: 10)
            }
            guard let v = value, let scalar = Unicode.Scalar(v) else { return nil }
            return String(Character(scalar))
        }
        switch body {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return "'"
        case "nbsp": return " "
        default: return nil
        }
    }

    /// Body HTML → plain text: line-break tags become newlines, tags stripped, entities decoded, blank lines collapsed
    static func text(_ html: String) -> String {
        var s = Rx(#"<br\s*/?>"#, ignoreCase: true).replacing(in: html, with: "\n")
        s = Rx(#"</(?:p|div|section|h[1-6]|li)>"#, ignoreCase: true).replacing(in: s, with: "\n")
        s = Rx(#"<[^>]*>"#).replacing(in: s, with: "")
        s = unescape(s)
        s = Rx(#"[ \t]+\n"#).replacing(in: s, with: "\n")
        s = Rx(#"\n{3,}"#).replacing(in: s, with: "\n\n")
        return s.trimmed
    }

    /// All `<name ...>` opening tags (whole tag text)
    static func openTags(_ name: String, in html: String) -> [String] {
        Rx("<" + name + #"\b[^>]*>"#, ignoreCase: true).allMatches(in: html).map { $0[0] }
    }

    /// Value of an attribute in a tag (entities decoded); `src` won't falsely match `data-src`
    static func attribute(_ name: String, in tag: String) -> String? {
        let rx = Rx(#"\s"# + Rx.escape(name) + #"\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))"#, ignoreCase: true)
        guard let m = rx.firstMatch(in: tag) else { return nil }
        let value = m.dropFirst().first(where: { !$0.isEmpty }) ?? ""
        return unescape(value)
    }

    /// Inner HTML of the first element whose class contains `cls` (finds the matching closing tag by counting same-named tags)
    static func element(class cls: String, in html: String) -> String? {
        let pattern = #"<([a-zA-Z][a-zA-Z0-9]*)(?=[\s>])[^>]*?\sclass\s*=\s*(["'])(?:[^"']*\s)?"#
            + Rx.escape(cls) + #"(?:\s[^"']*)?\2[^>]*>"#
        guard let open = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let ns = html as NSString
        guard let m = open.firstMatch(in: html, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let tag = ns.substring(with: m.range(at: 1))
        let start = m.range.location + m.range.length
        guard let tagRx = try? NSRegularExpression(pattern: "<(/?)" + tag + #"\b[^>]*>"#, options: [.caseInsensitive]) else { return nil }
        var depth = 1
        let rest = NSRange(location: start, length: ns.length - start)
        for t in tagRx.matches(in: html, range: rest) {
            let closing = t.range(at: 1).length > 0
            if closing {
                depth -= 1
                if depth == 0 {
                    return ns.substring(with: NSRange(location: start, length: t.range.location - start))
                }
            } else if !ns.substring(with: t.range).hasSuffix("/>") {
                depth += 1
            }
        }
        return ns.substring(from: start)
    }

    /// Guess the image extension from the direct link path
    static func imageExtension(_ url: String, fallback: String = "jpg") -> String {
        let path = URL(string: url)?.path ?? url.substringBefore("?")
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "jpeg", "jpg": return "jpg"
        case "png", "gif", "webp", "bmp", "heic", "avif": return ext
        default: return fallback
        }
    }

    /// Add https to protocol-relative / plain-http URLs
    static func absolute(_ url: String) -> String {
        if url.hasPrefix("//") { return "https:" + url }
        if url.hasPrefix("http://") || url.hasPrefix("https://") { return url }
        return url
    }
}

/// Lenient JS object literal (unquoted keys, single-quoted strings, trailing commas, comments, implicit conversions like `'0' * 1`),
/// which also parses plain JSON as-is; objects keep key order (Zuiyou takes images by "the last key").
indirect enum JSLiteral {
    case object([(String, JSLiteral)])
    case array([JSLiteral])
    case string(String)
    case int(Int64)
    case double(Double)
    case bool(Bool)
    case null

    static func parse(_ text: String) -> JSLiteral? {
        var p = JSLiteralParser(text)
        return p.parseTop()
    }

    subscript(key: String) -> JSLiteral? {
        guard case .object(let pairs) = self else { return nil }
        return pairs.last(where: { $0.0 == key })?.1
    }

    /// The object's values (in order of appearance)
    var orderedValues: [JSLiteral] {
        guard case .object(let pairs) = self else { return [] }
        return pairs.map { $0.1 }
    }

    var items: [JSLiteral] {
        guard case .array(let a) = self else { return [] }
        return a
    }

    var stringValue: String {
        switch self {
        case .string(let s): return s
        case .int(let n): return String(n)
        case .double(let d): return String(d)
        case .bool(let b): return b ? "true" : "false"
        default: return ""
        }
    }

    /// Convert to Foundation objects, then wrap for JSON access
    var foundation: Any {
        switch self {
        case .object(let pairs):
            var dict: [String: Any] = [:]
            for (k, v) in pairs { dict[k] = v.foundation }
            return dict
        case .array(let a): return a.map { $0.foundation }
        case .string(let s): return s
        case .int(let n): return NSNumber(value: n)
        case .double(let d): return NSNumber(value: d)
        case .bool(let b): return NSNumber(value: b)
        case .null: return NSNull()
        }
    }

    var json: JSON { JSON(foundation) }
}

struct JSLiteralParser {
    private let s: [Unicode.Scalar]
    private var i = 0
    /// Current nesting depth: web page data isn't trustworthy, and `[[[[…` nested tens of thousands deep would overflow the recursive parser's stack (an outright crash)
    private var depth = 0
    static let maxDepth = 256

    init(_ text: String) { s = Array(text.unicodeScalars) }

    /// Parse the leading value, ignoring what follows
    mutating func parseTop() -> JSLiteral? {
        skipSpace()
        return parseValue()
    }

    private func peek(_ offset: Int = 0) -> Unicode.Scalar? {
        let j = i + offset
        return j < s.count ? s[j] : nil
    }

    private static func isIdent(_ c: Unicode.Scalar) -> Bool {
        let v = c.value
        return (v >= 48 && v <= 57) || (v >= 65 && v <= 90) || (v >= 97 && v <= 122) || c == "_" || c == "$" || v > 127
    }

    private mutating func skipSpace() {
        while let c = peek() {
            if c == " " || c == "\n" || c == "\r" || c == "\t" || c == "\u{FEFF}" || c == "\u{A0}" || c == "\u{2028}" || c == "\u{2029}" {
                i += 1
            } else if c == "/" && peek(1) == "/" {
                while let d = peek(), d != "\n" { i += 1 }
            } else if c == "/" && peek(1) == "*" {
                i += 2
                while i < s.count && !(s[i] == "*" && peek(1) == "/") { i += 1 }
                i = min(i + 2, s.count)
            } else {
                return
            }
        }
    }

    private mutating func parseValue() -> JSLiteral? {
        guard var value = parsePrimary() else { return nil }
        // Trailing implicit conversions like " * 1", "|| default", ".replace(...)": consume them, keeping the first value
        while true {
            skipSpace()
            guard let c = peek() else { break }
            if c == "*" || c == "+" {
                i += 1
                skipSpace()
                _ = parsePrimary()
            } else if c == "|" && peek(1) == "|" {
                i += 2
                skipSpace()
                let alt = parsePrimary()
                if case .string(let str) = value, str.isEmpty, let alt { value = alt }
            } else {
                break
            }
        }
        return value
    }

    private mutating func parsePrimary() -> JSLiteral? {
        skipSpace()
        guard let c = peek() else { return nil }
        guard depth < Self.maxDepth else { return nil }
        depth += 1
        defer { depth -= 1 }
        var value: JSLiteral?
        switch c {
        case "{": value = parseObject()
        case "[": value = parseArray()
        case "\"", "'", "`": value = parseString().map { JSLiteral.string($0) }
        case "(":
            i += 1
            value = parseValue()
            skipSpace()
            if peek() == ")" { i += 1 }
        default:
            if c == "-" || c == "+" || c == "." || (c.value >= 48 && c.value <= 57) {
                value = parseNumber()
            } else if Self.isIdent(c) {
                value = parseIdentifierValue()
            } else {
                return nil
            }
        }
        skipPostfix()
        return value
    }

    /// Method calls like `.html(false)`, `.replace(/x/, 'y')`
    private mutating func skipPostfix() {
        while true {
            let save = i
            skipSpace()
            guard peek() == ".", let n = peek(1), Self.isIdent(n), !(n.value >= 48 && n.value <= 57) else { i = save; return }
            i += 1
            while let d = peek(), Self.isIdent(d) { i += 1 }
            skipSpace()
            if peek() == "(" { skipBalanced() }
        }
    }

    private mutating func skipBalanced() {
        var depth = 0
        while let c = peek() {
            if c == "\"" || c == "'" || c == "`" {
                _ = parseString()
                continue
            }
            if c == "(" { depth += 1 }
            if c == ")" {
                depth -= 1
                if depth <= 0 { i += 1; return }
            }
            i += 1
        }
    }

    private mutating func parseObject() -> JSLiteral? {
        i += 1
        var pairs: [(String, JSLiteral)] = []
        while true {
            skipSpace()
            guard let c = peek() else { return .object(pairs) }
            if c == "}" { i += 1; return .object(pairs) }
            if c == "," { i += 1; continue }
            var key = ""
            if c == "\"" || c == "'" {
                guard let k = parseString() else { return nil }
                key = k
            } else {
                while let d = peek(), Self.isIdent(d) || d == "-" { key.unicodeScalars.append(d); i += 1 }
                if key.isEmpty { return nil }
            }
            skipSpace()
            guard peek() == ":" else { return nil }
            i += 1
            guard let v = parseValue() else { return nil }
            pairs.append((key, v))
            skipSpace()
            if peek() == "," { i += 1 } else if peek() == "}" { i += 1; return .object(pairs) } else { return nil }
        }
    }

    private mutating func parseArray() -> JSLiteral? {
        i += 1
        var items: [JSLiteral] = []
        while true {
            skipSpace()
            guard let c = peek() else { return .array(items) }
            if c == "]" { i += 1; return .array(items) }
            if c == "," { i += 1; continue }
            guard let v = parseValue() else { return nil }
            items.append(v)
            skipSpace()
            if peek() == "," { i += 1 } else if peek() == "]" { i += 1; return .array(items) } else { return nil }
        }
    }

    private mutating func readHex(_ count: Int) -> UInt32? {
        guard i + count <= s.count else { return nil }
        var text = ""
        for k in 0..<count { text.unicodeScalars.append(s[i + k]) }
        guard let v = UInt32(text, radix: 16) else { return nil }
        i += count
        return v
    }

    private mutating func parseString() -> String? {
        guard let quote = peek() else { return nil }
        i += 1
        var out = String.UnicodeScalarView()
        var pendingHigh: UInt32?
        while let c = peek() {
            i += 1
            if c == quote {
                return String(out)
            }
            if c != "\\" {
                out.append(c)
                continue
            }
            guard let e = peek() else { break }
            i += 1
            var code: UInt32?
            switch e {
            case "n": out.append("\n")
            case "r": out.append("\r")
            case "t": out.append("\t")
            case "b": out.append("\u{08}")
            case "f": out.append("\u{0C}")
            case "v": out.append("\u{0B}")
            case "0": out.append("\u{0}")
            case "\n": break
            case "\r": if peek() == "\n" { i += 1 }
            case "x": code = readHex(2)
            case "u":
                if peek() == "{" {
                    i += 1
                    var hex = ""
                    while let d = peek(), d != "}" { hex.unicodeScalars.append(d); i += 1 }
                    i += 1
                    code = UInt32(hex, radix: 16)
                } else {
                    code = readHex(4)
                }
            default: out.append(e)
            }
            guard let v = code else { continue }
            if v >= 0xD800 && v <= 0xDBFF {
                pendingHigh = v
                continue
            }
            if v >= 0xDC00 && v <= 0xDFFF, let high = pendingHigh {
                pendingHigh = nil
                let combined = 0x10000 + ((high - 0xD800) << 10) + (v - 0xDC00)
                if let scalar = Unicode.Scalar(combined) { out.append(scalar) }
                continue
            }
            if let scalar = Unicode.Scalar(v) { out.append(scalar) }
        }
        return String(out)
    }

    private mutating func parseNumber() -> JSLiteral? {
        var text = ""
        if let c = peek(), c == "-" || c == "+" { text.unicodeScalars.append(c); i += 1 }
        if peek() == "I" {
            _ = parseIdentifierValue()
            return .double(text == "-" ? -Double.infinity : Double.infinity)
        }
        if peek() == "0", let x = peek(1), x == "x" || x == "X" {
            i += 2
            var hex = ""
            while let d = peek(), d.properties.isASCIIHexDigit { hex.unicodeScalars.append(d); i += 1 }
            let v = Int64(hex, radix: 16) ?? 0
            return .int(text == "-" ? -v : v)
        }
        var isFloat = false
        while let d = peek() {
            let isDigit = d.value >= 48 && d.value <= 57
            if isDigit {
                text.unicodeScalars.append(d)
            } else if d == "." || d == "e" || d == "E" {
                isFloat = true
                text.unicodeScalars.append(d)
            } else if (d == "-" || d == "+"), let last = text.unicodeScalars.last, last == "e" || last == "E" {
                text.unicodeScalars.append(d)
            } else {
                break
            }
            i += 1
        }
        if !isFloat, let n = Int64(text) { return .int(n) }
        guard let d = Double(text) else { return nil }
        return .double(d)
    }

    private mutating func parseIdentifierValue() -> JSLiteral? {
        var name = ""
        while let d = peek(), Self.isIdent(d) { name.unicodeScalars.append(d); i += 1 }
        switch name {
        case "true": return .bool(true)
        case "false": return .bool(false)
        case "null", "undefined": return .null
        case "NaN": return .double(Double.nan)
        case "Infinity": return .double(Double.infinity)
        default:
            // Variable reference / function call: no value available, treated as null
            skipSpace()
            if peek() == "(" { skipBalanced() }
            return .null
        }
    }
}

/// One quality of the same video (intermediate form for the Chinese parsers): listed first with "the default (highest quality) first",
/// then converted uniformly by `medias` into VideoMedia of the same group (deduped, limited, with distinct file names)
struct DomesticVariant: Equatable, Sendable {
    var url: String
    /// Short label shown in the picker, e.g. "1080P", "720P · H.265", "Ultra HD"
    var label: String
    /// Byte count; -1 when unknown
    var size: Int64 = -1
    var isHLS: Bool = false
    var audioURL: String = ""
    /// Request headers this quality needs on its own (uses the caller's when nil)
    var headers: [String: String]?

    init(url: String, label: String, size: Int64 = -1, isHLS: Bool = false, audioURL: String = "", headers: [String: String]? = nil) {
        self.url = url
        self.label = label
        self.size = size > 0 ? size : -1
        self.isHLS = isHLS
        self.audioURL = audioURL
        self.headers = headers
    }

    /// Maximum qualities listed per video
    static let maxCount = 6

    /// "Short side + P" (e.g. 1920×1080 → 1080P), with a suffix for H.265; uses fallback when width/height are unknown
    static func label(width: Int, height: Int, hevc: Bool = false, fallback: String = "") -> String {
        let side = width > 0 && height > 0 ? min(width, height) : max(width, height, 0)
        var text = side > 0 ? "\(side)P" : fallback
        if hevc { text = text.isEmpty ? "H.265" : text + " · H.265" }
        return text
    }

    /// Whether the codec name is H.265 / HEVC (including ByteDance's bytevc1)
    static func isHEVC(_ codec: String) -> Bool {
        let c = codec.lowercased()
        return c.contains("265") || c.contains("hevc") || c.contains("hvc1") || c.contains("hev1") || c.contains("bytevc1")
    }

    /// Remove empty URLs, dedupe by URL (keeping the first), up to maxCount
    static func normalized(_ list: [DomesticVariant], limit: Int = DomesticVariant.maxCount) -> [DomesticVariant] {
        var seen = Set<String>()
        var out: [DomesticVariant] = []
        for v in list where !v.url.isEmpty && seen.insert(v.url).inserted {
            out.append(v)
            if out.count >= limit { break }
        }
        return out
    }

    /// Label → file name suffix ("720P · H.265" → "720P_H.265")
    static func fileSuffix(_ label: String) -> String {
        let replaced = label.replacingOccurrences(of: "·", with: " ")
            .split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).joined(separator: "_")
        return FileNames.sanitize(replaced)
    }

    /// Qualities → VideoMedia: the first's file name is "base.ext", the rest "base_label.ext";
    /// when only one remains, no quality group is set (same as the old single result)
    static func medias(_ list: [DomesticVariant], base: String, ext: String = "mp4", group: String = "video",
                       kind: MediaKind = .video, headers: [String: String]) -> [VideoMedia] {
        let items = normalized(list)
        let groupName = items.count > 1 ? group : ""
        var usedSuffixes = Set<String>()
        var out: [VideoMedia] = []
        for (i, v) in items.enumerated() {
            let name: String
            if i == 0 {
                name = "\(base).\(ext)"
            } else {
                var suffix = fileSuffix(v.label)
                if suffix.isEmpty || usedSuffixes.contains(suffix) { suffix = suffix.isEmpty ? "v\(i + 1)" : "\(suffix)_\(i + 1)" }
                usedSuffixes.insert(suffix)
                name = "\(base)_\(suffix).\(ext)"
            }
            out.append(VideoMedia(url: v.url, kind: kind, fileName: name, size: v.size > 0 ? v.size : -1, isHLS: v.isHLS,
                                  headers: v.headers ?? headers, quality: v.label, audioURL: v.audioURL, variantGroup: groupName))
        }
        return out
    }
}
