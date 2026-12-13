// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// "My Drive" file management: browse, download, create folders, rename, move, delete, create shares, quota.
// Each platform's personal drive API is based on YunX's (AGPL-3.0) *Api / *CloudViewModel.
import Foundation

/// Drive quota (bytes)
public struct DriveQuota: Equatable, Sendable {
    public let used: Int64
    public let total: Int64

    public init(used: Int64, total: Int64) {
        self.used = used
        self.total = total
    }
}

/// A newly created share link
public struct DriveShareLink: Equatable, Sendable {
    public let url: String
    public let pwd: String

    public init(url: String, pwd: String = "") {
        self.url = url
        self.pwd = pwd
    }

    /// Text to copy for others
    public var text: String { pwd.isEmpty ? url : "\(url) Access code: \(pwd)" }
}

/// Share expiry (in days); 0 = never expires. Field semantics differ per platform and are converted in each createShare (see YunX §3.20)
public struct ShareExpiry: Hashable, Sendable, Identifiable {
    public let days: Int
    public init(days: Int) { self.days = days }

    public var id: Int { days }
    public var isForever: Bool { days == 0 }
    public var label: String { isForever ? "Never expires" : (days == 1 ? "1 day" : "\(days) days") }

    public static let forever = ShareExpiry(days: 0)
    /// Quark / UC / Baidu / Xunlei / 123 / 139 / GuangYa
    public static let standard = [0, 1, 7, 30].map(ShareExpiry.init(days:))
    /// 115 only has these options
    public static let pan115 = [0, 1, 3, 7, 15].map(ShareExpiry.init(days:))

    /// An expiry not among the platform's options errors out instead of quietly switching to another option
    func require(in options: [ShareExpiry]) throws {
        guard options.contains(self) else { throw CloudnError("This drive doesn't support a share expiry of \"\(label)\"") }
    }
}

/// Who can open the share link
public enum ShareAudience: String, Sendable, CaseIterable, Identifiable {
    /// Anyone with the link
    case anyone
    /// Only people in the same organization (work or school account)
    case organization

    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .anyone: return "Anyone with the link"
        case .organization: return "People in your organization"
        }
    }
}

/// What people who open the share link can do
public enum ShareRole: String, Sendable, CaseIterable, Identifiable {
    case view, edit

    public var id: String { rawValue }
    public var label: String { self == .view ? "View only" : "Can edit" }
}

/// Full options for creating a share (supported platforms choose each item on the share settings page)
public struct ShareOptions: Sendable, Equatable {
    public var audience: ShareAudience
    public var role: ShareRole
    public var expiry: ShareExpiry
    /// Empty string for no password
    public var password: String

    public init(audience: ShareAudience = .anyone, role: ShareRole = .view, expiry: ShareExpiry = .forever, password: String = "") {
        self.audience = audience
        self.role = role
        self.expiry = expiry
        self.password = password
    }
}

/// An existing share link
public struct DriveShareInfo: Sendable, Equatable, Identifiable {
    public let id: String
    public let url: String
    public let audience: String
    public let role: String
    /// Expiry time (formatted), empty when it never expires
    public let expires: String
    public let hasPassword: Bool
    /// Share inherited from a parent folder: that folder's name (revoking applies to that folder)
    public let inheritedFrom: String?

    public init(id: String, url: String, audience: String, role: String, expires: String, hasPassword: Bool, inheritedFrom: String? = nil) {
        self.id = id
        self.url = url
        self.audience = audience
        self.role = role
        self.expires = expires
        self.hasPassword = hasPassword
        self.inheritedFrom = inheritedFrom
    }
}

/// Management operations a platform supports
public struct DriveCapabilities: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let createFolder = DriveCapabilities(rawValue: 1 << 0)
    public static let rename = DriveCapabilities(rawValue: 1 << 1)
    public static let move = DriveCapabilities(rawValue: 1 << 2)
    public static let delete = DriveCapabilities(rawValue: 1 << 3)
    public static let share = DriveCapabilities(rawValue: 1 << 4)
    public static let all: DriveCapabilities = [.createFolder, .rename, .move, .delete, .share]
}

/// Manage files in your own drive after signing in (requires the platform to be signed in)
public protocol DriveManager: Sendable {
    /// Root folder id
    var driveRootId: String { get }
    var driveCapabilities: DriveCapabilities { get }

    /// List a folder (files + folders)
    func listDrive(_ folderId: String) async throws -> [ShareFile]
    /// Personal drive file direct link
    func driveDownloadLink(_ file: ShareFile) async throws -> DownloadLink
    func createFolder(_ name: String, in parentId: String) async throws
    func rename(_ file: ShareFile, to name: String) async throws
    func move(_ files: [ShareFile], to folderId: String) async throws
    func delete(_ files: [ShareFile]) async throws
    /// Available share expiries; the first is the default
    var shareExpiryOptions: [ShareExpiry] { get }
    func createShare(_ files: [ShareFile], expiry: ShareExpiry) async throws -> DriveShareLink
    /// Quota; nil if unavailable
    func quota() async -> DriveQuota?

    /// "Who can access" options on the share settings page; empty means the platform has no fine-grained settings and only uses the expiry menu
    var shareAudienceOptions: [ShareAudience] { get }
    var shareRoleOptions: [ShareRole] { get }
    /// Whether shares can have a password
    var supportsSharePassword: Bool { get }
    /// Note at the bottom of the share settings page (e.g. a password on the personal edition requires a subscription)
    var shareOptionsNote: String { get }
    func createShare(_ files: [ShareFile], options: ShareOptions) async throws -> DriveShareLink
    /// Whether existing shares can be listed / revoked
    var supportsShareManagement: Bool { get }
    func existingShares(_ file: ShareFile) async throws -> [DriveShareInfo]
    func revokeShare(_ file: ShareFile, id: String) async throws
}

public extension DriveManager {
    var driveCapabilities: DriveCapabilities { .all }
    func createFolder(_ name: String, in parentId: String) async throws { throw CloudnError("This drive doesn't support creating folders yet") }
    func rename(_ file: ShareFile, to name: String) async throws { throw CloudnError("This drive doesn't support renaming yet") }
    func move(_ files: [ShareFile], to folderId: String) async throws { throw CloudnError("This drive doesn't support moving yet") }
    func delete(_ files: [ShareFile]) async throws { throw CloudnError("This drive doesn't support deleting yet") }
    var shareExpiryOptions: [ShareExpiry] { ShareExpiry.standard }
    func createShare(_ files: [ShareFile], expiry: ShareExpiry) async throws -> DriveShareLink { throw CloudnError("This drive doesn't support creating shares yet") }
    /// Share that never expires
    func createShare(_ files: [ShareFile]) async throws -> DriveShareLink { try await createShare(files, expiry: .forever) }
    func quota() async -> DriveQuota? { nil }

    var shareAudienceOptions: [ShareAudience] { [] }
    var shareRoleOptions: [ShareRole] { [] }
    var supportsSharePassword: Bool { false }
    var shareOptionsNote: String { "" }
    func createShare(_ files: [ShareFile], options: ShareOptions) async throws -> DriveShareLink {
        try await createShare(files, expiry: options.expiry)
    }
    var supportsShareManagement: Bool { false }
    func existingShares(_ file: ShareFile) async throws -> [DriveShareInfo] { [] }
    func revokeShare(_ file: ShareFile, id: String) async throws { throw CloudnError("This drive doesn't support revoking shares yet") }
}

// MARK: - Offline download (the cloud downloads magnets / URLs into your own drive)

/// Offline task state
public enum OfflineTaskState: Sendable, Equatable {
    case waiting, running, done
    case failed(String)

    public var isFinished: Bool {
        switch self {
        case .done, .failed: return true
        case .waiting, .running: return false
        }
    }
}

/// One offline download task
public struct OfflineTask: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    /// 0...1; nil when the platform gives no progress
    public let progress: Double?
    public let size: Int64
    public let state: OfflineTaskState
    /// Folder containing the file / folder when done (when it can be located), for "Open Containing Folder"
    public let folderId: String?

    public init(id: String, name: String, progress: Double?, size: Int64, state: OfflineTaskState, folderId: String? = nil) {
        self.id = id
        self.name = name
        self.progress = progress
        self.size = size
        self.state = state
        self.folderId = folderId
    }
}

/// Drives that support offline download (login required)
public protocol DriveOfflineDownloader: Sendable {
    /// Supported link prefixes (lowercase), e.g. ["magnet:", "http", "ed2k:"]
    var offlineSchemes: [String] { get }
    /// Note on platform limits (membership, quota, etc.), shown at the bottom of the add page; empty if none
    var offlineNote: String { get }
    /// Submit an offline task saving to folderId; returns the task name (nil if unavailable)
    func addOfflineTask(_ url: String, to folderId: String) async throws -> String?
    /// Recent offline tasks
    func offlineTasks() async throws -> [OfflineTask]
    /// Delete task records (doesn't delete downloaded files)
    func removeOfflineTasks(_ ids: [String]) async throws
}

public extension DriveOfflineDownloader {
    var offlineSchemes: [String] { ["magnet:", "http"] }
    var offlineNote: String { "" }

    /// Whether the link is a type this platform can download offline
    func acceptsOffline(_ url: String) -> Bool {
        let lower = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return offlineSchemes.contains { lower.hasPrefix($0) }
    }
}
