// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import UIKit

/// Home Screen long-press quick actions: Paste and Resolve, Downloads, and a few recently bookmarked links
@MainActor
enum QuickActions {
    private static let prefix = "com.mengangs.Cloudn.quick."
    private static let paste = prefix + "paste"
    private static let downloads = prefix + "downloads"
    private static let bookmark = prefix + "bookmark"

    /// The system shows at most 4: "Paste and Resolve" is fixed, the rest prefer bookmarks, with "Downloads" filling in when there aren't enough
    static func items(bookmarks: [Bookmark]) -> [UIApplicationShortcutItem] {
        var items = [UIApplicationShortcutItem(type: paste, localizedTitle: "Paste and Resolve", localizedSubtitle: nil,
                                               icon: UIApplicationShortcutIcon(systemImageName: "doc.on.clipboard"))]
        for b in bookmarks.prefix(3) {
            items.append(UIApplicationShortcutItem(type: bookmark, localizedTitle: b.title.isEmpty ? b.source : b.title,
                                                   localizedSubtitle: b.source,
                                                   icon: UIApplicationShortcutIcon(systemImageName: "star"),
                                                   userInfo: ["text": b.text as NSString]))
        }
        if items.count < 4 {
            items.append(UIApplicationShortcutItem(type: downloads, localizedTitle: "Downloads", localizedSubtitle: nil,
                                                   icon: UIApplicationShortcutIcon(systemImageName: "arrow.down.circle")))
        }
        return items
    }

    static func refresh(_ model: AppModel) {
        UIApplication.shared.shortcutItems = items(bookmarks: model.bookmarks.bookmarks)
    }

    @discardableResult
    static func perform(_ item: UIApplicationShortcutItem, model: AppModel) -> Bool {
        switch item.type {
        case paste:
            // On a cold launch the UI isn't up yet, so wait a moment before reading the clipboard (the system paste permission prompt needs UI to appear)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 300_000_000)
                let text = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if text.isEmpty {
                    model.selectedTab = .resolve
                    model.show("The clipboard is empty")
                } else {
                    model.pendingInput = text
                    model.selectedTab = .resolve
                }
            }
        case downloads:
            model.selectedTab = .downloads
        case bookmark:
            guard let text = item.userInfo?["text"] as? String, !text.isEmpty else { return false }
            model.pendingInput = text
            model.selectedTab = .resolve
        default:
            return false
        }
        return true
    }
}

/// When the app is already running, quick actions arrive via the scene delegate (the cold-launch one is handled in AppDelegate's scene configuration)
final class QuickActionSceneDelegate: NSObject, UIWindowSceneDelegate {
    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        completionHandler(MainActor.assumeIsolated { QuickActions.perform(shortcutItem, model: AppModel.shared) })
    }
}
