// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import SwiftUI
import UIKit

/// Toasts live in a separate window layer so presented sheets can't cover them. This window ignores touches, so the UI underneath stays tappable
@MainActor
final class ToastWindowPresenter {
    static let shared = ToastWindowPresenter()
    private var window: UIWindow?

    func install(in scene: UIWindowScene, model: AppModel) {
        guard window == nil else { return }
        let host = UIHostingController(rootView: ToastHost().environment(model))
        host.view.backgroundColor = .clear
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.windowLevel = .alert + 1
        window.isUserInteractionEnabled = false
        window.isHidden = false
        self.window = window
    }
}

private struct ToastHost: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Color.clear
            .toastOverlay($model.toast, lift: model.toastLifts.values.max() ?? 0)
            .preferredColorScheme(model.settings.appearance.colorScheme)
            .tint(model.settings.accentColor)
    }
}

/// Gets the containing window's scene, used to attach the toast window
struct WindowSceneReader: UIViewRepresentable {
    let onScene: (UIWindowScene) -> Void

    func makeUIView(context: Context) -> SceneProbeView {
        let view = SceneProbeView()
        view.onScene = onScene
        return view
    }

    func updateUIView(_ uiView: SceneProbeView, context: Context) {}

    final class SceneProbeView: UIView {
        var onScene: ((UIWindowScene) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let scene = window?.windowScene { onScene?(scene) }
        }
    }
}

/// Sets the accent color as the containing window's tintColor: system alert / confirmation buttons only follow the window's tintColor, not SwiftUI's .tint
struct WindowTint: UIViewRepresentable {
    let color: UIColor

    func makeUIView(context: Context) -> TintProbeView {
        let view = TintProbeView()
        view.color = color
        return view
    }

    func updateUIView(_ uiView: TintProbeView, context: Context) {
        uiView.color = color
    }

    final class TintProbeView: UIView {
        var color: UIColor? {
            didSet { window?.tintColor = color }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            window?.tintColor = color
        }
    }
}
