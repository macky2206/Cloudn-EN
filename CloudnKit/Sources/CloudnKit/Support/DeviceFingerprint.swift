// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Persistent device fingerprint, based on YunX's (AGPL-3.0) XunleiDeviceFingerprint.
import Foundation

/// A device identifier generated randomly on first use and reused from then on.
/// Appearing as a "new device" on every login easily triggers platform risk control (Xunlei / GuangYa will require SMS or web verification),
/// while having all users share one fixed captured fingerprint risks them being banned together, so it's generated and persisted per device.
public enum DeviceFingerprint {
    private static let lock = NSLock()
    private static var defaults: UserDefaults { .standard }

    /// Get the n-digit hex identifier for key, generating and saving one if absent
    public static func hex(_ key: String, length: Int = 32) -> String {
        lock.lock()
        defer { lock.unlock() }
        let storageKey = "cloudn.fingerprint." + key
        if let saved = defaults.string(forKey: storageKey), saved.count == length, saved.allSatisfy(\.isHexDigit) { return saved }
        let fresh = String((0..<length).map { _ in "0123456789abcdef".randomElement()! })
        defaults.set(fresh, forKey: storageKey)
        return fresh
    }
}
