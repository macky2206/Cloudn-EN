// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// 115 Drive offline download (cloud download): submit via lixianssp add_task_urls (request body and response both use the desktop m115 encryption, same as Pan115Crypto),
// list tasks via lixian task_lists, delete records via task_del.
// Protocol based on OpenList (AGPL-3.0) drivers/115, internal/offline_download/115 and the SheltonZhu/115driver (MIT) pkg/driver/offline.go it uses.
import Foundation

extension Pan115Resolver: DriveOfflineDownloader {
    static let lixianAddURL = "https://lixian.115.com/lixianssp/?ac=add_task_urls"
    static let lixianListURL = "https://lixian.115.com/lixian/?ct=lixian&ac=task_lists"
    static let lixianDeleteURL = "https://lixian.115.com/lixian/?ct=lixian&ac=task_del"

    public var offlineSchemes: [String] { ["magnet:", "http", "ed2k:", "ftp:"] }
    public var offlineNote: String { "Supports magnet, eDonkey and URL links. Offline quota is granted by 115 membership level; non-members may not be able to add tasks" }

    public func addOfflineTask(_ url: String, to folderId: String) async throws -> String? {
        let link = url.trimmed
        guard !link.isEmpty else { throw CloudnError("Invalid link") }
        let cookie = try await driveCookie()
        guard let uid = Self.userId(fromCookie: cookie) else { throw CloudnError("The login state is missing the user ID; sign in to 115 Drive again") }
        await refreshClientVersion()
        let ua = await clientUA()
        let payload = Self.offlineAddPayload(urls: [link], folderId: folderId.nilIfBlank ?? "0",
                                             appVersion: Self.appVersion(fromUA: ua), uid: uid)
        let key = (0..<16).map { _ in UInt8.random(in: 0...255) }
        let req = HTTPRequest.postForm(Self.lixianAddURL + "&t=\(Int64(Date().timeIntervalSince1970))",
                                       [("data", Pan115Crypto.encode(payload, key: key))],
                                       headers: headers(cookie: cookie, referer: Self.referer, ua: ua))
        let r = try await client.send(req)
        guard let json = r.json, json.isObject else { throw CloudnError("Failed to parse the response (HTTP \(r.status))") }
        try Self.checkOffline(json, fallback: "Failed to add offline task")
        guard let plain = Pan115Crypto.decode(json["data"].string, key: key), let decoded = JSON(text: plain) else {
            throw CloudnError("Failed to parse the 115 offline response")
        }
        return try Self.parseOfflineAddResult(decoded)
    }

    public func offlineTasks() async throws -> [OfflineTask] {
        let cookie = try await driveCookie()
        let ua = await clientUA()
        var all: [OfflineTask] = []
        var page = 1
        while page <= 5 {
            let req = HTTPRequest(url: Self.lixianListURL + "&page=\(page)", method: "POST",
                                  headers: headers(cookie: cookie, referer: Self.referer, ua: ua))
            let r = try await client.send(req)
            guard let json = r.json, json.isObject else { throw CloudnError("Failed to parse the response (HTTP \(r.status))") }
            try Self.checkOffline(json, fallback: "Failed to get offline tasks")
            all += Self.parseOfflineTasks(json)
            if page >= json["page_count"].int { break }
            page += 1
        }
        return all
    }

    /// Same as 115driver: one request per hash (the server only honors the last of repeated hash keys in a form); flag=0 keeps downloaded files
    public func removeOfflineTasks(_ ids: [String]) async throws {
        let cookie = try await driveCookie()
        let ua = await clientUA()
        for hash in ids where !hash.isEmpty {
            let r = try await client.send(.postForm(Self.lixianDeleteURL, Self.offlineDeleteFields(hash: hash),
                                                    headers: headers(cookie: cookie, referer: Self.referer, ua: ua)))
            guard let json = r.json, json.isObject else { throw CloudnError("Failed to parse the response (HTTP \(r.status))") }
            try Self.checkOffline(json, fallback: "Failed to delete offline task")
        }
    }

    // MARK: Request body / parsing

    /// 115driver serializes with a Go map (keys in alphabetical order): ac, app_ver, uid, url[i], wp_path_id
    static func offlineAddPayload(urls: [String], folderId: String, appVersion: String, uid: String) -> String {
        var pairs: [(String, OrderedJSON)] = [("ac", .string("add_task_urls")), ("app_ver", .string(appVersion)), ("uid", .string(uid))]
        for (i, u) in urls.enumerated() { pairs.append(("url[\(i)]", .string(u))) }
        pairs.append(("wp_path_id", .string(folderId)))
        return OrderedJSON.object(pairs).text
    }

    static func offlineDeleteFields(hash: String) -> [(String, String)] {
        [("hash", hash), ("flag", "0")]
    }

    /// UA looks like "Mozilla/5.0 115Browser/36.0.1"
    static func appVersion(fromUA ua: String) -> String {
        guard let range = ua.range(of: "115Browser/") else { return "36.0.1" }
        return String(ua[range.upperBound...]).trimmed.nilIfBlank ?? "36.0.1"
    }

    /// Decrypted {"state":true,"result":[{"state":..., "errcode"/"errno":..., "error_msg":..., "info_hash":..., "name":...}]}
    static func parseOfflineAddResult(_ json: JSON) throws -> String? {
        if json.has("state"), !json["state"].bool { try checkOffline(json, fallback: "Failed to add offline task") }
        guard let item = json["result"].array.first else { return nil }
        if item.has("state"), !item["state"].bool {
            let code = item.has("errcode") ? item["errcode"].int : errorNo(item)
            throw CloudnError(offlineMessage(code) ?? item.string("error_msg", "error").nilIfBlank ?? "Failed to add offline task", code: code)
        }
        return item["name"].string.nilIfBlank
    }

    /// status: -1 failed, 0 waiting, 1 downloading, 2 done; percentDone is 0...100
    static func parseOfflineTasks(_ json: JSON) -> [OfflineTask] {
        json["tasks"].array.compactMap { t in
            let hash = t["info_hash"].string
            guard !hash.isEmpty else { return nil }
            let state: OfflineTaskState
            switch t["status"].int {
            case 2: state = .done
            case -1: state = .failed("Offline download failed")
            case 1: state = .running
            default: state = .waiting
            }
            let progress = state == .done ? 1 : min(1, max(0, t["percentDone"].double / 100))
            return OfflineTask(id: hash, name: t["name"].string.nilIfBlank ?? t["url"].string, progress: progress,
                               size: t["size"].int64, state: state, folderId: t["wp_path_id"].string.nilIfBlank)
        }
    }

    static func offlineMessage(_ code: Int) -> String? {
        switch code {
        case 10010: return "Offline quota used up; membership required"
        case 10004: return "Invalid link"
        case 10008: return "This task already exists"
        case 99, 990001: return "115 login expired; sign in again on the \"Me\" tab"
        case 911: return "115 requires security verification; complete it in the official app and retry"
        default: return nil
        }
    }

    static func checkOffline(_ json: JSON, fallback: String) throws {
        guard !ok(json) else { return }
        let code = errorNo(json)
        if let msg = offlineMessage(code) { throw CloudnError(msg, code: code) }
        try check(json, fallback: fallback)
    }
}
