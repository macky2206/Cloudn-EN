// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import ImageIO
import SwiftUI
import UIKit

/// Network image with request headers (image hosts check Referer / UA, and the system AsyncImage can't send headers)
@MainActor
final class ImageLoader {
    static let shared = ImageLoader()
    private let cache = NSCache<NSString, UIImage>()
    private let urlCache = URLCache(memoryCapacity: 20 << 20, diskCapacity: 200 << 20)
    private var sessionProxy: NetworkProxy?
    private var session: URLSession
    private var inFlight: [String: Task<UIImage?, Never>] = [:]

    init() {
        let proxy = NetworkProxy.current
        sessionProxy = proxy
        session = Self.makeSession(proxy: proxy, urlCache: urlCache)
        cache.countLimit = 300
        // Cost is the decoded byte size, so flipping through many gallery images won't exhaust memory
        cache.totalCostLimit = 120 << 20
    }

    private static func makeSession(proxy: NetworkProxy?, urlCache: URLCache) -> URLSession {
        let config = URLSessionConfiguration.default
        config.httpShouldSetCookies = false
        config.urlCache = urlCache
        proxy?.apply(to: config)
        return URLSession(configuration: config)
    }

    private func currentSession() -> URLSession {
        let proxy = NetworkProxy.current
        if proxy != sessionProxy {
            session.finishTasksAndInvalidate()
            sessionProxy = proxy
            session = Self.makeSession(proxy: proxy, urlCache: urlCache)
        }
        return session
    }

    func clear() {
        cache.removeAllObjects()
        urlCache.removeAllCachedResponses()
    }

    func cached(_ url: String) -> UIImage? { cache.object(forKey: url as NSString) }

    func load(_ url: String, headers: [String: String]) async -> UIImage? {
        if let hit = cache.object(forKey: url as NSString) { return hit }
        if headers.isEmpty, let ongoing = inFlight[url] { return await ongoing.value }
        let activeSession = currentSession()
        let task = Task<UIImage?, Never> {
            guard let u = URL(string: url) else { return nil }
            var request = URLRequest(url: u)
            for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
            guard let (data, _) = try? await activeSession.data(for: request) else { return nil }
            // Originals are often 3–4K pixels (40–50 MB decoded), so decode downsampled to 1600 px on the longest side, on a background thread
            return await Task.detached(priority: .userInitiated, operation: { Self.downsample(data, maxPixel: 1600) }).value
        }
        if headers.isEmpty { inFlight[url] = task }
        let image = await task.value
        if headers.isEmpty { inFlight[url] = nil }
        if let image {
            let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
            cache.setObject(image, forKey: url as NSString, cost: cost)
        }
        return image
    }

    nonisolated static func downsample(_ data: Data, maxPixel: Int) -> UIImage? {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary) else { return UIImage(data: data) }
        let thumb: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, thumb as CFDictionary) else { return UIImage(data: data) }
        return UIImage(cgImage: cg)
    }
}

struct RemoteImage: View {
    let url: String
    var headers: [String: String] = [:]
    var contentMode: ContentMode = .fill

    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else {
                // While loading, just a warm gray block, no spinner (dozens of spinners in a gallery are noisy); an image icon on failure
                Rectangle()
                    .fill(Color.fillMuted)
                    .overlay {
                        if failed { IconView(.image, size: 20).foregroundStyle(Color.ink3) }
                    }
            }
        }
        .task(id: url) {
            guard !url.isEmpty else { image = nil; failed = true; return }
            // Address changed (list reuse): clear the previous image's failure flag first so the "failed" icon doesn't show while loading
            failed = false
            image = ImageLoader.shared.cached(url)
            if image == nil {
                image = await ImageLoader.shared.load(url, headers: headers)
                failed = image == nil
            }
        }
    }
}
