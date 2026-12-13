// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// 123Pan offline download: parse resources via /b/api/v2/offline_download/task/resolve → submit to a folder via task/submit,
// list tasks via /b/api/offline_download/task/list, delete records via task/delete (all with auth-key / auth-value signature headers).
// Protocol based on OpenList (AGPL-3.0) drivers/123 (util.go / types.go) and internal/offline_download/123.
import Foundation

extension Pan123Resolver: DriveOfflineDownloader {
    static let offlineResolvePath = "/b/api/v2/offline_download/task/resolve"
    static let offlineSubmitPath = "/b/api/v2/offline_download/task/submit"
    static let offlineListPath = "/b/api/offline_download/task/list"
    static let offlineDeletePath = "/b/api/offline_download/task/delete"

    public var offlineSchemes: [String] { ["magnet:", "http"] }
    public var offlineNote: String { "Supports magnet and URL links. Offline download count and availability depend on 123Pan membership benefits" }

    public func addOfflineTask(_ url: String, to folderId: String) async throws -> String? {
        let link = url.trimmed
        guard !link.isEmpty else { throw CloudnError("Invalid link") }
        guard let dir = Int64(folderId.nilIfBlank ?? "0") else { throw CloudnError("Invalid destination folder") }
        let token = try await driveToken()
        let resolved = try await offlineCall(Self.offlineResolvePath, ["urls": link], token: token, fallback: "Failed to parse the link")
        let resource = try Self.parseOfflineResolve(resolved)
        let submitted = try await offlineCall(Self.offlineSubmitPath,
                                              Self.offlineSubmitBody(resourceId: resource.id, fileIds: resource.fileIds, uploadDir: dir),
                                              token: token, fallback: "Failed to submit offline task")
        try Self.checkOfflineSubmit(submitted)
        return resource.name
    }

    public func offlineTasks() async throws -> [OfflineTask] {
        let token = try await driveToken()
        var all: [OfflineTask] = []
        for page in 1...5 {
            let json = try await offlineCall(Self.offlineListPath, Self.offlineListBody(page: page), token: token, fallback: "Failed to get offline tasks")
            let tasks = Self.parseOfflineTasks(json)
            all += tasks
            if tasks.isEmpty || page * 100 >= json["data"]["total"].int { break }
        }
        return all
    }

    public func removeOfflineTasks(_ ids: [String]) async throws {
        let taskIds = ids.compactMap { Int64($0) }
        guard !taskIds.isEmpty else { return }
        let token = try await driveToken()
        _ = try await offlineCall(Self.offlineDeletePath, ["task_ids": taskIds], token: token, fallback: "Failed to delete offline task")
    }

    /// The signed path must match the request path exactly
    private func offlineCall(_ path: String, _ body: [String: Any], token: String, fallback: String) async throws -> JSON {
        let json = try await callJSON(.postJSON(apiBase + path, body, headers: jsonAuthHeaders(path: path, token: token)))
        try Self.check(json, fallback: fallback)
        return json
    }

    // MARK: Request body / parsing

    static func offlineSubmitBody(resourceId: Int64, fileIds: [Int64], uploadDir: Int64) -> [String: Any] {
        ["resource_list": [["resource_id": resourceId, "select_file_id": fileIds]], "upload_dir": uploadDir]
    }

    static func offlineListBody(page: Int) -> [String: Any] {
        ["current_page": page, "page_size": 100, "status_arr": [0, 1, 2, 3]]
    }

    /// data.list[0]: result != 0 means parsing failed (err_msg); files are the selectable files, all selected by default
    static func parseOfflineResolve(_ json: JSON) throws -> (id: Int64, fileIds: [Int64], name: String?) {
        guard let item = json["data"]["list"].array.first else { throw CloudnError("Failed to parse the link") }
        if item["result"].int != 0 {
            throw CloudnError(item["err_msg"].string.nilIfBlank ?? "Invalid or unsupported link", code: item["err_code"].int)
        }
        let id = item["id"].int64
        guard id != 0 else { throw CloudnError("Failed to parse the link") }
        let files = item["files"].array
        let fileIds = files.map { $0["id"].int64 }.filter { $0 > 0 }
        guard !fileIds.isEmpty else { throw CloudnError("The link has no downloadable files") }
        let name = item.string("name", "resource_name", "file_name").nilIfBlank
            ?? (files.count == 1 ? files[0].string("name", "file_name").nilIfBlank : nil)
        return (id, fileIds, name)
    }

    static func checkOfflineSubmit(_ json: JSON) throws {
        guard let task = json["data"]["task_list"].array.first else { throw CloudnError("Failed to submit offline task") }
        guard task["result"].int == 0, task["task_id"].int64 != 0 else {
            throw CloudnError(task.string("err_msg", "message").nilIfBlank ?? "Failed to submit offline task")
        }
    }

    /// status: 0 downloading, 1 failed, 2 succeeded, 3 retrying; progress may be 0...1 or 0...100, normalized to 0...1
    static func parseOfflineTasks(_ json: JSON) -> [OfflineTask] {
        json["data"]["list"].array.compactMap { t in
            let id = t["task_id"].int64
            guard id != 0 else { return nil }
            let state: OfflineTaskState
            switch t["status"].int {
            case 2: state = .done
            case 1: state = .failed(t.string("err_msg", "message").nilIfBlank ?? "Offline download failed")
            case 0, 3: state = .running
            default: state = .waiting
            }
            let size = t["size"].int64
            let raw = t["progress"].double
            var progress = raw > 1 ? raw / 100 : raw
            if progress <= 0, size > 0 { progress = Double(t["downloaded"].int64) / Double(size) }
            if state == .done { progress = 1 }
            let dir = t["upload_idr"].string
            return OfflineTask(id: String(id), name: t.string("name", "upload_name").nilIfBlank ?? "Offline task",
                               progress: min(1, max(0, progress)), size: size, state: state, folderId: dir.nilIfBlank)
        }
    }
}
