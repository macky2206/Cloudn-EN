// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// Shared by international platforms: organize several qualities of one video into a single VideoMedia quality group.
/// The first is the default choice (the one each parser originally returned, which must be the highest quality); the rest follow for picking.
enum OverseasVariants {
    /// One quality (plain data, for offline testing)
    struct Option: Equatable, Sendable {
        var url: String
        var quality: String
        var size: Int64 = -1
        /// Separate audio track (DASH video track); needs muxing after download
        var audioURL = ""
        var isHLS = false
    }

    /// Maximum qualities listed per video
    static let maxOptions = 6

    /// Remove empty links, duplicate direct links and duplicate labels (keeping the first), up to limit; the first is kept as-is
    static func dedupe(_ options: [Option], limit: Int = maxOptions) -> [Option] {
        var urls = Set<String>()
        var labels = Set<String>()
        var out: [Option] = []
        for option in options where !option.url.isEmpty {
            guard !urls.contains(option.url) else { continue }
            if !option.quality.isEmpty {
                guard labels.insert(option.quality).inserted else { continue }
            }
            urls.insert(option.url)
            out.append(option)
            if out.count >= limit { break }
        }
        return out
    }

    /// Qualities → media. If only one remains after dedupe, don't group (matches the old behavior with a single quality);
    /// with several, they share a group; the first's file name is `stem.ext`, the rest get a quality suffix to avoid name clashes
    static func medias(_ options: [Option], stem: String, ext: String = "mp4", group: String,
                       kind: MediaKind = .video, headers: [String: String] = [:]) -> [VideoMedia] {
        let list = dedupe(options)
        guard list.count > 1 else {
            return list.map {
                VideoMedia(url: $0.url, kind: kind, fileName: "\(stem).\(ext)", size: $0.size, isHLS: $0.isHLS, headers: headers,
                           quality: $0.quality, audioURL: $0.audioURL)
            }
        }
        var names = Set<String>()
        var out: [VideoMedia] = []
        for (i, option) in list.enumerated() {
            var name = "\(stem).\(ext)"
            if i > 0 {
                let tag = fileTag(option.quality)
                name = "\(stem)_\(tag.isEmpty ? "v\(i + 1)" : tag).\(ext)"
                var n = 2
                while names.contains(name) {
                    name = "\(stem)_\(tag.isEmpty ? "v\(i + 1)" : tag)_\(n).\(ext)"
                    n += 1
                }
            }
            names.insert(name)
            out.append(VideoMedia(url: option.url, kind: kind, fileName: name, size: option.size, isHLS: option.isHLS,
                                  headers: headers, quality: option.quality, audioURL: option.audioURL, variantGroup: group))
        }
        return out
    }

    /// Quality label → file name suffix: `720P · H.265` → `720P_H.265`, `2.1 Mbps` → `2.1Mbps`
    static func fileTag(_ quality: String) -> String {
        let s = quality.replacingOccurrences(of: " · ", with: "_").replacingOccurrences(of: " ", with: "")
        return FileNames.sanitize(s)
    }

    /// Width/height → `1080P` (short side; if only one side is known, use it)
    static func label(width: Int, height: Int) -> String {
        let side = width > 0 && height > 0 ? min(width, height) : max(width, height)
        return side > 0 ? "\(side)P" : ""
    }

    /// Bitrate (bit/s) → `2.1 Mbps` / `832 kbps`
    static func label(bitrate: Int) -> String {
        guard bitrate > 0 else { return "" }
        if bitrate >= 1_000_000 { return String(format: "%.1f Mbps", Double(bitrate) / 1_000_000) }
        return "\(max(1, bitrate / 1000)) kbps"
    }

    /// Meta (Instagram / Threads) video_versions: the first is the default (what was taken before), the rest sorted by resolution high to low (same resolution keeps original order)
    static func metaVideoVersions(_ versions: [JSON]) -> [Option] {
        var all: [(index: Int, area: Int, option: Option)] = []
        for (i, v) in versions.enumerated() {
            let url = v["url"].string
            guard !url.isEmpty else { continue }
            let w = v["width"].int, h = v["height"].int
            all.append((i, w * h, Option(url: url, quality: label(width: w, height: h))))
        }
        guard let first = all.first else { return [] }
        let rest = all.dropFirst().sorted { $0.area != $1.area ? $0.area > $1.area : $0.index < $1.index }
        return [first.option] + rest.map { $0.option }
    }

    /// `1280x720` in a direct link path → `720P`
    static func label(fromPath url: String) -> String {
        guard let m = Rx(#"/(\d{2,5})x(\d{2,5})/"#).firstMatch(in: url), m.count >= 3 else { return "" }
        return label(width: Int(m[1]) ?? 0, height: Int(m[2]) ?? 0)
    }
}
