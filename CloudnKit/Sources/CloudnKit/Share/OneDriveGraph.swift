// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// OneDrive "My Drive": after Microsoft account OAuth login, uses Microsoft Graph (/me/drive).
// Browse, download, create folders, rename, move, delete, quota, upload (small files directly, large files via chunked sessions);
// sharing can choose who can access (anyone / organization), view or edit, expiry, password, and can list / revoke existing links.
import Foundation

extension OneDriveResolver {
    static let graph = "https://graph.microsoft.com/v1.0"
    static let graphFields = "id,name,size,folder,file,lastModifiedDateTime,parentReference,@microsoft.graph.downloadUrl"
    /// Below this size PUT the content directly, otherwise use an upload session
    static let simpleUploadLimit: Int64 = 4 << 20
    /// Upload session chunks: must be a multiple of 320 KiB
    static let uploadChunk: Int64 = 320 * 1024 * 32

    /// Current account's drive info (cached by access token, naturally invalidated when switching accounts)
    actor GraphState {
        private var token = ""
        private var info: DriveInfo?
        func get(_ access: String) -> DriveInfo? { access == token ? info : nil }
        func set(_ access: String, _ value: DriveInfo) { token = access; info = value }
    }

    struct DriveInfo: Sendable, Equatable {
        let driveId: String
        let rootId: String
        /// personal / business / documentLibrary
        let driveType: String
        var isPersonal: Bool { driveType == "personal" }
    }

    // MARK: Login state

    /// Current account's access token; nil if not signed in. Renews and writes back when about to expire (or just rejected); concurrent renewals are merged into one
    func graphToken(rejecting rejected: String? = nil) async throws -> String? {
        try await OAuthCredential.accessToken(.onedrive, provider: .microsoft, credentials: credentials, client: client, rejecting: rejected)
    }

    /// Login state check: goes through the renewal flow (new token is written back)
    public func checkLogin() async -> Bool {
        guard let token = try? await graphToken() else { return false }
        return (try? await graphRequest("GET", "/me?$select=id", token: token)) != nil
    }

    /// Account display name (for login validation)
    public static func accountName(_ cred: OAuthCredential, client: HTTPClient = .shared) async -> String? {
        var token = cred.accessToken
        if !cred.isFresh {
            guard let renewed = try? await OAuthProvider.microsoft.refresh(cred, client: client) else { return nil }
            await CredentialRenewal.shared.recordValidated(.onedrive, consumedRefreshToken: cred.refreshToken, renewed: renewed.serialized)
            token = renewed.accessToken
        }
        guard let r = try? await client.send(.get(graph + "/me?$select=displayName,userPrincipalName,mail",
                                                  headers: [("Authorization", "Bearer " + token)])),
              r.isSuccess, let json = r.json else { return nil }
        return json.string("displayName", "userPrincipalName", "mail").nilIfBlank ?? "OneDrive user"
    }

    /// When a share can't be opened anonymously, access it with your own account
    func graphShareContext() async throws -> Context {
        guard let token = try await graphToken() else { throw SharePlatform.onedrive.loginRequired }
        // The token is only guaranteed valid for 5+ more minutes: rebuild the context after 4 minutes (rebuilding only reads the keychain, renewing only near expiry), to avoid 401 after long browsing
        var context = Context(api: Self.graph, auth: [("Authorization", "Bearer " + token), ("Prefer", "redeemSharingLinkIfNecessary")],
                              expiresAt: Date().addingTimeInterval(4 * 60), root: nil)
        context.fields = Self.graphFields
        context.isGraph = true
        return context
    }

    // MARK: Requests

    @discardableResult
    func graphRequest(_ method: String, _ path: String, body: Any? = nil, token: String? = nil) async throws -> JSON {
        var access: String
        if let token { access = token } else {
            guard let t = try await graphToken() else { throw SharePlatform.onedrive.loginRequired }
            access = t
        }
        for attempt in 0..<2 {
            var headers: [(String, String)] = [("Authorization", "Bearer " + access), ("Accept", "application/json")]
            var data: Data?
            if let body {
                headers.append(("Content-Type", "application/json"))
                data = JSON.serialize(body)
            }
            let r = try await client.send(HTTPRequest(url: path.hasPrefix("http") ? path : Self.graph + path, method: method,
                                                      headers: headers, body: data))
            if r.status == 401, attempt == 0, let fresh = try await graphToken(rejecting: access) {
                access = fresh
                continue
            }
            if r.isSuccess { return r.body.isEmpty ? JSON([String: Any]()) : (r.json ?? JSON([String: Any]())) }
            throw Self.graphError(r)
        }
        throw SharePlatform.onedrive.loginRequired
    }

    static func graphError(_ r: HTTPResponse) -> CloudnError {
        let error = r.json?["error"] ?? JSON(nil)
        let code = error["code"].string
        let message = error["message"].string
        switch (r.status, code) {
        case (401, _): return CloudnError("OneDrive login expired; sign in again on the \"Me\" tab", code: 401)
        case (_, "nameAlreadyExists"): return CloudnError("A file or folder with the same name already exists")
        case (_, "itemNotFound"): return CloudnError("The file doesn't exist or was deleted")
        case (_, "quotaLimitReached"), (_, "insufficientStorage"): return CloudnError("Not enough OneDrive space")
        case (_, "activityLimitReached"), (429, _): return CloudnError("Too many requests to OneDrive; try again later")
        case (_, "accessDenied"), (403, _): return CloudnError("OneDrive refused this operation (no permission)", code: 403)
        case (_, "notAllowed"): return CloudnError("OneDrive doesn't allow this operation")
        default:
            if r.status >= 500 { return CloudnError("OneDrive is temporarily unavailable (HTTP \(r.status)); try again later") }
            return CloudnError("OneDrive: \(message.nilIfBlank ?? "Request failed (HTTP \(r.status))")")
        }
    }

    func driveInfo() async throws -> DriveInfo {
        guard let token = try await graphToken() else { throw SharePlatform.onedrive.loginRequired }
        if let cached = await graphState.get(token) { return cached }
        let drive = try await graphRequest("GET", "/me/drive?$select=id,driveType", token: token)
        let root = try await graphRequest("GET", "/me/drive/root?$select=id", token: token)
        let info = DriveInfo(driveId: drive["id"].string, rootId: root["id"].string, driveType: drive["driveType"].string)
        await graphState.set(token, info)
        return info
    }

    /// API path of a folder (empty string for the root)
    static func itemPath(_ id: String) -> String { id.isEmpty ? "/me/drive/root" : "/me/drive/items/\(id)" }

    static func parseGraphItem(_ j: JSON, parent: String) -> ShareFile {
        ShareFile(fid: j["id"].string, name: j["name"].string, size: j["size"].int64, isDirectory: j.has("folder"), parentId: parent,
                  token: j["parentReference"]["driveId"].string, modified: ISO8601DateFormatter.listText(j["lastModifiedDateTime"].string))
    }
}

// MARK: - My Drive

extension OneDriveResolver: DriveManager {
    public var driveRootId: String { "" }
    public var driveCapabilities: DriveCapabilities { .all }

    public func listDrive(_ folderId: String) async throws -> [ShareFile] {
        var all: [ShareFile] = []
        var next: String? = Self.itemPath(folderId) + "/children?$top=200&$select=" + Self.graphFields
        var pages = 0
        while let url = next, pages < 200 {
            pages += 1
            let json = try await graphRequest("GET", url)
            all += json["value"].array.map { Self.parseGraphItem($0, parent: folderId) }
            next = json["@odata.nextLink"].string.nilIfBlank
        }
        return all
    }

    public func driveDownloadLink(_ file: ShareFile) async throws -> DownloadLink {
        guard !file.isDirectory else { throw CloudnError("Folders can't be downloaded directly") }
        // The personal edition often omits the direct link field with $select: fetch the full item; if still missing, request /content and read the pre-authorized URL from the 302 redirect
        let json = try await graphRequest("GET", Self.itemPath(file.fid))
        var url = json["@microsoft.graph.downloadUrl"].string
        if url.isEmpty { url = try await contentRedirect(file.fid) }
        guard !url.isEmpty else { throw CloudnError("OneDrive returned no download URL") }
        let size = json["size"].int64 > 0 ? json["size"].int64 : file.size
        return DownloadLink(fileName: file.name, url: url, size: size, headers: ["User-Agent": Self.ua])
    }

    /// GET /content without following redirects; Location is the auth-free download URL
    private func contentRedirect(_ id: String) async throws -> String {
        guard let token = try await graphToken() else { throw SharePlatform.onedrive.loginRequired }
        let r = try await client.send(HTTPRequest(url: Self.graph + Self.itemPath(id) + "/content",
                                                  headers: [("Authorization", "Bearer " + token)], followRedirects: false))
        if (300..<400).contains(r.status), let location = r.header("Location") { return location }
        if !r.isSuccess { throw Self.graphError(r) }
        return ""
    }

    public func createFolder(_ name: String, in parentId: String) async throws {
        try await graphRequest("POST", Self.itemPath(parentId) + "/children",
                               body: ["name": name, "folder": [String: Any](), "@microsoft.graph.conflictBehavior": "fail"])
    }

    public func rename(_ file: ShareFile, to name: String) async throws {
        try await graphRequest("PATCH", Self.itemPath(file.fid), body: ["name": name])
    }

    public func move(_ files: [ShareFile], to folderId: String) async throws {
        let target = folderId.isEmpty ? try await driveInfo().rootId : folderId
        for file in files {
            try await graphRequest("PATCH", Self.itemPath(file.fid), body: ["parentReference": ["id": target]])
        }
    }

    /// Delete into the OneDrive recycle bin
    public func delete(_ files: [ShareFile]) async throws {
        for file in files { try await graphRequest("DELETE", Self.itemPath(file.fid)) }
    }

    public func quota() async -> DriveQuota? {
        guard let json = try? await graphRequest("GET", "/me/drive?$select=quota") else { return nil }
        let total = json["quota"]["total"].int64
        guard total > 0 else { return nil }
        return DriveQuota(used: json["quota"]["used"].int64, total: total)
    }

    // MARK: Sharing

    public var shareExpiryOptions: [ShareExpiry] { ShareExpiry.standard }
    public var shareAudienceOptions: [ShareAudience] { ShareAudience.allCases }
    public var shareRoleOptions: [ShareRole] { ShareRole.allCases }
    public var supportsSharePassword: Bool { true }
    public var shareOptionsNote: String {
        "\"People in your organization\" only applies to work or school accounts. Setting expiry or a password on the personal edition requires a Microsoft 365 subscription; without one, OneDrive refuses."
    }
    public var supportsShareManagement: Bool { true }

    public func createShare(_ files: [ShareFile], expiry: ShareExpiry) async throws -> DriveShareLink {
        try await createShare(files, options: ShareOptions(expiry: expiry))
    }

    /// One link per file; one per line for multiple files
    public func createShare(_ files: [ShareFile], options: ShareOptions) async throws -> DriveShareLink {
        guard !files.isEmpty else { throw CloudnError("Select files to share") }
        let info = try await driveInfo()
        if options.audience == .organization, info.isPersonal { throw CloudnError("Personal OneDrive has no \"organization\"; choose \"Anyone with the link\"") }
        var urls: [String] = []
        let restricted = info.isPersonal && (!options.password.isEmpty || !options.expiry.isForever)
        for file in files {
            let json: JSON
            do {
                json = try await graphRequest("POST", Self.itemPath(file.fid) + "/createLink", body: Self.linkBody(options, now: Date()))
            } catch let e as CloudnError where restricted && e.code == 403 {
                throw CloudnError("Setting a password or expiry on personal OneDrive requires a Microsoft 365 subscription")
            }
            let url = json["link"]["webUrl"].string
            guard !url.isEmpty else { throw CloudnError("OneDrive failed to create the share") }
            urls.append(url)
        }
        return DriveShareLink(url: urls.joined(separator: "\n"), pwd: options.password)
    }

    static func linkBody(_ options: ShareOptions, now: Date) -> [String: Any] {
        var body: [String: Any] = ["type": options.role == .edit ? "edit" : "view",
                                   "scope": options.audience == .organization ? "organization" : "anonymous"]
        if !options.password.isEmpty { body["password"] = options.password }
        if !options.expiry.isForever {
            let f = ISO8601DateFormatter()
            body["expirationDateTime"] = f.string(from: now.addingTimeInterval(TimeInterval(options.expiry.days) * 86400))
        }
        return body
    }

    public func existingShares(_ file: ShareFile) async throws -> [DriveShareInfo] {
        let json = try await graphRequest("GET", Self.itemPath(file.fid) + "/permissions")
        return json["value"].array.compactMap(Self.parseShareInfo)
    }

    static func parseShareInfo(_ p: JSON) -> DriveShareInfo? {
        let link = p["link"]
        let url = link["webUrl"].string
        guard !url.isEmpty, !p["id"].string.isEmpty else { return nil }
        let audience: String
        switch link["scope"].string {
        case "anonymous": audience = ShareAudience.anyone.label
        case "organization": audience = ShareAudience.organization.label
        default: audience = "Specific people"
        }
        let role = link["type"].string == "edit" || p["roles"].array.contains { $0.string == "write" } ? ShareRole.edit.label : ShareRole.view.label
        let expires = p["expirationDateTime"].string.isEmpty ? "" : ISO8601DateFormatter.listText(p["expirationDateTime"].string)
        return DriveShareInfo(id: p["id"].string, url: url, audience: audience, role: role, expires: expires, hasPassword: p["hasPassword"].bool)
    }

    public func revokeShare(_ file: ShareFile, id: String) async throws {
        try await graphRequest("DELETE", Self.itemPath(file.fid) + "/permissions/\(id)")
    }
}

// MARK: - Upload

extension OneDriveResolver: DriveUploader {
    public var uploadSizeLimit: Int64? { 250 << 30 }

    public func upload(_ file: URL, name: String, to folderId: String, progress: UploadProgress) async throws {
        let size = FileChunks.size(of: file)
        let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/:"))) ?? name
        let base = Self.itemPath(folderId) + ":/\(encoded):"
        guard let token = try await graphToken() else { throw SharePlatform.onedrive.loginRequired }
        if size <= Self.simpleUploadLimit {
            let r = try await client.upload(HTTPRequest(url: Self.graph + base + "/content?@microsoft.graph.conflictBehavior=rename", method: "PUT",
                                                        headers: [("Authorization", "Bearer " + token)]),
                                            body: .file(file, offset: 0, length: size)) { done in
                progress(.uploading, size > 0 ? Double(done) / Double(size) : 1)
            }
            guard r.isSuccess else { throw Self.graphError(r) }
            progress(.finishing, 1)
            return
        }
        let session = try await graphRequest("POST", base + "/createUploadSession",
                                             body: ["item": ["@microsoft.graph.conflictBehavior": "rename"]], token: token)
        let uploadURL = session["uploadUrl"].string
        guard !uploadURL.isEmpty else { throw CloudnError("OneDrive failed to create the upload session") }
        var offset: Int64 = 0
        while offset < size {
            let length = min(Self.uploadChunk, size - offset)
            // The upload session URL carries its own authorization; Authorization mustn't be added
            let r = try await client.upload(HTTPRequest(url: uploadURL, method: "PUT",
                                                        headers: [("Content-Range", "bytes \(offset)-\(offset + length - 1)/\(size)")]),
                                            body: .file(file, offset: offset, length: length)) { [offset] done in
                progress(.uploading, Double(offset + done) / Double(size))
            }
            guard r.isSuccess else {
                _ = try? await client.send(HTTPRequest(url: uploadURL, method: "DELETE"))
                throw Self.graphError(r)
            }
            offset += length
        }
        progress(.finishing, 1)
    }
}
