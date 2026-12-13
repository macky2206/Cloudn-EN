// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation
import UserNotifications

/// Local notifications for finished / failed downloads (sent only when the app isn't in the foreground).
/// Several tasks finishing (or failing) while in the background are merged into one summary ("12 downloads finished"), later ones replacing earlier ones, so it doesn't spam;
/// counts reset on returning to the foreground. Tapping a notification opens the app on the Downloads tab
enum Notifier {
    /// Notification group: kept together in Notification Center
    static let threadIdentifier = "downloads"
    /// Fixed identifier of the summary notification: posting again with it replaces the delivered one
    static let finishedIdentifier = "downloads.finished"
    static let failedIdentifier = "downloads.failed"

    /// Tasks finished / failed during this background period (names; failed ones with reasons)
    @MainActor private static var finished: [String] = []
    @MainActor private static var failed: [(name: String, message: String)] = []
    /// Last time a sound played: when replacing the summary, don't play again within a short time
    @MainActor private static var lastSound = Date.distantPast

    /// Request permission the first time something is added to downloads; the system only prompts once
    static func requestAuthorizationIfNeeded() {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
    }

    /// A task finished downloading (the caller has checked that the app isn't in the foreground and the user enabled notifications)
    @MainActor static func downloadFinished(_ name: String) {
        finished.append(name)
        let (title, body) = summary(count: finished.count, names: finished, noun: "finished")
        post(title: title, body: body, identifier: finishedIdentifier)
    }

    /// A task failed to download
    @MainActor static func downloadFailed(_ name: String, message: String) {
        failed.append((name, message))
        if failed.count == 1 {
            post(title: "Download failed", body: "\(name): \(message)", identifier: failedIdentifier)
        } else {
            let (title, body) = summary(count: failed.count, names: failed.map(\.name), noun: "failed")
            post(title: title, body: body, identifier: failedIdentifier)
        }
    }

    /// Back in the foreground: restart counting (delivered notifications stay in Notification Center)
    @MainActor static func resetSummary() {
        finished = []
        failed = []
    }

    /// 1: title "Download finished", body is the file name; several: title "12 downloads finished", body lists the most recent few
    static func summary(count: Int, names: [String], noun: String) -> (title: String, body: String) {
        guard count > 1 else { return ("Download \(noun)", names.last ?? "") }
        let recent = names.suffix(3).reversed().joined(separator: ", ")
        let body = count > 3 ? "\(recent) and \(count - 3) more" : recent
        return ("\(count) downloads \(noun)", body)
    }

    @MainActor private static func post(title: String, body: String, identifier: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.threadIdentifier = threadIdentifier
        // When replacing the summary repeatedly, only play a sound after a gap, so a batch finishing doesn't ring over and over
        let now = Date()
        if now.timeIntervalSince(lastSound) > 30 {
            content.sound = .default
            lastSound = now
        }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
    }

    static func post(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.threadIdentifier = threadIdentifier
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}

/// Tapped a download notification: open the app and switch to the Downloads tab.
/// AppDelegate sets itself as the notification center delegate at launch (see AppDelegate.swift); this adds the tap callback
extension AppDelegate {
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let isDownload = response.notification.request.content.threadIdentifier == Notifier.threadIdentifier
        DispatchQueue.main.async {
            if isDownload {
                MainActor.assumeIsolated { AppModel.shared.selectedTab = .downloads }
            }
            completionHandler()
        }
    }
}
