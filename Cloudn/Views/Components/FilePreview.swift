// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import AVKit
import CloudnKit
import CryptoKit
import ImageIO
import QuickLook
import SwiftUI
import UIKit

/// Full-screen preview of downloaded files: picks the best viewer by type, with a common dark action bar on top (close / share / more); tap the content to hide or show it
struct FilePreviewView: View {
    let url: URL
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var chromeVisible = true
    @State private var player: AVPlayer?
    /// Swipe down to close: how far the finger has dragged down
    @State private var dragY: CGFloat = 0
    /// The MP4 converted from MKV (played instead once converted)
    @State private var converted: URL?
    /// Conversion progress 0...1; nil means not converting
    @State private var converting: Double?
    @State private var convertError: String?
    @State private var convertNotes: [String] = []
    @State private var convertSubtitles: [ConvertedSubtitle] = []
    /// Whether the file header allows conversion: nil not checked yet, "" convertible, otherwise the reason it can't be converted
    @State private var remuxIssue: String?
    /// The conversion in progress; cancelled when the preview closes
    @State private var remuxTask: Task<Void, Never>?
    /// File size: read once on open (nil means not read yet), so the disk isn't hit on every UI refresh
    @State private var fileSize: Int64?
    /// When image decoding fails (corrupt file or unsupported format), show a "Can't preview" card instead
    @State private var imageFailed = false
    /// Saving the converted MP4 into downloads (prevents double taps from saving several copies)
    @State private var savingConverted = false

    enum Mode { case player, image, text, document, unsupported }

    /// Formats AVFoundation can play directly; mkv / avi / flv etc. go to other apps
    static let playable: Set<String> = ["mp4", "mov", "m4v", "3gp", "mp3", "m4a", "aac", "wav", "aiff", "caf", "flac", "m3u8", "ts"]

    /// Containers that can be losslessly converted to MP4 for playback
    static let remuxable: Set<String> = ["mkv", "webm", "mka"]

    private var mode: Mode {
        if converted != nil { return .player }
        let ext = url.pathExtension.lowercased()
        switch FileNames.kind(of: url.lastPathComponent) {
        case .video, .audio: return Self.playable.contains(ext) ? .player : .unsupported
        case .image: return imageFailed ? .unsupported : .image
        case .text: return .text
        default: return QLPreviewController.canPreview(url as NSURL) ? .document : .unsupported
        }
    }

    /// Document / text pages are light with a permanent action bar; media is full-screen on black, tap to hide
    private var immersive: Bool { mode == .player || mode == .image }

    var body: some View {
        ZStack(alignment: .top) {
            // The background fades while pulling down, revealing the page beneath
            (immersive ? Color.black.opacity(DismissDrag.backdrop(dragY)) : Color.paper).ignoresSafeArea()
            if immersive {
                // Images / videos fill the screen with the action bar floating on top: tap to toggle, auto-hides after a few seconds during playback (no longer pushing the content down)
                content.dismissDragEffect(dragY)
                if chromeVisible && dragY == 0 { topBar.transition(.opacity) }
            } else {
                // The player has its own PiP / volume buttons at the top, so the action bar sits outside the video instead of overlapping
                VStack(spacing: 0) {
                    topBar.opacity(dragY > 0 ? 0 : 1)
                    content.frame(maxHeight: .infinity).dismissDragEffect(dragY)
                }
            }
        }
        .statusBarHidden(immersive && !chromeVisible)
        .task(id: chromeVisible) { await autoHideChrome() }
        .animation(.easeInOut(duration: 0.2), value: chromeVisible)
        .preferredColorScheme(immersive ? .dark : nil)
        .presentationBackground(.clear)
        .task {
            guard fileSize == nil else { return }
            let source = url
            fileSize = await Task.detached { FileChunks.size(of: source) }.value
        }
        .onDisappear {
            // Closing the preview stops waiting for the conversion (finished parts stay in the cache and are reused next time)
            remuxTask?.cancel()
            remuxTask = nil
        }
    }

    private var isVideo: Bool { mode == .player && FileNames.kind(of: url.lastPathComponent) != .audio }

    /// During video playback the action bar auto-hides after 3 seconds (matching the system playback controls)
    private func autoHideChrome() async {
        guard chromeVisible, isVideo else { return }
        try? await Task.sleep(for: .seconds(3))
        guard !Task.isCancelled, (player?.rate ?? 0) > 0 else { return }
        chromeVisible = false
    }

    private var dismissDrag: DismissDrag {
        DismissDrag(onChange: { dragY = $0 }, onEnd: { distance, velocity in
            if DismissDrag.shouldDismiss(distance, velocity) {
                dismiss()
            } else {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { dragY = 0 }
            }
        })
    }

    @ViewBuilder
    private var content: some View {
        switch mode {
        case .player:
            if let player {
                // The system playback controls make room for the top bar's height; the video itself fills the screen
                PlayerController(player: player, drag: dismissDrag, topInset: chromeVisible ? 56 : 0,
                                 onTap: { chromeVisible.toggle() })
                    .ignoresSafeArea()
            } else {
                Color.black.onAppear { player = PlayerController.makePlayer(converted ?? url) }
            }
        case .image:
            ZoomableImageFile(url: url, onTap: { chromeVisible.toggle() }, onFailure: { imageFailed = true }, drag: dismissDrag)
                .ignoresSafeArea()
        case .text:
            LocalTextView(url: url)
        case .document:
            QuickLookContent(url: url)
        case .unsupported:
            unsupportedCard
        }
    }

    // MARK: Top action bar

    private var meta: String {
        let size = fileSize ?? 0
        let ext = url.pathExtension.uppercased()
        return [ext.isEmpty ? nil : ext, size > 0 ? ByteFormat.string(size) : nil].compactMap { $0 }.joined(separator: " · ")
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Button { dismiss() } label: { IconView(.close, size: 15) }
                .buttonStyle(PreviewBarButtonStyle(dark: immersive))
                .accessibilityLabel("Close")
            VStack(spacing: 2) {
                Text(url.lastPathComponent)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !meta.isEmpty {
                    Text(meta).font(.caption2.monospacedDigit()).opacity(0.65)
                }
            }
            .foregroundStyle(immersive ? Color.white : Color.ink)
            .frame(maxWidth: .infinity)
            if mode == .player, FileNames.kind(of: url.lastPathComponent) == .video {
                RotateButton()
            }
            // Save to Photos is on the top bar (formerly in "…"), so you can save right after previewing
            if MediaTools.canSaveToPhotos(url) {
                Button { saveToPhotos() } label: { IconView(.download, size: 16) }
                    .buttonStyle(PreviewBarButtonStyle(dark: immersive))
                    .accessibilityLabel("Save to Photos")
            }
            ShareLink(item: url) { IconView(.share, size: 16) }
                .buttonStyle(PreviewBarButtonStyle(dark: immersive))
                .accessibilityLabel("Share")
            Menu {
                if converted != nil {
                    Button { saveConverted() } label: { Label("Add Converted MP4 to Downloads", glyph: .download) }
                        .disabled(savingConverted)
                }
                Button { DownloadsView.revealInFiles(url.deletingLastPathComponent()) } label: { Label("Show in Files", glyph: .folder) }
                Button { Clipboard.copy(url.lastPathComponent); app.show("File name copied") } label: { Label("Copy File Name", glyph: .paste) }
            } label: { IconView(.more, size: 16) }
                .buttonStyle(PreviewBarButtonStyle(dark: immersive))
                .accessibilityLabel("More")
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 10)
        .background {
            if immersive {
                LinearGradient(colors: [.black.opacity(0.65), .black.opacity(0)], startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea(edges: .top)
            } else {
                (immersive ? Color.black : Color.paper).ignoresSafeArea(edges: .top)
            }
        }
    }

    private func saveToPhotos() {
        Task {
            do { app.show(try await MediaTools.saveToPhotosSmart(url)) } catch { app.show(error.localizedDescription, error: true) }
        }
    }

    // MARK: Can't preview directly

    private var canRemux: Bool {
        Self.remuxable.contains(url.pathExtension.lowercased()) && (fileSize ?? 0) >= 1024 && remuxIssue == ""
    }

    private var unsupportedCard: some View {
        let kind = FileNames.kind(of: url.lastPathComponent)
        let size = fileSize ?? 0
        let tooSmall = (kind == .video || kind == .audio) && fileSize != nil && size < 1024
        let hint: String = switch kind {
        case _ where tooSmall: "The file is only \(ByteFormat.string(size)) and may be incomplete; download it again"
        case .image where imageFailed: "The image can't be decoded; it may be corrupt or in an unsupported format"
        case _ where !(remuxIssue ?? "").isEmpty: remuxIssue ?? ""
        case _ where canRemux: "Converting \(url.pathExtension.uppercased()) to an MP4 container for playback, without re-encoding or quality loss; usually takes a few seconds"
        case .video, .audio: "The system player doesn't support this format; open it with an app like VLC or Infuse"
        case .archive: "Tap the archive in the Files app to extract it"
        case .apk: "Use \"Share\" to send the package to a matching installer"
        default: "Open it with another app, or view it in the Files app"
        }
        return VStack(spacing: 18) {
            Spacer()
            FileIcon(name: url.lastPathComponent).scaleEffect(1.6).frame(width: 80, height: 80)
            VStack(spacing: 6) {
                Text(url.lastPathComponent)
                    .font(.headline)
                    .foregroundStyle(Color.ink)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                if !meta.isEmpty { Text(meta).font(.footnote.monospacedDigit()).foregroundStyle(Color.ink3) }
            }
            Text(hint).font(.footnote).foregroundStyle(Color.ink2).multilineTextAlignment(.center)
            if let convertError {
                Text(convertError).font(.footnote).foregroundStyle(Color.clayInk).multilineTextAlignment(.center)
            }
            VStack(spacing: 10) {
                if canRemux && convertError == nil {
                    if let converting {
                        VStack(spacing: 8) {
                            ProgressLine(value: converting)
                            Text("Preparing playback \(Int(converting * 100))%").font(.footnote.monospacedDigit()).foregroundStyle(Color.ink3)
                        }
                        .padding(.vertical, 6)
                    } else {
                        Button { startRemux() } label: {
                            Label("Convert to MP4 and Play", glyph: .play).frame(maxWidth: .infinity)
                        }
                        .buttonStyle(PillButtonStyle(kind: .primary))
                    }
                }
                ShareLink(item: url) {
                    Label("Open in Another App", glyph: .share).frame(maxWidth: .infinity)
                }
                .buttonStyle(PillButtonStyle(kind: canRemux && convertError == nil ? .secondary : .primary))
                Button { DownloadsView.revealInFiles(url.deletingLastPathComponent()) } label: {
                    Label("Show in Files", glyph: .folder).frame(maxWidth: .infinity)
                }
                .buttonStyle(PillButtonStyle(kind: .secondary))
            }
            .padding(.top, 8)
            Spacer()
            Spacer()
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: fileSize) {
            guard remuxIssue == nil, Self.remuxable.contains(url.pathExtension.lowercased()), let size = fileSize, size >= 1024 else { return }
            let source = url
            // Already converted and the source is unchanged: the cached MP4 plays directly, no need to read the file header again
            remuxIssue = await Task.detached { ConvertedCache.lookup(source) != nil ? "" : (MKVRemuxer.check(source) ?? "") }.value
            // Convert right away if possible: it just rewraps the audio/video in another container (no re-encoding, a few seconds) and plays automatically when done
            if remuxIssue == "" && !Task.isCancelled { startRemux() }
        }
    }

    // MARK: MKV to MP4

    /// The converted MP4 goes in the cache folder (reused directly if the same file was converted and is unchanged, see ConvertedCache); played instead once converted
    private func startRemux() {
        guard converting == nil else { return }
        convertError = nil
        converting = 0
        let source = url
        let progress: @Sendable (Double) -> Void = { value in
            Task { @MainActor in if converting != nil { converting = value } }
        }
        remuxTask = Task {
            do {
                let (output, meta) = try await Task.detached(priority: .userInitiated) {
                    try ConvertedCache.convert(source, progress: progress)
                }.value
                // Preview closed: the result stays in the cache, no player switch, no toast
                guard !Task.isCancelled else { return }
                converting = nil
                convertNotes = meta.skipped
                convertSubtitles = meta.subtitles
                player = nil
                converted = output
                var message = "Converted to MP4"
                if !meta.skipped.isEmpty { message += "; " + meta.skipped.joined(separator: "; ") }
                app.show(message)
            } catch {
                guard !Task.isCancelled else { return }
                converting = nil
                convertError = error.localizedDescription
            }
        }
    }

    /// Save the converted MP4 (and text subtitles) into the download list, visible in the Files app and savable to Photos
    private func saveConverted() {
        guard let converted, !savingConverted else { return }
        savingConverted = true
        let base = url.deletingPathExtension().lastPathComponent
        let subtitles = convertSubtitles
        Task {
            defer { savingConverted = false }
            do {
                let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
                try FileManager.default.copyItem(at: converted, to: copy)
                try await app.downloads.importLocalFile(copy, name: base + ".mp4", source: "Format conversion")
                for (i, sub) in subtitles.enumerated() {
                    let tag = [sub.language, sub.name].filter { !$0.isEmpty }.first ?? "\(i + 1)"
                    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".srt")
                    try Data(sub.srt.utf8).write(to: file)
                    try await app.downloads.importLocalFile(file, name: "\(base).\(tag).srt", source: "Format conversion")
                }
                app.show(subtitles.isEmpty ? "MP4 added to downloads" : "MP4 and \(subtitles.count) subtitles added to downloads")
            } catch {
                app.show(error.localizedDescription, error: true)
            }
        }
    }
}

/// Round button on the preview's top bar (translucent black on dark content)
struct PreviewBarButtonStyle: ButtonStyle {
    var dark: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(dark ? Color.white : Color.ink)
            .frame(width: 38, height: 38)
            .background(dark ? AnyShapeStyle(Color.white.opacity(0.14)) : AnyShapeStyle(Color.fillMuted), in: Circle())
            .contentShape(Circle().inset(by: -4))
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}

// MARK: - Player

/// System player (AVPlayerViewController): built-in progress, PiP, AirPlay, playback speed
struct PlayerController: UIViewControllerRepresentable {
    let player: AVPlayer
    var drag: DismissDrag?
    /// Height of the floating top action bar: the system controls move down, the video stays put
    var topInset: CGFloat = 0
    /// Tap on the video (toggles the action bar in sync with the system controls)
    var onTap: (() -> Void)?

    /// A local file or a direct link with request headers
    static func makePlayer(_ url: URL, headers: [String: String] = [:]) -> AVPlayer {
        var options: [String: Any] = [:]
        if !headers.isEmpty { options["AVURLAssetHTTPHeaderFieldsKey"] = headers }
        if let ua = headers["User-Agent"] { options[AVURLAssetHTTPUserAgentKey] = ua }
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        return AVPlayer(playerItem: AVPlayerItem(asset: AVURLAsset(url: url, options: options)))
    }

    func makeCoordinator() -> DismissPanCoordinator { DismissPanCoordinator(drag: drag) }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.allowsPictureInPicturePlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.view.backgroundColor = .clear
        if drag != nil { context.coordinator.attach(to: controller.view) }
        context.coordinator.tapAction = onTap
        context.coordinator.attachTap(to: controller.view)
        controller.additionalSafeAreaInsets.top = topInset
        player.play()
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        context.coordinator.drag = drag
        context.coordinator.tapAction = onTap
        if controller.additionalSafeAreaInsets.top != topInset {
            UIView.animate(withDuration: 0.2) {
                controller.additionalSafeAreaInsets.top = topInset
                controller.view.layoutIfNeeded()
            }
        }
        if controller.player !== player { controller.player = player; player.play() }
    }

    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: DismissPanCoordinator) {
        controller.player?.pause()
        controller.player = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

// MARK: - Images

/// Source of a zoomable image: a local file, or a network image with request headers
enum ZoomSource: Equatable {
    case file(URL)
    case remote(String, headers: [String: String])
}

/// Image: pinch to zoom, drag, double-tap to zoom in / reset, single tap toggles the action bar (shared by local files and network images; one per page when paging a gallery)
struct ZoomableImageFile: UIViewRepresentable {
    let source: ZoomSource
    var onTap: () -> Void = {}
    /// Decoding failed (corrupt file / unsupported format)
    var onFailure: () -> Void = {}
    var drag: DismissDrag?

    init(source: ZoomSource, onTap: @escaping () -> Void = {}, onFailure: @escaping () -> Void = {}, drag: DismissDrag? = nil) {
        self.source = source
        self.onTap = onTap
        self.onFailure = onFailure
        self.drag = drag
    }

    init(url: URL, onTap: @escaping () -> Void = {}, onFailure: @escaping () -> Void = {}, drag: DismissDrag? = nil) {
        self.init(source: .file(url), onTap: onTap, onFailure: onFailure, drag: drag)
    }

    func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator(onTap: onTap, drag: drag)
        coordinator.onFailure = onFailure
        return coordinator
    }

    /// Downscaled decoding as needed: the long side is at most about 3× the screen's pixels, so huge images of tens of megapixels aren't decoded whole and don't fill memory
    nonisolated static func downsampled(_ url: URL, maxPixel: CGFloat) -> UIImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else { return nil }
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        return UIImage(cgImage: image)
    }

    func makeUIView(context: Context) -> UIScrollView {
        let scroll = UIScrollView()
        scroll.delegate = context.coordinator
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 6
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.backgroundColor = .clear
        let imageView = UIImageView()
        imageView.contentMode = .scaleAspectFit
        imageView.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            imageView.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
            imageView.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor)
        ])
        context.coordinator.imageView = imageView
        let double = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTap(_:)))
        double.numberOfTapsRequired = 2
        let single = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.singleTap))
        single.require(toFail: double)
        scroll.addGestureRecognizer(double)
        scroll.addGestureRecognizer(single)
        // When not zoomed, drag down to close; when zoomed, the scroll view pans
        context.coordinator.scroll = scroll
        if drag != nil { context.coordinator.attach(to: scroll) }
        // Decode in the background and show when done; the main thread never decodes a whole image
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.color = .white
        spinner.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: scroll.frameLayoutGuide.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: scroll.frameLayoutGuide.centerYAnchor)
        ])
        spinner.startAnimating()
        let screen = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen.bounds }.first
        let maxPixel = max(screen?.width ?? 1024, screen?.height ?? 1366) * 3
        let source = source
        let coordinator = context.coordinator
        context.coordinator.loading = Task { @MainActor [weak imageView, weak spinner] in
            let image: UIImage?
            switch source {
            case .file(let url):
                image = await Task.detached(priority: .userInitiated) { Self.downsampled(url, maxPixel: maxPixel) }.value
            case .remote(let url, let headers):
                image = await ImageLoader.shared.load(url, headers: headers)
            }
            guard !Task.isCancelled else { return }
            spinner?.removeFromSuperview()
            if let image {
                imageView?.image = image
            } else {
                coordinator.onFailure()
            }
        }
        return scroll
    }

    func updateUIView(_ scroll: UIScrollView, context: Context) {
        context.coordinator.onTap = onTap
        context.coordinator.onFailure = onFailure
        context.coordinator.drag = drag
    }

    static func dismantleUIView(_ scroll: UIScrollView, coordinator: Coordinator) {
        coordinator.loading?.cancel()
    }

    final class Coordinator: DismissPanCoordinator, UIScrollViewDelegate {
        var onTap: () -> Void
        var onFailure: () -> Void = {}
        weak var imageView: UIImageView?
        weak var scroll: UIScrollView?
        var loading: Task<Void, Never>?
        init(onTap: @escaping () -> Void, drag: DismissDrag?) {
            self.onTap = onTap
            super.init(drag: drag)
        }

        override func canBegin() -> Bool {
            guard let scroll else { return true }
            return scroll.zoomScale <= scroll.minimumZoomScale + 0.01
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

        @objc func singleTap() { onTap() }

        @objc func doubleTap(_ g: UITapGestureRecognizer) {
            guard let scroll = g.view as? UIScrollView else { return }
            if scroll.zoomScale > 1 {
                scroll.setZoomScale(1, animated: true)
            } else {
                let p = g.location(in: imageView)
                let size = CGSize(width: scroll.bounds.width / 2.5, height: scroll.bounds.height / 2.5)
                scroll.zoom(to: CGRect(x: p.x - size.width / 2, y: p.y - size.height / 2, width: size.width, height: size.height), animated: true)
            }
        }
    }
}

// MARK: - Text

/// Local text: reads only the first 2MB, encoding auto-detected (UTF-8 / GB18030). Reading and detection happen in the background; shown in a UITextView (no lag on large text)
struct LocalTextView: View {
    let url: URL
    @State private var text: String?
    @State private var truncated = false

    var body: some View {
        Group {
            if let text {
                VStack(alignment: .leading, spacing: 0) {
                    if truncated {
                        Label("Large file; only the first 2MB is shown", glyph: .warning)
                            .font(.footnote)
                            .foregroundStyle(Color.ink3)
                            .padding(.horizontal, 16)
                            .padding(.top, 12)
                    }
                    ReadOnlyTextView(text: text)
                }
            } else {
                Spinner(size: 26).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            let limit = TextPreviewView.limit
            let source = url
            let (decoded, isTruncated) = await Task.detached(priority: .userInitiated) { () -> (String, Bool) in
                let data = (try? FileChunks.read(source, offset: 0, length: limit)) ?? Data()
                return (TextPreviewView.decode(data), FileChunks.size(of: source) > Int64(limit))
            }.value
            truncated = isTruncated
            text = decoded
        }
    }
}

// MARK: - Documents (QuickLook, without its own navigation bar)

struct QuickLookContent: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
    }
}

// MARK: - Landscape

/// Video landscape: works even with portrait lock on; returns to portrait when the preview closes
@MainActor
enum ScreenRotation {
    private static var scene: UIWindowScene? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive }
    }

    static var isLandscape: Bool { scene?.effectiveGeometry.interfaceOrientation.isLandscape ?? false }

    static func set(landscape: Bool) {
        scene?.requestGeometryUpdate(.iOS(interfaceOrientations: landscape ? .landscapeRight : .portrait)) { _ in }
    }
}

/// The preview top bar's landscape / portrait toggle; when leaving the preview, rotate back if it was what switched to landscape
struct RotateButton: View {
    var dark = true
    @State private var landscape = false

    var body: some View {
        Button {
            landscape.toggle()
            ScreenRotation.set(landscape: landscape)
        } label: {
            Image(systemName: landscape ? "rectangle.portrait.rotate" : "rectangle.landscape.rotate")
                .font(.system(size: 15, weight: .medium))
        }
        .buttonStyle(PreviewBarButtonStyle(dark: dark))
        .accessibilityLabel(landscape ? "Portrait" : "Landscape")
        .onAppear { landscape = ScreenRotation.isLandscape }
        .onDisappear { if landscape { ScreenRotation.set(landscape: false) } }
    }
}

// MARK: - Swipe down to close

/// Swipe-down-to-close callbacks: drag distance; distance and velocity on release
struct DismissDrag {
    var onChange: (CGFloat) -> Void
    var onEnd: (CGFloat, CGFloat) -> Void

    static func shouldDismiss(_ distance: CGFloat, _ velocity: CGFloat) -> Bool { distance > 120 || velocity > 900 }
    static func backdrop(_ distance: CGFloat) -> Double { Double(max(0.15, 1 - distance / 420)) }
}

extension View {
    /// Follows the finger down while shrinking slightly
    func dismissDragEffect(_ distance: CGFloat) -> some View {
        offset(y: distance).scaleEffect(1 - min(distance, 400) / 1600)
    }
}

/// UIKit-level swipe-down gesture: only begins on a clear downward drag, not stealing horizontal drags (scrubbers, paging)
class DismissPanCoordinator: NSObject, UIGestureRecognizerDelegate {
    var drag: DismissDrag?

    /// Tap callback for the player view (the image page's Coordinator has its own onTap)
    var tapAction: (() -> Void)?

    init(drag: DismissDrag?) { self.drag = drag }

    func attach(to view: UIView) {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handle(_:)))
        pan.delegate = self
        view.addGestureRecognizer(pan)
    }

    /// Tap: recognized together with the system player's own tap gesture, not stealing its control show/hide
    func attachTap(to view: UIView) {
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        view.addGestureRecognizer(tap)
    }

    @objc func tapped() { tapAction?() }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        g is UITapGestureRecognizer
    }

    /// Subclasses can add conditions (like not responding while an image is zoomed)
    func canBegin() -> Bool { true }

    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        if g is UITapGestureRecognizer { return true }
        guard let pan = g as? UIPanGestureRecognizer, drag != nil, canBegin() else { return false }
        let v = pan.velocity(in: pan.view)
        return v.y > 0 && v.y > abs(v.x) * 1.5
    }

    /// Measure displacement in window coordinates: the dragged view itself moves and shrinks with the finger, so its own coordinates would jitter
    @objc func handle(_ pan: UIPanGestureRecognizer) {
        let y = max(0, pan.translation(in: nil).y)
        switch pan.state {
        case .changed: drag?.onChange(y)
        case .ended: drag?.onEnd(y, pan.velocity(in: nil).y)
        case .cancelled, .failed: drag?.onEnd(0, 0)
        default: break
        }
    }
}

// MARK: - MKV conversion cache

/// Converted subtitles (cached along with the converted result, so reuse can also "Save to Downloads")
struct ConvertedSubtitle: Codable, Sendable {
    var language: String
    var name: String
    var srt: String
}

/// MP4s converted from MKV live in Caches/Converted, named by a hash of source path + size + modification time, so different files don't overwrite each other;
/// the same unchanged file is reused directly. The .json beside it records skipped tracks and subtitles. Old files are cleaned at launch (see trim)
enum ConvertedCache {
    static let maxAge: TimeInterval = 7 * 24 * 3600
    static let maxBytes: Int64 = 2 * 1024 * 1024 * 1024

    struct Meta: Codable, Sendable {
        var skipped: [String]
        var subtitles: [ConvertedSubtitle]
    }

    static var directory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Converted", isDirectory: true)
    }

    /// Cache key: source path (minus the container path that changes with app updates) + size + modification time
    static func key(for source: URL) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: source.path) else { return nil }
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let path = source.standardizedFileURL.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")
        let digest = SHA256.hash(data: Data("\(path)|\(size)|\(modified)".utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Existing conversion result (also touches the modification time, since cleanup keeps the most recently used)
    static func lookup(_ source: URL) -> (URL, Meta)? {
        guard let key = key(for: source) else { return nil }
        return cached(key)
    }

    private static func cached(_ key: String) -> (URL, Meta)? {
        let fm = FileManager.default
        let video = directory.appendingPathComponent(key + ".mp4")
        guard let size = (try? fm.attributesOfItem(atPath: video.path)[.size] as? NSNumber)?.int64Value, size > 0 else { return nil }
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: video.path)
        let meta = (try? Data(contentsOf: metaURL(key))).flatMap { try? JSONDecoder().decode(Meta.self, from: $0) }
        return (video, meta ?? Meta(skipped: [], subtitles: []))
    }

    private static func metaURL(_ key: String) -> URL { directory.appendingPathComponent(key + ".json") }

    /// Return the cache if present; otherwise convert to a temp name and rename to the final name on success (an interrupted conversion won't leave a broken file posing as cache)
    static func convert(_ source: URL, progress: @escaping @Sendable (Double) -> Void) throws -> (URL, Meta) {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let key = key(for: source) else { throw CloudnError("Can't read the file") }
        if let hit = cached(key) { return hit }
        let partial = directory.appendingPathComponent("\(key)-\(UUID().uuidString).partial")
        let result: MKVRemuxer.Result
        do {
            result = try MKVRemuxer.remux(source, to: partial, progress: progress)
        } catch {
            try? fm.removeItem(at: partial)
            throw error
        }
        let video = directory.appendingPathComponent(key + ".mp4")
        if fm.fileExists(atPath: video.path) {
            // The same file was converted twice at once (like closing and reopening right away): use the one that finished first
            try? fm.removeItem(at: partial)
        } else {
            try fm.moveItem(at: partial, to: video)
        }
        let meta = Meta(skipped: result.skipped,
                        subtitles: result.subtitles.map { ConvertedSubtitle(language: $0.language, name: $0.name, srt: $0.srt) })
        if let data = try? JSONEncoder().encode(meta) { try? data.write(to: metaURL(key), options: .atomic) }
        return (video, meta)
    }

    /// Cleanup at launch: unused for more than 7 days, over 2GB in total (deleting least recently used first), and leftovers from interruptions
    static func trim(now: Date = Date()) {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys) else { return }
        var videos: [(url: URL, date: Date, size: Int64)] = []
        for file in files {
            let values = try? file.resourceValues(forKeys: Set(keys))
            let date = values?.contentModificationDate ?? .distantPast
            let age = now.timeIntervalSince(date)
            switch file.pathExtension {
            case "partial":
                // A partial file being written keeps updating its modification time; one untouched for an hour was left by an earlier interruption
                if age > 3600 { try? fm.removeItem(at: file) }
            case "mp4":
                if age > maxAge {
                    try? fm.removeItem(at: file)
                } else {
                    videos.append((file, date, Int64(values?.fileSize ?? 0)))
                }
            default:
                break
            }
        }
        var total: Int64 = 0
        for (index, video) in videos.sorted(by: { $0.date > $1.date }).enumerated() {
            total += video.size
            // Always keep the most recently used
            if total > maxBytes && index > 0 { try? fm.removeItem(at: video.url) }
        }
        // When a video is deleted, delete its sidecar file too
        for file in files where file.pathExtension == "json" {
            let video = file.deletingPathExtension().appendingPathExtension("mp4")
            if !fm.fileExists(atPath: video.path) { try? fm.removeItem(at: file) }
        }
    }
}
