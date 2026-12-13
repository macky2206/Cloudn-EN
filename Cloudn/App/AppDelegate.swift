// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import UIKit
import UserNotifications

/// Handles only system-level callbacks: background download session events and how notifications present in the foreground
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        // The system may launch the app in the background to deliver background download events: the UI may not exist yet, so make sure the download engine and session are ready
        _ = AppModel.shared
        return true
    }

    /// Attach the scene delegate to receive Home Screen quick actions; on a cold launch the quick action is only delivered here, once
    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        if let item = options.shortcutItem { QuickActions.perform(item, model: AppModel.shared) }
        let config = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        config.delegateClass = QuickActionSceneDelegate.self
        return config
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == BackgroundTransfers.identifier else {
            completionHandler()
            return
        }
        AppModel.shared.background.setSystemCompletion(completionHandler)
    }

    /// No banner while the app is in the foreground (the UI already shows a message)
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        []
    }
}
