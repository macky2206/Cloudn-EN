// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// Account credential storage (implemented by the Keychain on iOS). Parsers only read cookies, writing back when the server renews them.
public protocol CredentialStore: Sendable {
    func cookie(for kind: AccountKind) async -> String?
    /// The server renewed the session via Set-Cookie: replace with `new` only if what's currently saved is still `old`
    func updateCookie(_ new: String, replacing old: String, for kind: AccountKind) async
}

/// Multi-account: which account of the same platform this request uses (0 is the primary). The credential source returns that account's credentials,
/// and multi-account downloads rotate per file, so each account takes on part of the link fetching / temporary saves.
public enum AccountSlot {
    @TaskLocal public static var current: Int = 0
}

/// Share resolve flow for one drive platform: session → list folder → get direct link.
public protocol ShareResolver: Sendable {
    var platform: SharePlatform { get }
    /// Whether it can download directly without login (small Quark files / UC / Lanzou Cloud)
    var supportsGuestDownload: Bool { get }

    func openSession(_ share: ParsedShare, pwd: String?) async throws -> ShareSession
    func list(_ session: ShareSession, dirId: String) async throws -> [ShareFile]
    func downloadLink(_ session: ShareSession, file: ShareFile) async throws -> DownloadLink
    /// Cleanup after download finishes (Quark's temporary save folder); no-op by default
    func cleanup(token: String) async
}

public extension ShareResolver {
    func cleanup(token: String) async {}
}

/// Save files / folders from a share to your own drive (requires login on that platform)
public protocol ShareSaver: Sendable {
    /// Root folder id of "My Drive"
    var rootFolderId: String { get }
    /// Subfolders of a folder in the personal drive (folders only)
    func listFolders(_ parentId: String) async throws -> [ShareFile]
    /// Save into the target folder; files come from the same share session
    func save(_ session: ShareSession, files: [ShareFile], to folderId: String) async throws
}

extension SharePlatform {
    /// Common message for saving / fetching links when not signed in
    var loginRequired: CloudnError { CloudnError("Please sign in to \(displayName) on the \"Me\" tab first") }
}

/// Runtime-adjustable resolve options (changes in Settings take effect immediately)
public final class ResolverOptions: @unchecked Sendable {
    private let lock = NSLock()
    private var _directFirst = true

    public init() {}

    /// Download without saving: fetch the link with the share credentials first, falling back to a temporary save; when off, Quark / UC always save first and then fetch (more reliable for some shares)
    public var directFirst: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _directFirst }
        set { lock.lock(); _directFirst = newValue; lock.unlock() }
    }
}

/// Platform → parser
public final class ShareResolvers: Sendable {
    public let credentials: CredentialStore
    public let options: ResolverOptions
    private let resolvers: [SharePlatform: ShareResolver]

    public init(credentials: CredentialStore, client: HTTPClient = .shared, options: ResolverOptions = ResolverOptions()) {
        self.credentials = credentials
        self.options = options
        var map: [SharePlatform: ShareResolver] = [:]
        map[.quark] = QuarkFamilyResolver(config: .quark, credentials: credentials, client: client, options: options)
        map[.uc] = QuarkFamilyResolver(config: .uc, credentials: credentials, client: client, options: options)
        map[.lanzou] = LanzouResolver(credentials: credentials, client: client)
        map[.ilanzou] = ILanzouResolver(credentials: credentials, client: client)
        map[.pan123] = Pan123Resolver(credentials: credentials, client: client)
        map[.c139] = C139Resolver(credentials: credentials, client: client)
        map[.baidu] = BaiduResolver(credentials: credentials, client: client)
        map[.guangya] = GuangYaResolver(credentials: credentials, client: client)
        map[.xunlei] = XunleiResolver(credentials: credentials, client: client)
        map[.pan115] = Pan115Resolver(credentials: credentials, client: client)
        map[.aliyun] = AliyunResolver(credentials: credentials, client: client)
        map[.gdrive] = GoogleDriveResolver(credentials: credentials, client: client)
        map[.onedrive] = OneDriveResolver(credentials: credentials, client: client)
        map[.pikpak] = PikPakResolver(credentials: credentials, client: client)
        map[.cloud189] = Cloud189Resolver(credentials: credentials, client: client)
        map[.dropbox] = DropboxResolver(credentials: credentials, client: client)
        map[.webdav] = WebDAVResolver(credentials: credentials, client: client)
        map[.ctfile] = CtFileResolver(credentials: credentials, client: client)
        resolvers = map
    }

    public func resolver(for platform: SharePlatform) -> ShareResolver? { resolvers[platform] }

    /// Returned only for platforms that support saving to your own drive
    public func saver(for platform: SharePlatform) -> ShareSaver? { resolvers[platform] as? ShareSaver }

    /// Returned only for platforms that support "My Drive" file management
    public func manager(for platform: SharePlatform) -> DriveManager? { resolvers[platform] as? DriveManager }

    /// Returned only for platforms that support uploading to "My Drive"
    public func uploader(for platform: SharePlatform) -> DriveUploader? { resolvers[platform] as? DriveUploader }

    /// Returned only for platforms that support offline download (magnet / URL saved to drive)
    public func offline(for platform: SharePlatform) -> DriveOfflineDownloader? {
        // Quark and UC share a parser: UC doesn't support offline (offlineSchemes is empty)
        guard let downloader = resolvers[platform] as? DriveOfflineDownloader, !downloader.offlineSchemes.isEmpty else { return nil }
        return downloader
    }
}
