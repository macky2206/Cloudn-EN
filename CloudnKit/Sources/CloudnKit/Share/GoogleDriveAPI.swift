// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Google Drive "My Drive": after Google account OAuth login, uses Drive API v3.
// Browse, download (Google Docs exported to Office), create folders, rename, move, delete (to trash), quota, resumable upload;
// sharing can set "Anyone with the link" to view / comment / edit, and list / remove existing permissions; files in public shares can be copied to your own drive.
import Foundation

extension GoogleDriveResolver {
    static let api = "https://www.googleapis.com/drive/v3"
    static let uploadAPI = "https://www.googleapis.com/upload/drive/v3/files"
    static let folderMime = "application/vnd.google-apps.folder"
    static let fileFields = "id,name,mimeType,size,modifiedTime,parents,webViewLink"
    /// Resumable upload chunks: must be a multiple of 256 KiB
    static let uploadChunk: Int64 = 256 * 1024 * 40

    // MARK: Login state

    /// rejected: a token just rejected by the server (401), requiring renewal
    func driveToken(rejecting rejected: String? = nil) async throws -> String? {
        try await OAuthCredential.accessToken(.gdrive, provider: .google, credentials: credentials, client: client, rejecting: rejected)
    }

    public func checkLogin() async -> Bool {
        (try? await apiRequest("GET", "/about?fields=user(emailAddress)")) != nil
    }

    /// Account display name (for login validation)
    public static func accountName(_ cred: OAuthCredential, client: HTTPClient = .shared) async -> String? {
        var token = cred.accessToken
        if !cred.isFresh {
            guard let renewed = try? await OAuthProvider.google.refresh(cred, client: client) else { return nil }
            await CredentialRenewal.shared.recordValidated(.gdrive, consumedRefreshToken: cred.refreshToken, renewed: renewed.serialized)
            token = renewed.accessToken
        }
        guard let r = try? await client.send(.get(api + "/about?fields=user(displayName,emailAddress)",
                                                  headers: [("Authorization", "Bearer " + token)])),
              r.isSuccess, let json = r.json else { return nil }
        return json["user"].string("displayName", "emailAddress").nilIfBlank ?? "Google user"
    }

    // MARK: Requests

    @discardableResult
    func apiRequest(_ method: String, _ path: String, body: Any? = nil, headers extra: [(String, String)] = []) async throws -> JSON {
        guard var access = try await driveToken() else { throw SharePlatform.gdrive.loginRequired }
        for attempt in 0..<2 {
            var headers: [(String, String)] = [("Authorization", "Bearer " + access), ("Accept", "application/json")] + extra
            var data: Data?
            if let body {
                headers.append(("Content-Type", "application/json"))
                data = JSON.serialize(body)
            }
            let r = try await client.send(HTTPRequest(url: path.hasPrefix("http") ? path : Self.api + path, method: method, headers: headers, body: data))
            if r.status == 401, attempt == 0, let fresh = try await driveToken(rejecting: access) {
                access = fresh
                continue
            }
            if r.isSuccess { return r.body.isEmpty ? JSON([String: Any]()) : (r.json ?? JSON([String: Any]())) }
            throw Self.apiError(r)
        }
        throw SharePlatform.gdrive.loginRequired
    }

    static func apiError(_ r: HTTPResponse) -> CloudnError {
        let error = r.json?["error"] ?? JSON(nil)
        let reason = error["errors"][0]["reason"].string
        let message = error["message"].string
        switch (r.status, reason) {
        case (401, _): return CloudnError("Google Drive login expired; sign in again on the \"Me\" tab", code: 401)
        case (_, "storageQuotaExceeded"), (_, "quotaExceeded"): return CloudnError("Not enough Google Drive space")
        case (404, _): return CloudnError("The file doesn't exist or you don't have access")
        case (_, "exportSizeLimitExceeded"): return CloudnError("The Google document exceeds 10MB and can't be exported; download it from the web")
        case (_, "downloadQuotaExceeded"): return CloudnError("This file has been downloaded too many times and Google has temporarily limited downloads; try again later")
        case (_, "cannotCopyFile"): return CloudnError("The file owner has disabled copying")
        case (_, "fileNotDownloadable"): return CloudnError("This kind of Google file can't be downloaded directly")
        case (_, "rateLimitExceeded"), (_, "userRateLimitExceeded"), (429, _): return CloudnError("Too many requests to Google; try again later")
        case (403, "insufficientFilePermissions"), (403, "insufficientPermissions"), (403, "forbidden"):
            if message.lowercased().contains("inherited") { return inheritedShareError }
            return CloudnError("You don't have permission for this operation")
        default:
            if message.lowercased().contains("inherited") { return inheritedShareError }
            if r.status >= 500 { return CloudnError("Google Drive is temporarily unavailable (HTTP \(r.status)); try again later") }
            return CloudnError("Google Drive: \(message.nilIfBlank ?? "Request failed (HTTP \(r.status))")")
        }
    }

    static let inheritedShareError = CloudnError("This share is inherited from a parent folder; revoke it in the parent folder")

    static func folderRef(_ id: String) -> String { id.isEmpty ? "root" : id }

    /// File → ShareFile: token stores the mimeType (folders / Google Docs are handled differently)
    static func parseAPIFile(_ j: JSON, parent: String) -> ShareFile {
        let mime = j["mimeType"].string
        var name = j["name"].string
        if let kind = docKind(mime: mime) { name = exportName(name, kind: kind) }
        return ShareFile(fid: j["id"].string, name: name, size: j["size"].int64, isDirectory: mime == folderMime, parentId: parent,
                         token: mime, modified: ISO8601DateFormatter.listText(j["modifiedTime"].string))
    }

    /// Native Google document mimeType → export kind
    static func docKind(mime: String) -> String? {
        switch mime {
        case "application/vnd.google-apps.document": return "document"
        case "application/vnd.google-apps.spreadsheet": return "spreadsheets"
        case "application/vnd.google-apps.presentation": return "presentation"
        case "application/vnd.google-apps.drawing": return "drawings"
        default: return nil
        }
    }

    /// Office / image format to export to
    static func exportMime(_ kind: String) -> String? {
        switch kind {
        case "document": return "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
        case "spreadsheets": return "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
        case "presentation": return "application/vnd.openxmlformats-officedocument.presentationml.presentation"
        case "drawings": return "image/png"
        default: return nil
        }
    }

    static func listQuery(_ folderId: String) -> String {
        "'\(folderRef(folderId))' in parents and trashed = false"
    }
}

// MARK: - My Drive

extension GoogleDriveResolver: DriveManager {
    public var driveRootId: String { "" }
    public var driveCapabilities: DriveCapabilities { .all }

    public func listDrive(_ folderId: String) async throws -> [ShareFile] {
        try await listFiles(folderId, query: Self.listQuery(folderId), orderBy: "folder,name")
    }

    /// files.list paged until done (nextPageToken); stops when the same pageToken appears again, so no infinite loop
    private func listFiles(_ folderId: String, query: String, orderBy: String) async throws -> [ShareFile] {
        var all: [ShareFile] = []
        var pageToken = ""
        var seen = Set<String>()
        for _ in 0..<200 {
            let json = try await apiRequest("GET", Self.listURL(query: query, orderBy: orderBy, pageToken: pageToken))
            all += json["files"].array.map { Self.parseAPIFile($0, parent: folderId) }
            pageToken = json["nextPageToken"].string
            if pageToken.isEmpty || !seen.insert(pageToken).inserted { break }
        }
        return all
    }

    /// q contains quotes, spaces etc., so URLComponents encodes it ("+" encoded separately, or the server treats it as a space)
    static func listURL(query: String, orderBy: String, pageToken: String) -> String {
        var components = URLComponents(string: api + "/files")!
        components.queryItems = [URLQueryItem(name: "q", value: query),
                                 URLQueryItem(name: "fields", value: "nextPageToken,files(\(fileFields))"),
                                 URLQueryItem(name: "pageSize", value: "1000"), URLQueryItem(name: "orderBy", value: orderBy),
                                 URLQueryItem(name: "pageToken", value: pageToken.nilIfBlank)].filter { $0.value != nil }
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url?.absoluteString ?? api + "/files"
    }

    /// Download with an Authorization header (access tokens last about 1 hour; very long downloads re-fetch the link when retried after interruption)
    public func driveDownloadLink(_ file: ShareFile) async throws -> DownloadLink {
        guard !file.isDirectory else { throw CloudnError("Folders can't be downloaded directly") }
        guard let token = try await driveToken() else { throw SharePlatform.gdrive.loginRequired }
        let headers = ["Authorization": "Bearer " + token, "User-Agent": Self.ua]
        if let kind = Self.docKind(mime: file.token) {
            guard let mime = Self.exportMime(kind)?.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else {
                throw CloudnError("This kind of Google document can't be exported")
            }
            return DownloadLink(fileName: file.name, url: Self.api + "/files/\(file.fid)/export?mimeType=\(mime)", size: 0, headers: headers)
        }
        if file.token.hasPrefix("application/vnd.google-apps.") { throw CloudnError("This kind of Google file (forms, sites, etc.) can't be downloaded") }
        return DownloadLink(fileName: file.name, url: Self.api + "/files/\(file.fid)?alt=media&acknowledgeAbuse=true", size: file.size, headers: headers)
    }

    public func createFolder(_ name: String, in parentId: String) async throws {
        try await apiRequest("POST", "/files?fields=id", body: ["name": name, "mimeType": Self.folderMime, "parents": [Self.folderRef(parentId)]])
    }

    public func rename(_ file: ShareFile, to name: String) async throws {
        try await apiRequest("PATCH", "/files/\(file.fid)?fields=id", body: ["name": name])
    }

    public func move(_ files: [ShareFile], to folderId: String) async throws {
        for file in files {
            let current = try await apiRequest("GET", "/files/\(file.fid)?fields=parents")
            let old = current["parents"].array.map(\.string).joined(separator: ",")
            var path = "/files/\(file.fid)?fields=id&addParents=\(Self.folderRef(folderId))"
            if !old.isEmpty { path += "&removeParents=\(old)" }
            try await apiRequest("PATCH", path, body: [String: Any]())
        }
    }

    /// Move to the Google Drive trash
    public func delete(_ files: [ShareFile]) async throws {
        for file in files { try await apiRequest("PATCH", "/files/\(file.fid)?fields=id", body: ["trashed": true]) }
    }

    public func quota() async -> DriveQuota? {
        guard let json = try? await apiRequest("GET", "/about?fields=storageQuota") else { return nil }
        let q = json["storageQuota"]
        let total = q["limit"].int64
        guard total > 0 else { return nil }   // Not shown when there's no limit (unlimited enterprise storage)
        return DriveQuota(used: q["usage"].int64, total: total)
    }

    // MARK: Sharing

    public var shareExpiryOptions: [ShareExpiry] { [.forever] }
    public var shareAudienceOptions: [ShareAudience] { [.anyone] }
    public var shareRoleOptions: [ShareRole] { ShareRole.allCases }
    public var shareOptionsNote: String {
        "Google's \"Anyone with the link\" can't have a password or expiry. To make it private again, remove \"Anyone with the link\" under \"Existing Shares\" below, so only you and people you added can see it."
    }
    public var supportsShareManagement: Bool { true }

    public func createShare(_ files: [ShareFile], expiry: ShareExpiry) async throws -> DriveShareLink {
        try await createShare(files, options: ShareOptions(expiry: expiry))
    }

    /// Add the "Anyone with the link" permission to each file, returning each one's web link (one per line for multiple)
    public func createShare(_ files: [ShareFile], options: ShareOptions) async throws -> DriveShareLink {
        guard !files.isEmpty else { throw CloudnError("Select files to share") }
        var urls: [String] = []
        for file in files {
            try await apiRequest("POST", "/files/\(file.fid)/permissions?fields=id",
                                 body: ["type": "anyone", "role": options.role == .edit ? "writer" : "reader", "allowFileDiscovery": false])
            let info = try await apiRequest("GET", "/files/\(file.fid)?fields=webViewLink")
            urls.append(info["webViewLink"].string.nilIfBlank ?? "https://drive.google.com/open?id=\(file.fid)")
        }
        return DriveShareLink(url: urls.joined(separator: "\n"))
    }

    public func existingShares(_ file: ShareFile) async throws -> [DriveShareInfo] {
        let perms = try await apiRequest("GET", "/files/\(file.fid)/permissions?fields=permissions(\(Self.permissionFields))")
        let info = try await apiRequest("GET", "/files/\(file.fid)?fields=webViewLink")
        let url = info["webViewLink"].string
        var folderNames: [String: String] = [:]
        var result: [DriveShareInfo] = []
        for p in perms["permissions"].array {
            guard var share = Self.parseShareInfo(p, url: url) else { continue }
            if let folder = Self.inheritedSource(p) {
                if folderNames[folder] == nil {
                    folderNames[folder] = (try? await apiRequest("GET", "/files/\(folder)?fields=name"))?["name"].string.nilIfBlank ?? "Parent folder"
                }
                share = DriveShareInfo(id: Self.inheritedPrefix + folder + "|" + share.id, url: share.url, audience: share.audience,
                                       role: share.role, expires: share.expires, hasPassword: false, inheritedFrom: folderNames[folder])
            }
            result.append(share)
        }
        return result
    }

    static let permissionFields = "id,type,role,emailAddress,domain,displayName,expirationTime,permissionDetails(inherited,inheritedFrom)"
    static let inheritedPrefix = "inherited|"

    /// When all permissions come from parent folders, returns the source folder id (nil if the file itself has the same permission, so it can be deleted directly)
    static func inheritedSource(_ p: JSON) -> String? {
        let details = p["permissionDetails"].array
        guard !details.isEmpty, details.allSatisfy({ $0["inherited"].bool }) else { return nil }
        return details.lazy.map { $0["inheritedFrom"].string }.first { !$0.isEmpty }
    }

    /// The file owner's entry isn't listed (can't be removed)
    static func parseShareInfo(_ p: JSON, url: String) -> DriveShareInfo? {
        let role = p["role"].string
        guard role != "owner", !p["id"].string.isEmpty else { return nil }
        let audience: String
        switch p["type"].string {
        case "anyone": audience = ShareAudience.anyone.label
        case "domain": audience = "People in \(p["domain"].string)"
        default: audience = p["emailAddress"].string.nilIfBlank ?? p["displayName"].string.nilIfBlank ?? "Specific people"
        }
        let roleText: String
        switch role {
        case "writer", "fileOrganizer", "organizer": roleText = ShareRole.edit.label
        case "commenter": roleText = "Can comment"
        default: roleText = ShareRole.view.label
        }
        let expires = p["expirationTime"].string.isEmpty ? "" : ISO8601DateFormatter.listText(p["expirationTime"].string)
        return DriveShareInfo(id: p["id"].string, url: url, audience: audience, role: roleText, expires: expires, hasPassword: false)
    }

    /// Inherited shares can only be revoked on the source folder (Google doesn't allow removing inherited permissions from a single file)
    public func revokeShare(_ file: ShareFile, id: String) async throws {
        if id.hasPrefix(Self.inheritedPrefix) {
            let parts = id.dropFirst(Self.inheritedPrefix.count).split(separator: "|", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { throw CloudnError("Share info is invalid; refresh and try again") }
            try await apiRequest("DELETE", "/files/\(parts[0])/permissions/\(parts[1])")
            return
        }
        // Inherited permissions that can't be revoked individually are turned by apiError into "revoke it in the parent folder"
        try await apiRequest("DELETE", "/files/\(file.fid)/permissions/\(id)")
    }
}

// MARK: - Save files from public shares

extension GoogleDriveResolver: ShareSaver {
    public var rootFolderId: String { "" }

    public func listFolders(_ parentId: String) async throws -> [ShareFile] {
        try await listFiles(parentId, query: Self.listQuery(parentId) + " and mimeType = '\(Self.folderMime)'", orderBy: "name")
    }

    /// The Drive API can't copy folders: only the selected files are copied (open a folder to select its files)
    public func save(_ session: ShareSession, files: [ShareFile], to folderId: String) async throws {
        let targets = files.filter { !$0.isDirectory }
        guard !targets.isEmpty else { throw CloudnError("Google Drive can't copy folders; open the folder and select files to save") }
        var headers: [(String, String)] = []
        for file in targets {
            if !session.stoken.isEmpty { headers = [("X-Goog-Drive-Resource-Keys", "\(file.fid)/\(session.stoken)")] }
            try await apiRequest("POST", "/files/\(file.fid)/copy?fields=id",
                                 body: ["parents": [Self.folderRef(folderId)], "name": file.name], headers: headers)
        }
    }
}

// MARK: - Upload

extension GoogleDriveResolver: DriveUploader {
    /// Resumable upload: create a session for the upload URL, then PUT in 10MB chunks (intermediate chunks return 308)
    public func upload(_ file: URL, name: String, to folderId: String, progress: UploadProgress) async throws {
        let size = FileChunks.size(of: file)
        guard let token = try await driveToken() else { throw SharePlatform.gdrive.loginRequired }
        let start = try await client.send(.postJSON(Self.uploadAPI + "?uploadType=resumable&fields=id",
                                                    ["name": name, "parents": [Self.folderRef(folderId)]],
                                                    headers: [("Authorization", "Bearer " + token), ("X-Upload-Content-Length", "\(size)")]))
        guard start.isSuccess, let session = start.header("Location"), !session.isEmpty else { throw Self.apiError(start) }
        var offset: Int64 = 0
        var stalls = 0
        while true {
            let length = min(Self.uploadChunk, size - offset)
            let range = length > 0 ? "bytes \(offset)-\(offset + length - 1)/\(size)" : "bytes */\(size)"
            let r = try await client.upload(HTTPRequest(url: session, method: "PUT", headers: [("Content-Range", range)]),
                                            body: .file(file, offset: offset, length: length)) { [offset] done in
                progress(.uploading, size > 0 ? Double(offset + done) / Double(size) : 1)
            }
            if r.isSuccess { break }
            guard r.status == 308 else { throw Self.apiError(r) }
            // The 308 Range is what the server actually received: if incomplete, continue from there instead of assuming the whole chunk arrived
            let next = Self.resumeOffset(r.header("Range"))
            stalls = next > offset ? 0 : stalls + 1
            guard stalls < 3, next < size || size == 0 else { throw CloudnError("Google Drive upload was interrupted; retry") }
            offset = next
        }
        progress(.finishing, 1)
    }

    /// Range of a resumable upload 308 response (bytes=0-N) → the next offset to upload; no Range means not a single byte was received
    static func resumeOffset(_ range: String?) -> Int64 {
        guard let range, let last = range.split(separator: "-").last, let end = Int64(last.trimmingCharacters(in: .whitespaces)) else { return 0 }
        return end + 1
    }
}
