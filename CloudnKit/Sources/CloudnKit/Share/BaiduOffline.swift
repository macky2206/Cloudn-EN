// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Baidu Netdisk offline download: pan.baidu.com/rest/2.0/services/cloud_dl (app_id=250528), with cookie login state.
// URLs / eDonkey: add_task (task_from=0, selected_idx=1); magnets: query_magnetinfo for the file count first, then add_task (type=4, selected_idx selecting all).
// list_task lists tasks, query_task (op_type=1) fills in size and progress, cancel_task + delete_task delete records.
// Protocol based on BaiduPCS-Go (Apache-2.0, qjfoidnh/BaiduPCS-Go) baidupcs/cloud_dl.go and prepare.go.
import Foundation

extension BaiduResolver: DriveOfflineDownloader {
    static let cloudDlURL = "https://pan.baidu.com/rest/2.0/services/cloud_dl"

    public var offlineSchemes: [String] { ["magnet:", "http", "ed2k:", "ftp:"] }
    public var offlineNote: String {
        "Supports magnet, eDonkey and URL links. Whether a magnet succeeds depends on whether the resource exists on Baidu's servers; some resources or peak times require membership; concurrent tasks are limited"
    }

    public func addOfflineTask(_ url: String, to folderId: String) async throws -> String? {
        let link = url.trimmed
        guard !link.isEmpty else { throw CloudnError("Invalid link") }
        guard let cookie = await loginCookie() else { throw SharePlatform.baidu.loginRequired }
        let token = try await bdstoken(cookie)
        let savePath = folderId.nilIfBlank ?? "/"
        if link.lowercased().hasPrefix("magnet:") {
            let info = try await cloudDl(Self.magnetInfoParams(source: link, savePath: savePath), cookie: cookie, bdstoken: token)
            let files = info["magnet_info"].array
            let count = max(files.count, info["total"].int)
            guard count > 0 else { throw CloudnError("Invalid magnet link, or it can't be parsed right now") }
            _ = try await cloudDl(Self.addTaskParams(source: link, savePath: savePath, magnetFileCount: count), cookie: cookie, bdstoken: token)
            return files.count == 1 ? files[0]["file_name"].string.nilIfBlank : nil
        }
        _ = try await cloudDl(Self.addTaskParams(source: link, savePath: savePath, magnetFileCount: nil), cookie: cookie, bdstoken: token)
        return nil
    }

    public func offlineTasks() async throws -> [OfflineTask] {
        guard let cookie = await loginCookie() else { throw SharePlatform.baidu.loginRequired }
        let token = try await bdstoken(cookie)
        let list = try await cloudDl(Self.listTaskParams(), cookie: cookie, bdstoken: token)
        var tasks = Self.parseOfflineTasks(list)
        // list_task doesn't always include size and progress: query again precisely by id (at most 100; failure doesn't affect the list)
        let ids = tasks.prefix(100).map(\.id)
        if !ids.isEmpty, let detail = try? await cloudDl(Self.queryTaskParams(ids: Array(ids)), cookie: cookie, bdstoken: token) {
            tasks = Self.mergeQueryTask(tasks, detail)
        }
        return tasks
    }

    /// In-progress tasks must be cancelled before deletion; cancel errors on finished tasks, which is ignored
    public func removeOfflineTasks(_ ids: [String]) async throws {
        guard let cookie = await loginCookie() else { throw SharePlatform.baidu.loginRequired }
        let token = try await bdstoken(cookie)
        for id in ids where !id.isEmpty {
            _ = try? await cloudDl([("method", "cancel_task"), ("app_id", Self.appId), ("task_id", id)], cookie: cookie, bdstoken: token)
            _ = try await cloudDl([("method", "delete_task"), ("app_id", Self.appId), ("task_id", id)], cookie: cookie, bdstoken: token)
        }
    }

    /// All parameters go in the query string with POST (same as BaiduPCS-Go); failure is {error_code, error_msg}, or possibly {errno} with web parameters
    private func cloudDl(_ params: [(String, String)], cookie: String, bdstoken: String) async throws -> JSON {
        let url = Self.cloudDlRequestURL(params, bdstoken: bdstoken)
        let r = try await client.send(HTTPRequest(url: url, method: "POST", headers: [
            ("Cookie", cookie), ("User-Agent", Self.netdiskUA), ("Referer", "https://pan.baidu.com/"),
            ("Content-Type", "application/x-www-form-urlencoded")
        ], body: Data()))
        guard let json = r.json, json.isObject else { throw CloudnError("Failed to parse the response (HTTP \(r.status))") }
        try Self.checkCloudDl(json)
        return json
    }

    // MARK: Request parameters / parsing

    static func cloudDlRequestURL(_ params: [(String, String)], bdstoken: String) -> String {
        let all = params + [("channel", "chunlei"), ("web", "1"), ("clienttype", "0"), ("bdstoken", bdstoken)]
        return cloudDlURL + "?" + all.map { "\($0.0)=\($0.1.formEncoded)" }.joined(separator: "&")
    }

    static func magnetInfoParams(source: String, savePath: String) -> [(String, String)] {
        [("method", "query_magnetinfo"), ("app_id", appId), ("source_url", source), ("save_path", savePath), ("type", "4")]
    }

    /// Magnets: type=4, selected_idx 1...n selecting all, task_from=1 (web); other links per BaiduPCS-Go: task_from=0, selected_idx=1
    static func addTaskParams(source: String, savePath: String, magnetFileCount: Int?) -> [(String, String)] {
        var p: [(String, String)] = [("method", "add_task"), ("app_id", appId), ("save_path", savePath), ("source_url", source)]
        if let n = magnetFileCount {
            p += [("type", "4"), ("task_from", "1"), ("selected_idx", (1...max(1, n)).map(String.init).joined(separator: ","))]
        } else {
            p += [("task_from", "0"), ("selected_idx", "1")]
        }
        return p
    }

    static func listTaskParams() -> [(String, String)] {
        [("method", "list_task"), ("app_id", appId), ("need_task_info", "1"), ("status", "255"), ("start", "0"), ("limit", "100")]
    }

    static func queryTaskParams(ids: [String]) -> [(String, String)] {
        [("method", "query_task"), ("app_id", appId), ("op_type", "1"), ("task_ids", ids.joined(separator: ","))]
    }

    static func checkCloudDl(_ json: JSON) throws {
        let code = json.has("error_code") ? json["error_code"].int : json["errno"].int
        guard code != 0 else { return }
        let server = json.string("error_msg", "show_msg", "err_msg")
        throw CloudnError(cloudDlMessage(code) ?? (server.isEmpty ? "Baidu offline download failed (\(code))" : server), code: code)
    }

    static func cloudDlMessage(_ code: Int) -> String? {
        switch code {
        case 36013, 36022: return "Too many concurrent offline tasks; try again later"
        case 36016: return "This task already exists"
        case 36018: return "Invalid link or parsing failed"
        case 36024: return "This month's offline downloads are used up; membership may be required"
        case 36032: return "The resource contains prohibited content and can't be downloaded offline"
        case 36000, 36001, 36031: return "Baidu Netdisk is busy; try again later"
        case -6, 110, 111: return "Baidu Netdisk login expired; sign in again on the \"Me\" tab"
        case -19: return "Baidu requires a captcha; add an offline task once in the official app first"
        default: return nil
        }
    }

    /// status: 0 success, 1 in progress, 2 system error, 3 resource not found, 4 timeout, 5 download failed, 6 out of space, 7 cancelled
    static func offlineState(_ status: Int) -> OfflineTaskState {
        switch status {
        case 0: return .done
        case 1: return .running
        case 2: return .failed("System error")
        case 3: return .failed("Resource not found")
        case 4: return .failed("Download timed out")
        case 5: return .failed("Resource exists but download failed")
        case 6: return .failed("Not enough drive space")
        case 7: return .failed("Task cancelled")
        default: return .waiting
        }
    }

    static func parseOfflineTasks(_ json: JSON) -> [OfflineTask] {
        json["task_info"].array.compactMap { t in
            let id = t["task_id"].string
            guard !id.isEmpty else { return nil }
            return task(id: id, t)
        }
    }

    /// query_task's task_info is a {task_id: details} dictionary
    static func mergeQueryTask(_ tasks: [OfflineTask], _ json: JSON) -> [OfflineTask] {
        let info = json["task_info"]
        guard info.isObject else { return tasks }
        return tasks.map { old in
            let t = info[old.id]
            guard t.isObject else { return old }
            let merged = task(id: old.id, t)
            return OfflineTask(id: old.id, name: merged.name == "Offline task" ? old.name : merged.name, progress: merged.progress ?? old.progress,
                               size: merged.size > 0 ? merged.size : old.size, state: t.has("status") ? merged.state : old.state,
                               folderId: merged.folderId ?? old.folderId)
        }
    }

    static func task(id: String, _ t: JSON) -> OfflineTask {
        let state = t.has("status") ? offlineState(t["status"].int) : .waiting
        let size = t["file_size"].int64
        let finished = t["finished_size"].int64
        var progress: Double? = size > 0 && t.has("finished_size") ? min(1, Double(finished) / Double(size)) : nil
        if state == .done { progress = 1 }
        let name = t["task_name"].string.nilIfBlank ?? t["source_url"].string.nilIfBlank ?? "Offline task"
        return OfflineTask(id: id, name: name, progress: progress, size: size, state: state, folderId: t["save_path"].string.nilIfBlank)
    }
}
