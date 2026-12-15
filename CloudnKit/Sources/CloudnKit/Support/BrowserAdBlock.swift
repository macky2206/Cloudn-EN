// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// Rules for the visible browser only. Never filter documents, media, fetch/XHR
/// (including HLS playlists and segments), or first-party resources.
public enum BrowserAdBlock {
    private static let domains = [
        "doubleclick.net", "googlesyndication.com", "googleadservices.com",
        "adnxs.com", "adsrvr.org", "amazon-adsystem.com", "criteo.com",
        "criteo.net", "pubmatic.com", "rubiconproject.com", "openx.net",
        "taboola.com", "outbrain.com", "popads.net", "popcash.net",
        "adsterra.com", "exoclick.com", "adform.net", "adroll.com"
    ]

    /// Accept a website or a pasted link. Only the exact hostname is stored.
    public static func exceptionHost(_ input: String) -> String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = text.contains("://") ? text : "https://" + text
        guard let url = BrowserAddress.webURL(address), url.user == nil, url.password == nil,
              let host = url.host?.lowercased(), host.count <= 253,
              host.contains(".") || host == "localhost" else { return nil }
        for label in host.split(separator: ".", omittingEmptySubsequences: false) {
            guard (1...63).contains(label.count), label.first != "-", label.last != "-",
                  label.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return nil }
        }
        return host
    }

    public static func rules(exceptions: Set<String>) throws -> String {
        let hosts = exceptions.sorted()
        let rules = domains.map { domain -> [String: Any] in
            let escaped = domain.replacingOccurrences(of: ".", with: #"\."#)
            var trigger: [String: Any] = [
                "url-filter": #"^https?://([^/:]+\.)?\#(escaped)[:/]"#,
                "load-type": ["third-party"],
                "resource-type": ["script", "image", "style-sheet"]
            ]
            if !hosts.isEmpty { trigger["unless-domain"] = hosts }
            return ["trigger": trigger, "action": ["type": "block"]]
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: rules), as: UTF8.self)
    }
}
