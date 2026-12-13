// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Quark Drive offline download (cloud add, Quark only, UC doesn't support it). Private API on the web host drive.quark.cn (cookie is enough; drive-pc needs client signature headers):
//   POST /1/clouddrive/offline/download/parse?api_ver=2  → token + file list (wait and retry when finished=false)
//   POST /1/clouddrive/offline/download/submit           → task_id (selected_files are file_no, all selected by default)
//   GET  /1/clouddrive/task/current/list?task_type=5     → task list; GET /1/clouddrive/task?task_id= precise query
//   POST /1/clouddrive/task/status {task_ids, op_type:0}  → delete task records
// parse / submit request bodies use "wg" wrapping: base64(2-byte big-endian secureNo ‖ AES-128-CBC(PKCS7(plaintext JSON), key=iv=data key)),
// with X-U-Content-Encoding: wg; the data key e21247a68938d36f for secureNo 14100 comes from client reverse engineering.
// Protocol based on qrypt (yinzhenyu-su/qrypt, pkg/drivers/quark/offline.go, offline_crypto.go and
// openspec/changes/add-offline-download/design.md appendix A) and QuarkPlusPlus (TabNahida/QuarkPlusPlus docs/protocol.md).
import Foundation

extension QuarkFamilyResolver: DriveOfflineDownloader {
    static let offlineBase = "https://drive.quark.cn/1/clouddrive"
    static let wgSecureNo: UInt16 = 14100
    static let wgKey = Array("e21247a68938d36f".utf8)

    /// Task ids submitted by this process: queried one by one as a fallback when the list API misses them
    private static let recent = RecentQuarkOfflineTasks()

    public var offlineSchemes: [String] { config.platform == .quark ? ["magnet:", "http", "ftp:"] : [] }
    public var offlineNote: String {
        config.platform == .quark
            ? "Supports magnet and URL links (private Quark API). Count and speed are limited by Quark membership; may fail quickly when the resource isn't cached on Quark's servers"
            : "UC Drive doesn't support offline download yet"
    }

    public func addOfflineTask(_ url: String, to folderId: String) async throws -> String? {
        guard config.platform == .quark else { throw CloudnError("UC Drive doesn't support offline download yet") }
        let link = url.trimmed
        guard !link.isEmpty else { throw CloudnError("Invalid link") }
        guard let cookie = await freshCookie() else { throw config.platform.loginRequired }
        var parsed = JSON(nil)
        for attempt in 0..<4 {
            parsed = try await offlineRequest("/offline/download/parse", query: "&api_ver=2", wg: Self.offlineParseBody(url: link),
                                              cookie: cookie, fallback: "Failed to parse the link")
            if parsed["finished"].bool || attempt == 3 { break }
            try await Task.sleep(nanoseconds: 2_000_000_000)
        }
        guard parsed["finished"].bool else { throw CloudnError("Quark is still parsing the link; try again later") }
        let token = parsed["token"].string
        guard !token.isEmpty else { throw CloudnError("Failed to parse the link") }
        let files = Self.selectedFileNumbers(parsed["files"].array)
        let submitted = try await offlineRequest("/offline/download/submit", query: "",
                                                 wg: Self.offlineSubmitBody(token: token, pdirFid: folderId.nilIfBlank ?? "0", files: files),
                                                 cookie: cookie, fallback: "Failed to submit offline task")
        let taskId = submitted["task_id"].string
        guard !taskId.isEmpty else { throw CloudnError("Failed to submit offline task") }
        await Self.recent.add(taskId)
        return parsed["title"].string.nilIfBlank ?? (parsed["files"].array.count == 1 ? parsed["files"][0]["file_name"].string.nilIfBlank : nil)
    }

    public func offlineTasks() async throws -> [OfflineTask] {
        guard config.platform == .quark else { return [] }
        guard let cookie = await freshCookie() else { throw config.platform.loginRequired }
        var tasks: [OfflineTask] = []
        var listError: Error?
        do {
            let data = try await offlineRequest("/task/current/list", query: "&task_type=5&status=0,1,2,3,4", wg: nil, method: "GET",
                                                cookie: cookie, fallback: "Failed to get offline tasks")
            tasks = Self.parseOfflineTasks(data)
        } catch {
            listError = error
        }
        // The list API's status filtering is unreliable: tasks submitted by this process but missing from the list are queried by id
        var seen = Set(tasks.map(\.id))
        for id in await Self.recent.ids where !seen.contains(id) {
            guard let data = try? await offlineRequest("/task", query: "&task_id=\(id.formEncoded)", wg: nil, method: "GET",
                                                       cookie: cookie, fallback: "Failed to query offline task"),
                  let task = Self.parseOfflineTask(data) else { continue }
            tasks.append(task)
            seen.insert(id)
        }
        if tasks.isEmpty, let listError { throw listError }
        return tasks
    }

    public func removeOfflineTasks(_ ids: [String]) async throws {
        guard config.platform == .quark, !ids.isEmpty else { return }
        guard let cookie = await freshCookie() else { throw config.platform.loginRequired }
        do {
            _ = try await offlineRequest("/task/status", query: "", plain: Self.taskStatusBody(ids: ids, opType: 0),
                                         cookie: cookie, fallback: "Failed to delete offline task")
        } catch let error as CloudnError where error.code == 23004 {
            // The task no longer exists
        }
        await Self.recent.remove(ids)
    }

    /// When wg is non-empty the body is encrypted with X-U-Content-Encoding: wg; plain is a regular JSON body; no body when both are empty
    private func offlineRequest(_ path: String, query: String, wg: OrderedJSON? = nil, plain: OrderedJSON? = nil, method: String = "POST",
                                cookie: String, fallback: String) async throws -> JSON {
        var headers: [(String, String)] = [
            ("Cookie", cookie), ("User-Agent", config.apiUA), ("Origin", config.webOrigin), ("Referer", config.webOrigin),
            ("Accept", "application/json, text/plain, */*")
        ]
        var body: Data?
        if let wg {
            headers += [("Content-Type", "application/json"), ("X-U-Content-Encoding", "wg")]
            body = Data(Self.wgEncrypt(wg.text).utf8)
        } else if let plain {
            headers.append(("Content-Type", "application/json"))
            body = Data(plain.text.utf8)
        }
        let r = try await client.send(HTTPRequest(url: Self.offlineBase + path + "?pr=ucpro&fr=pc" + query, method: method,
                                                  headers: headers, body: body))
        let json = Self.decodeOfflineResponse(r)
        guard let json, json.isObject else { throw CloudnError("Failed to parse the Quark response (HTTP \(r.status))") }
        try Self.checkOffline(json, status: r.status, fallback: fallback)
        return json["data"].isNull ? json : json["data"]
    }

    // MARK: wg wrapping

    static func wgEncrypt(_ plain: String) -> String {
        guard let aes = AES(key: wgKey) else { return "" }
        let cipher = aes.encrypt(Array(plain.utf8), mode: .cbc(iv: wgKey))
        return Data([UInt8(wgSecureNo >> 8), UInt8(wgSecureNo & 0xff)] + cipher).base64EncodedString()
    }

    /// Only secureNo 14100 is accepted; other versions or invalid padding return nil
    static func wgDecrypt(_ text: String) -> String? {
        guard let raw = Crypto.base64Decode(text.trimmed), raw.count >= 18 else { return nil }
        let bytes = [UInt8](raw)
        guard UInt16(bytes[0]) << 8 | UInt16(bytes[1]) == wgSecureNo, let aes = AES(key: wgKey),
              let plain = aes.decrypt(Array(bytes[2...]), mode: .cbc(iv: wgKey)) else { return nil }
        return String(decoding: plain, as: UTF8.self)
    }

    /// Decrypt first when the response header is marked wg; plain JSON also accepted
    static func decodeOfflineResponse(_ r: HTTPResponse) -> JSON? {
        let marked = [r.header("X-U-Content-Encoding"), r.header("Content-Encoding")].contains { $0?.trimmed.lowercased() == "wg" }
        if marked || r.json == nil, let plain = wgDecrypt(r.text), let json = JSON(text: plain) { return json }
        return r.json
    }

    // MARK: Request body / parsing

    static func offlineParseBody(url: String) -> OrderedJSON {
        .object([
            ("url", .string(url)), ("fid", .string("")), ("title", .string("")), ("parse_mode", .int(0)), ("cookie", .string("")),
            ("referer", .string("")), ("page_url", .string("")), ("entry", .string("download")),
            ("req_info", .object([("method", .string("")), ("body", .string("")), ("is_multipart", .bool(false))])),
            ("conflict_mode", .int(4)), ("save_path", .string("")), ("auto_download", .bool(false)), ("support_v2_play", .bool(true))
        ])
    }

    static func offlineSubmitBody(token: String, pdirFid: String, files: [Int]) -> OrderedJSON {
        .object([("token", .string(token)), ("entry", .string("download")), ("parse_mode", .int(0)), ("pdir_fid", .string(pdirFid)),
                 ("auto_select", .bool(false)), ("selected_files", .array(files.map { .int(Int64($0)) })), ("title", .string(""))])
    }

    static func taskStatusBody(ids: [String], opType: Int) -> OrderedJSON {
        .object([("task_ids", .array(ids.map { .string($0) })), ("op_type", .int(Int64(opType)))])
    }

    /// file_no may be a number or "3,4,5" for folder entries: expand, dedupe, keep order
    static func selectedFileNumbers(_ files: [JSON]) -> [Int] {
        var out: [Int] = []
        for f in files {
            let raw = f["file_no"]
            let numbers: [Int] = raw.raw is String
                ? raw.string.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                : (raw.isNull ? [] : [raw.int])
            for n in numbers where !out.contains(n) { out.append(n) }
        }
        return out
    }

    /// List field names vary by version: list / tasks / task_list, or data itself is an array
    static func parseOfflineTasks(_ data: JSON) -> [OfflineTask] {
        let items = data.isArray ? data.array : data.arrayValue("list", "tasks", "task_list")
        return items.filter { !$0.has("task_type") || $0["task_type"].int == 5 }.compactMap(parseOfflineTask)
    }

    /// status: 0 queued, 1 downloading, 2 done, 3 failed, 4 cancelled; progress is 0...1000
    static func parseOfflineTask(_ t: JSON) -> OfflineTask? {
        let id = t["task_id"].string
        guard !id.isEmpty else { return nil }
        let state: OfflineTaskState
        switch t["status"].int {
        case 2: state = .done
        case 3: state = .failed(t.string("message", "err_msg").nilIfBlank ?? "Offline download failed")
        case 4: state = .failed("Task cancelled")
        case 1: state = .running
        default: state = .waiting
        }
        let results = t["offdl_result"]["list"].array
        var size = t["size"].int64
        if size <= 0 { size = t["total_size"].int64 }
        if size <= 0 { size = results.reduce(0) { $0 + $1["size"].int64 } }
        let progress = state == .done ? 1 : min(1, max(0, t["progress"].double / 1000))
        let name = t.string("task_title", "title").nilIfBlank ?? results.first?["file_name"].string.nilIfBlank ?? "Offline task"
        return OfflineTask(id: id, name: name, progress: progress, size: size, state: state,
                           folderId: results.first?["pdir_fid"].string.nilIfBlank)
    }

    static func checkOffline(_ json: JSON, status: Int, fallback: String) throws {
        let code = json["code"].int
        // The outer status is an HTTP-style 200; in task details without a data wrapper, status is the 0...4 task state, not a failure
        guard code != 0 || json["status"].int >= 400 || status == 401 else { return }
        let server = json["message"].string
        throw CloudnError(offlineMessage(code) ?? (server.isEmpty ? "\(fallback) (\(code))" : server), code: code)
    }

    static func offlineMessage(_ code: Int) -> String? {
        switch code {
        case 31001, 31004, 43004: return "Quark login expired; sign in again on the \"Me\" tab"
        case 32005, 32006, 32018, 32022: return "Offline quota used up; membership required"
        case 25005: return "Invalid link"
        case 14014, 14016, 22001: return "Resource restricted; can't download offline"
        case 32003: return "Not enough drive space"
        case 32004, 25003, 25004: return "File too large; membership required"
        case 32007: return "This task already exists"
        case 15000: return "Quark is busy; try again later"
        case 31007: return "Quark request validation failed; the API may have changed"
        case 14013: return "The task doesn't exist"
        default: return nil
        }
    }
}

/// Recently submitted Quark offline task ids (in-process, up to 50)
actor RecentQuarkOfflineTasks {
    private(set) var ids: [String] = []

    func add(_ id: String) {
        ids.removeAll { $0 == id }
        ids.insert(id, at: 0)
        if ids.count > 50 { ids.removeLast(ids.count - 50) }
    }

    func remove(_ removed: [String]) { ids.removeAll { removed.contains($0) } }
}
