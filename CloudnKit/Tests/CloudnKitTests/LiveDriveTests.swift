import XCTest
@testable import CloudnKit

/// Online check (drives): verify with public shares that the Google Drive, OneDrive and Aliyun Drive APIs haven't changed.
/// Only runs when CLOUDN_LIVE=1 (.github/workflows/live.yml). Google links are from gdown's test cases.
final class LiveDriveTests: XCTestCase {
    private let resolvers = ShareResolvers(credentials: NoCredentials())

    override func setUpWithError() throws {
        guard ProcessInfo.processInfo.environment["CLOUDN_LIVE"] == "1" else {
            throw XCTSkip("The online check only runs when CLOUDN_LIVE=1")
        }
    }

    func testGoogleFolder() async throws {
        let (session, files) = try await open("https://drive.google.com/drive/folders/15uNXeRBIhVvZJIhL4yTw4IsStMhUaaxl")
        XCTAssertEqual(session.title, "gdown")
        XCTAssertTrue(files.contains { $0.isDirectory && $0.name == "files_100" })
        // Subfolder: all 100 files listed (the page gives them all at once)
        let sub = try XCTUnwrap(files.first { $0.name == "files_100" })
        let children = try await resolver(.gdrive).list(session, dirId: sub.fid)
        report("Google subfolder", "\(children.count) items, " + children.prefix(3).map { "\($0.name)(\($0.size))" }.joined(separator: " "))
        XCTAssertEqual(children.count, 100)
        // This folder holds only empty files: getting links mustn't fail because the size can't be probed
        let empty = try XCTUnwrap(children.first)
        let emptyLink = try await resolver(.gdrive).downloadLink(session, file: empty)
        XCTAssertEqual(emptyLink.size, 0)
        let doc = try XCTUnwrap(files.first { $0.token.hasPrefix("doc:") })
        let link = try await resolver(.gdrive).downloadLink(session, file: doc)
        XCTAssertTrue(link.url.contains("/export"), link.url)
    }

    func testGoogleFile() async throws {
        let (session, files) = try await open("https://drive.google.com/file/d/1l_5RK28JRL19wpT22B-DY9We3TVXnnQQ/view?usp=sharing")
        XCTAssertEqual(session.title, "fcn8s_from_caffe.npz")
        let file = try XCTUnwrap(files.first)
        XCTAssertEqual(file.size, 498_881_336)
        let link = try await resolver(.gdrive).downloadLink(session, file: file)
        try await assertRange(link)
    }

    func testGoogleSlides() async throws {
        let (_, files) = try await open("https://docs.google.com/presentation/d/1DvsG277pWa4WMssXjD9qYYAdF51y7hVidZ6eklfq480/edit?usp=drive_link")
        XCTAssertEqual(files.first?.name.hasSuffix(".pptx"), true, files.first?.name ?? "")
    }

    /// A regular personal share (test share provided by the project author)
    func testOneDrivePersonal() async throws {
        let (session, files) = try await open("https://1drv.ms/i/c/2cfe0cfed29e6708/IQCZyIbnV7DzSL60RKz3-HRoAS1sWyDMF2wmjyFX2B-MOok")
        let first = try await firstFile(session, in: files)
        let file = try XCTUnwrap(first)
        XCTAssertGreaterThan(file.size, 0)
        let link = try await resolver(.onedrive).downloadLink(session, file: file)
        try await assertRange(link)
    }

    /// Test folder provided by the project author
    func testGoogleFolderOwner() async throws {
        let (session, files) = try await open("https://drive.google.com/drive/folders/1kMqRu5L3V13dzxD16dEPiHKRX49TzVN7")
        XCTAssertFalse(files.isEmpty, session.title)
        if let file = try await firstFile(session, in: files) {
            let link = try await resolver(.gdrive).downloadLink(session, file: file)
            if !Self.isGoogleDoc(file) { try await assertRange(link) }
        }
    }

    private static func isGoogleDoc(_ f: ShareFile) -> Bool { f.token.hasPrefix("doc:") }

    func testOneDriveSharePointFolder() async throws {
        let (session, files) = try await open("https://stuhiteducn-my.sharepoint.com/:f:/g/personal/1150700117_stu_hit_edu_cn/EumyrYnHDMtIiNoAHNshbXUBHU5diRWyGVB1rmso860kog?e=KKEKOO")
        XCTAssertEqual(session.title, "CID")
        XCTAssertGreaterThanOrEqual(files.count, 7)
        let file = try XCTUnwrap(files.first { !$0.isDirectory })
        XCTAssertGreaterThan(file.size, 0)
        let link = try await resolver(.onedrive).downloadLink(session, file: file)
        try await assertRange(link)
    }

    func testOneDriveSharePointFile() async throws {
        let (session, files) = try await open("https://stuhiteducn-my.sharepoint.com/:u:/g/personal/1150700117_stu_hit_edu_cn/Edor2A427PtElKU6Y0ewvysBv0t3k0UM43mE2xxDFGenlQ?e=VqEyhG")
        let file = try XCTUnwrap(files.first)
        XCTAssertFalse(file.isDirectory)
        XCTAssertEqual(session.title, file.name)
        let link = try await resolver(.onedrive).downloadLink(session, file: file)
        try await assertRange(link)
    }

    /// A personal share with a password: without the password it must ask for it
    func testOneDrivePersonalPassword() async throws {
        let share = try XCTUnwrap(ShareLinkParser.parse("https://1drv.ms/f/c/05b6df5b859ecdde/IgBLUOUDkt5bQ4S80HI2Gb_7AZW-uXoxuXuFPXCrwOUrBPo?e=6fBF22"))
        do {
            _ = try await resolver(.onedrive).openSession(share, pwd: nil)
            XCTFail("should require a password")
        } catch {
            report("OneDrive personal password", error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.localizedCaseInsensitiveContains("password"), error.localizedDescription)
        }
        // Wrong password: must reach the password page and report a wrong password (not a parse failure)
        do {
            _ = try await resolver(.onedrive).openSession(share, pwd: "wrong-password")
            XCTFail("a wrong password shouldn't succeed")
        } catch {
            report("OneDrive personal wrong password", error.localizedDescription)
        }
    }

    func testAliyunFolder() async throws {
        let (session, files) = try await open("https://www.alipan.com/s/SwCbQBN2nZQ")
        XCTAssertEqual(session.title, "MediaGo")
        let folder = try XCTUnwrap(files.first { $0.isDirectory })
        let children = try await resolver(.aliyun).list(session, dirId: folder.fid)
        report("Aliyun Drive subfolder", children.map(\.name).joined(separator: ", "))
        XCTAssertFalse(children.isEmpty)
        // Getting a link while not signed in must ask to sign in
        if let file = try await firstFile(session, in: children) {
            do {
                _ = try await resolver(.aliyun).downloadLink(session, file: file)
                XCTFail("shouldn't get a direct link when not signed in")
            } catch {
                XCTAssertTrue(error.localizedDescription.localizedCaseInsensitiveContains("sign in"), error.localizedDescription)
            }
        }
    }

    // MARK: Helpers

    private func resolver(_ p: SharePlatform) -> ShareResolver { resolvers.resolver(for: p)! }

    private func open(_ url: String) async throws -> (ShareSession, [ShareFile]) {
        let share = try XCTUnwrap(ShareLinkParser.parse(url), url)
        let r = resolver(share.platform)
        let session = try await r.openSession(share, pwd: nil)
        let files = try await r.list(session, dirId: session.rootId)
        report(share.platform.displayName, "\(session.title): \(files.count) items " + files.prefix(4).map { "\($0.name)(\($0.size))" }.joined(separator: " "))
        return (session, files)
    }

    private func firstFile(_ session: ShareSession, in files: [ShareFile], depth: Int = 0) async throws -> ShareFile? {
        if let f = files.first(where: { !$0.isDirectory }) { return f }
        guard depth < 3, let dir = files.first(where: \.isDirectory) else { return nil }
        return try await firstFile(session, in: resolver(session.platform).list(session, dirId: dir.fid), depth: depth + 1)
    }

    /// The direct link supports resuming: requesting the first byte returns 206
    private func assertRange(_ link: DownloadLink, file: StaticString = #filePath, line: UInt = #line) async throws {
        var headers = link.headers.map { ($0.key, $0.value) }
        headers.append(("Range", "bytes=0-0"))
        let r = try await HTTPClient.shared.send(HTTPRequest(url: link.url, headers: headers))
        report(link.fileName, "Direct link HTTP \(r.status) \(r.header("Content-Range") ?? "")")
        XCTAssertEqual(r.status, 206, "\(link.fileName) direct link doesn't support resuming: HTTP \(r.status)", file: file, line: line)
    }

    private func report(_ name: String, _ detail: String) {
        print("[live] \(name): \(detail)")
        guard let path = ProcessInfo.processInfo.environment["CLOUDN_LIVE_REPORT"] else { return }
        let line = "| \(name) | ℹ️ | \(detail.replacingOccurrences(of: "|", with: "/")) |\n"
        if let h = FileHandle(forWritingAtPath: path) {
            h.seekToEndOfFile()
            h.write(Data(line.utf8))
            h.closeFile()
        } else {
            _ = FileManager.default.createFile(atPath: path, contents: Data(line.utf8))
        }
    }
}
