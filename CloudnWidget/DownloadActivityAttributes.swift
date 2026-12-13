// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import ActivityKit
import Foundation

/// Live Activity for download progress (Lock Screen / Dynamic Island). The main app and widget extension each have a same-named definition; fields must stay identical
struct DownloadActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// Number of tasks in progress
        var active: Int
        /// Number of tasks finished in this round
        var finished: Int
        /// Overall progress 0...1 (-1 when unknown)
        var fraction: Double
        /// Total speed (bytes / second)
        var speed: Int64
        /// File name of the current main task
        var title: String
        /// Extra note ("Fetching torrent info", "Paused, return to the app to continue", etc.); hidden when empty
        var note: String = ""
        /// Number of failed downloads when nothing is in progress or paused (greater than 0 means this round ended in failure).
        /// Optional: state written by older versions lacks this field and decodes as nil, still readable
        var failed: Int? = nil
        /// Bytes remaining for in-progress tasks (nil when a task's size is unknown): used with speed to compute time remaining. Optional; absent in older versions' state
        var remaining: Int64? = nil
        /// Accent color "light RRGGBB,dark RRGGBB"; nil means the default terracotta. Optional; absent in older versions' state
        var accent: String? = nil
    }
}
