// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// WebDAV (Jianguoyun, Synology / NAS, Alist / OpenList's /dav, etc.) My Drive: PROPFIND to list, MKCOL to create,
// MOVE to rename / move (Overwrite: F), DELETE to delete, PUT to upload, quota-*-bytes for quota.
// Protocol details based on OpenList (AGPL-3.0) drivers/webdav and the gowebdav it uses; RFC 4918 / RFC 4331.
// WebDAV has no share links: only "My Drive" is provided.
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(FoundationXML)
import FoundationXML
#endif

/// WebDAV login credentials: server URL (with path) + username + password, stored as JSON in the account's cookie slot
public struct WebDAVCredential: Equatable, Sendable {
    /// Normalized server URL: with scheme, ending in /, e.g. https://dav.jianguoyun.com/dav/
    public var url: String
    public var username: String
    public var password: String

    public init(url: String, username: String, password: String) {
        self.url = WebDAVCredential.normalizeURL(url)
        self.username = username
        self.password = password
    }

    /// Parse the stored JSON (accepts aliases like address / user / pass); nil if the URL is invalid
    public static func parse(_ raw: String) -> WebDAVCredential? {
        let text = raw.trimmed
        guard text.hasPrefix("{"), let obj = JSON(text: text), obj.isObject else { return nil }
        let url = obj.string("url", "address", "server", "host")
        guard !url.isEmpty else { return nil }
        let cred = WebDAVCredential(url: url, username: obj.string("username", "user", "account"),
                                    password: obj.string("password", "pass"))
        return cred.base == nil ? nil : cred
    }

    public var serialized: String {
        OrderedJSON.object([("url", .string(url)), ("username", .string(username)), ("password", .string(password))]).text
    }

    /// Add the scheme, drop the query string, end the path with /
    static func normalizeURL(_ raw: String) -> String {
        var s = raw.trimmed
        guard !s.isEmpty else { return s }
        // Default to https without a scheme; other schemes (ftp:// etc.) are kept as-is and rejected by the later URL validation
        if !s.contains("://") { s = "https://" + s }
        // Forms some clients use: davs:// / dav://
        if s.lowercased().hasPrefix("davs://") { s = "https://" + s.dropFirst(7) }
        if s.lowercased().hasPrefix("dav://") { s = "http://" + s.dropFirst(6) }
        if let q = s.firstIndex(where: { $0 == "?" || $0 == "#" }) { s = String(s[..<q]) }
        // Add the root path when only a host name is given
        let afterScheme = s.range(of: "://").map { s[$0.upperBound...] } ?? Substring(s)
        if !afterScheme.contains("/") { s += "/" }
        if !s.hasSuffix("/") { s += "/" }
        return s
    }

    /// Scheme + host (with port) and base path (encoded, ending in /)
    var base: (origin: String, path: String)? {
        guard let comps = URLComponents(string: url), let scheme = comps.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = comps.host, !host.isEmpty else { return nil }
        var origin = "\(scheme)://\(host)"
        if let port = comps.port { origin += ":\(port)" }
        var path = comps.percentEncodedPath
        if path.isEmpty { path = "/" }
        if !path.hasSuffix("/") { path += "/" }
        return (origin, path)
    }

    /// Base path (decoded, ending in /), used to turn hrefs returned by the server into relative paths
    var decodedBasePath: String {
        let p = base?.path ?? "/"
        return p.removingPercentEncoding ?? p
    }

    /// Host name for display (with the port if non-default)
    var host: String? {
        guard let comps = URLComponents(string: url), let host = comps.host else { return nil }
        if let port = comps.port { return "\(host):\(port)" }
        return host
    }

    /// Basic auth header; omitted when no username and password are filled in
    var authorization: String? {
        guard !username.isEmpty || !password.isEmpty else { return nil }
        return "Basic " + Data("\(username):\(password)".utf8).base64EncodedString()
    }
}

public final class WebDAVResolver: ShareResolver, @unchecked Sendable {
    public var platform: SharePlatform { .webdav }
    public var supportsGuestDownload: Bool { false }

    private let credentials: CredentialStore
    private let client: HTTPClient

    public init(credentials: CredentialStore = NoCredentials(), client: HTTPClient = .shared) {
        self.credentials = credentials
        self.client = client
    }

    static let userAgent = "Cloudn-WebDAV/1.0"

    /// Login form: join the URL, username and password into the credential string to save (then normalizeCredential + validate as usual)
    public static func makeCredential(url: String, username: String, password: String) -> String {
        WebDAVCredential(url: url, username: username.trimmed, password: password).serialized
    }

    /// Server host name in the credentials (shown in the account list)
    public static func displayHost(_ credential: String) -> String? {
        WebDAVCredential.parse(credential)?.host
    }

    /// WebDAV has no share links
    static func shareTarget(_ url: String) -> (id: String, pwd: String?)? { nil }

    /// Normalize credentials into the saved form (JSON with the normalized URL)
    static func normalizeCredential(_ raw: String) -> String {
        WebDAVCredential.parse(raw)?.serialized ?? raw.trimmed
    }

    /// PROPFIND on the root (Depth: 0): returns "username@host" on success, nil on auth failure / not WebDAV
    static func validate(cookie: String) async -> String? {
        guard let cred = WebDAVCredential.parse(cookie), let host = cred.host else { return nil }
        let resolver = WebDAVResolver()
        guard (try? await resolver.propfind(cred, path: "/", depth: "0", body: propfindBody)) != nil else { return nil }
        return cred.username.isEmpty ? host : "\(cred.username)@\(host)"
    }

    public func openSession(_ share: ParsedShare, pwd: String?) async throws -> ShareSession {
        throw CloudnError("WebDAV has no share links; browse it in \"My Drive\"")
    }

    public func list(_ session: ShareSession, dirId: String) async throws -> [ShareFile] { [] }

    public func downloadLink(_ session: ShareSession, file: ShareFile) async throws -> DownloadLink {
        throw CloudnError("WebDAV has no share links; download from \"My Drive\"")
    }

    // MARK: Requests

    private func credential() async throws -> WebDAVCredential {
        guard let raw = await credentials.cookie(for: .webdav)?.nilIfBlank, let cred = WebDAVCredential.parse(raw) else {
            throw SharePlatform.webdav.loginRequired
        }
        return cred
    }

    /// Percent-encode everything except ASCII unreserved characters (Chinese, spaces, #, ?, etc.)
    static let segmentAllowed: CharacterSet = {
        var set = CharacterSet()
        set.insert(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~!$&'()*+,;=:@")
        return set
    }()

    /// Relative path (decoded, starting with /) → full URL; folders may be required to end with /
    static func resourceURL(_ cred: WebDAVCredential, path: String, directory: Bool = false) -> String {
        guard let base = cred.base else { return cred.url }
        let segments = path.split(separator: "/", omittingEmptySubsequences: true).map {
            String($0).addingPercentEncoding(withAllowedCharacters: segmentAllowed) ?? String($0)
        }
        var url = base.origin + base.path + segments.joined(separator: "/")
        if directory && !segments.isEmpty && !url.hasSuffix("/") { url += "/" }
        return url
    }

    /// href returned by the server (full URL or path, encoded) → relative path (decoded, starting with /, not ending with /; root is /)
    static func relativePath(href: String, cred: WebDAVCredential) -> String {
        var path = href.trimmed
        if let comps = URLComponents(string: path), comps.scheme != nil {
            path = comps.percentEncodedPath
        } else if let q = path.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            path = String(path[..<q])
        }
        var decoded = path.removingPercentEncoding ?? path
        if !decoded.hasPrefix("/") { decoded = "/" + decoded }
        let base = cred.decodedBasePath
        if decoded.hasPrefix(base) {
            decoded = "/" + decoded.dropFirst(base.count)
        } else if decoded + "/" == base {
            decoded = "/"
        } else if decoded.lowercased().hasPrefix(base.lowercased()) {
            // Some servers return a different case than the configured URL
            decoded = "/" + decoded.dropFirst(base.count)
        }
        while decoded.count > 1 && decoded.hasSuffix("/") { decoded.removeLast() }
        while decoded.contains("//") { decoded = decoded.replacingOccurrences(of: "//", with: "/") }
        return decoded
    }

    static func parentPath(_ path: String) -> String {
        guard let i = path.lastIndex(of: "/"), i != path.startIndex else { return "/" }
        return String(path[..<i])
    }

    static func join(_ parent: String, _ name: String) -> String {
        (parent == "/" || parent.isEmpty ? "" : parent) + "/" + name
    }

    private func headers(_ cred: WebDAVCredential, _ extra: [(String, String)] = []) -> [(String, String)] {
        var h: [(String, String)] = [("User-Agent", Self.userAgent)]
        if let auth = cred.authorization { h.append(("Authorization", auth)) }
        return h + extra
    }

    static let propfindBody = """
    <?xml version="1.0" encoding="utf-8"?><d:propfind xmlns:d="DAV:"><d:prop><d:displayname/><d:resourcetype/>\
    <d:getcontentlength/><d:getlastmodified/></d:prop></d:propfind>
    """

    static let quotaBody = """
    <?xml version="1.0" encoding="utf-8"?><d:propfind xmlns:d="DAV:"><d:prop><d:quota-available-bytes/>\
    <d:quota-used-bytes/></d:prop></d:propfind>
    """

    static func statusError(_ status: Int, action: String) -> CloudnError {
        switch status {
        case 401: return CloudnError("Wrong WebDAV username or password; sign in again")
        case 403: return CloudnError("No permission to \(action.lowercased())")
        case 404: return CloudnError("The file doesn't exist or was deleted")
        case 405: return CloudnError("The server doesn't allow this (\(action.lowercased())); a file with the same name may already exist")
        case 409: return CloudnError("The destination folder doesn't exist")
        case 412: return CloudnError("A file with the same name already exists at the destination")
        case 423: return CloudnError("The file is locked")
        case 507: return CloudnError("Not enough WebDAV space")
        default: return CloudnError("\(action) failed (HTTP \(status))")
        }
    }

    func propfind(_ cred: WebDAVCredential, path: String, depth: String, body: String) async throws -> [WebDAVEntry] {
        let req = HTTPRequest(url: Self.resourceURL(cred, path: path, directory: true), method: "PROPFIND",
                              headers: headers(cred, [("Depth", depth), ("Content-Type", "application/xml; charset=utf-8")]),
                              body: Data(body.utf8))
        let r = try await client.send(req)
        guard r.status == 207 || r.status == 200 else { throw Self.statusError(r.status, action: "Read folder") }
        guard let entries = WebDAVMultistatus.parse(r.body) else { throw CloudnError("The server didn't return a WebDAV folder") }
        return entries
    }

    private func perform(_ cred: WebDAVCredential, method: String, url: String, extra: [(String, String)] = [], action: String) async throws {
        let r = try await client.send(HTTPRequest(url: url, method: method, headers: headers(cred, extra)))
        guard (200..<300).contains(r.status) else { throw Self.statusError(r.status, action: action) }
    }

    /// Move / rename: a folder's source URL ends with / (same as gowebdav), without overwriting same-named items
    private func moveItem(_ cred: WebDAVCredential, from path: String, isDirectory: Bool, to dest: String, action: String) async throws {
        try await perform(cred, method: "MOVE", url: Self.resourceURL(cred, path: path, directory: isDirectory),
                          extra: [("Destination", Self.resourceURL(cred, path: dest)), ("Overwrite", "F")], action: action)
    }
}

// MARK: - My Drive

extension WebDAVResolver: DriveManager {
    /// Folder id is the path relative to the credential URL (decoded); the root is /
    public var driveRootId: String { "/" }
    public var driveCapabilities: DriveCapabilities { [.createFolder, .rename, .move, .delete] }

    public func listDrive(_ folderId: String) async throws -> [ShareFile] {
        let cred = try await credential()
        let dir = folderId.isEmpty ? "/" : folderId
        let entries = try await propfind(cred, path: dir, depth: "1", body: Self.propfindBody)
        return Self.files(entries, in: dir, cred: cred)
    }

    /// PROPFIND results → file list: drop the folder itself; names from the last href segment (displayname as fallback)
    static func files(_ entries: [WebDAVEntry], in dir: String, cred: WebDAVCredential) -> [ShareFile] {
        let current = relativePath(href: resourceURL(cred, path: dir, directory: true), cred: cred)
        var seen = Set<String>()
        var result: [ShareFile] = []
        for e in entries {
            let path = relativePath(href: e.href, cred: cred)
            guard path != current, path != "/", !seen.contains(path) else { continue }
            seen.insert(path)
            let last = path.substringAfterLast("/", default: path)
            let name = last.isEmpty ? e.displayName : last
            guard !name.isEmpty else { continue }
            result.append(ShareFile(fid: path, name: name, size: e.isCollection ? 0 : e.size, isDirectory: e.isCollection,
                                    parentId: parentPath(path), modified: listText(e.lastModified)))
        }
        return result
    }

    /// getlastmodified (RFC 1123) → "yyyy-MM-dd HH:mm"; returned as-is if unrecognized
    static func listText(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        let input = DateFormatter()
        input.locale = Locale(identifier: "en_US_POSIX")
        input.timeZone = TimeZone(identifier: "GMT")
        for format in ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy"] {
            input.dateFormat = format
            if let date = input.date(from: text) {
                let out = DateFormatter()
                out.locale = Locale(identifier: "en_US_POSIX")
                out.dateFormat = "yyyy-MM-dd HH:mm"
                return out.string(from: date)
            }
        }
        return ISO8601DateFormatter.listText(text)
    }

    /// File URL + Basic auth header. Alist / OpenList's /dav 302s to the real storage: HEAD once without following redirects to get Location,
    /// and don't send the auth header when redirected to another host (the direct link carries its own signature)
    public func driveDownloadLink(_ file: ShareFile) async throws -> DownloadLink {
        guard !file.isDirectory else { throw CloudnError("Folders can't be downloaded directly") }
        let cred = try await credential()
        let url = Self.resourceURL(cred, path: file.fid)
        var headers = ["User-Agent": Self.userAgent]
        if let auth = cred.authorization { headers["Authorization"] = auth }
        // Probe with HEAD: servers without Range support return the whole file for GET
        let probe = HTTPRequest(url: url, method: "HEAD", headers: self.headers(cred), followRedirects: false, timeout: 20)
        if let r = try? await client.send(probe) {
            if r.status == 401 { throw Self.statusError(401, action: "Download") }
            if r.status == 404 { throw Self.statusError(404, action: "Download") }
            if [301, 302, 303, 307, 308].contains(r.status), let location = r.header("location")?.nilIfBlank,
               let target = URL(string: location, relativeTo: URL(string: url))?.absoluteURL.absoluteString {
                if URL(string: target)?.host?.lowercased() != URL(string: url)?.host?.lowercased() {
                    headers.removeValue(forKey: "Authorization")
                }
                return DownloadLink(fileName: file.name, url: target, size: file.size, headers: headers)
            }
        }
        return DownloadLink(fileName: file.name, url: url, size: file.size, headers: headers)
    }

    public func createFolder(_ name: String, in parentId: String) async throws {
        let cred = try await credential()
        let path = Self.join(parentId.isEmpty ? "/" : parentId, name)
        try await perform(cred, method: "MKCOL", url: Self.resourceURL(cred, path: path, directory: true), action: "Create folder")
    }

    public func rename(_ file: ShareFile, to name: String) async throws {
        let cred = try await credential()
        let dest = Self.join(Self.parentPath(file.fid), name)
        guard dest != file.fid else { return }
        try await moveItem(cred, from: file.fid, isDirectory: file.isDirectory, to: dest, action: "Rename")
    }

    public func move(_ files: [ShareFile], to folderId: String) async throws {
        let cred = try await credential()
        let target = folderId.isEmpty ? "/" : folderId
        for file in files {
            let dest = Self.join(target, file.name)
            guard dest != file.fid else { continue }
            try await moveItem(cred, from: file.fid, isDirectory: file.isDirectory, to: dest, action: "Move")
        }
    }

    public func delete(_ files: [ShareFile]) async throws {
        let cred = try await credential()
        for file in files {
            try await perform(cred, method: "DELETE", url: Self.resourceURL(cred, path: file.fid, directory: file.isDirectory), action: "Delete")
        }
    }

    /// RFC 4331 quota-used-bytes / quota-available-bytes; nil when the server doesn't support it
    public func quota() async -> DriveQuota? {
        guard let cred = try? await credential(),
              let entries = try? await propfind(cred, path: "/", depth: "0", body: Self.quotaBody) else { return nil }
        return Self.quota(entries)
    }

    static func quota(_ entries: [WebDAVEntry]) -> DriveQuota? {
        guard let e = entries.first(where: { $0.quotaUsed != nil || $0.quotaAvailable != nil }) else { return nil }
        let used = max(0, e.quotaUsed ?? 0)
        guard let available = e.quotaAvailable, available >= 0 else { return nil }
        return DriveQuota(used: used, total: used + available)
    }
}

// MARK: - Upload

extension WebDAVResolver: DriveUploader {
    /// PUT the whole file (streamed from disk, not loaded into memory)
    public func upload(_ file: URL, name: String, to folderId: String, progress: UploadProgress) async throws {
        let cred = try await credential()
        let size = FileChunks.size(of: file)
        let url = Self.resourceURL(cred, path: Self.join(folderId.isEmpty ? "/" : folderId, name))
        let req = HTTPRequest(url: url, method: "PUT", headers: headers(cred, [("Content-Type", "application/octet-stream")]))
        progress(.uploading, 0)
        let r = try await client.upload(req, body: .file(file, offset: 0, length: size)) { sent in
            progress(.uploading, size > 0 ? Double(sent) / Double(size) : 1)
        }
        guard (200..<300).contains(r.status) else { throw Self.statusError(r.status, action: "Upload") }
        progress(.finishing, 1)
    }
}

// MARK: - PROPFIND response parsing

/// One response in a multistatus (only 200 propstats are taken)
struct WebDAVEntry: Equatable, Sendable {
    var href = ""
    var displayName = ""
    var size: Int64 = 0
    var lastModified = ""
    var isCollection = false
    var quotaUsed: Int64?
    var quotaAvailable: Int64?
}

/// Minimal multistatus parser (XMLParser): ignores namespace prefixes (D: / d: / lp1: etc.)
final class WebDAVMultistatus: NSObject, XMLParserDelegate {
    private var entries: [WebDAVEntry] = []
    private var current: WebDAVEntry?
    private var pending = WebDAVEntry()
    private var propstatStatus = ""
    private var inPropstat = false
    private var stack: [String] = []
    private var text = ""
    private var sawMultistatus = false

    /// nil if not a valid multistatus
    static func parse(_ data: Data) -> [WebDAVEntry]? {
        let delegate = WebDAVMultistatus()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.delegate = delegate
        guard parser.parse() || !delegate.entries.isEmpty, delegate.sawMultistatus else { return nil }
        return delegate.entries
    }

    private static func local(_ name: String) -> String {
        (name.split(separator: ":").last.map(String.init) ?? name).lowercased()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let name = Self.local(elementName)
        stack.append(name)
        text = ""
        switch name {
        case "multistatus": sawMultistatus = true
        case "response": current = WebDAVEntry()
        case "propstat":
            inPropstat = true
            propstatStatus = ""
            pending = WebDAVEntry()
        case "collection" where stack.contains("resourcetype"): pending.isCollection = true
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) { text += String(decoding: CDATABlock, as: UTF8.self) }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let name = Self.local(elementName)
        let value = text.trimmed
        if stack.last == name { stack.removeLast() }
        switch name {
        case "href" where !inPropstat:
            if current?.href.isEmpty == true { current?.href = value }
        case "status" where inPropstat: propstatStatus = value
        case "displayname": pending.displayName = value
        case "getcontentlength": pending.size = Int64(value) ?? 0
        case "getlastmodified": pending.lastModified = value
        case "quota-used-bytes": pending.quotaUsed = Int64(value)
        case "quota-available-bytes": pending.quotaAvailable = Int64(value)
        case "propstat":
            inPropstat = false
            // Only propstats without a status or with 2xx count (unsupported properties go in the 404 propstat)
            let ok = propstatStatus.isEmpty || propstatStatus.range(of: #"\s2\d\d(\s|$)"#, options: .regularExpression) != nil
            if ok, var c = current {
                if !pending.displayName.isEmpty { c.displayName = pending.displayName }
                if pending.size > 0 { c.size = pending.size }
                if !pending.lastModified.isEmpty { c.lastModified = pending.lastModified }
                if pending.isCollection { c.isCollection = true }
                if let q = pending.quotaUsed { c.quotaUsed = q }
                if let q = pending.quotaAvailable { c.quotaAvailable = q }
                current = c
            }
        case "response":
            if let c = current, !c.href.isEmpty { entries.append(c) }
            current = nil
        default: break
        }
        text = ""
    }
}
