// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// When a platform only gives one m3u8 master playlist (with several qualities), split it into selectable quality groups.
/// The first is still the original master playlist URL (downloads pick the highest bitrate automatically, as before); the rest are each quality's sub-playlist.
/// Qualities that reference separate audio tracks (AUDIO groups) aren't split: the standalone sub-playlist would have no sound
enum HLSVariants {
    /// Maximum number of m3u8s expanded per resolve, so collection-type results don't send too many requests
    static let maxExpanded = 4
    static let maxOptions = 6

    static func expand(_ medias: [VideoMedia], client: HTTPClient = .shared) async -> [VideoMedia] {
        let targets = medias.indices.filter { medias[$0].isHLS && medias[$0].kind == .video && medias[$0].variantGroup.isEmpty }
        guard !targets.isEmpty, targets.count <= maxExpanded else { return medias }
        var expanded: [Int: [VideoMedia]] = [:]
        await withTaskGroup(of: (Int, [VideoMedia]?).self) { group in
            for i in targets {
                let media = medias[i]
                group.addTask {
                    guard let r = try? await client.send(HTTPRequest(url: media.url, headers: media.headers.sortedPairs, timeout: 10)),
                          r.isSuccess, r.text.contains("#EXTM3U") else { return (i, nil) }
                    return (i, options(for: media, playlist: M3U8.parse(r.text, baseURL: r.url), group: "hls\(i)"))
                }
            }
            for await (i, list) in group { if let list { expanded[i] = list } }
        }
        guard !expanded.isEmpty else { return medias }
        return medias.indices.flatMap { expanded[$0] ?? [medias[$0]] }
    }

    /// Master playlist → quality groups; nil if it isn't a master playlist, has only one quality, or has separate audio tracks
    static func options(for media: VideoMedia, playlist: M3U8, group: String) -> [VideoMedia]? {
        guard playlist.isMaster, playlist.variants.count > 1,
              playlist.variantAudioGroups.allSatisfy({ $0 == nil }) else { return nil }
        // Keep only the highest-bitrate entry per quality, sorted by quality then bitrate, highest first
        var best: [String: (height: Int, bandwidth: Int, url: String)] = [:]
        for (i, v) in playlist.variants.enumerated() {
            let height = i < playlist.variantHeights.count ? playlist.variantHeights[i] : 0
            let key = height > 0 ? "h\(height)" : "b\(v.bandwidth)"
            if let old = best[key], old.bandwidth >= v.bandwidth { continue }
            best[key] = (height, v.bandwidth, v.url)
        }
        let sorted = best.values.sorted { ($0.height, $0.bandwidth) > ($1.height, $1.bandwidth) }
        guard sorted.count > 1 else { return nil }
        let base = (media.fileName as NSString).deletingPathExtension
        let ext = (media.fileName as NSString).pathExtension.isEmpty ? "mp4" : (media.fileName as NSString).pathExtension
        return sorted.prefix(maxOptions).enumerated().map { n, v in
            let label = label(height: v.height, bandwidth: v.bandwidth)
            return VideoMedia(url: n == 0 ? media.url : v.url, kind: media.kind,
                              fileName: n == 0 ? media.fileName : "\(base)_\(v.height > 0 ? "\(v.height)P" : "\(n)").\(ext)",
                              isHLS: true, headers: media.headers,
                              quality: n == 0 && !media.quality.isEmpty ? media.quality : label, variantGroup: group)
        }
    }

    static func label(height: Int, bandwidth: Int) -> String {
        if height > 0 { return "\(height)P" }
        return String(format: "%.1f Mbps", Double(bandwidth) / 1_000_000)
    }
}
