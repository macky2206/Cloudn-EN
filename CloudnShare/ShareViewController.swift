// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import UIKit
import UniformTypeIdentifiers

/// Share extension: "Share → Cloudn" in Safari, WeChat, Douyin and other apps hands the link or text to the main app to resolve.
/// First opens the main app via cloudn://resolve?text=…, and only dismisses after confirming it actually came to the foreground (the source app goes to the background);
/// when the system says it opened but didn't actually switch (happens on newer systems), the content goes to the clipboard with "Open Cloudn" to retry and "Done", instead of vanishing in a flash.
/// The user's clipboard is left alone when opening succeeds.
final class ShareViewController: UIViewController {
    /// viewDidAppear may run more than once (after a popped-up alert closes, etc.): handle it only once, to avoid opening the main app repeatedly
    private var handled = false
    private var sharedURL: URL?
    /// The source app went to the background: the main app really came to the foreground
    private var hostLeft = false
    private var observers: [NSObjectProtocol] = []

    private let card = UIStackView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let openButton = UIButton(type: .system)
    private let doneButton = UIButton(type: .system)

    override func viewDidLoad() {
        super.viewDidLoad()
        buildCard()
        // Only "entered background" counts: losing active state (a system alert popping up, etc.) doesn't mean we switched to Cloudn
        observers.append(NotificationCenter.default.addObserver(forName: .NSExtensionHostDidEnterBackground, object: nil, queue: .main) { [weak self] _ in
            self?.hostLeft = true
        })
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !handled else { return }
        handled = true
        Task { await handle() }
    }

    private func handle() async {
        let text = await sharedText()
        guard !text.isEmpty else {
            show(title: "No Link Found", detail: "This share has no link or passcode that can be resolved.", canRetry: false)
            return
        }
        var comps = URLComponents()
        comps.scheme = "cloudn"
        comps.host = "resolve"
        comps.queryItems = [URLQueryItem(name: "text", value: text)]
        sharedURL = comps.url
        if await open() { return }
        // Fall back to the clipboard only if switching failed: opening Cloudn manually will also offer to paste
        UIPasteboard.general.string = text
        show(title: "Link Copied", detail: "Tap \"Open Cloudn\" to continue; if it still doesn't switch, open Cloudn manually and paste to resolve.", canRetry: true)
    }

    /// Open the main app and wait for it to really come to the foreground (up to 2 seconds); dismiss the extension when it does, returning true
    private func open() async -> Bool {
        guard let url = sharedURL else { return false }
        setOpening()
        // Try the scene's and the application object's open APIs in turn: even after the system accepts, wait for the source app to really go to the background before it counts
        for target in openTargets() {
            hostLeft = false
            guard await openHostApp(url, via: target) else { continue }
            for _ in 0..<20 where !hostLeft { try? await Task.sleep(nanoseconds: 100_000_000) }
            if hostLeft {
                extensionContext?.completeRequest(returningItems: nil)
                return true
            }
        }
        return false
    }

    // MARK: UI

    /// A few colors matching the main app's "paper and clay" (extensions can't access the main app's design tokens, so each keeps its own copy)
    private static func dynamic(_ light: UInt32, _ dark: UInt32) -> UIColor {
        UIColor { $0.userInterfaceStyle == .dark ? Self.hex(dark) : Self.hex(light) }
    }

    private static func hex(_ v: UInt32) -> UIColor {
        UIColor(red: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }

    private static let paper = dynamic(0xF7F5EF, 0x161513)
    private static let ink = dynamic(0x1F1E1B, 0xEDEAE3)
    private static let ink2 = dynamic(0x66625A, 0xA8A397)
    private static let clay = dynamic(0xB4532F, 0xE08A66)
    /// Text on clay: white in light mode, dark ink in dark mode (brightened clay)
    private static let onClay = dynamic(0xFFFFFF, 0x161513)

    private func buildCard() {
        view.backgroundColor = Self.paper
        titleLabel.font = UIFontMetrics(forTextStyle: .headline).scaledFont(for: .systemFont(ofSize: 17, weight: .semibold))
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = Self.ink
        titleLabel.textAlignment = .center
        titleLabel.numberOfLines = 0
        detailLabel.font = .preferredFont(forTextStyle: .subheadline)
        detailLabel.adjustsFontForContentSizeCategory = true
        detailLabel.textColor = Self.ink2
        detailLabel.textAlignment = .center
        detailLabel.numberOfLines = 0
        spinner.color = Self.clay

        var primary = UIButton.Configuration.filled()
        primary.title = "Open Cloudn"
        primary.baseBackgroundColor = Self.clay
        primary.baseForegroundColor = Self.onClay
        primary.cornerStyle = .capsule
        primary.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 24, bottom: 12, trailing: 24)
        openButton.configuration = primary
        openButton.addAction(UIAction { [weak self] _ in self?.retryOpen() }, for: .primaryActionTriggered)

        var plain = UIButton.Configuration.plain()
        plain.title = "Done"
        plain.baseForegroundColor = Self.ink2
        doneButton.configuration = plain
        doneButton.addAction(UIAction { [weak self] _ in
            self?.extensionContext?.completeRequest(returningItems: nil)
        }, for: .primaryActionTriggered)

        card.axis = .vertical
        card.alignment = .center
        card.spacing = 12
        for item in [spinner, titleLabel, detailLabel, openButton, doneButton] as [UIView] { card.addArrangedSubview(item) }
        card.setCustomSpacing(20, after: detailLabel)
        card.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(card)
        NSLayoutConstraint.activate([
            card.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
            card.leadingAnchor.constraint(greaterThanOrEqualTo: view.layoutMarginsGuide.leadingAnchor, constant: 8),
            card.trailingAnchor.constraint(lessThanOrEqualTo: view.layoutMarginsGuide.trailingAnchor, constant: -8),
            card.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            card.widthAnchor.constraint(lessThanOrEqualToConstant: 360),
        ])
        setOpening()
    }

    /// Opening: just a spinner and one line
    private func setOpening() {
        spinner.startAnimating()
        spinner.isHidden = false
        titleLabel.text = "Opening Cloudn…"
        detailLabel.isHidden = true
        openButton.isHidden = true
        doneButton.isHidden = true
    }

    /// Didn't switch / no content: explain and offer the next step
    private func show(title: String, detail: String, canRetry: Bool) {
        spinner.stopAnimating()
        spinner.isHidden = true
        titleLabel.text = title
        detailLabel.text = detail
        detailLabel.isHidden = false
        openButton.isHidden = !canRetry
        doneButton.isHidden = false
        UIAccessibility.post(notification: .screenChanged, argument: titleLabel)
    }

    /// The user tapped "Open Cloudn": open again inside the tap (newer systems may only allow it from a user action)
    private func retryOpen() {
        Task {
            if await open() { return }
            show(title: "Couldn't Switch Automatically", detail: "The link is on the clipboard; open Cloudn manually and paste to resolve.", canRetry: true)
        }
    }

    /// Build the shared content: web link first, then text (share text often includes the extraction code, so keep it)
    private func sharedText() async -> String {
        var parts: [String] = []
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
               let url = try? await provider.loadItem(forTypeIdentifier: UTType.url.identifier) as? URL, !url.isFileURL {
                parts.append(url.absoluteString)
            } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
                      let text = try? await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier) as? String {
                parts.append(text)
            }
        }
        // Don't append again when the text already contains the link
        var seen = Set<String>()
        return parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
            .reduce(into: [String]()) { acc, part in
                if !acc.contains(where: { $0.contains(part) }) { acc.append(part) }
            }
            .joined(separator: " ")
    }

    /// Objects that can open URLs: the scene (UIScene) and the application object (UIApplication) on the responder chain.
    /// Both open methods share a name (openURL:options:completionHandler:) but their options types differ:
    /// scenes take UISceneOpenExternalURLOptions, the application a dictionary. We used to call whatever we met with a dictionary; in extensions on newer systems
    /// the first thing on the responder chain is the scene, and passing a dictionary crashes it, so the extension vanished in a flash. So only these two kinds are accepted, each called with its own signature
    private enum OpenTarget {
        case scene(UIResponder)
        case application(UIResponder)
    }

    private func openTargets() -> [OpenTarget] {
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        let sceneClass: AnyClass? = NSClassFromString("UIScene")
        let applicationClass: AnyClass? = NSClassFromString("UIApplication")
        var scenes: [OpenTarget] = []
        var applications: [OpenTarget] = []
        var responder: UIResponder? = self
        while let current = responder {
            if current.responds(to: selector) {
                if let sceneClass, current.isKind(of: sceneClass) {
                    scenes.append(.scene(current))
                } else if let applicationClass, current.isKind(of: applicationClass) {
                    applications.append(.application(current))
                }
            }
            responder = current.next
        }
        return scenes + applications
    }

    /// The open APIs of UIApplication / UIScene are unavailable at compile time in extensions: call the method implementation directly.
    /// Wait for the system to report whether it accepted; treated as failed with no answer in 3 seconds
    @MainActor
    private func openHostApp(_ url: URL, via target: OpenTarget) async -> Bool {
        typealias Completion = @convention(block) (Bool) -> Void
        typealias OpenWithDictionary = @convention(c) (AnyObject, Selector, NSURL, NSDictionary, Completion?) -> Void
        typealias OpenWithSceneOptions = @convention(c) (AnyObject, Selector, NSURL, AnyObject?, Completion?) -> Void
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        let object: UIResponder
        switch target {
        case .scene(let scene): object = scene
        case .application(let application): object = application
        }
        guard let imp = object.method(for: selector) else { return false }
        return await withCheckedContinuation { continuation in
            // Only whichever of the callback and the timeout arrives first takes effect (both on the main thread)
            let once = ResumeOnce()
            let finish: (Bool) -> Void = { ok in
                guard !once.done else { return }
                once.done = true
                continuation.resume(returning: ok)
            }
            let completion: Completion = { ok in DispatchQueue.main.async { finish(ok) } }
            switch target {
            case .scene:
                // Scene options are passed as nil (default options)
                unsafeBitCast(imp, to: OpenWithSceneOptions.self)(object, selector, url as NSURL, nil, completion)
            case .application:
                unsafeBitCast(imp, to: OpenWithDictionary.self)(object, selector, url as NSURL, NSDictionary(), completion)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { finish(false) }
        }
    }
}

/// A continuation can only be resumed once: whichever of the system callback and the timeout arrives first wins
private final class ResumeOnce {
    var done = false
}
