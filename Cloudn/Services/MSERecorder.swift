// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import Foundation

/// Web MSE stream recording: the data the page appends to each SourceBuffer is written, in append order, to that track's own temp file (one per SourceBuffer).
/// base64 decoding and file writes happen on one serial queue; the main thread only passes messages along.
///
/// When the page switches quality it appends a new init segment: the same track starts a new run from there, and only the longest run is kept on save;
/// an init segment identical to the previous one (some players resend it before every segment) is skipped.
final class MSERecorder: @unchecked Sendable {
    struct Progress: Sendable {
        var bytes: Int64
        var tracks: Int
        var capped: Bool
    }

    /// One continuous run of data: an init segment + the media segments after it
    struct Run: Sendable {
        let url: URL
        let mime: String
        let bytes: Int64
    }

    struct TrackResult: Sendable {
        let id: String
        /// The longest run in this track
        let best: Run
        /// The init segment changed mid-recording (most likely a quality switch)
        let switched: Bool
    }

    /// Total recording size limit
    static let maxBytes: Int64 = 2 * 1024 * 1024 * 1024
    static let directoryPrefix = "mse-record-"

    let directory: URL
    /// Progress callback (called on the recording queue, about 4 times / second)
    var onProgress: (@Sendable (Progress) -> Void)?

    private let queue = DispatchQueue(label: "cloudn.mse-recorder", qos: .utility)
    private var tracks: [String: Track] = [:]
    private var order: [String] = []
    private var total: Int64 = 0
    private var capped = false
    private var closed = false
    private var lastReport = Date.distantPast

    private final class Track {
        let index: Int
        var mime: String
        var runs: [Run] = []
        var handle: FileHandle?
        var current: URL?
        var currentMime = ""
        var currentBytes: Int64 = 0
        var lastInit: Data?
        var hasInit = false

        init(index: Int, mime: String) {
            self.index = index
            self.mime = mime
        }
    }

    /// Recording temp files left over from last time (e.g. the app was killed mid-recording): cleaned only once per process before the first recording,
    /// so a new recording doesn't delete the directory of another recording in this process that's still recording / saving
    private static let sweepStale: Void = {
        let fm = FileManager.default
        if let old = try? fm.contentsOfDirectory(at: fm.temporaryDirectory, includingPropertiesForKeys: nil) {
            for url in old where url.lastPathComponent.hasPrefix(directoryPrefix) { try? fm.removeItem(at: url) }
        }
    }()

    init() {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
        _ = Self.sweepStale
        directory = tmp.appendingPathComponent(Self.directoryPrefix + UUID().uuidString, isDirectory: true)
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// The page changed the SourceBuffer's format (changeType)
    func setMime(_ mime: String, track id: String) {
        queue.async { [self] in
            tracks[id]?.mime = mime
        }
    }

    /// part 0 means the start of one page append (possibly followed by more pieces split from the same append)
    func append(track id: String, mime: String, part: Int, base64: String) {
        queue.async { [self] in
            guard !closed, !capped, var data = Data(base64Encoded: base64), !data.isEmpty else { return }
            let track: Track
            if let existing = tracks[id] {
                track = existing
            } else {
                track = Track(index: order.count, mime: mime)
                tracks[id] = track
                order.append(id)
            }
            if !mime.isEmpty { track.mime = mime }
            if part == 0, MSESegments.startsWithInit(data) {
                let length = MSESegments.initLength(data)
                if let length, let last = track.lastInit, data.prefix(length) == last {
                    // The same init segment appended again
                    data = Data(data.dropFirst(length))
                    if data.isEmpty { return }
                } else {
                    // New init segment (recording started / quality switched): start a new run
                    if track.currentBytes > 0 { closeRun(track) }
                    if let length {
                        track.lastInit = Data(data.prefix(length))
                    } else {
                        track.lastInit = nil
                    }
                    track.hasInit = true
                }
            }
            // Media data without an init segment can't play on its own; record it once an init segment appears
            guard track.hasInit else { return }
            if total + Int64(data.count) > Self.maxBytes {
                capped = true
                report(force: true)
                return
            }
            do {
                if track.handle == nil { try openRun(track) }
                try track.handle?.write(contentsOf: data)
                track.currentBytes += Int64(data.count)
                total += Int64(data.count)
            } catch {
                Log.error("Web recording write failed: \(error.localizedDescription)")
            }
            report(force: false)
        }
    }

    /// Stop recording: close all files, return each track's longest run
    func finish() async -> [TrackResult] {
        await withCheckedContinuation { (cont: CheckedContinuation<[TrackResult], Never>) in
            queue.async { [self] in
                closed = true
                var results: [TrackResult] = []
                for id in order {
                    guard let track = tracks[id] else { continue }
                    closeRun(track)
                    guard let best = track.runs.max(by: { $0.bytes < $1.bytes }) else { continue }
                    results.append(TrackResult(id: id, best: best, switched: track.runs.count > 1))
                }
                cont.resume(returning: results)
            }
        }
    }

    /// Discard the recording and delete temp files
    func discard() {
        queue.async { [self] in
            closed = true
            for track in tracks.values {
                try? track.handle?.close()
                track.handle = nil
            }
            try? FileManager.default.removeItem(at: directory)
        }
    }

    // MARK: Recording queue internals

    private func openRun(_ track: Track) throws {
        let ext = Self.fileExtension(for: track.mime)
        let url = directory.appendingPathComponent("track\(track.index)-run\(track.runs.count).\(ext)")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        track.handle = try FileHandle(forWritingTo: url)
        track.current = url
        track.currentMime = track.mime
        track.currentBytes = 0
    }

    private func closeRun(_ track: Track) {
        try? track.handle?.close()
        track.handle = nil
        if let url = track.current {
            if track.currentBytes > 0 {
                track.runs.append(Run(url: url, mime: track.currentMime, bytes: track.currentBytes))
            } else {
                try? FileManager.default.removeItem(at: url)
            }
        }
        track.current = nil
        track.currentBytes = 0
    }

    private func report(force: Bool) {
        let now = Date()
        guard force || now.timeIntervalSince(lastReport) > 0.25 else { return }
        lastReport = now
        let count = tracks.values.filter { $0.currentBytes > 0 || !$0.runs.isEmpty }.count
        onProgress?(Progress(bytes: total, tracks: count, capped: capped))
    }

    /// Extension by MIME: video/mp4 → mp4, audio/mp4 → m4a, webm → webm
    static func fileExtension(for mime: String) -> String {
        let lower = mime.lowercased()
        if lower.contains("webm") { return "webm" }
        if lower.contains("mp2t") { return "ts" }
        if lower.hasPrefix("audio/") { return "m4a" }
        return "mp4"
    }

    static func isVideo(_ mime: String) -> Bool { mime.lowercased().hasPrefix("video/") }
    static func isAudio(_ mime: String) -> Bool { mime.lowercased().hasPrefix("audio/") }
    static func isMP4(_ mime: String) -> Bool { mime.lowercased().contains("mp4") }
}

/// Save the recording to the download list
@MainActor
enum MSERecordingSaver {
    struct Outcome {
        let saved: Int
        let message: String
    }

    static let source = "Web recording"

    /// One video track + one audio track (both MP4) are combined into one mp4; with only one track (or already muxed audio/video) save directly;
    /// WebM or a failed merge saves them separately
    static func save(_ results: [MSERecorder.TrackResult], base: String, page: String, workDirectory: URL,
                     downloads: DownloadStore) async throws -> Outcome {
        let usable = results.filter { $0.best.bytes >= 4096 }
        guard !usable.isEmpty else {
            throw CloudnError("No video was recorded; start recording, then play the video in the web page")
        }
        let videos = usable.filter { MSERecorder.isVideo($0.best.mime) }.sorted { $0.best.bytes > $1.best.bytes }
        let audios = usable.filter { MSERecorder.isAudio($0.best.mime) }.sorted { $0.best.bytes > $1.best.bytes }
        var notes: [String] = []
        if usable.contains(where: { $0.switched }) {
            notes.append("Quality was switched mid-recording; only the longest part was kept")
        }

        if let video = videos.first, let audio = audios.first, MSERecorder.isMP4(video.best.mime), MSERecorder.isMP4(audio.best.mime) {
            let output = workDirectory.appendingPathComponent("merged.mp4")
            do {
                try await MediaTools.merger(video.best.url, audio.best.url, output)
                try await downloads.importLocalFile(output, name: base + ".mp4", source: source, page: page)
                return Outcome(saved: 1, message: joined("Recorded video saved to Downloads", notes))
            } catch {
                Log.error("Web recording merge failed: \(error.localizedDescription)")
                notes.append("Merging audio and video failed; saved separately")
            }
        }

        var picks: [(MSERecorder.TrackResult, String)] = []
        if let video = videos.first { picks.append((video, audios.isEmpty ? "" : " (video)")) }
        if let audio = audios.first { picks.append((audio, videos.isEmpty ? "" : " (audio)")) }
        if picks.isEmpty, let other = usable.max(by: { $0.best.bytes < $1.best.bytes }) { picks.append((other, "")) }
        if picks.count > 1, !notes.contains(where: { $0.contains("saved separately") }) {
            notes.append("WebM can't be merged; video and audio are in two files")
        }

        var saved = 0
        var firstError: Error?
        for (track, suffix) in picks {
            let ext = track.best.url.pathExtension.isEmpty ? MSERecorder.fileExtension(for: track.best.mime) : track.best.url.pathExtension
            var file = track.best.url
            if MSERecorder.isMP4(track.best.mime) {
                // Recording started midway: shift timestamps to start at 0; save as-is on failure
                let rebased = workDirectory.appendingPathComponent("rebased-\(saved).\(ext)")
                if (try? await MediaTools.rebase(file, to: rebased)) == true { file = rebased }
            }
            do {
                try await downloads.importLocalFile(file, name: base + suffix + "." + ext, source: source, page: page)
                saved += 1
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if saved == 0 { throw firstError ?? CloudnError("Save failed") }
        if picks.contains(where: { $0.0.best.mime.lowercased().contains("webm") }) {
            notes.append("WebM needs a player like VLC to open")
        }
        return Outcome(saved: saved, message: joined(saved > 1 ? "Saved \(saved) files to Downloads" : "Recorded video saved to Downloads", notes))
    }

    private static func joined(_ head: String, _ notes: [String]) -> String {
        notes.isEmpty ? head : head + ". " + notes.joined(separator: "; ")
    }
}
