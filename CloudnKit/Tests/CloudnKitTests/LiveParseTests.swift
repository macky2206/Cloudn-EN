import XCTest
@testable import CloudnKit

/// Online check: parse each platform with real links to confirm APIs haven't changed and direct links are reachable.
/// Only runs when CLOUDN_LIVE=1 is set (daily scheduled job .github/workflows/live.yml), skipped otherwise.
/// Links are mostly from yt-dlp's test cases (long-lived public posts). Chinese platforms block access from overseas servers, so they aren't checked here.
final class LiveParseTests: XCTestCase {
    private static let service = VideoParseService(credentials: NoCredentials(), webExtractor: nil)

    override func setUpWithError() throws {
        guard ProcessInfo.processInfo.environment["CLOUDN_LIVE"] == "1" else {
            throw XCTSkip("The online check only runs when CLOUDN_LIVE=1")
        }
    }

    func testYouTube() async throws { try await check("https://www.youtube.com/watch?v=jNQXAC9IVRw") }
    func testBilibili() async throws { try await check("https://www.bilibili.com/video/BV13x41117TL") }
    func testTwitter() async throws { try await check("https://twitter.com/s2FAKER/status/1621117700482416640") }
    func testTikTok() async throws { try await check("https://www.tiktok.com/@patroxofficial/video/6742501081818877190") }
    func testInstagram() async throws { try await check("https://www.instagram.com/p/BQ0eAlwhDrw/") }
    func testFacebook() async throws { try await check("https://www.facebook.com/radiokicksfm/videos/3676516585958356/") }
    func testReddit() async throws { try await check("https://www.reddit.com/r/videos/comments/6rrwyj/that_small_heart_attack/") }
    func testPinterest() async throws { try await check("https://www.pinterest.com/pin/664281013778109217/") }
    func testTumblr() async throws { try await check("https://tatianamaslanydaily.tumblr.com/post/54196191430/orphan-black-dvd-extra-behind-the-scenes") }
    func testImgur() async throws { try await check("https://imgur.com/A61SaA1") }
    func testBluesky() async throws { try await check("https://bsky.app/profile/bsky.app/post/3l3vgf77uco2g") }
    func testSnapchat() async throws { try await check("https://www.snapchat.com/spotlight/W7_EDlXWTBiXAEEniNoMPwAAYYWtidGhudGZpAX1TKn0JAX1TKnXJAAAAAA") }
    func testVimeo() async throws { try await check("https://vimeo.com/76979871") }
    func testDailymotion() async throws { try await check("https://www.dailymotion.com/video/x5kesuj") }
    func testTwitchClip() async throws { try await check("https://clips.twitch.tv/FaintLightGullWholeWheat") }
    func testSoundCloud() async throws { try await check("https://soundcloud.com/ethmusic/lostin-powers-she-so-heavy") }

    /// Parses at least one media, and the first media's direct link can be probed (size or duration).
    /// Platform risk control against datacenter IPs (YouTube "confirm you're not a bot", Reddit blocking etc.) is an environment issue: recorded as "restricted" and skipped, not a failure
    private func check(_ url: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        guard let link = VideoLinkParser.parse(url) else {
            report(url, ok: false, detail: "Link detection failed")
            return XCTFail("Link detection failed: \(url)", file: file, line: line)
        }
        let name = link.platform.displayName
        do {
            let result = try await Self.service.parse(link)
            guard let media = result.medias.first else {
                report(name, ok: false, detail: "No media parsed")
                return XCTFail("\(name): no media parsed", file: file, line: line)
            }
            let probe = await MediaProbe.probe(media.url, headers: media.headers, isHLS: media.isHLS)
            let reachable = probe.map { $0.size != nil || $0.duration != nil } ?? false
            let detail = "\(result.medias.count) media" + (media.quality.isEmpty ? "" : ", first \(media.quality)")
                + (reachable ? "" : ", but the direct link probe failed")
            report(name, ok: reachable, detail: detail)
            XCTAssertTrue(reachable, "\(name): direct link probe failed \(media.url)", file: file, line: line)
        } catch {
            let detail = error.localizedDescription + ((error as? VideoParseError).map { " (\($0.detail))" } ?? "")
            if Self.isEnvironmentBlock(error) {
                report(name, ok: nil, detail: "Datacenter IP restricted: " + detail)
                throw XCTSkip("\(name): datacenter IP restricted, skipped")
            }
            report(name, ok: false, detail: detail)
            XCTFail("\(name): \(error.localizedDescription)", file: file, line: line)
        }
    }

    static func isEnvironmentBlock(_ error: Error) -> Bool {
        if let e = error as? VideoParseError, e.kind == .blocked { return true }
        let text = error.localizedDescription + ((error as? VideoParseError)?.detail ?? "")
        return ["not a bot", "risk control", "HTTP 412", "HTTP 429", "requires signing in"].contains { text.contains($0) }
    }

    /// One line per platform written to the report file (CLOUDN_LIVE_REPORT); the scheduled job posts it to the run summary
    private func report(_ name: String, ok: Bool?, detail: String) {
        guard let path = ProcessInfo.processInfo.environment["CLOUDN_LIVE_REPORT"] else { return }
        let mark = ok.map { $0 ? "✅" : "❌" } ?? "⚠️"
        let line = "| \(name) | \(mark) | \(detail.replacingOccurrences(of: "|", with: "/")) |\n"
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            handle.closeFile()
        } else {
            _ = FileManager.default.createFile(atPath: path, contents: Data(line.utf8))
        }
    }
}
