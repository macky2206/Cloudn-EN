// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import Foundation
import Observation
import SwiftUI
import UIKit

/// The single entry point for all preferences (UserDefaults); value ranges are enforced in setters
@MainActor
@Observable
final class AppSettings {
    private let defaults = UserDefaults.standard

    var maxConcurrentTasks: Int {
        didSet { defaults.set(maxConcurrentTasks, forKey: "maxConcurrentTasks"); publish() }
    }
    var retryCount: Int {
        didSet { defaults.set(retryCount, forKey: "retryCount"); publish() }
    }
    /// Global speed limit (KB/s), 0 means unlimited
    var speedLimitKB: Int {
        didSet { defaults.set(speedLimitKB, forKey: "speedLimitKB"); publish() }
    }
    /// Per-platform connection count override per task (keyed by platform display name)
    var connectionsBySource: [String: Int] {
        didSet { defaults.set(connectionsBySource, forKey: "connectionsBySource"); publish() }
    }
    /// Download without saving (Quark / UC fetch the link directly first, falling back to a temporary save)
    var directFirst: Bool {
        didSet { defaults.set(directFirst, forKey: "directFirst"); resolverOptions.directFirst = directFirst }
    }
    /// Folder to move to when done (security-scoped bookmark); nil means stay in the app's downloads folder. Only changed via setExportFolder
    private(set) var exportFolderBookmark: Data? {
        didSet { defaults.set(exportFolderBookmark, forKey: "exportFolderBookmark") }
    }
    /// Folder resolved from the bookmark: resolved once at launch and when the folder changes; UI reads don't touch disk or change state
    private(set) var exportFolder: URL? = nil
    /// The folder currently holding security access (same as exportFolder; start / stop in pairs, see resolveExportFolder)
    @ObservationIgnored private var exportFolderAccess: URL?
    var clipboardHint: Bool {
        didSet { defaults.set(clipboardHint, forKey: "clipboardHint") }
    }
    var saveBrowserHistory: Bool {
        didSet { defaults.set(saveBrowserHistory, forKey: "browser.saveHistory") }
    }
    var blocksAds: Bool {
        didSet { defaults.set(blocksAds, forKey: "browser.blocksAds") }
    }
    var adExceptions: Set<String> {
        didSet { defaults.set(adExceptions.sorted(), forKey: "browser.adExceptions") }
    }
    /// Automatically save videos/images to Photos when downloaded
    var autoSaveToPhotos: Bool {
        didSet { defaults.set(autoSaveToPhotos, forKey: "autoSaveToPhotos") }
    }
    /// Show download progress on the Lock Screen and Dynamic Island (Live Activity)
    var liveActivity: Bool {
        didSet { defaults.set(liveActivity, forKey: "liveActivity") }
    }
    /// Send a local notification when downloads finish / fail while the app isn't in the foreground
    var notifyOnFinish: Bool {
        didSet {
            defaults.set(notifyOnFinish, forKey: "notifyOnFinish")
            if notifyOnFinish && !oldValue { Notifier.requestAuthorizationIfNeeded() }
        }
    }
    /// Append the built-in public trackers to BT downloads (trackers in magnet links are often dead)
    var useExtraTrackers: Bool {
        didSet { defaults.set(useExtraTrackers, forKey: "useExtraTrackers"); publish() }
    }
    /// Multi-account download: rotate between multiple accounts of the same platform per file in batch downloads
    var multiAccountDownload: Bool {
        didSet { defaults.set(multiAccountDownload, forKey: "multiAccountDownload") }
    }
    /// Name Douyin post files "nickname_DouyinID_publish time" (by title by default)
    var authorStyledNames: Bool {
        didSet { defaults.set(authorStyledNames, forKey: Self.authorStyledNamesKey) }
    }
    static let authorStyledNamesKey = "authorStyledNames"
    /// Allow sending Quark / UC Chinese passcodes to the third-party "StarSea" service (the only place a third-party service is used; asked on first use)
    var allowCommandService: Bool {
        didSet { defaults.set(allowCommandService, forKey: "allowCommandService") }
    }
    /// Multi-source segments per file: large files share segments across direct links each account got (depends on multi-account download)
    var multiSourceDownload: Bool {
        didSet { defaults.set(multiSourceDownload, forKey: "multiSourceDownload") }
    }
    /// GitHub download mirror prefix (empty string means direct to GitHub)
    var githubMirror: String {
        didSet { defaults.set(githubMirror, forKey: "githubMirror") }
    }
    /// GitHub Token (stored in the keychain; only used to raise API limits / access your own private repos)
    var githubToken: String {
        didSet {
            if githubToken.isEmpty { Keychain.delete("github.token") } else { Keychain.write("github.token", Data(githubToken.utf8)) }
        }
    }
    /// Theme color (hex RRGGBB, empty string for the default)
    var accentHex: String {
        didSet { defaults.set(accentHex, forKey: "accentHex") }
    }
    /// Appearance: follow system / light / dark
    var appearance: Appearance {
        didSet { defaults.set(appearance.rawValue, forKey: "appearance") }
    }
    /// Platform icons: line (default) / solid. Components read the same key directly via @AppStorage, so changes take effect immediately
    var platformIconStyle: PlatformIconStyle {
        didSet { defaults.set(platformIconStyle.rawValue, forKey: PlatformIconStyle.key) }
    }
    /// Drives hidden on the "Me" tab (AccountKind.rawValue); hiding only affects display, resolving and downloading work as usual
    var hiddenDrives: [String] {
        didSet { defaults.set(hiddenDrives, forKey: "hiddenDrives") }
    }
    /// Check for updates automatically at launch (at most once a day)
    var autoCheckUpdates: Bool {
        didSet { defaults.set(autoCheckUpdates, forKey: "autoCheckUpdates") }
    }
    /// Include pre-releases (betas) when checking for updates
    var acceptPrerelease: Bool {
        didSet { defaults.set(acceptPrerelease, forKey: "acceptPrerelease"); lastUpdateCheck = nil }
    }
    var lastUpdateCheck: Date? {
        didSet { defaults.set(lastUpdateCheck, forKey: "lastUpdateCheck") }
    }
    /// Versions the user chose to ignore (automatic checks no longer prompt)
    var skippedVersion: String {
        didSet { defaults.set(skippedVersion, forKey: "skippedVersion") }
    }
    var acceptedNotice: Bool {
        didSet { defaults.set(acceptedNotice, forKey: "acceptedNotice") }
    }
    /// In-app network proxy; when off, follows the system (including VPN)
    var proxyEnabled: Bool {
        didSet { defaults.set(proxyEnabled, forKey: "proxyEnabled"); applyProxy() }
    }
    var proxyKind: NetworkProxy.Kind {
        didSet { defaults.set(proxyKind.rawValue, forKey: "proxyKind"); applyProxy() }
    }
    var proxyHost: String {
        didSet { defaults.set(proxyHost, forKey: "proxyHost"); applyProxy() }
    }
    var proxyPort: Int {
        didSet { defaults.set(proxyPort, forKey: "proxyPort"); applyProxy() }
    }

    /// The download engine reads on a background thread, so a thread-safe snapshot is kept here
    @ObservationIgnored let snapshot = SettingsSnapshot()
    @ObservationIgnored let resolverOptions = ResolverOptions()

    init() {
        defaults.register(defaults: [
            "maxConcurrentTasks": 3,
            "clipboardHint": true,
            "browser.blocksAds": true,
            "browser.saveHistory": true,
            "autoSaveToPhotos": false,
            "notifyOnFinish": true,
            "retryCount": 3,
            "speedLimitKB": 0,
            "directFirst": true,
            "autoCheckUpdates": true,
            "liveActivity": true,
            "useExtraTrackers": true,
            "proxyPort": 7890
        ])
        maxConcurrentTasks = min(5, max(1, defaults.integer(forKey: "maxConcurrentTasks")))
        retryCount = min(10, max(0, defaults.integer(forKey: "retryCount")))
        speedLimitKB = max(0, defaults.integer(forKey: "speedLimitKB"))
        connectionsBySource = defaults.dictionary(forKey: "connectionsBySource") as? [String: Int] ?? [:]
        directFirst = defaults.bool(forKey: "directFirst")
        exportFolderBookmark = defaults.data(forKey: "exportFolderBookmark")
        clipboardHint = defaults.bool(forKey: "clipboardHint")
        blocksAds = defaults.bool(forKey: "browser.blocksAds")
        saveBrowserHistory = defaults.bool(forKey: "browser.saveHistory")
        adExceptions = Set(defaults.stringArray(forKey: "browser.adExceptions") ?? [])
        autoSaveToPhotos = defaults.bool(forKey: "autoSaveToPhotos")
        notifyOnFinish = defaults.bool(forKey: "notifyOnFinish")
        liveActivity = defaults.bool(forKey: "liveActivity")
        acceptedNotice = defaults.bool(forKey: "acceptedNotice")
        multiAccountDownload = defaults.bool(forKey: "multiAccountDownload")
        allowCommandService = defaults.bool(forKey: "allowCommandService")
        authorStyledNames = defaults.bool(forKey: Self.authorStyledNamesKey)
        useExtraTrackers = defaults.bool(forKey: "useExtraTrackers")
        multiSourceDownload = defaults.bool(forKey: "multiSourceDownload")
        accentHex = defaults.string(forKey: "accentHex") ?? ""
        githubMirror = defaults.string(forKey: "githubMirror") ?? ""
        githubToken = Keychain.read("github.token").map { String(decoding: $0, as: UTF8.self) } ?? ""
        appearance = Appearance(rawValue: defaults.string(forKey: "appearance") ?? "") ?? .system
        platformIconStyle = PlatformIconStyle(rawValue: defaults.string(forKey: PlatformIconStyle.key) ?? "") ?? .line
        hiddenDrives = defaults.stringArray(forKey: "hiddenDrives") ?? []
        autoCheckUpdates = defaults.bool(forKey: "autoCheckUpdates")
        acceptPrerelease = defaults.bool(forKey: "acceptPrerelease")
        lastUpdateCheck = defaults.object(forKey: "lastUpdateCheck") as? Date
        skippedVersion = defaults.string(forKey: "skippedVersion") ?? ""
        proxyEnabled = defaults.bool(forKey: "proxyEnabled")
        proxyKind = NetworkProxy.Kind(rawValue: defaults.string(forKey: "proxyKind") ?? "") ?? .http
        proxyHost = defaults.string(forKey: "proxyHost") ?? ""
        proxyPort = min(65535, max(1, defaults.integer(forKey: "proxyPort")))
        resolverOptions.directFirst = directFirst
        publish()
        applyProxy()
        resolveExportFolder()
    }

    /// Proxy settings (only effective when fully filled in)
    var proxy: NetworkProxy? {
        let p = NetworkProxy(kind: proxyKind, host: proxyHost.trimmingCharacters(in: .whitespaces), port: proxyPort)
        return proxyEnabled && p.isValid ? p : nil
    }

    private func applyProxy() {
        NetworkProxy.current = proxy
    }

    private func publish() {
        var settings = DownloadSettings(maxConcurrentTasks: maxConcurrentTasks, retryCount: retryCount,
                                        speedLimit: Int64(speedLimitKB) * 1024, connectionsBySource: connectionsBySource)
        settings.useExtraTrackers = useExtraTrackers
        snapshot.set(settings)
    }
}

final class SettingsSnapshot: @unchecked Sendable {
    private let lock = NSLock()
    private var value = DownloadSettings()

    func set(_ v: DownloadSettings) { lock.lock(); value = v; lock.unlock() }
    func get() -> DownloadSettings { lock.lock(); defer { lock.unlock() }; return value }
}

// MARK: - Move to the chosen folder when done

extension AppSettings {
    /// Resolve the bookmark to a folder URL and cache it; refreshed in place when stale, nil when completely invalid.
    /// Only one security access is held for the chosen folder: opening, sharing (the share sheet reads files asynchronously) and deleting moved files all need it,
    /// and these operations are scattered elsewhere and can't each be wrapped; the old access ends before changing or clearing the folder, so start / stop are always paired,
    /// instead of opening one more on every UI refresh and never releasing, as before
    private func resolveExportFolder() {
        if let previous = exportFolderAccess {
            previous.stopAccessingSecurityScopedResource()
            exportFolderAccess = nil
        }
        guard let data = exportFolderBookmark else {
            exportFolder = nil
            return
        }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale) else {
            exportFolder = nil
            return
        }
        if url.startAccessingSecurityScopedResource() { exportFolderAccess = url }
        if stale, let fresh = try? url.bookmarkData() { exportFolderBookmark = fresh }
        exportFolder = url
    }

    /// Location of a download moved to an external folder (exportedTo records "folder name/subfolder/file name"); nil if the file is gone.
    /// The folder's security access is held centrally by resolveExportFolder, so it isn't opened again here
    func exportedFileURL(_ item: DownloadItem) -> URL? {
        guard let text = item.exportedTo, let folder = exportFolder else { return nil }
        let relative = text.split(separator: "/").dropFirst().joined(separator: "/")
        guard !relative.isEmpty else { return nil }
        let url = folder.appendingPathComponent(relative)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func setExportFolder(_ url: URL?) {
        if let url {
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            exportFolderBookmark = try? url.bookmarkData()
        } else {
            exportFolderBookmark = nil
        }
        resolveExportFolder()
    }
}

extension AppSettings {
    /// Preset theme colors: each has a brightened version for dark mode, so they stay visible on dark backgrounds
    static let accentPresets: [(name: String, hex: String, dark: String)] = [
        ("Clay", "", ""), ("Ink Blue", "3D5A80", "8FB3D9"), ("Moss", "4F6F52", "8DB596"),
        ("Ochre", "A0682A", "D9A066"), ("Grape", "6E4E7E", "B596C4"), ("Ink Black", "2B2A27", "E6E1D6")
    ]

    /// Current accent color (light / dark each); the clay color from assets when not customized
    var accentUIColor: UIColor {
        Self.accentUIColor(hex: accentHex) ?? UIColor(named: "AccentColor") ?? UIColor(red: 0.71, green: 0.33, blue: 0.18, alpha: 1)
    }

    /// The light / dark versions actually used for a theme color (RRGGBB); nil when hex is empty or malformed (uses the clay color from assets).
    /// In light mode, colors under 4.5:1 against paper (like ochre or a custom light yellow) are darkened automatically; dark mode uses the preset brightened version, custom ones brightened by contrast
    static func accentUIColor(hex: String) -> UIColor? {
        guard let raw = UIColor(hexString: hex) else { return nil }
        let light = lightModeVariant(of: raw)
        let dark = accentPresets.first { $0.hex == hex }.flatMap { UIColor(hexString: $0.dark) } ?? darkModeVariant(of: raw)
        return UIColor { $0.userInterfaceStyle == .dark ? dark : light }
    }

    private static func luminance(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGFloat {
        func lin(_ c: CGFloat) -> CGFloat { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
    }

    /// Accent for light mode: mix toward black step by step until contrast against the light paper (#F7F5EF) reaches 4.5:1; returned as-is if already dark enough
    static func lightModeVariant(of color: UIColor) -> UIColor {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard color.getRed(&r, green: &g, blue: &b, alpha: &a) else { return color }
        let paper = luminance(0xF7 / 255, 0xF5 / 255, 0xEF / 255)
        var t: CGFloat = 0
        while t < 0.9 {
            let (mr, mg, mb) = (r * (1 - t), g * (1 - t), b * (1 - t))
            if (paper + 0.05) / (luminance(mr, mg, mb) + 0.05) >= 4.5 {
                return t == 0 ? color : UIColor(red: mr, green: mg, blue: mb, alpha: a)
            }
            t += 0.02
        }
        return UIColor(red: r * 0.1, green: g * 0.1, blue: b * 0.1, alpha: a)
    }

    /// Accent for dark mode: mix toward white step by step until contrast against the dark card (#23221F) reaches 4.5:1; returned as-is if already bright enough
    static func darkModeVariant(of color: UIColor) -> UIColor {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard color.getRed(&r, green: &g, blue: &b, alpha: &a) else { return color }
        let surface = luminance(0x23 / 255, 0x22 / 255, 0x1F / 255)
        var t: CGFloat = 0
        while t < 0.9 {
            let (mr, mg, mb) = (r + (1 - r) * t, g + (1 - g) * t, b + (1 - b) * t)
            if (luminance(mr, mg, mb) + 0.05) / (surface + 0.05) >= 4.5 {
                return UIColor(red: mr, green: mg, blue: mb, alpha: a)
            }
            t += 0.05
        }
        return UIColor(red: r + (1 - r) * 0.9, green: g + (1 - g) * 0.9, blue: b + (1 - b) * 0.9, alpha: a)
    }

    var accentColor: Color { Color(uiColor: accentUIColor) }
}

extension UIColor {
    /// RRGGBB → color; nil if malformed
    convenience init?(hexString: String) {
        let h = hexString.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
        guard h.count == 6, let v = UInt32(h, radix: 16) else { return nil }
        self.init(red: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }
}

extension Color {
    /// RRGGBB → color; nil if malformed
    init?(hex: String) {
        let h = hex.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
        guard h.count == 6, let v = UInt32(h, radix: 16) else { return nil }
        self.init(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }

    /// Color → RRGGBB (components in sRGB)
    var hexString: String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(self).getRed(&r, green: &g, blue: &b, alpha: &a)
        func byte(_ c: CGFloat) -> Int { Int((min(1, max(0, c)) * 255).rounded()) }
        return String(format: "%02X%02X%02X", byte(r), byte(g), byte(b))
    }
}

enum PlatformIconStyle: String, CaseIterable, Identifiable {
    case line, solid

    static let key = "platformIconStyle"
    var id: String { rawValue }

    var title: String {
        switch self {
        case .line: return "Line"
        case .solid: return "Solid"
        }
    }
}

enum Appearance: String, CaseIterable, Identifiable {
    case system, light, dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}
