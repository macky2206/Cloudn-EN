// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// Cloud drive platforms. Detection rules are in `ShareLinkParser`, resolving support in `SharePlatform.isResolvable`.
public enum SharePlatform: String, Codable, CaseIterable, Sendable, Identifiable {
    case quark, uc, xunlei, baidu, c139, pan123, pan115, guangya, ilanzou, lanzou, aliyun, gdrive, onedrive
    case pikpak, cloud189, dropbox, ctfile
    /// Only "My Drive" (no share links)
    case webdav

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .quark: return "Quark Drive"
        case .uc: return "UC Drive"
        case .xunlei: return "Xunlei Drive"
        case .baidu: return "Baidu Netdisk"
        case .c139: return "139 Cloud"
        case .pan123: return "123Pan"
        case .pan115: return "115 Drive"
        case .guangya: return "GuangYa Drive"
        case .ilanzou: return "Lanzou Cloud Plus"
        case .lanzou: return "Lanzou Cloud"
        case .aliyun: return "Aliyun Drive"
        case .gdrive: return "Google Drive"
        case .onedrive: return "OneDrive"
        case .pikpak: return "PikPak"
        case .cloud189: return "Tianyi Cloud"
        case .dropbox: return "Dropbox"
        case .ctfile: return "CTFile"
        case .webdav: return "WebDAV"
        }
    }

    /// Platforms with resolving implemented (when detection rules add a platform, keep false until the resolver is implemented, so it shows "not supported yet")
    public var isResolvable: Bool { true }

    /// The matching login account type (nil for platforms that need no login)
    public var accountKind: AccountKind? {
        switch self {
        case .quark: return .quark
        case .uc: return .uc
        case .xunlei: return .xunlei
        case .baidu: return .baidu
        case .c139: return .c139
        case .pan123: return .pan123
        case .pan115: return .pan115
        case .guangya: return .guangya
        case .ilanzou: return .ilanzou
        case .lanzou: return .lanzou
        case .aliyun: return .aliyun
        case .onedrive: return .onedrive
        case .gdrive: return .gdrive
        case .pikpak: return .pikpak
        case .cloud189: return .cloud189
        case .dropbox: return .dropbox
        case .webdav: return .webdav
        case .ctfile: return nil
        }
    }
}

/// Link detection result: share id + access code + platform + original link
public struct ParsedShare: Equatable, Sendable {
    public let shareId: String
    public let pwd: String?
    public let platform: SharePlatform
    public let url: String

    public init(shareId: String, pwd: String?, platform: SharePlatform, url: String) {
        self.shareId = shareId
        self.pwd = pwd
        self.platform = platform
        self.url = url
    }
}

/// Session credentials for one share resolve
public struct ShareSession: Hashable, Sendable {
    public let platform: SharePlatform
    public let shareId: String
    /// Share access token (Quark/UC's stoken; Lanzou stores the access code)
    public let stoken: String
    public let title: String
    /// Root folder id ("0" for Quark/UC)
    public let rootId: String

    public init(platform: SharePlatform, shareId: String, stoken: String, title: String, rootId: String = "0") {
        self.platform = platform
        self.shareId = shareId
        self.stoken = stoken
        self.title = title
        self.rootId = rootId
    }
}

/// A file / folder in a share
public struct ShareFile: Hashable, Identifiable, Sendable {
    public let fid: String
    public let name: String
    public let size: Int64
    public let isDirectory: Bool
    public let parentId: String
    /// File token (Quark/UC's share_fid_token; the file share page URL for Lanzou)
    public let token: String
    public let modified: String

    public var id: String { fid }

    public init(fid: String, name: String, size: Int64, isDirectory: Bool, parentId: String = "", token: String = "", modified: String = "") {
        self.fid = fid
        self.name = name
        self.size = size
        self.isDirectory = isDirectory
        self.parentId = parentId
        self.token = token
        self.modified = modified
    }
}

/// Direct download link: the link + request headers required when downloading (Cookie / UA / Referer; without any of them the CDN returns 403/412)
public struct DownloadLink: Sendable, Equatable {
    public let fileName: String
    public let url: String
    public let size: Int64
    public let headers: [String: String]
    /// Token handed back to the resolver for cleanup after download (Quark temporary save subfolder fid); nil means no cleanup needed
    public let cleanupToken: String?

    public init(fileName: String, url: String, size: Int64, headers: [String: String], cleanupToken: String? = nil) {
        self.fileName = fileName
        self.url = url
        self.size = size
        self.headers = headers
        self.cleanupToken = cleanupToken
    }
}

/// Platform account types that need login
public enum AccountKind: String, Codable, CaseIterable, Sendable, Identifiable {
    case quark, uc, baidu, xunlei, pan123, pan115, c139, guangya, ilanzou, lanzou, aliyun, cloud189, pikpak, onedrive, gdrive, dropbox, webdav, douyin, bilibili, xiaohongshu, pixiv, zhihu, yuanbao
    /// Overseas video platforms (optional login: resolve restricted content, avoid guest limits)
    case twitter, instagram, tiktok, reddit, facebook, threads

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .quark: return "Quark Drive"
        case .uc: return "UC Drive"
        case .baidu: return "Baidu Netdisk"
        case .xunlei: return "Xunlei Drive"
        case .pan123: return "123Pan"
        case .pan115: return "115 Drive"
        case .c139: return "139 Cloud"
        case .guangya: return "GuangYa Drive"
        case .ilanzou: return "Lanzou Cloud Plus"
        case .lanzou: return "Lanzou Cloud"
        case .aliyun: return "Aliyun Drive"
        case .onedrive: return "OneDrive"
        case .gdrive: return "Google Drive"
        case .cloud189: return "Tianyi Cloud"
        case .pikpak: return "PikPak"
        case .dropbox: return "Dropbox"
        case .webdav: return "WebDAV"
        case .douyin: return "Douyin"
        case .bilibili: return "Bilibili"
        case .xiaohongshu: return "Xiaohongshu"
        case .pixiv: return "Pixiv"
        case .zhihu: return "Zhihu"
        case .yuanbao: return "Tencent Yuanbao"
        case .twitter: return "X"
        case .instagram: return "Instagram"
        case .tiktok: return "TikTok"
        case .reddit: return "Reddit"
        case .facebook: return "Facebook"
        case .threads: return "Threads"
        }
    }

    /// Drive accounts (as opposed to video platform accounts)
    public var isDrive: Bool {
        ![.douyin, .bilibili, .xiaohongshu, .pixiv, .zhihu, .yuanbao, .twitter, .instagram, .tiktok, .reddit, .facebook, .threads].contains(self)
    }
}

/// Errors shown to the user during resolving (the message is the prompt)
public struct CloudnError: Error, LocalizedError, Sendable, Equatable {
    public let message: String
    public let code: Int

    public init(_ message: String, code: Int = 0) {
        self.message = message
        self.code = code
    }

    public var errorDescription: String? { message }
}
