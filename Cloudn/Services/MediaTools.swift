// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import AVFoundation
import CloudnKit
import Foundation
import Photos

enum MediaTools {
    /// Bilibili DASH muxing: passthrough the two fMP4 streams (no re-encoding) into one mp4
    static let merger: TrackMerger = { video, audio, output in
        // AVFoundation detects the container by extension, so .m4s must be renamed to open
        let fm = FileManager.default
        let v = video.deletingPathExtension().appendingPathExtension("mp4")
        let a = audio.deletingPathExtension().appendingPathExtension("m4a")
        for (src, dst) in [(video, v), (audio, a)] where src != dst {
            try? fm.removeItem(at: dst)
            try fm.moveItem(at: src, to: dst)
        }
        defer {
            // Keep the original track file names when muxing fails, to make retrying easier
            if !fm.fileExists(atPath: output.path) {
                try? fm.moveItem(at: v, to: video)
                try? fm.moveItem(at: a, to: audio)
            }
        }

        let videoAsset = AVURLAsset(url: v)
        let audioAsset = AVURLAsset(url: a)
        let composition = AVMutableComposition()
        guard let videoTrack = try await videoAsset.loadTracks(withMediaType: .video).first else {
            throw MergeError("Failed to read the video track")
        }
        // Use each track's own time range: streams recorded from mid-page don't start at timestamp 0 (e.g. from 2:00),
        // and reading from 0 would leave a blank at the start and compute the wrong duration
        let videoRange = try await videoTrack.load(.timeRange)
        let compVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        try compVideo?.insertTimeRange(videoRange, of: videoTrack, at: .zero)
        compVideo?.preferredTransform = try await videoTrack.load(.preferredTransform)
        if let audioTrack = try await audioAsset.loadTracks(withMediaType: .audio).first {
            // Align the two tracks by their own timestamps, taking only the part overlapping the video
            let audioRange = try await audioTrack.load(.timeRange)
            let start = CMTimeMaximum(audioRange.start, videoRange.start)
            let end = CMTimeMinimum(audioRange.end, videoRange.end)
            if end > start {
                let compAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
                try compAudio?.insertTimeRange(CMTimeRange(start: start, end: end), of: audioTrack,
                                               at: CMTimeSubtract(start, videoRange.start))
            }
        }
        try await MediaTools.exportPassthrough(composition, to: output, failure: "Failed to merge audio and video")
    }

    /// When a single MP4's timestamps don't start at 0 (web videos recorded from the middle), shift all tracks together to start at 0,
    /// removing the leading blank and fixing the duration. Returns false without creating a file when no shift is needed
    static func rebase(_ input: URL, to output: URL) async throws -> Bool {
        let asset = AVURLAsset(url: input)
        let tracks = try await asset.loadTracks(withMediaType: .video) + asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { return false }
        var ranges: [CMTimeRange] = []
        for track in tracks { ranges.append(try await track.load(.timeRange)) }
        guard let origin = ranges.map(\.start).min(), origin.seconds > 0.5 else { return false }
        let composition = AVMutableComposition()
        for (track, range) in zip(tracks, ranges) {
            let comp = composition.addMutableTrack(withMediaType: track.mediaType, preferredTrackID: kCMPersistentTrackID_Invalid)
            try comp?.insertTimeRange(range, of: track, at: CMTimeSubtract(range.start, origin))
            if track.mediaType == .video { comp?.preferredTransform = try await track.load(.preferredTransform) }
        }
        try await exportPassthrough(composition, to: output, failure: "Failed to tidy up the video")
        return true
    }

    private static func exportPassthrough(_ composition: AVComposition, to output: URL, failure: String) async throws {
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw MergeError("Couldn't create the merge task")
        }
        try? FileManager.default.removeItem(at: output)
        export.outputURL = output
        export.outputFileType = .mp4
        export.shouldOptimizeForNetworkUse = true
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            export.exportAsynchronously { cont.resume() }
        }
        if export.status != .completed {
            throw MergeError("\(failure): \(export.error?.localizedDescription ?? "unknown error")")
        }
    }

    struct MergeError: LocalizedError {
        let message: String
        init(_ m: String) { message = m }
        var errorDescription: String? { message }
    }

    static func canSaveToPhotos(_ url: URL) -> Bool {
        switch FileNames.kind(of: url.lastPathComponent) {
        case .image: return true
        case .video: return ["mp4", "mov", "m4v"].contains(url.pathExtension.lowercased())
        default: return false
        }
    }

    /// Save to Photos (requests "add only" permission)
    static func saveToPhotos(_ url: URL) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw MergeError("No Photos permission; allow it in system Settings") }
        let isImage = FileNames.kind(of: url.lastPathComponent) == .image
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: isImage ? .photo : .video, fileURL: url, options: nil)
        }
    }
}
