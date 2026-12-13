// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation
import UIKit

/// All of the app's own clipboard writes go through here. After writing, it records this clipboard version (changeCount),
/// so the Resolve page won't treat a direct link / address the app just copied as "There's a link on the clipboard" and prompt again
enum Clipboard {
    /// Key for the "already handled clipboard version" recorded by the Resolve page (shared by ResolveView's @AppStorage and this)
    static let handledChangeKey = "clipboardHandledChange"

    @MainActor static func copy(_ text: String) {
        UIPasteboard.general.string = text
        markHandled()
    }

    @MainActor static func copy(_ url: URL) {
        UIPasteboard.general.url = url
        markHandled()
    }

    /// Mark the current clipboard version as handled (can also be called after writing the clipboard elsewhere)
    @MainActor static func markHandled() {
        UserDefaults.standard.set(UIPasteboard.general.changeCount, forKey: handledChangeKey)
    }
}
