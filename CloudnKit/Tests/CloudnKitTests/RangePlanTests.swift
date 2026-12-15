import XCTest
@testable import CloudnKit

/// How the response to the pre-download probe (Range: bytes=0-0) determines the total length
final class RangePlanTests: XCTestCase {
    func testPartialContentUsesContentRangeTotal() throws {
        let r = try XCTUnwrap(RangeTransfer.planTotal(status: 206, headers: ["content-range": "bytes 0-0/50855936", "content-length": "1"]))
        XCTAssertEqual(r.total, 50_855_936)
        XCTAssertTrue(r.ranged)
    }

    /// Non-standard range responses like GuangYa Drive's aren't trustworthy; ask again without Range
    func testUntrustedRangeResponses() {
        XCTAssertNil(RangeTransfer.planTotal(status: 206, headers: ["content-length": "1"]))
        XCTAssertNil(RangeTransfer.planTotal(status: 206, headers: ["content-range": "bytes 0-0/*"]))
        XCTAssertNil(RangeTransfer.planTotal(status: 206, headers: ["content-range": "bytes 0-0/1"]))
        XCTAssertNil(RangeTransfer.planTotal(status: 206, headers: ["content-range": "bytes 0-1023/50855936"]))
        XCTAssertNil(RangeTransfer.planTotal(status: 200, headers: ["content-length": "1"]))
        XCTAssertNil(RangeTransfer.planTotal(status: 206, headers: ["content-range": "bytes 0-0/9999", "content-type": "text/html; charset=utf-8"]))
    }

    func testPlainProbe() {
        XCTAssertEqual(RangeTransfer.plainTotal(status: 200, headers: ["content-length": "50855936"]), 50_855_936)
        XCTAssertEqual(RangeTransfer.plainTotal(status: 200, headers: [:]), -1)
        XCTAssertEqual(RangeTransfer.plainTotal(status: 200, headers: ["content-length": "512", "content-type": "text/html"]), -1)
    }

    func testSizeMismatch() {
        XCTAssertNotNil(DownloadEngine.sizeMismatch(expected: 50_855_936, actual: 1))
        XCTAssertNil(DownloadEngine.sizeMismatch(expected: 50_855_936, actual: 50_855_936))
        XCTAssertNil(DownloadEngine.sizeMismatch(expected: -1, actual: 1))
        XCTAssertNil(DownloadEngine.sizeMismatch(expected: 1000, actual: 1))
    }

    /// A 206 that starts somewhere else, or belongs to a file of another size, must not be written into the file
    func testRangeResponseMustMatchSegment() {
        XCTAssertNil(RangeTransfer.rangeProblem("bytes 100-199/1000", offset: 100, total: 1000))
        XCTAssertNil(RangeTransfer.rangeProblem("bytes 100-199/*", offset: 100, total: 1000))
        XCTAssertNil(RangeTransfer.rangeProblem(nil, offset: 100, total: 1000))
        XCTAssertNil(RangeTransfer.rangeProblem("bytes 100-199/1000", offset: 100, total: -1))
        XCTAssertNotNil(RangeTransfer.rangeProblem("bytes 0-199/1000", offset: 100, total: 1000))
        XCTAssertNotNil(RangeTransfer.rangeProblem("bytes 100-199/2000", offset: 100, total: 1000))
    }
}
