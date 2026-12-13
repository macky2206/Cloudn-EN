// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Xunlei Drive offline download (cloud add): submit via POST drive/v1/files (kind=drive#file, upload_type=UPLOAD_TYPE_URL),
// list tasks via GET drive/v1/tasks?type=offline, delete records via DELETE drive/v1/tasks.
// Protocol based on OpenList (AGPL-3.0) drivers/thunder and internal/offline_download/thunder.
import Foundation

extension XunleiResolver: DriveOfflineDownloader {
    public var offlineSchemes: [String] { ["magnet:", "http", "ed2k:", "ftp:", "thunder:"] }
    public var offlineNote: String { "Supports magnet, eDonkey and URL links. Daily add count and download speed are limited by Xunlei membership level" }

    public func addOfflineTask(_ url: String, to folderId: String) async throws -> String? {
        let link = url.trimmed
        guard !link.isEmpty else { throw CloudnError("Invalid link") }
        let id = try await driveIdentity()
        let data = try await pan("POST:/drive/v1/files", url: panBase + "/drive/v1/files",
                                 body: Self.offlineAddBody(url: link, parent: Self.driveParent(folderId)), identity: id)
        let task = data["task"]
        if task["phase"].string == "PHASE_TYPE_ERROR" {
            throw CloudnError(task["message"].string.nilIfBlank ?? "Failed to create Xunlei offline task")
        }
        return task.string("name", "file_name").nilIfBlank ?? data["file"]["name"].string.nilIfBlank
    }

    public func offlineTasks() async throws -> [OfflineTask] {
        let id = try await driveIdentity()
        var all: [OfflineTask] = []
        var pageToken = ""
        for _ in 0..<5 {
            let data = try await pan("GET:/drive/v1/tasks", url: Self.offlineListURL(panBase, pageToken: pageToken), identity: id)
            all += Self.parseOfflineTasks(data)
            pageToken = data["next_page_token"].string
            if pageToken.isEmpty { break }
        }
        return all
    }

    public func removeOfflineTasks(_ ids: [String]) async throws {
        guard !ids.isEmpty else { return }
        let id = try await driveIdentity()
        do {
            _ = try await pan("DELETE:/drive/v1/tasks", url: Self.offlineDeleteURL(panBase, ids: ids), method: "DELETE", identity: id)
        } catch let error as CloudnError where error.message.hasPrefix("Failed to parse Xunlei response (HTTP 2") {
            // A successful delete may return an empty body
        }
    }

    // MARK: Request body / parsing

    /// Leave name empty and the server names it from the link; space must be a string
    static func offlineAddBody(url: String, parent: String) -> OrderedJSON {
        .object([("kind", .string("drive#file")), ("name", .string("")), ("parent_id", .string(parent)),
                 ("upload_type", .string("UPLOAD_TYPE_URL")), ("url", .object([("url", .string(url))])), ("space", .string(""))])
    }

    static func offlineListURL(_ base: String, pageToken: String) -> String {
        base + "/drive/v1/tasks?type=offline&limit=100&page_token=\(pageToken.formEncoded)&space="
    }

    static func offlineDeleteURL(_ base: String, ids: [String]) -> String {
        base + "/drive/v1/tasks?task_ids=\(ids.joined(separator: ",").formEncoded)&delete_files=false&space="
    }

    /// phase: PENDING / RUNNING / COMPLETE / ERROR; progress is 0...100; file_size is a string
    static func parseOfflineTasks(_ data: JSON) -> [OfflineTask] {
        data["tasks"].array.compactMap { t in
            let id = t["id"].string
            guard !id.isEmpty else { return nil }
            let state: OfflineTaskState
            switch t["phase"].string {
            case "PHASE_TYPE_COMPLETE": state = .done
            case "PHASE_TYPE_ERROR": state = .failed(t["message"].string.nilIfBlank ?? "Download failed")
            case "PHASE_TYPE_RUNNING": state = .running
            default: state = .waiting
            }
            let progress = state == .done ? 1 : min(1, max(0, t["progress"].double / 100))
            let name = t.string("name", "file_name").nilIfBlank ?? "Offline task"
            return OfflineTask(id: id, name: name, progress: progress, size: t["file_size"].int64, state: state)
        }
    }
}
