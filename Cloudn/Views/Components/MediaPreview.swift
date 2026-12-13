// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import AVKit
import QuickLook
import SwiftUI

struct MediaPreviewItem: Identifiable {
    enum Kind { case video, audio, image }
    let id = UUID()
    let url: String
    let headers: [String: String]
    let title: String
    let kind: Kind
    /// Gallery: the same group of images, swiped left/right while previewing (empty means just this one)
    var gallery: [GalleryImage] = []

    struct GalleryImage: Identifiable, Equatable {
        let url: String
        let headers: [String: String]
        let title: String
        var id: String { url }
    }
}

/// Online preview: video/audio via AVPlayer (each request carries the headers the direct link requires), images zoomable
struct MediaPreviewView: View {
    let item: MediaPreviewItem
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var failure: String?
    /// Swipe down to close: how far the finger has dragged down
    @State private var dragY: CGFloat = 0
    /// Current gallery page
    @State private var page = ""
    @State private var chromeVisible = true
    @State private var statusTask: Task<Void, Never>?

    private var pages: [MediaPreviewItem.GalleryImage] {
        item.gallery.isEmpty ? [.init(url: item.url, headers: item.headers, title: item.title)] : item.gallery
    }

    private var pageIndex: Int { pages.firstIndex { $0.id == page } ?? 0 }

    private var title: String {
        guard item.kind == .image, pages.count > 1 else { return item.title }
        return "\(pageIndex + 1) / \(pages.count)"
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

    var body: some View {
        // The action bar floats over the picture (doesn't squeeze it): tap to toggle, auto-hides after 3 seconds of video playback
        ZStack(alignment: .top) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .dismissDragEffect(dragY)
            topBar
        }
        .background(Color.black.opacity(DismissDrag.backdrop(dragY)).ignoresSafeArea())
        .statusBarHidden(!chromeVisible)
        .task(id: chromeVisible) {
            guard chromeVisible, item.kind == .video else { return }
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, (player?.rate ?? 0) > 0 else { return }
            chromeVisible = false
        }
        .preferredColorScheme(.dark)
        .presentationBackground(.clear)
        // onAppear may fire more than once (returning from Picture in Picture, etc.): don't rebuild an existing player, or it would play from the start
        .onAppear {
            if page.isEmpty { page = item.url }
            if player == nil && failure == nil { startPlayer() }
        }
        .sensoryFeedback(.selection, trigger: page)
        .onDisappear {
            statusTask?.cancel()
            statusTask = nil
            player?.pause()
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Button { dismiss() } label: { IconView(.close, size: 15) }
                .buttonStyle(PreviewBarButtonStyle(dark: true))
                .accessibilityLabel("Close")
            Text(title)
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.middle)
                .contentTransition(.numericText())
                .frame(maxWidth: .infinity)
            if item.kind == .video {
                RotateButton()
            } else {
                // Same width as the left button, keeping the title centered
                Color.clear.frame(width: 38, height: 38)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 10)
        .background {
            LinearGradient(colors: [.black.opacity(0.6), .black.opacity(0)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: .top)
                .allowsHitTesting(false)
        }
        .opacity(dragY > 0 || !chromeVisible ? 0 : 1)
        .allowsHitTesting(chromeVisible && dragY == 0)
        .animation(.easeInOut(duration: 0.2), value: chromeVisible)
    }

    private var content: some View {
        ZStack {
            switch item.kind {
            case .video, .audio:
                if let failure {
                    // Expired direct link, 403, etc.: explain it and offer retry instead of a black screen
                    VStack(spacing: 12) {
                        IconView(.warning, size: 26)
                        Text("Can't Play").font(.cardTitle)
                        Text(failure).font(.footnote).opacity(0.7).multilineTextAlignment(.center)
                        Button("Retry") { startPlayer() }
                            .buttonStyle(PillButtonStyle(kind: .secondary, height: 38))
                            .padding(.top, 4)
                    }
                    .foregroundStyle(.white)
                    .padding(32)
                } else if let player {
                    // The system playback controls make room for the top bar; the video fills the screen
                    PlayerController(player: player, drag: dismissDrag, topInset: chromeVisible ? 56 : 0,
                                     onTap: { chromeVisible.toggle() })
                        .ignoresSafeArea()
                }
            case .image:
                if pages.count > 1 {
                    // Gallery: swipe left/right to page, each page zooms independently; when zoomed, pan within the image first, then page at the edge
                    TabView(selection: $page) {
                        ForEach(pages) { image in
                            ZoomableImageFile(source: .remote(image.url, headers: image.headers),
                                              onTap: { chromeVisible.toggle() }, drag: dismissDrag)
                                .tag(image.id)
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: .never))
                    .ignoresSafeArea()
                } else {
                    ZoomableImageFile(source: .remote(item.url, headers: item.headers),
                                      onTap: { chromeVisible.toggle() }, drag: dismissDrag)
                        .ignoresSafeArea()
                }
            }
        }
    }

    private func startPlayer() {
        guard item.kind != .image, let url = URL(string: item.url) else { return }
        failure = nil
        let p = PlayerController.makePlayer(url, headers: item.headers)
        guard let playerItem = p.currentItem else { return }
        player = p
        statusTask?.cancel()
        // Watch the playback status for a while: on failure, switch to an explanation + retry
        statusTask = Task { @MainActor in
            for _ in 0..<60 {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, player === p else { return }
                switch playerItem.status {
                case .readyToPlay: return
                case .failed:
                    failure = playerItem.error?.localizedDescription ?? "The link may have expired; go back and fetch it again"
                    return
                default: continue
                }
            }
        }
    }
}
