import XCTest
@testable import CloudnKit

/// Small fixes in the resolve flow: size probing, classifying failed short-link expansion, passing cancellation, batch dedup, live photo pairing
final class ResolveFlowTests: XCTestCase {
    func testRangeProbeSize() {
        XCTAssertEqual(MediaProbe.sizeFromRangeProbe(status: 206, headers: ["content-range": "bytes 0-0/12345", "content-length": "1"]), 12345)
        // The server ignores Range: the whole file's length
        XCTAssertEqual(MediaProbe.sizeFromRangeProbe(status: 200, headers: ["content-length": "999"]), 999)
        // 206 without a total: Content-Length is only this segment and can't be used as the size
        XCTAssertNil(MediaProbe.sizeFromRangeProbe(status: 206, headers: ["content-range": "bytes 0-0/*", "content-length": "1"]))
        XCTAssertNil(MediaProbe.sizeFromRangeProbe(status: 200, headers: [:]))
        XCTAssertNil(MediaProbe.sizeFromRangeProbe(status: 404, headers: ["content-length": "999"]))
        XCTAssertNil(MediaProbe.sizeFromRangeProbe(status: 0, headers: [:]))
    }

    func testUnexpandedShortLink() {
        let short = DetectedVideoLink(platform: .douyin, kind: "short", id: "", url: "https://v.douyin.com/AbCd/")
        // No new URL after expanding: still "expansion failed"
        let same = VideoParseService.unexpandedError(original: short, resolved: short)
        XCTAssertEqual(same?.kind, .unsupported)
        XCTAssertTrue(same?.detail.contains("Failed to expand the short link") ?? false)
        XCTAssertNil(same?.sniffURL)

        // Expanded to an unrecognized page: unsupported, with the final URL attached for web sniffing
        let landed = DetectedVideoLink(platform: .douyin, kind: "short", id: "", url: "https://live.douyin.com/123456")
        let other = VideoParseService.unexpandedError(original: short, resolved: landed)
        XCTAssertEqual(other?.kind, .unsupported)
        XCTAssertTrue(other?.detail.hasPrefix("This kind of link isn't supported yet") ?? false)
        XCTAssertEqual(other?.sniffURL, "https://live.douyin.com/123456")
        XCTAssertEqual(other?.errorDescription, other?.detail)

        // Expanded successfully / Kuaishou short links go to the parser
        let video = DetectedVideoLink(platform: .douyin, kind: "video", id: "7300000000000000000", url: "https://www.douyin.com/video/7300000000000000000")
        XCTAssertNil(VideoParseService.unexpandedError(original: short, resolved: video))
        let ks = DetectedVideoLink(platform: .kuaishou, kind: "short", id: "", url: "https://v.kuaishou.com/abc")
        XCTAssertNil(VideoParseService.unexpandedError(original: ks, resolved: ks))

        // Short link expanded but the downstream parse failed (e.g. a DRM-protected series): add the expanded final URL as sniffURL
        let biliShort = DetectedVideoLink(platform: .bilibili, kind: "short", id: "", url: "https://b23.tv/eCg6ovZ")
        let biliEp = DetectedVideoLink(platform: .bilibili, kind: "ep", id: "2696933", url: "https://www.bilibili.com/bangumi/play/ep2696933")
        let drmErr = VideoParseError(.unsupported, "Bilibili series are DRM-protected; the video stream can't be extracted")
        let attached = VideoParseService.attachExpandedSniffURL(drmErr, original: biliShort, resolved: biliEp)
        XCTAssertEqual(attached.kind, .unsupported)
        XCTAssertEqual(attached.detail, drmErr.detail)
        XCTAssertEqual(attached.sniffURL, "https://www.bilibili.com/bangumi/play/ep2696933")
        // Kept unchanged when not a short link or sniffURL already set
        let unexpanded = VideoParseService.attachExpandedSniffURL(drmErr, original: biliEp, resolved: biliEp)
        XCTAssertNil(unexpanded.sniffURL)
        let customSniff = VideoParseError(.unsupported, drmErr.detail, sniffURL: "https://m.bilibili.com/bangumi/play/ep2696933")
        let preserved = VideoParseService.attachExpandedSniffURL(customSniff, original: biliShort, resolved: biliEp)
        XCTAssertEqual(preserved.sniffURL, "https://m.bilibili.com/bangumi/play/ep2696933")
    }

    func testVideoHTTPPropagatesCancellation() async {
        let task = Task { () -> Error? in
            do {
                _ = try await VideoHTTP.send(.get("https://10.255.255.1/never"))
                return nil
            } catch {
                return error
            }
        }
        task.cancel()
        let error = await task.value
        XCTAssertTrue(error is CancellationError, "cancellation should be rethrown as-is, got: \(String(describing: error))")
    }

    func testVideoHTTPKeepsErrorDetail() async {
        do {
            _ = try await VideoHTTP.send(.get(""))
            XCTFail("an invalid address should fail")
        } catch let error as VideoParseError {
            XCTAssertEqual(error.kind, .network)
            XCTAssertTrue(error.detail.contains("Invalid address"), error.detail)
        } catch {
            XCTFail("should be wrapped as VideoParseError: \(error)")
        }
    }

    func testDedupeLinks() {
        let urls = [
            "https://twitter.com/jack/status/20",
            "https://x.com/jack/status/20?s=46&t=abc",
            "https://www.bilibili.com/video/BV1xx411c7mD",
            "https://m.bilibili.com/video/BV1xx411c7mD?share_source=copy",
            "https://v.douyin.com/AbCd/",
            "https://v.douyin.com/EfGh/",
            "https://v.douyin.com/AbCd/",
            "https://example.com/not-a-video",
        ]
        XCTAssertEqual(VideoLinkParser.uniqueLinks(urls), [
            "https://twitter.com/jack/status/20",
            "https://www.bilibili.com/video/BV1xx411c7mD",
            "https://v.douyin.com/AbCd/",
            "https://v.douyin.com/EfGh/",
        ])
        // The same id with a different type isn't a duplicate
        let a = DetectedVideoLink(platform: .bangumi, kind: "subject", id: "1", url: "a")
        let b = DetectedVideoLink(platform: .bangumi, kind: "group", id: "1", url: "b")
        XCTAssertNotEqual(VideoLinkParser.dedupeKey(a), VideoLinkParser.dedupeKey(b))
    }

    func testLivePairs() {
        let img1 = VideoMedia(url: "https://i/1.jpg", kind: .image, fileName: "作品_1.jpg")
        let live1 = VideoMedia(url: "https://v/1.mp4", kind: .video, fileName: "作品_1_live.mp4", quality: "Live")
        let img2 = VideoMedia(url: "https://i/2.webp", kind: .image, fileName: "作品_2.webp")
        let live2 = VideoMedia(url: "https://v/2.mov", kind: .video, fileName: "作品_2_live.mov", quality: "Live")
        // A _live video without a same-named image is listed as a video as usual
        let orphan = VideoMedia(url: "https://v/3.mp4", kind: .video, fileName: "作品_3_live.mp4", quality: "Live")
        let video = VideoMedia(url: "https://v/main.mp4", kind: .video, fileName: "作品.mp4")
        let result = VideoParseResult(platform: .xiaohongshu, title: "作品", medias: [img1, live1, img2, live2, orphan, video])
        let pairs = result.livePairs
        XCTAssertEqual(pairs.count, 2)
        XCTAssertEqual(pairs[img1.id]?.id, live1.id)
        XCTAssertEqual(pairs[img2.id]?.id, live2.id)
        XCTAssertFalse(pairs.values.contains { $0.id == orphan.id || $0.id == video.id })
    }
}
