// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import AVFoundation
import Foundation
import ImageIO
import Photos
import UniformTypeIdentifiers

/// Live Photos: in resolve results, the video part of a Live Photo has the same name as the image plus a `_live` suffix (e.g. `post_1.jpg` + `post_1_live.mp4`).
/// When saving to Photos the two are paired: the image gets the content identifier in Apple MakerNote (key 17), the video gets the same
/// `com.apple.quicktime.content.identifier` and a still-image-time metadata track, then they're imported as one Live Photo
enum LivePhoto {
    static let suffix = "_live"
    private static let videoExtensions = ["mov", "mp4", "m4v"]
    private static let imageExtensions = ["jpg", "jpeg", "png", "webp", "heic", "avif"]

    /// The other half paired with this file in the downloads folder: (image, video); nil if it isn't a Live Photo
    static func pair(for url: URL) -> (image: URL, video: URL)? {
        let dir = url.deletingLastPathComponent()
        let stem = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension.lowercased()
        if videoExtensions.contains(ext), stem.hasSuffix(suffix) {
            let imageStem = String(stem.dropLast(suffix.count))
            guard let image = existing(dir, imageStem, imageExtensions) else { return nil }
            return (image, url)
        }
        if imageExtensions.contains(ext), let video = existing(dir, stem + suffix, videoExtensions) {
            return (url, video)
        }
        return nil
    }

    /// This file is half of a Live Photo (judged by name; the other half may not have finished downloading)
    static func partnerNames(for fileName: String) -> [String] {
        let stem = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension.lowercased()
        if videoExtensions.contains(ext), stem.hasSuffix(suffix) {
            let imageStem = String(stem.dropLast(suffix.count))
            return imageExtensions.map { "\(imageStem).\($0)" }
        }
        if imageExtensions.contains(ext) { return videoExtensions.map { "\(stem)\(suffix).\($0)" } }
        return []
    }

    /// a and b are the two halves of the same Live Photo (judged by file name)
    static func isPartner(_ a: String, of b: String) -> Bool {
        partnerNames(for: b).contains { $0.caseInsensitiveCompare(a) == .orderedSame }
    }

    /// The name shared by a Live Photo pair (image without extension): both halves compute the same value; nil if not half of a Live Photo
    static func pairKey(for fileName: String) -> String? {
        let stem = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension.lowercased()
        if videoExtensions.contains(ext), stem.hasSuffix(suffix) { return String(stem.dropLast(suffix.count)) }
        if imageExtensions.contains(ext) { return stem }
        return nil
    }

    private static func existing(_ dir: URL, _ stem: String, _ exts: [String]) -> URL? {
        let fm = FileManager.default
        for ext in exts {
            let lower = dir.appendingPathComponent("\(stem).\(ext)")
            if fm.fileExists(atPath: lower.path) { return lower }
            let upper = ext.uppercased()
            if upper != ext {
                let upperURL = dir.appendingPathComponent("\(stem).\(upper)")
                if fm.fileExists(atPath: upperURL.path) { return upperURL }
            }
        }
        return nil
    }

    // MARK: Save to Photos

    static func save(image: URL, video: URL) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw LiveError("No Photos permission; allow it in system Settings") }
        let identifier = UUID().uuidString
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("live-\(identifier)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let still = work.appendingPathComponent("IMG.JPG")
        let motion = work.appendingPathComponent("IMG.MOV")
        try await Task.detached(priority: .userInitiated) {
            try Self.writeImage(image, to: still, identifier: identifier)
            try await Self.writeVideo(video, to: motion, identifier: identifier)
        }.value
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .photo, fileURL: still, options: nil)
            request.addResource(with: .pairedVideo, fileURL: motion, options: nil)
        }
    }

    /// Convert to JPEG and write the content identifier into MakerNote
    static func writeImage(_ source: URL, to output: URL, identifier: String) throws {
        guard let src = CGImageSourceCreateWithURL(source as CFURL, nil), CGImageSourceGetCount(src) > 0,
              let dest = CGImageDestinationCreateWithURL(output as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw LiveError("Couldn't read the Live Photo image")
        }
        var properties = (CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]) ?? [:]
        var maker = (properties[kCGImagePropertyMakerAppleDictionary] as? [String: Any]) ?? [:]
        maker["17"] = identifier
        properties[kCGImagePropertyMakerAppleDictionary] = maker
        properties[kCGImageDestinationLossyCompressionQuality] = 0.95
        CGImageDestinationAddImageFromSource(dest, src, 0, properties as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw LiveError("Failed to write the Live Photo image") }
    }

    /// Copy audio/video as-is (no re-encoding) into a MOV, writing the content identifier and still-image-time metadata
    static func writeVideo(_ source: URL, to output: URL, identifier: String) async throws {
        let asset = AVURLAsset(url: source)
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else { throw LiveError("Couldn't read the Live Photo video") }
        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: output, fileType: .mov)

        let idItem = AVMutableMetadataItem()
        idItem.keySpace = .quickTimeMetadata
        idItem.key = AVMetadataKey.quickTimeMetadataKeyContentIdentifier.rawValue as NSString
        idItem.value = identifier as NSString
        idItem.dataType = kCMMetadataBaseDataType_UTF8 as String
        writer.metadata = [idItem]

        var pairs: [(AVAssetReaderTrackOutput, AVAssetWriterInput)] = []
        let videoOut = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: nil)
        let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: nil,
                                         sourceFormatHint: try await videoTrack.load(.formatDescriptions).first)
        videoIn.transform = try await videoTrack.load(.preferredTransform)
        videoIn.expectsMediaDataInRealTime = false
        guard reader.canAdd(videoOut), writer.canAdd(videoIn) else { throw LiveError("Unsupported Live Photo video format") }
        reader.add(videoOut)
        writer.add(videoIn)
        pairs.append((videoOut, videoIn))
        if let audioTrack = try await asset.loadTracks(withMediaType: .audio).first {
            let out = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil,
                                           sourceFormatHint: try await audioTrack.load(.formatDescriptions).first)
            input.expectsMediaDataInRealTime = false
            if reader.canAdd(out), writer.canAdd(input) {
                reader.add(out)
                writer.add(input)
                pairs.append((out, input))
            }
        }

        // still-image-time: tells Photos which frame matches the still image
        let stillKey = "com.apple.quicktime.still-image-time"
        let spec: [String: Any] = [
            kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String: "mdta/\(stillKey)",
            kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String: "com.apple.metadata.datatype.int8"
        ]
        var description: CMFormatDescription?
        CMMetadataFormatDescriptionCreateWithMetadataSpecifications(allocator: kCFAllocatorDefault, metadataType: kCMMetadataFormatType_Boxed,
                                                                    metadataSpecifications: [spec] as CFArray, formatDescriptionOut: &description)
        let metadataIn = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: description)
        let adaptor = AVAssetWriterInputMetadataAdaptor(assetWriterInput: metadataIn)
        guard writer.canAdd(metadataIn) else { throw LiveError("Failed to write the Live Photo video") }
        writer.add(metadataIn)

        guard reader.startReading(), writer.startWriting() else {
            throw LiveError("Failed to process the Live Photo video: \(writer.error?.localizedDescription ?? reader.error?.localizedDescription ?? "unknown error")")
        }
        writer.startSession(atSourceTime: .zero)

        let stillItem = AVMutableMetadataItem()
        stillItem.keySpace = .quickTimeMetadata
        stillItem.key = stillKey as NSString
        stillItem.value = 0 as NSNumber
        stillItem.dataType = "com.apple.metadata.datatype.int8"
        adaptor.append(AVTimedMetadataGroup(items: [stillItem], timeRange: CMTimeRange(start: .zero, duration: CMTime(value: 1, timescale: 100))))
        metadataIn.markAsFinished()

        // Feed all tracks at once (the writer requires interleaving; writing one track at a time would stall).
        // After an append fails (writer error), isReadyForMoreMediaData never turns true again and the callback stops coming:
        // the track must be finished on the spot, or the group never completes and the whole save hangs
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let group = DispatchGroup()
            for (index, (out, input)) in pairs.enumerated() {
                group.enter()
                let queue = DispatchQueue(label: "com.mengangs.Cloudn.live.\(index)")
                let state = FeedState(out: out, input: input, writer: writer)
                input.requestMediaDataWhenReady(on: queue) {
                    guard !state.done else { return }
                    while state.input.isReadyForMoreMediaData {
                        if let buffer = state.out.copyNextSampleBuffer(), state.writer.status == .writing, state.input.append(buffer) { continue }
                        state.done = true
                        if state.writer.status == .writing { state.input.markAsFinished() }
                        group.leave()
                        return
                    }
                }
            }
            group.notify(queue: .global()) { cont.resume() }
        }
        // Calling finishWriting after the writer has failed throws an Objective-C exception (an outright crash): only finish while still writing
        if writer.status == .writing, reader.status != .failed {
            await writer.finishWriting()
        } else if writer.status == .writing {
            writer.cancelWriting()
        }
        reader.cancelReading()
        if writer.status != .completed {
            throw LiveError("Failed to write the Live Photo video: \(writer.error?.localizedDescription ?? "unknown error")")
        }
    }

    /// Feeding state and track handles for each track (accessed only on that track's own serial queue)
    private final class FeedState: @unchecked Sendable {
        let out: AVAssetReaderTrackOutput
        let input: AVAssetWriterInput
        let writer: AVAssetWriter
        var done = false

        init(out: AVAssetReaderTrackOutput, input: AVAssetWriterInput, writer: AVAssetWriter) {
            self.out = out
            self.input = input
            self.writer = writer
        }
    }

    struct LiveError: LocalizedError {
        let message: String
        init(_ m: String) { message = m }
        var errorDescription: String? { message }
    }
}

extension MediaTools {
    /// Save to Photos: either half of a Live Photo is saved as a Live Photo (image + video paired), otherwise as-is. Returns the message shown to the user
    @discardableResult
    static func saveToPhotosSmart(_ url: URL) async throws -> String {
        if let pair = LivePhoto.pair(for: url) {
            try await LivePhoto.save(image: pair.image, video: pair.video)
            return "Saved as Live Photo"
        }
        try await saveToPhotos(url)
        return "Saved to Photos"
    }
}
