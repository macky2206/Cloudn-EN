import XCTest
@testable import CloudnKit

/// Merged credential renewal, OAuth token reuse, Google / OneDrive errors, resume offsets etc. (offline)
final class CredentialRenewalTests: XCTestCase {
    private actor Counter {
        var value = 0
        func next() -> Int { value += 1; return value }
    }

    private actor MemoryStore: CredentialStore {
        var stored: [AccountKind: String]
        init(_ stored: [AccountKind: String]) { self.stored = stored }
        func cookie(for kind: AccountKind) async -> String? { stored[kind] }
        func updateCookie(_ new: String, replacing old: String, for kind: AccountKind) async {
            if stored[kind] == old { stored[kind] = new }
        }
    }

    func testConcurrentRenewalsRunOnce() async throws {
        let renewal = CredentialRenewal()
        let counter = Counter()
        let results = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    try await renewal.renew(.aliyun, raw: "old") {
                        try await Task.sleep(nanoseconds: 50_000_000)
                        return "new-\(await counter.next())"
                    }
                }
            }
            return try await group.reduce(into: [String]()) { $0.append($1) }
        }
        XCTAssertEqual(Set(results), ["new-1"])
        // A request that arrives with the old credential after renewal finished: use the fresh result directly, not the revoked old token
        let late = try await renewal.renew(.aliyun, raw: "old") { "new-\(await counter.next())" }
        XCTAssertEqual(late, "new-1")
        // Different platforms / credentials renew separately
        let other = try await renewal.renew(.xunlei, raw: "old") { "new-\(await counter.next())" }
        XCTAssertEqual(other, "new-2")
    }

    func testFailedRenewalIsNotCached() async throws {
        let renewal = CredentialRenewal()
        do {
            _ = try await renewal.renew(.gdrive, raw: "r") { throw CloudnError("boom") }
            XCTFail("should throw")
        } catch {}
        let value = try await renewal.renew(.gdrive, raw: "r") { "ok" }
        XCTAssertEqual(value, "ok")
    }

    func testValidatedRenewalHandoff() async {
        let renewal = CredentialRenewal()
        await renewal.recordValidated(.aliyun, consumedRefreshToken: "r0", renewed: "{\"refresh_token\":\"r1\"}")
        let hit = await renewal.validatedRenewal(.aliyun, refreshToken: "r0")
        let missOther = await renewal.validatedRenewal(.guangya, refreshToken: "r0")
        XCTAssertEqual(hit, "{\"refresh_token\":\"r1\"}")
        XCTAssertNil(missOther)
    }

    func testOAuthAccessTokenReusesStoredTokenWithoutNetwork() async throws {
        let expires = Int64(Date().timeIntervalSince1970) + 3600
        let cred = OAuthCredential(refreshToken: "rt", accessToken: "at-2", expiresAt: expires, name: "")
        let store = MemoryStore([.gdrive: cred.serialized])
        // Not expired: use directly
        let fresh = try await OAuthCredential.accessToken(.gdrive, provider: .google, credentials: store, client: .shared)
        XCTAssertEqual(fresh, "at-2")
        // The rejected token is old and the saved one was already renewed by another request: use the new one without renewing again
        let reused = try await OAuthCredential.accessToken(.gdrive, provider: .google, credentials: store, client: .shared, rejecting: "at-1")
        XCTAssertEqual(reused, "at-2")
        // Not signed in
        let none = try await OAuthCredential.accessToken(.onedrive, provider: .microsoft, credentials: store, client: .shared)
        XCTAssertNil(none)
    }

    func testOAuthErrorBrief() {
        let ms = "AADSTS70008: The provided authorization code or refresh token has expired.\r\nTrace ID: abc\r\nCorrelation ID: def"
        XCTAssertEqual(OAuthProvider.brief(ms), "AADSTS70008: The provided authorization code or refresh token has expired.")
        XCTAssertEqual(OAuthProvider.brief("bad request Trace ID: 123"), "bad request")
        XCTAssertEqual(OAuthProvider.brief(String(repeating: "x", count: 200)).count, 121)
        XCTAssertEqual(OAuthProvider.brief(""), "")
    }

    func testGoogleResumeOffset() {
        XCTAssertEqual(GoogleDriveResolver.resumeOffset("bytes=0-10485759"), 10_485_760)
        XCTAssertEqual(GoogleDriveResolver.resumeOffset("bytes=0-4095"), 4096)
        XCTAssertEqual(GoogleDriveResolver.resumeOffset(nil), 0)
        XCTAssertEqual(GoogleDriveResolver.resumeOffset("garbage"), 0)
    }

    func testGoogleListURLEncodesQuery() throws {
        let url = GoogleDriveResolver.listURL(query: GoogleDriveResolver.listQuery("abc"), orderBy: "folder,name", pageToken: "a+b/c=")
        let items = URLComponents(string: url)?.queryItems ?? []
        func value(_ n: String) -> String? { items.first { $0.name == n }?.value }
        XCTAssertEqual(value("q"), "'abc' in parents and trashed = false")
        XCTAssertEqual(value("pageToken"), "a+b/c=")
        XCTAssertTrue(url.contains("pageToken=a%2Bb"), url)
        XCTAssertFalse(GoogleDriveResolver.listURL(query: "x", orderBy: "name", pageToken: "").contains("pageToken"))
    }

    private func response(_ status: Int, _ body: String) -> HTTPResponse {
        HTTPResponse(status: status, headers: [:], cookies: [], body: Data(body.utf8), url: "https://example.com")
    }

    func testGoogleAPIErrorMapping() {
        func message(_ status: Int, reason: String, _ text: String = "English text") -> String {
            GoogleDriveResolver.apiError(response(status, #"{"error":{"message":"\#(text)","errors":[{"reason":"\#(reason)"}]}}"#)).message
        }
        XCTAssertEqual(message(401, reason: "authError"), "Google Drive login expired; sign in again on the \"Me\" tab")
        XCTAssertEqual(message(403, reason: "insufficientFilePermissions"), "You don't have permission for this operation")
        XCTAssertEqual(message(403, reason: "cannotDeletePermission", "Cannot delete an inherited permission."),
                       GoogleDriveResolver.inheritedShareError.message)
        XCTAssertEqual(message(429, reason: ""), "Too many requests to Google; try again later")
        XCTAssertEqual(message(503, reason: "backendError"), "Google Drive is temporarily unavailable (HTTP 503); try again later")
        XCTAssertEqual(message(400, reason: "badRequest", "Invalid value"), "Google Drive: Invalid value")
    }

    func testGraphErrorMapping() {
        func error(_ status: Int, code: String) -> CloudnError {
            OneDriveResolver.graphError(response(status, #"{"error":{"code":"\#(code)","message":"English"}}"#))
        }
        XCTAssertEqual(error(403, code: "accessDenied").code, 403)
        XCTAssertEqual(error(429, code: "activityLimitReached").message, "Too many requests to OneDrive; try again later")
        XCTAssertEqual(error(507, code: "insufficientStorage").message, "Not enough OneDrive space")
        XCTAssertEqual(error(502, code: "").message, "OneDrive is temporarily unavailable (HTTP 502); try again later")
        XCTAssertEqual(error(409, code: "nameAlreadyExists").message, "A file or folder with the same name already exists")
    }

    func testNetworkErrorText() {
        let timeout = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        XCTAssertEqual(HTTPError.from(timeout).errorDescription, "Network request failed: the request timed out")
        let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        XCTAssertEqual(HTTPError.from(offline).errorDescription, "Network request failed: not connected to the internet")
    }

    func testSingleStreamEndedEarly() {
        XCTAssertTrue(RangeTransfer.endedEarly(received: 10, total: 100))
        XCTAssertFalse(RangeTransfer.endedEarly(received: 100, total: 100))
        // Total length unknown (-1), or compressed transfer received more than the probed length: not a premature disconnect
        XCTAssertFalse(RangeTransfer.endedEarly(received: 10, total: -1))
        XCTAssertFalse(RangeTransfer.endedEarly(received: 150, total: 100))
    }
}
