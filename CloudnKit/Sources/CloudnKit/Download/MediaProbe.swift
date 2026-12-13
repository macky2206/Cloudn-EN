// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// Probe media URLs before downloading: size for files; duration, quality and a bitrate-based size estimate for m3u8 (used by the web sniffing list)
public struct MediaProbeResult: Equatable, Sendable {
    /// Byte count; nil when unknown
    public var size: Int64?
    /// Size was estimated from bitrate × duration
    public var estimated = false
    /// Seconds; nil when unknown
    public var duration: Double?
    /// Short side of the resolution (720 means 720p); 0 when unknown
    public var height = 0

    public init(size: Int64? = nil, estimated: Bool = false, duration: Double? = nil, height: Int = 0) {
        self.size = size
        self.estimated = estimated
        self.duration = duration
        self.height = height
    }

    /// Very short or very small ones are most likely page preview clips / ads
    public var looksLikePreview: Bool {
        if let duration { return duration < 30 }
        if let size, !estimated { return size < 2 * 1024 * 1024 }
        return false
    }
}

public enum MediaProbe {
    public static func probe(_ url: String, headers: [String: String], isHLS: Bool, client: HTTPClient = .shared) async -> MediaProbeResult? {
        isHLS ? await probeHLS(url, headers: headers, client: client) : await probeFile(url, headers: headers, client: client)
    }

    /// HEAD first; if there's no length (or the server doesn't support HEAD), request just the first byte with Range and read Content-Range.
    /// The first-byte request is streamed: if the server ignores Range and returns the whole file, disconnect on the first chunk so the file isn't read into memory
    static func probeFile(_ url: String, headers: [String: String], client: HTTPClient) async -> MediaProbeResult? {
        let pairs = headers.sortedPairs
        if let r = try? await client.send(HTTPRequest(url: url, method: "HEAD", headers: pairs, timeout: 12)), r.isSuccess,
           let length = Int64(r.header("Content-Length") ?? ""), length > 0 {
            return MediaProbeResult(size: length)
        }
        guard let r = try? await HTTPClient.fetchPrefixResponse(url, headers: pairs, limit: 1, timeout: 12) else { return nil }
        return sizeFromRangeProbe(status: r.status, headers: r.headers).map { MediaProbeResult(size: $0) }
    }

    /// Range probe response → total file size: prefer the total from Content-Range; when the server ignores Range and returns 200, use Content-Length.
    /// headers keys are lowercase
    static func sizeFromRangeProbe(status: Int, headers: [String: String]) -> Int64? {
        guard (200..<300).contains(status) else { return nil }
        if let total = headers["content-range"].flatMap({ totalFromContentRange($0) }) { return total }
        if status == 200, let length = Int64(headers["content-length"] ?? ""), length > 0 { return length }
        return nil
    }

    static func probeHLS(_ url: String, headers: [String: String], client: HTTPClient) async -> MediaProbeResult? {
        guard var playlist = await load(url, headers: headers, client: client) else { return nil }
        var bandwidth = 0
        var height = 0
        if playlist.isMaster {
            guard let i = playlist.variants.indices.max(by: { playlist.variants[$0].bandwidth < playlist.variants[$1].bandwidth }),
                  let media = await load(playlist.variants[i].url, headers: headers, client: client) else { return nil }
            bandwidth = playlist.variants[i].bandwidth
            height = i < playlist.variantHeights.count ? playlist.variantHeights[i] : 0
            playlist = media
        }
        let duration = playlist.totalDuration
        var result = MediaProbeResult(duration: duration > 0 ? duration : nil, height: height)
        if bandwidth > 0 && duration > 0 {
            result.size = Int64(saturating: Double(bandwidth) * duration / 8)
            result.estimated = true
        } else if let first = playlist.segments.first,
                  let probed = await probeFile(first.url, headers: headers, client: client), let size = probed.size {
            // No bitrate given: estimate from the first segment's size × segment count
            // Server-provided sizes aren't trustworthy: skip the estimate if the multiplication overflows
            let (estimate, overflow) = size.multipliedReportingOverflow(by: Int64(playlist.segments.count))
            result.size = overflow ? nil : estimate
            result.estimated = true
        }
        return result
    }

    private static func load(_ url: String, headers: [String: String], client: HTTPClient) async -> M3U8? {
        guard let r = try? await client.send(.get(url, headers: headers.sortedPairs)), r.isSuccess, r.text.contains("#EXTM3U") else { return nil }
        return M3U8.parse(r.text, baseURL: r.url)
    }

    /// `bytes 0-0/12345` → 12345
    static func totalFromContentRange(_ value: String) -> Int64? {
        guard let total = value.split(separator: "/").last, let n = Int64(total.trimmingCharacters(in: .whitespaces)), n > 0 else { return nil }
        return n
    }
}
