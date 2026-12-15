// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

public enum DownloadKind: Codable, Sendable, Hashable {
    /// Plain direct link (multi-connection segments when Range is supported)
    case file
    /// m3u8: segments downloaded then concatenated in order
    case hls
    /// Separate audio/video tracks (Bilibili DASH): both downloaded separately, muxed by post-processing when done
    case dash(audioURL: String)
    /// BT (url is a magnet link): files are the selected file indices, nil means all
    case torrent(files: [Int]?)
}

/// Token handed back to the drive resolver for cleanup after the download finishes
public struct CleanupToken: Codable, Sendable, Hashable {
    public let platform: String
    public let token: String
    /// Index of the account that produced the token (cleanup for multi-account downloads must use the same account); missing in old data
    public let slot: Int?

    public init(platform: String, token: String, slot: Int? = nil) {
        self.platform = platform
        self.token = token
        self.slot = slot
    }
}

/// Drive file source info: used to re-resolve the link after the direct link expires
public struct ShareOrigin: Codable, Sendable, Hashable {
    public let platform: SharePlatform
    public let shareURL: String
    public let pwd: String
    public let fileId: String
    public let fileToken: String
    public let parentId: String
    public let fileName: String
    public let size: Int64

    public init(platform: SharePlatform, shareURL: String, pwd: String, file: ShareFile) {
        self.platform = platform
        self.shareURL = shareURL
        self.pwd = pwd
        fileId = file.fid
        fileToken = file.token
        parentId = file.parentId
        fileName = file.name
        size = file.size
    }

    public var file: ShareFile {
        ShareFile(fid: fileId, name: fileName, size: size, isDirectory: false, parentId: parentId, token: fileToken)
    }
}

/// A file in your own drive (My Drive download): used to re-fetch the link after the direct link expires
public struct DriveFileRef: Codable, Sendable, Hashable {
    public let fid: String
    public let name: String
    public let size: Int64
    public let parentId: String
    public let token: String

    public init(_ file: ShareFile) {
        fid = file.fid
        name = file.name
        size = file.size
        parentId = file.parentId
        token = file.token
    }

    public var file: ShareFile {
        ShareFile(fid: fid, name: name, size: size, isDirectory: false, parentId: parentId, token: token)
    }
}

/// Downloads not from share links (My Drive, short videos / galleries): used to re-fetch the link after the direct link expires
public enum RefreshSource: Codable, Sendable, Hashable {
    /// A file in your own drive
    case drive(platform: SharePlatform, file: DriveFileRef)
    /// Post page URL + media file name (by index when no same-named one is found)
    case video(pageURL: String, fileName: String, index: Int)
}

/// One batch download (a whole folder, a set of images): the Downloads page collapses the batch's tasks into one group
public struct DownloadGroup: Codable, Sendable, Hashable {
    public let id: UUID
    public let title: String

    public init(id: UUID = UUID(), title: String) {
        self.id = id
        self.title = title
    }
}

/// Another direct link for the same file (links each account got in multi-account mode), sharing segments in multi-source downloads
public struct DownloadSource: Codable, Sendable, Hashable {
    public var url: String
    public var headers: [String: String]

    public init(url: String, headers: [String: String]) {
        self.url = url
        self.headers = headers
    }
}

public struct DownloadRequest: Codable, Sendable, Hashable {
    public var url: String
    public var headers: [String: String]
    public var fileName: String
    /// Relative subfolder under the downloads folder (keeps hierarchy for folder downloads); may be empty
    public var folder: String
    public var kind: DownloadKind
    public var expectedSize: Int64
    /// Source display name (e.g. "Quark Drive", "Douyin")
    public var source: String
    public var cleanup: CleanupToken?
    public var origin: ShareOrigin?
    /// Batch it belongs to (optional; missing in old task tables)
    public var group: DownloadGroup?
    /// Other direct links for the same file (multi-source segments; missing in old task tables)
    public var mirrors: [DownloadSource]?
    /// Re-fetch info for non-share sources (missing in old task tables)
    public var refresh: RefreshSource?
    /// Optional probe facts for matching a renewed Web Sniffer playlist.
    public var streamHeight: Int?
    public var streamDuration: Double?

    /// Whether the link can be re-fetched after the direct link expires
    public var canRefresh: Bool { origin != nil || refresh != nil }

    public init(url: String, headers: [String: String] = [:], fileName: String, folder: String = "", kind: DownloadKind = .file,
                expectedSize: Int64 = -1, source: String = "", cleanup: CleanupToken? = nil, origin: ShareOrigin? = nil,
                group: DownloadGroup? = nil, mirrors: [DownloadSource]? = nil, refresh: RefreshSource? = nil) {
        self.refresh = refresh
        self.mirrors = mirrors
        self.origin = origin
        self.group = group
        self.url = url
        self.headers = headers
        self.fileName = fileName
        self.folder = folder
        self.kind = kind
        self.expectedSize = expectedSize
        self.source = source
        self.cleanup = cleanup
    }
}

public enum DownloadStatus: String, Codable, Sendable {
    case queued, running, paused, merging, completed, failed

    public var isActive: Bool { self == .queued || self == .running || self == .merging }
}

/// Segment: [start, end] (end = -1 means unknown length, read until the stream ends)
public struct DownloadChunk: Codable, Sendable, Hashable {
    public var start: Int64
    public var end: Int64
    public var received: Int64

    public var isDone: Bool { end >= 0 && start + received > end }
}

public struct DownloadItem: Codable, Identifiable, Sendable, Hashable {
    public let id: UUID
    public var request: DownloadRequest
    public var status: DownloadStatus
    public var totalBytes: Int64
    public var receivedBytes: Int64
    public var errorMessage: String?
    public let createdAt: Date
    public var finishedAt: Date?
    /// File path when done (relative to the downloads folder)
    public var outputPath: String?
    /// Segment plan for resuming (current stage)
    public var chunks: [DownloadChunk]
    /// Separate-track download stage: 0 video track / 1 audio track / 2 muxing
    public var phase: Int
    public var segmentsDone: Int
    public var segmentsTotal: Int
    /// Remaining segments handed to the system background download session (state stays running)
    public var backgrounded: Bool = false
    /// Moved to the user-chosen folder when done (location description for display); outputPath is empty then
    public var exportedTo: String?
    /// Instantaneous speed (not saved)
    public var speed: Double = 0
    /// BT: connected / known peer counts (not saved)
    public var peers = 0
    public var knownPeers = 0
    /// BT: peer-search diagnostics (not saved)
    public var note: String?

    enum CodingKeys: String, CodingKey {
        case id, request, status, totalBytes, receivedBytes, errorMessage, createdAt, finishedAt, outputPath, chunks, phase, segmentsDone, segmentsTotal
        case backgrounded, exportedTo
    }

    /// Compatibility with old task tables: default values when new fields are missing
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        request = try c.decode(DownloadRequest.self, forKey: .request)
        status = try c.decode(DownloadStatus.self, forKey: .status)
        totalBytes = try c.decode(Int64.self, forKey: .totalBytes)
        receivedBytes = try c.decode(Int64.self, forKey: .receivedBytes)
        errorMessage = try c.decodeIfPresent(String.self, forKey: .errorMessage)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        finishedAt = try c.decodeIfPresent(Date.self, forKey: .finishedAt)
        outputPath = try c.decodeIfPresent(String.self, forKey: .outputPath)
        chunks = try c.decodeIfPresent([DownloadChunk].self, forKey: .chunks) ?? []
        phase = try c.decodeIfPresent(Int.self, forKey: .phase) ?? 0
        segmentsDone = try c.decodeIfPresent(Int.self, forKey: .segmentsDone) ?? 0
        segmentsTotal = try c.decodeIfPresent(Int.self, forKey: .segmentsTotal) ?? 0
        backgrounded = try c.decodeIfPresent(Bool.self, forKey: .backgrounded) ?? false
        exportedTo = try c.decodeIfPresent(String.self, forKey: .exportedTo)
    }

    init(request: DownloadRequest) {
        id = UUID()
        self.request = request
        status = .queued
        totalBytes = request.expectedSize
        receivedBytes = 0
        createdAt = Date()
        chunks = []
        phase = 0
        segmentsDone = 0
        segmentsTotal = 0
    }

    public var displayName: String { request.fileName }

    /// An unfinished task for the same file (same name and folder): a new link for it can continue this task instead of adding a second copy.
    /// Plain files only: their resume checks the size, while HLS / DASH would splice segments of a different video into the old ones
    public func isUnfinishedCopy(of other: DownloadRequest) -> Bool {
        guard case .file = other.kind, case .file = request.kind else { return false }
        return status != .completed && !other.url.isEmpty
            && request.fileName == other.fileName && request.folder == other.folder
    }

    /// 0...1; nil when total size is unknown
    public var fraction: Double? {
        if status == .completed { return 1 }
        if segmentsTotal > 0 { return Double(segmentsDone) / Double(segmentsTotal) }
        guard totalBytes > 0 else { return nil }
        let base = min(1, Double(receivedBytes) / Double(totalBytes))
        if case .dash = request.kind { return phase == 0 ? base * 0.8 : (phase == 1 ? 0.8 + base * 0.15 : 0.97) }
        return base
    }
}

public struct DownloadSettings: Sendable {
    public var maxConcurrentTasks: Int
    public var connectionsPerTask: Int
    public var retryCount: Int
    /// Global speed limit (bytes / second), 0 means unlimited
    public var speedLimit: Int64
    /// Per-task connection count override by source (DownloadRequest.source, i.e. the platform display name)
    public var connectionsBySource: [String: Int]
    /// Append the built-in public trackers for BT downloads
    public var useExtraTrackers = true

    public init(maxConcurrentTasks: Int = 3, connectionsPerTask: Int = 8, retryCount: Int = 3,
                speedLimit: Int64 = 0, connectionsBySource: [String: Int] = [:]) {
        self.maxConcurrentTasks = maxConcurrentTasks
        self.connectionsPerTask = connectionsPerTask
        self.retryCount = retryCount
        self.speedLimit = speedLimit
        self.connectionsBySource = connectionsBySource
    }

    /// When not set individually, the default maximum connections for concurrency-sensitive platforms:
    /// Baidu flags multi-connection downloads as "abnormal downloads" with throttling / risk control; 115's CDN returns 403 with too much concurrency on one file
    public static let defaultCaps: [String: Int] = [
        SharePlatform.baidu.displayName: 2,
        SharePlatform.pan115.displayName: 2,
        // Xunlei's CDN ignores Range and returns the whole file with more than about 8 concurrent connections on one file, forcing the whole task back to a single stream
        SharePlatform.xunlei.displayName: 8,
    ]

    public func connections(for source: String) -> Int {
        if let custom = connectionsBySource[source] { return max(1, custom) }
        return max(1, min(connectionsPerTask, Self.defaultCaps[source] ?? connectionsPerTask))
    }
}

/// One segment handed to the system background download session: download from offset to end (end = -1 means unknown length, whole file)
public struct BackgroundChunkJob: Codable, Sendable, Hashable {
    public let itemId: UUID
    public let chunkIndex: Int
    public let url: String
    public let headers: [String: String]
    public let offset: Int64
    public let end: Int64

    public init(itemId: UUID, chunkIndex: Int, url: String, headers: [String: String], offset: Int64, end: Int64) {
        self.itemId = itemId
        self.chunkIndex = chunkIndex
        self.url = url
        self.headers = headers
        self.offset = offset
        self.end = end
    }

    /// Value of the Range request header; nil for whole-file downloads
    public var rangeHeader: String? {
        if end >= 0 { return "bytes=\(offset)-\(end)" }
        return offset > 0 ? "bytes=\(offset)-" : nil
    }

    /// Written into URLSessionTask.taskDescription, so it still matches after the process is reclaimed by the system and relaunched
    public var taskDescription: String { "\(itemId.uuidString)|\(chunkIndex)|\(offset)|\(end)" }

    public static func parse(taskDescription: String?) -> (itemId: UUID, chunkIndex: Int, offset: Int64, end: Int64)? {
        let parts = (taskDescription ?? "").components(separatedBy: "|")
        guard parts.count == 4, let id = UUID(uuidString: parts[0]), let index = Int(parts[1]),
              let offset = Int64(parts[2]), let end = Int64(parts[3]),
              // Indices and offsets are used directly for array access and file positioning: negative values would crash
              index >= 0, offset >= 0 else { return nil }
        return (id, index, offset, end)
    }
}
