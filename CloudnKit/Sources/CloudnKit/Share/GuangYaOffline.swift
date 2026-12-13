// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// GuangYa Drive offline download (cloud collection): parse via /cloudcollection/v1/resolve_res → submit via create_task (BT selects all sub-files by default),
// list tasks via /cloudcollection/v1/list_task, delete records via /cloudcollection/v2/delete_task.
// Protocol based on OpenList (AGPL-3.0) drivers/guangyapan/offline.go and internal/offline_download/guangyapan.
import Foundation

extension GuangYaResolver: DriveOfflineDownloader {
    public var offlineSchemes: [String] { ["magnet:", "http", "ed2k:", "ftp:"] }
    public var offlineNote: String { "Supports magnet and URL links. Offline count and speed are limited by GuangYa Drive membership benefits" }

    public func addOfflineTask(_ url: String, to folderId: String) async throws -> String? {
        let link = url.trimmed
        guard !link.isEmpty else { throw CloudnError("Invalid link") }
        let cred = try await credential()
        let resolved = try await call("resolve_res", .object([("url", .string(link))]), fallback: "Failed to parse the link", cred: cred,
                                      prefix: "/cloudcollection/v1/")
        let request = Self.offlineCreateBody(resolved, source: link, parentId: folderId)
        let data = try await call("create_task", request.body, fallback: "Failed to create offline task", cred: cred, prefix: "/cloudcollection/v1/")
        guard !data["taskId"].string.isEmpty else { throw CloudnError("Failed to create offline task") }
        return request.name
    }

    public func offlineTasks() async throws -> [OfflineTask] {
        let cred = try await credential()
        var all: [OfflineTask] = []
        var cursor = ""
        for _ in 0..<5 {
            var pairs: [(String, OrderedJSON)] = [("pageSize", .int(100))]
            if !cursor.isEmpty { pairs.append(("cursor", .string(cursor))) }
            let data = try await call("list_task", .object(pairs), fallback: "Failed to get offline tasks", cred: cred, prefix: "/cloudcollection/v1/")
            let tasks = Self.parseOfflineTasks(data)
            all += tasks
            let next = data["cursor"].string
            if tasks.isEmpty || next.isEmpty || next == cursor { break }
            cursor = next
        }
        return all
    }

    public func removeOfflineTasks(_ ids: [String]) async throws {
        guard !ids.isEmpty else { return }
        let cred = try await credential()
        _ = try await call("delete_task", .object([("taskIds", .array(ids.map { .string($0) }))]), fallback: "Failed to delete offline task",
                           cred: cred, prefix: "/cloudcollection/v2/")
    }

    // MARK: Request body / parsing

    /// resolve_res's data: url is the normalized address; select all btResInfo.subfiles (by index when fileIndex is missing);
    /// pass an empty string as parentId for the root; newName prefers the torrent name, then the last URL path segment
    static func offlineCreateBody(_ resolved: JSON, source: String, parentId: String) -> (body: OrderedJSON, name: String) {
        let taskURL = resolved["url"].string.trimmed.nilIfBlank ?? source
        let bt = resolved["btResInfo"]
        let name = bt["fileName"].string.trimmed.nilIfBlank ?? defaultOfflineName(taskURL)
        var pairs: [(String, OrderedJSON)] = [("url", .string(taskURL)), ("parentId", .string(parentId == "0" ? "" : parentId)),
                                              ("newName", .string(name))]
        let subfiles = bt["subfiles"].array
        if !subfiles.isEmpty {
            let indexes = subfiles.enumerated().map { i, f in f.has("fileIndex") && !f["fileIndex"].isNull ? f["fileIndex"].int64 : Int64(i) }
            pairs.append(("fileIndexes", .array(indexes.map { .int($0) })))
        }
        return (.object(pairs), name)
    }

    static func defaultOfflineName(_ url: String) -> String {
        let path = URL(string: url)?.path ?? ""
        let last = (path as NSString).lastPathComponent
        guard !last.isEmpty, last != "/", last != "." else { return "offline_download" }
        return last.removingPercentEncoding ?? last
    }

    /// status: 0 queued, 1 downloading, 2 done, 3 failed, 4 cancelled, 5 partially done; progress is 0...100
    static func parseOfflineTasks(_ data: JSON) -> [OfflineTask] {
        listArray(data).compactMap { t in
            let id = t["taskId"].string
            guard !id.isEmpty else { return nil }
            let state: OfflineTaskState
            switch t["status"].int {
            case 2, 5: state = .done
            case 3: state = .failed("Offline download failed")
            case 4: state = .failed("Task cancelled")
            case 1: state = .running
            default: state = .waiting
            }
            let progress = state == .done ? 1 : min(1, max(0, t["progress"].double / 100))
            return OfflineTask(id: id, name: t["fileName"].string.nilIfBlank ?? t["res"].string, progress: progress,
                               size: t["totalSize"].int64, state: state)
        }
    }
}
