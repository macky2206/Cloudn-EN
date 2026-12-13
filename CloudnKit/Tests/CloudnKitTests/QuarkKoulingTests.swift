import XCTest
@testable import CloudnKit

final class QuarkKoulingTests: XCTestCase {
    func testExtract() {
        XCTAssertEqual(QuarkKouling.extract("  绝对有效 咐置松君杂货铺叩苓\n"), "绝对有效 咐置松君杂货铺叩苓")
        // When the whole thing is wrapped in paired brackets the outer ones are removed; lead-in text is kept (the server uses it to tell Quark / UC)
        XCTAssertEqual(QuarkKouling.extract("「绝对有效 咐置松君杂货铺叩苓」"), "绝对有效 咐置松君杂货铺叩苓")
        XCTAssertEqual(QuarkKouling.extract("复制整段，打开「夸克APP」即可获取 /~f55235Aq4Q~:/"), "复制整段，打开「夸克APP」即可获取 /~f55235Aq4Q~:/")
        // Same brackets inside too: not a whole wrapper, kept as-is
        XCTAssertEqual(QuarkKouling.extract("「资源」打开「夸克APP」"), "「资源」打开「夸克APP」")
        // A bare passcode counts too; pure English and digits don't
        XCTAssertEqual(QuarkKouling.extract(" /~f55235Aq4Q~:/ "), "/~f55235Aq4Q~:/")
        XCTAssertNil(QuarkKouling.extract("abc123"))
        XCTAssertNil(QuarkKouling.extract("   "))
        XCTAssertNil(QuarkKouling.extract("「」"))
        XCTAssertNil(QuarkKouling.extract("看这个 https://example.com/a"))
        XCTAssertNil(QuarkKouling.extract("看这个 HTTP://example.com/a"))
        XCTAssertNil(QuarkKouling.extract(String(repeating: "字", count: 121)))
        XCTAssertNotNil(QuarkKouling.extract(String(repeating: "字", count: 120)))
    }

    func testMentionsQuarkOrUC() {
        XCTAssertTrue(QuarkKouling.mentionsQuarkOrUC("打开「夸克APP」即可获取"))
        XCTAssertTrue(QuarkKouling.mentionsQuarkOrUC("打开UC浏览器查看"))
        XCTAssertTrue(QuarkKouling.mentionsQuarkOrUC("复制这段 /~f55235Aq4Q~:/ 打开"))
        XCTAssertFalse(QuarkKouling.mentionsQuarkOrUC("张三丰资源"))
        XCTAssertFalse(QuarkKouling.mentionsQuarkOrUC("绝对有效 咐置松君杂货铺叩苓"))
    }

    func testRequest() throws {
        let req = QuarkKouling.request(for: "绝对有效 \"口令\"")
        XCTAssertEqual(req.url, "https://starsea-api.qwq.pics/api/resolve")
        XCTAssertEqual(req.method, "POST")
        XCTAssertLessThanOrEqual(req.timeout, 15)
        let headers = Dictionary(req.headers, uniquingKeysWith: { $1 })
        XCTAssertEqual(headers["X-API-Key"], QuarkKouling.apiKey)
        XCTAssertEqual(headers["Content-Type"], "application/json")
        XCTAssertEqual(headers["Accept"], "application/json")
        let body = try XCTUnwrap(req.body.flatMap { JSON(data: $0) })
        XCTAssertEqual(body["clipboard"].string, "绝对有效 \"口令\"")
        XCTAssertEqual(body["platform"].string, "auto")
        XCTAssertEqual(body["step"].string, "parse")
        XCTAssertNotNil(URL(string: req.url))
    }

    func testShareURLForPlatform() {
        XCTAssertEqual(QuarkKouling.shareURL(platform: "qk", pwdId: "81c7b58ff633"), "https://pan.quark.cn/s/81c7b58ff633")
        XCTAssertEqual(QuarkKouling.shareURL(platform: "UC", pwdId: "abc"), "https://drive.uc.cn/s/abc")
        XCTAssertEqual(QuarkKouling.shareURL(platform: "", pwdId: "abc"), "https://pan.quark.cn/s/abc")
        // The synthesized link must be recognized by local share detection, or the "passcode → local flow" path breaks
        let quark = ShareLinkParser.parse(QuarkKouling.shareURL(platform: "qk", pwdId: "81c7b58ff633"))
        XCTAssertEqual(quark?.platform, .quark)
        XCTAssertEqual(quark?.shareId, "81c7b58ff633")
        let uc = ShareLinkParser.parse(QuarkKouling.shareURL(platform: "uc", pwdId: "abcdef123456"))
        XCTAssertEqual(uc?.platform, .uc)
        XCTAssertEqual(uc?.shareId, "abcdef123456")
    }

    private func parse(_ status: Int, _ body: String) throws -> String {
        try QuarkKouling.shareURL(status: status, body: Data(body.utf8))
    }

    private func failure(_ status: Int, _ body: String) -> String? {
        do {
            _ = try parse(status, body)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func testParseSuccess() throws {
        XCTAssertEqual(try parse(200, #"{"success":true,"msg":"ok","data":{"platform":"qk","pwdId":"81c7b58ff633"}}"#),
                       "https://pan.quark.cn/s/81c7b58ff633")
        XCTAssertEqual(try parse(200, #"{"success":true,"data":{"platform":"uc","pwdId":"abcdef123456"}}"#),
                       "https://drive.uc.cn/s/abcdef123456")
    }

    func testParseFailures() {
        // When the server gives a reason, use it regardless of the HTTP code
        XCTAssertEqual(failure(200, #"{"success":false,"msg":"口令无效或已过期"}"#), "口令无效或已过期")
        XCTAssertEqual(failure(500, #"{"success":false,"msg":"口令已过期"}"#), "口令已过期")
        // Without JSON, the reason comes from the HTTP code
        XCTAssertEqual(failure(429, "Too Many Requests"), "The passcode service is busy; try again later")
        XCTAssertEqual(failure(401, ""), "Passcode service authentication failed; update the app")
        XCTAssertEqual(failure(502, "<html>bad gateway</html>"), "Passcode lookup failed (HTTP 502)")
        XCTAssertEqual(failure(200, #"{"success":false}"#), "Couldn't recognize this passcode")
        // Success but missing / malformed fields
        XCTAssertEqual(failure(200, #"{"success":true}"#), "Passcode lookup failed: response is missing data")
        XCTAssertEqual(failure(200, #"{"success":true,"data":{"platform":"qk","pwdId":""}}"#), "Passcode lookup failed: no share ID returned")
        XCTAssertEqual(failure(200, #"{"success":true,"data":{"platform":"qk","pwdId":"../evil?x=1"}}"#), "Passcode lookup failed: invalid share ID format")
    }

    func testResolveRejectsNonKouling() async {
        do {
            _ = try await QuarkKouling.resolve("  ")
            XCTFail("empty text shouldn't send a request")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Doesn't look like a Quark / UC passcode")
        }
    }
}
