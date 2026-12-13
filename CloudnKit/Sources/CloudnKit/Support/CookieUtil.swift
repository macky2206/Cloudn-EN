// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// Cookie string utilities (request-header form `a=1; b=2`).
public enum CookieUtil {
    /// `a=1; b=2` → ordered key-value pairs (duplicate keys keep the last one)
    public static func parse(_ cookie: String) -> [(name: String, value: String)] {
        var result: [(String, String)] = []
        for part in cookie.split(separator: ";") {
            let kv = part.trimmingCharacters(in: .whitespaces)
            guard let eq = kv.firstIndex(of: "="), eq != kv.startIndex else { continue }
            let name = String(kv[..<eq])
            let value = String(kv[kv.index(after: eq)...])
            if let i = result.firstIndex(where: { $0.0 == name }) { result[i].1 = value } else { result.append((name, value)) }
        }
        return result
    }

    public static func build(_ pairs: [(name: String, value: String)]) -> String {
        pairs.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    public static func value(of name: String, in cookie: String) -> String? {
        parse(cookie).first(where: { $0.name == name })?.value
    }

    /// Set or replace a key
    public static func setting(_ name: String, _ value: String, in cookie: String) -> String {
        var pairs = parse(cookie)
        if let i = pairs.firstIndex(where: { $0.name == name }) { pairs[i].value = value } else { pairs.append((name, value)) }
        return build(pairs)
    }

    public static func removing(_ name: String, from cookie: String) -> String {
        build(parse(cookie).filter { $0.name != name })
    }

    /// Merge only the keys in `tracked` from response cookies back into the original cookie (Quark/UC __puus/__pus renewal)
    public static func merge(_ original: String, with cookies: [(name: String, value: String)], tracked: Set<String>) -> String {
        var merged = original
        for c in cookies where tracked.contains(c.name) && !c.value.isEmpty {
            merged = setting(c.name, c.value, in: merged)
        }
        return merged
    }

    /// Merge two cookie strings (the latter overrides same-named keys in the former)
    public static func join(_ a: String, _ b: String) -> String {
        var pairs = parse(a)
        for (n, v) in parse(b) {
            if let i = pairs.firstIndex(where: { $0.name == n }) { pairs[i].value = v } else { pairs.append((n, v)) }
        }
        return build(pairs)
    }

    /// Split Set-Cookie headers joined with commas: split only where a comma is followed by name=, avoiding commas inside Expires
    static func splitSetCookieHeader(_ raw: String) -> [(String, String)] {
        let entries = Rx(#",\s*(?=[^;,\s=]+=)"#).replacing(in: raw, with: "\n").split(separator: "\n")
        var result: [(String, String)] = []
        for entry in entries {
            let kv = String(entry).substringBefore(";").trimmingCharacters(in: .whitespaces)
            guard let eq = kv.firstIndex(of: "="), eq != kv.startIndex else { continue }
            let name = String(kv[..<eq])
            let lower = name.lowercased()
            // Attribute names aren't cookies
            if ["expires", "path", "domain", "max-age", "samesite"].contains(lower) { continue }
            result.append((name, String(kv[kv.index(after: eq)...])))
        }
        return result
    }
}
