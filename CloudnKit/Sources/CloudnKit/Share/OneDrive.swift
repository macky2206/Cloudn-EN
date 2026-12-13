// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// OneDrive share parsing (no login); both sources use the same OneDrive v2.0 API (shares/u!<base64 link>/driveitem):
// - Personal (1drv.ms, onedrive.live.com): first exchange an anonymous Badger token from api-badgerp.svc.ms; the API is at my.microsoftpersonalcontent.com;
// - Work or school (*.sharepoint.com/:x:/…): opening the share link gets a guest FedAuth cookie; the API is at that SharePoint site.
// Every file in the list has a cookie-free, resumable @content.downloadUrl. Password-protected shares submit the password via the SharePoint guest page form for FedAuth.
// The SharePoint guest cookie and password form approach is based on OpenList's (AGPL-3.0) onedrive_sharelink driver.
import Foundation

public final class OneDriveResolver: ShareResolver, @unchecked Sendable {
    public var platform: SharePlatform { .onedrive }
    public var supportsGuestDownload: Bool { true }

    static let ua = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
    static let personalAPI = "https://my.microsoftpersonalcontent.com/_api/v2.0"
    static let badgerURL = "https://api-badgerp.svc.ms/v1.0/token"
    /// App ID used by OneDrive web to exchange anonymous tokens
    static let badgerAppId = "5cbed6ac-a083-4e14-b191-b4ba07653de2"
    static let itemFields = "id,name,size,folder,file,lastModifiedDateTime,parentReference,@content.downloadUrl"

    let client: HTTPClient
    let credentials: CredentialStore
    private let contexts = ContextCache()
    let graphState = GraphState()

    public init(credentials: CredentialStore = NoCredentials(), client: HTTPClient = .shared) {
        self.credentials = credentials
        self.client = client
    }

    /// How one share session is accessed
    struct Context: Sendable {
        /// API root: …/_api/v2.0
        let api: String
        /// Auth header: Badger token or FedAuth cookie
        let auth: [(String, String)]
        let expiresAt: Date
        /// Share root item
        var root: ShareFile?
        /// $select fields: Graph's direct link field name differs from SharePoint v2.0
        var fields = OneDriveResolver.itemFields
        /// Access via Graph with your own account (also rebuilt via Graph when expired)
        var isGraph = false
    }

    static func isSharePoint(_ url: String) -> Bool {
        URL(string: url)?.host?.lowercased().hasSuffix(".sharepoint.com") ?? false
    }

    /// Share id for the shares API: u! + base64url(link)
    static func shareToken(_ url: String) -> String {
        "u!" + Data(url.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // MARK: ShareResolver

    public func openSession(_ share: ParsedShare, pwd: String?) async throws -> ShareSession {
        let link = share.url
        let password = pwd?.nilIfBlank ?? share.pwd
        var context: Context
        let root: ShareFile
        do {
            context = try await makeContext(link, password: password)
            root = try await rootItem(link, context: &context, password: password)
        } catch let error as CloudnError where !error.message.contains("password") {
            // Can't open anonymously (shared only with specific people / within an organization): if signed in to OneDrive, retry via Graph with your own account
            guard var graph = try? await graphShareContext() else { throw error }
            guard let item = try? await rootItem(link, context: &graph, password: nil) else { throw error }
            context = graph
            root = item
        }
        context.root = root
        await contexts.set(link, context)
        return ShareSession(platform: .onedrive, shareId: link, stoken: password ?? "", title: root.name.nilIfBlank ?? "OneDrive share",
                            rootId: root.isDirectory ? root.fid : "")
    }

    public func list(_ session: ShareSession, dirId: String) async throws -> [ShareFile] {
        let context = try await context(for: session)
        if dirId.isEmpty || session.rootId.isEmpty {
            guard let root = context.root else { throw CloudnError("The OneDrive session expired; resolve again") }
            if !root.isDirectory { return [root] }
        }
        let first: String
        if dirId == session.rootId || dirId.isEmpty {
            first = "\(context.api)/shares/\(Self.shareToken(session.shareId))/driveitem/children?$top=200&$select=\(context.fields)"
        } else {
            guard let drive = context.root?.token.nilIfBlank else {
                throw CloudnError("The OneDrive session expired; resolve again")
            }
            first = "\(context.api)/drives/\(drive)/items/\(dirId)/children?$top=200&$select=\(context.fields)"
        }
        var all: [ShareFile] = []
        var next: String? = first
        var pages = 0
        while let url = next, pages < 200 {
            pages += 1
            let json = try await get(url, context: context)
            all += json["value"].array.map { Self.parseItem($0, parent: dirId) }
            next = json["@odata.nextLink"].string.nilIfBlank
        }
        return all
    }

    public func downloadLink(_ session: ShareSession, file: ShareFile) async throws -> DownloadLink {
        let context = try await context(for: session)
        // Direct links in the list expire in about 1 hour: query the item again when fetching the link
        let url: String
        if let root = context.root, root.fid == file.fid, !root.isDirectory {
            url = "\(context.api)/shares/\(Self.shareToken(session.shareId))/driveitem?$select=\(context.fields)"
        } else {
            url = "\(context.api)/drives/\(file.token)/items/\(file.fid)?$select=\(context.fields)"
        }
        let json = try await get(url, context: context)
        let link = json.string("@content.downloadUrl", "@microsoft.graph.downloadUrl")
        guard !link.isEmpty else { throw CloudnError("OneDrive returned no download URL; the sharer may have disabled downloads") }
        let size = json["size"].int64 > 0 ? json["size"].int64 : file.size
        return DownloadLink(fileName: file.name, url: link, size: size, headers: ["User-Agent": Self.ua])
    }

    // MARK: Session

    private func context(for session: ShareSession) async throws -> Context {
        let cached = await contexts.get(session.shareId)
        if let c = cached, c.expiresAt > Date() { return c }
        var c = cached?.isGraph == true ? try await graphShareContext() : try await makeContext(session.shareId, password: session.stoken.nilIfBlank)
        c.root = await contexts.get(session.shareId)?.root
        if c.root == nil { c.root = try await rootItem(session.shareId, context: &c, password: session.stoken.nilIfBlank) }
        await contexts.set(session.shareId, c)
        return c
    }

    private func makeContext(_ link: String, password: String?) async throws -> Context {
        if Self.isSharePoint(link) {
            return try await sharePointContext(link, password: password)
        }
        return try await personalContext()
    }

    /// Personal: anonymous Badger token (valid about 1 hour)
    private func personalContext() async throws -> Context {
        let r = try await client.send(.postJSON(Self.badgerURL, ["appId": Self.badgerAppId], headers: [("User-Agent", Self.ua)]))
        guard let json = r.json, !json["token"].string.isEmpty else {
            throw CloudnError("Failed to get the OneDrive anonymous access token (HTTP \(r.status))")
        }
        let scheme = json["authScheme"].string.nilIfBlank ?? "Badger"
        return Context(api: Self.personalAPI, auth: [("Authorization", "\(scheme) \(json["token"].string)"), ("Prefer", "autoredeem")],
                       expiresAt: Date().addingTimeInterval(45 * 60), root: nil)
    }

    /// Work or school: open the share link, and the server sets a guest FedAuth in the 302
    private func sharePointContext(_ link: String, password: String?) async throws -> Context {
        guard let host = URL(string: link)?.host else { throw CloudnError("Invalid OneDrive share link") }
        let api = "https://\(host)/_api/v2.0"
        let r = try await client.send(HTTPRequest(url: link, headers: [("User-Agent", Self.ua)], followRedirects: false))
        if let fed = r.cookie("FedAuth") {
            return Context(api: api, auth: [("Cookie", "FedAuth=\(fed)")], expiresAt: Date().addingTimeInterval(45 * 60), root: nil)
        }
        if r.status == 404 { throw CloudnError("The OneDrive share link doesn't exist or has expired") }
        // No 302: most likely the password page
        if r.text.contains("txtPassword") || r.text.contains("inputForm") {
            guard let password else { throw CloudnError("This OneDrive share has a password; enter it and resolve again") }
            let fed = try await submitPassword(page: r, url: link, password: password)
            return Context(api: api, auth: [("Cookie", "FedAuth=\(fed)")], expiresAt: Date().addingTimeInterval(45 * 60), root: nil)
        }
        throw CloudnError("The OneDrive share can't be accessed (HTTP \(r.status)); signing in to an organization account may be required")
    }

    /// Share root item; for personal shares with a password, get FedAuth via the guest page form, then access
    private func rootItem(_ link: String, context: inout Context, password: String?) async throws -> ShareFile {
        let url = "\(context.api)/shares/\(Self.shareToken(link))/driveitem?$select=\(context.fields)"
        do {
            return Self.parseItem(try await get(url, context: context), parent: "")
        } catch let e as PasswordRequired {
            guard let password else { throw CloudnError("This OneDrive share has a password; enter it and resolve again") }
            guard let fixURL = e.fixItURL.nilIfBlank, let host = URL(string: fixURL)?.host else {
                throw CloudnError("OneDrive password-protected shares aren't supported yet; open it in a browser")
            }
            let page = try await client.send(HTTPRequest(url: fixURL, headers: [("User-Agent", Self.ua)]))
            let fed = try await submitPassword(page: page, url: page.url, password: password)
            context = Context(api: "https://\(host)/_api/v2.0", auth: [("Cookie", "FedAuth=\(fed)")],
                              expiresAt: Date().addingTimeInterval(45 * 60), root: nil)
            return Self.parseItem(try await get(url.replacingOccurrences(of: Self.personalAPI, with: context.api), context: context), parent: "")
        }
    }

    /// SharePoint guest password page: submit txtPassword with __VIEWSTATE / __EVENTVALIDATION; FedAuth is set on success
    private func submitPassword(page: HTTPResponse, url: String, password: String) async throws -> String {
        let html = page.text
        func input(_ id: String) -> String {
            Rx(#"<input[^>]*id="\#(id)"[^>]*value="([^"]*)""#).first(in: html)
                ?? Rx(#"<input[^>]*value="([^"]*)"[^>]*id="\#(id)""#).first(in: html) ?? ""
        }
        guard let action = Rx(#"<form[^>]*id="inputForm"[^>]*action="([^"]*)""#).first(in: html)
                ?? Rx(#"<form[^>]*action="([^"]*)"[^>]*id="inputForm""#).first(in: html),
              let base = URL(string: url), let target = URL(string: GoogleDriveResolver.decodeEntities(action), relativeTo: base)?.absoluteString else {
            throw CloudnError("Failed to parse the OneDrive password page; open it in a browser")
        }
        let fields = [("txtPassword", password), ("__EVENTVALIDATION", GoogleDriveResolver.decodeEntities(input("__EVENTVALIDATION"))),
                      ("__VIEWSTATE", GoogleDriveResolver.decodeEntities(input("__VIEWSTATE"))), ("__VIEWSTATEENCRYPTED", "")]
        let r = try await client.send(.postForm(target, fields, headers: [("User-Agent", Self.ua)], followRedirects: false))
        guard let fed = r.cookie("FedAuth") else { throw CloudnError("Incorrect OneDrive share password") }
        return fed
    }

    // MARK: Requests

    struct PasswordRequired: Error {
        let fixItURL: String
    }

    private func get(_ url: String, context: Context) async throws -> JSON {
        var headers: [(String, String)] = [("User-Agent", Self.ua), ("Accept", "application/json;odata.metadata=minimal")]
        headers += context.auth
        let r = try await client.send(HTTPRequest(url: url, headers: headers))
        guard let json = r.json else { throw CloudnError("Failed to parse the OneDrive response (HTTP \(r.status))") }
        if r.isSuccess { return json }
        let error = json["error"]
        let inner = error["innerError"]["code"].string.nilIfBlank ?? error["innererror"]["code"].string
        if inner == "sharingPasswordRequired" { throw PasswordRequired(fixItURL: error["@error.fixItUrl"].string) }
        if inner == "sharingPasswordIncorrect" { throw CloudnError("Incorrect OneDrive share password") }
        switch r.status {
        case 401, 403: throw CloudnError("The OneDrive share has expired or only allows specific people")
        case 404: throw CloudnError("The file in the OneDrive share doesn't exist or was deleted")
        default: throw CloudnError("OneDrive: \(error["message"].string.nilIfBlank ?? "Request failed (HTTP \(r.status))")")
        }
    }

    /// The token stores the driveId (needed for subfolders and fetching links)
    static func parseItem(_ j: JSON, parent: String) -> ShareFile {
        ShareFile(fid: j["id"].string, name: j["name"].string, size: j["size"].int64, isDirectory: j.has("folder"),
                  parentId: parent, token: j["parentReference"]["driveId"].string, modified: ISO8601DateFormatter.listText(j["lastModifiedDateTime"].string))
    }

    private actor ContextCache {
        var map: [String: Context] = [:]
        func get(_ k: String) -> Context? { map[k] }
        func set(_ k: String, _ v: Context) { map[k] = v }
    }
}
