// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import Foundation
import Observation

struct Account: Codable, Equatable {
    var cookie: String
    var nickname: String
    var updatedAt: Date
}

/// Credential source for resolvers: the keychain is the single source of truth, written back here when servers renew cookies.
/// One main account per platform (keychain key is the platform name, compatible with old data) + several extra accounts (key "platform.extra").
actor AccountVault: CredentialStore {
    private var cache: [AccountKind: Account] = [:]
    private var extras: [AccountKind: [Account]] = [:]
    private let onChange: @Sendable () -> Void
    /// Accounts read from the keychain at launch: the UI uses them synchronously so the first frame already shows signed-in state, without flashing "Not signed in"
    nonisolated let initialAccounts: [AccountKind: Account]
    nonisolated let initialExtras: [AccountKind: [Account]]

    init(onChange: @escaping @Sendable () -> Void) {
        self.onChange = onChange
        var cache: [AccountKind: Account] = [:]
        var extras: [AccountKind: [Account]] = [:]
        for kind in AccountKind.allCases {
            if let data = Keychain.read(kind.rawValue), let account = try? JSONDecoder().decode(Account.self, from: data) {
                cache[kind] = account
            }
            if let data = Keychain.read(kind.rawValue + ".extra"), let list = try? JSONDecoder().decode([Account].self, from: data), !list.isEmpty {
                extras[kind] = list
            }
        }
        self.cache = cache
        self.extras = extras
        initialAccounts = cache
        initialExtras = extras
    }

    /// Returns the main account by default; rotated by AccountSlot for multi-account downloads
    func cookie(for kind: AccountKind) async -> String? {
        let slot = AccountSlot.current
        let all = list(kind)
        guard slot > 0, all.count > 1 else { return cache[kind]?.cookie }
        return all[slot % all.count].cookie
    }

    func updateCookie(_ new: String, replacing old: String, for kind: AccountKind) async {
        if var account = cache[kind], account.cookie == old {
            account.cookie = new
            account.updatedAt = Date()
            save(account, for: kind)
            return
        }
        guard var list = extras[kind], let i = list.firstIndex(where: { $0.cookie == old }) else { return }
        list[i].cookie = new
        list[i].updatedAt = Date()
        saveExtras(list, for: kind)
    }

    func all() -> [AccountKind: Account] { cache }
    func allExtras() -> [AccountKind: [Account]] { extras }

    /// Main account first
    func list(_ kind: AccountKind) -> [Account] { (cache[kind].map { [$0] } ?? []) + (extras[kind] ?? []) }

    func save(_ account: Account, for kind: AccountKind) {
        cache[kind] = account
        if let data = try? JSONEncoder().encode(account) { Keychain.write(kind.rawValue, data) }
        onChange()
    }

    func saveExtras(_ list: [Account], for kind: AccountKind) {
        extras[kind] = list.isEmpty ? nil : list
        if list.isEmpty {
            Keychain.delete(kind.rawValue + ".extra")
        } else if let data = try? JSONEncoder().encode(list) {
            Keychain.write(kind.rawValue + ".extra", data)
        }
        onChange()
    }

    /// Add an account: becomes the main account if there's none; the same credentials or same-named account are replaced directly.
    /// Placeholder names like "XX user" (used when no real nickname is available) can't be used to judge whether it's the same account
    func add(_ account: Account, for kind: AccountKind) {
        let placeholder = account.nickname.hasSuffix("用户") || account.nickname.hasSuffix(" user")
        func same(_ other: Account) -> Bool {
            other.cookie == account.cookie || (!placeholder && other.nickname == account.nickname)
        }
        guard let primary = cache[kind], !same(primary) else {
            save(account, for: kind)
            return
        }
        var list = extras[kind] ?? []
        if let i = list.firstIndex(where: same) {
            list[i] = account
        } else {
            list.append(account)
        }
        saveExtras(list, for: kind)
    }

    /// Make the account at index (in list order) the main account
    func makePrimary(_ index: Int, for kind: AccountKind) {
        var all = list(kind)
        guard index > 0, index < all.count else { return }
        let chosen = all.remove(at: index)
        save(chosen, for: kind)
        saveExtras(all, for: kind)
    }

    /// Remove the account at index; when removing the main account the next one takes its place
    func remove(_ index: Int, for kind: AccountKind) {
        var all = list(kind)
        guard index >= 0, index < all.count else { return }
        all.remove(at: index)
        if let first = all.first {
            save(first, for: kind)
            saveExtras(Array(all.dropFirst()), for: kind)
        } else {
            remove(kind)
        }
    }

    /// Sign out of all accounts on this platform
    func remove(_ kind: AccountKind) {
        cache[kind] = nil
        extras[kind] = nil
        Keychain.delete(kind.rawValue)
        Keychain.delete(kind.rawValue + ".extra")
        onChange()
    }
}

/// UI-side mirror of account state
@MainActor
@Observable
final class AccountStore {
    /// Each platform's main account
    private(set) var accounts: [AccountKind: Account] = [:]
    /// Each platform's extra accounts
    private(set) var extras: [AccountKind: [Account]] = [:]
    @ObservationIgnored private(set) var vault: AccountVault!
    /// "Add account" is in progress for this platform: the next sign-in is saved as an extra account.
    /// Cleared on successful sign-in; when the login page closes without signing in, the "Me" tab clears it (the sheet's onDismiss)
    @ObservationIgnored var pendingAdd: AccountKind?
    /// Login state check results for main accounts; stored in UserDefaults so they don't need rechecking after restart
    private(set) var health: [AccountKind: HealthRecord] = AccountStore.loadHealth()
    /// Platforms being checked
    private(set) var checking = Set<AccountKind>()

    init() {
        vault = AccountVault { [weak self] in
            Task { @MainActor in await self?.reload() }
        }
        accounts = vault.initialAccounts
        extras = vault.initialExtras
    }

    func reload() async {
        let all = await vault.all(), allExtras = await vault.allExtras()
        // Don't write if unchanged, so observers (the "Me" tab) don't recompute and refetch quotas for nothing
        if all != accounts { accounts = all }
        if allExtras != extras { extras = allExtras }
    }

    func isLoggedIn(_ kind: AccountKind) -> Bool { accounts[kind] != nil }

    func count(for kind: AccountKind) -> Int { (accounts[kind] == nil ? 0 : 1) + (extras[kind]?.count ?? 0) }

    /// Main account first
    func list(_ kind: AccountKind) -> [Account] { (accounts[kind].map { [$0] } ?? []) + (extras[kind] ?? []) }

    /// Save after validating the cookie; returns the nickname, nil if invalid. When adding is true it's added as an extra account (not replacing the main account)
    func login(_ kind: AccountKind, cookie: String, adding: Bool = false, webLogin: Bool = false) async -> String? {
        let normalized = AccountValidator.normalize(kind, cookie)
        guard !normalized.isEmpty else { return nil }
        var nickname = await AccountValidator.validate(kind, cookie: normalized)
        if nickname == nil, webLogin, OverseasAccount.kinds.contains(kind),
           OverseasAccount.looksLoggedIn(kind, cookie: normalized) {
            // Just finished signing in via the embedded web page but the validation API hit risk control / a checkpoint / a redirect: keep the current web session cookie to avoid getting stuck
            nickname = OverseasAccount.fallbackName(kind, cookie: normalized)
        }
        guard let nickname else { return nil }
        let account = Account(cookie: normalized, nickname: nickname, updatedAt: Date())
        let adding = adding || pendingAdd == kind
        pendingAdd = nil
        if adding {
            await vault.add(account, for: kind)
        } else {
            await vault.save(account, for: kind)
            recordHealth(kind, valid: true)
        }
        await reload()
        return nickname
    }

    /// Restore from backup: overwrites existing accounts on the same platforms
    func restore(_ restored: [AccountKind: Account], extras restoredExtras: [AccountKind: [Account]] = [:]) async {
        // Platforms in the backup are overwritten as a whole: main and extra accounts follow the backup (if the backup has no extra accounts, local ones are cleared)
        for (kind, account) in restored {
            await vault.save(account, for: kind)
            await vault.saveExtras(restoredExtras[kind] ?? [], for: kind)
        }
        await reload()
    }

    func makePrimary(_ index: Int, for kind: AccountKind) async {
        await vault.makePrimary(index, for: kind)
        await reload()
    }

    func remove(_ index: Int, for kind: AccountKind) async {
        await vault.remove(index, for: kind)
        await reload()
    }

    /// Sign out of this platform: the main and extra accounts are all deleted (the confirmation states the account count)
    func logout(_ kind: AccountKind) async {
        await vault.remove(kind)
        health[kind] = nil
        saveHealth()
        await reload()
    }
}

// MARK: - Login state checks

/// Only checked when the "Me" tab appears, at most once every 6 hours per platform (except manual checks), sending one lightweight request each time
/// (the same API as login validation). Drives whose quota can be fetched count as valid without an extra request.
/// When a request fails, check connectivity first: an unreachable platform counts as "unknown" and keeps the last result, so going offline doesn't mark accounts expired
extension AccountStore {
    struct HealthRecord: Codable, Equatable {
        var expired: Bool
        var checkedAt: Date
    }

    static let healthInterval: TimeInterval = 6 * 3600
    nonisolated private static let healthKey = "accountHealth"

    /// The main account's login expired. If the account was updated after that (re-signed in, server renewal written back), it no longer counts as expired
    func isExpired(_ kind: AccountKind) -> Bool {
        guard let account = accounts[kind], let record = health[kind], record.expired else { return false }
        return account.updatedAt <= record.checkedAt
    }

    func recordHealth(_ kind: AccountKind, valid: Bool) {
        health[kind] = HealthRecord(expired: !valid, checkedAt: Date())
        saveHealth()
    }

    enum CheckResult: Sendable { case valid, expired, unreachable }

    /// Check these platforms' main accounts; when force is false, skip ones checked within 6 hours
    @discardableResult
    func checkHealth(_ kinds: [AccountKind], resolvers: ShareResolvers, force: Bool = false) async -> [AccountKind: CheckResult] {
        let now = Date()
        let targets: [(AccountKind, String)] = kinds.compactMap { kind in
            guard let account = accounts[kind], !checking.contains(kind) else { return nil }
            if !force, let record = health[kind], now.timeIntervalSince(record.checkedAt) < Self.healthInterval,
               !(record.expired && account.updatedAt > record.checkedAt) { return nil }
            return (kind, account.cookie)
        }
        guard !targets.isEmpty else { return [:] }
        checking.formUnion(targets.map(\.0))
        let results = await withTaskGroup(of: (AccountKind, CheckResult).self) { group -> [AccountKind: CheckResult] in
            for (kind, cookie) in targets {
                let probe = "https://" + (kind.loginURL.host ?? "")
                group.addTask { (kind, await AccountStore.probeLogin(kind, cookie: cookie, probe: probe, resolvers: resolvers)) }
            }
            var out: [AccountKind: CheckResult] = [:]
            for await (kind, result) in group { out[kind] = result }
            return out
        }
        for (kind, result) in results {
            checking.remove(kind)
            switch result {
            case .valid: recordHealth(kind, valid: true)
            case .expired:
                recordHealth(kind, valid: false)
                Log.info("Login state check: \(kind.displayName) main account expired")
            case .unreachable: break
            }
        }
        return results
    }

    nonisolated private static func probeLogin(_ kind: AccountKind, cookie: String, probe: String, resolvers: ShareResolvers) async -> CheckResult {
        let valid: Bool
        if kind == .xunlei, let xunlei = resolvers.resolver(for: .xunlei) as? XunleiResolver {
            valid = await xunlei.checkLogin()
        } else if kind == .aliyun, let aliyun = resolvers.resolver(for: .aliyun) as? AliyunResolver {
            valid = await aliyun.checkLogin()
        } else if kind == .onedrive, let onedrive = resolvers.resolver(for: .onedrive) as? OneDriveResolver {
            valid = await onedrive.checkLogin()
        } else if kind == .gdrive, let google = resolvers.resolver(for: .gdrive) as? GoogleDriveResolver {
            valid = await google.checkLogin()
        } else {
            valid = await AccountValidator.validate(kind, cookie: cookie) != nil
        }
        if valid { return .valid }
        return await AccountValidator.reachable(probe) ? .expired : .unreachable
    }

    nonisolated private static func loadHealth() -> [AccountKind: HealthRecord] {
        guard let data = UserDefaults.standard.data(forKey: healthKey),
              let raw = try? JSONDecoder().decode([String: HealthRecord].self, from: data) else { return [:] }
        return Dictionary(uniqueKeysWithValues: raw.compactMap { k, v in AccountKind(rawValue: k).map { ($0, v) } })
    }

    private func saveHealth() {
        let raw = Dictionary(uniqueKeysWithValues: health.map { ($0.key.rawValue, $0.value) })
        if let data = try? JSONEncoder().encode(raw) { UserDefaults.standard.set(data, forKey: Self.healthKey) }
    }
}

/// Where to read credentials from after web sign-in
enum LoginCapture {
    /// Join the cookies under these domains (including subdomains); earlier domains take precedence
    case cookies([String])
    /// Run a script in the page whose return value is the credential (empty string means not signed in yet)
    case script(String)
}

extension AccountKind {
    var loginURL: URL {
        switch self {
        case .quark: return URL(string: QuarkFamilyConfig.quark.loginURL)!
        case .uc: return URL(string: QuarkFamilyConfig.uc.loginURL)!
        case .baidu: return URL(string: BaiduResolver.mobileLoginURL)!
        case .xunlei: return URL(string: XunleiCredential.loginURL)!
        case .pan123: return URL(string: Pan123Resolver.loginURL)!
        case .pan115: return URL(string: Pan115Resolver.loginURL)!
        case .c139: return URL(string: C139Resolver.loginURL)!
        case .guangya: return URL(string: "https://www.guangyapan.com/")!
        case .ilanzou: return URL(string: "https://www.ilanzou.com/")!
        case .lanzou: return URL(string: "https://up.woozooo.com/account.php?action=login")!
        case .aliyun: return URL(string: AliyunResolver.loginURL)!
        case .onedrive: return URL(string: "https://login.microsoftonline.com/")!
        case .gdrive: return URL(string: "https://accounts.google.com/")!
        case .pikpak: return URL(string: "https://mypikpak.com/drive/login")!
        case .cloud189: return URL(string: Cloud189Resolver.loginURL)!
        case .dropbox: return URL(string: "https://www.dropbox.com/login")!
        case .webdav: return URL(string: "https://example.com/")!
        case .douyin: return URL(string: "https://www.douyin.com/")!
        case .bilibili: return URL(string: "https://passport.bilibili.com/login")!
        // Must point straight at /login: the site root redirects to the desktop feed with a login popup on top
        case .xiaohongshu: return URL(string: "https://www.xiaohongshu.com/login")!
        case .pixiv: return URL(string: "https://accounts.pixiv.net/login")!
        case .zhihu: return URL(string: "https://www.zhihu.com/signin")!
        case .yuanbao: return URL(string: YuanbaoAccount.loginURL)!
        // Overseas platforms all use the mobile web login page
        case .twitter, .instagram, .threads, .tiktok, .reddit, .facebook:
            return URL(string: OverseasAccount.loginURL(self) ?? "https://x.com/i/flow/login")!
        }
    }

    var loginUserAgent: String {
        switch self {
        case .quark: return QuarkFamilyConfig.quark.loginUserAgent
        case .uc: return QuarkFamilyConfig.uc.loginUserAgent
        // The desktop login popup re-centers when the keyboard appears and the page jumps around: use the mobile login page
        case .baidu: return BaiduResolver.mobileUA
        // The web login state is only written on desktop pages
        case .xunlei: return XunleiCredential.desktopUA
        case .pan123: return Pan123Resolver.webUA
        case .pan115: return Pan115Resolver.webUA
        // 139's desktop page goes blank in a WebView due to environment checks; use the mobile version
        case .c139: return C139Resolver.loginUA
        case .guangya, .ilanzou, .lanzou: return VideoHTTP.uaChrome
        // The mobile page only prompts to download the app, no web login
        case .aliyun: return VideoHTTP.uaChrome
        case .onedrive, .gdrive, .dropbox, .webdav, .pikpak: return VideoHTTP.uaChrome
        case .cloud189: return VideoHTTP.uaChrome
        case .bilibili: return VideoHTTP.uaChrome
        // Under a mobile UA the web only prompts to open the app, with no login entry
        case .douyin: return VideoHTTP.uaChrome
        // No login page under a mobile UA (/login returns 404)
        case .xiaohongshu: return VideoHTTP.uaChrome
        case .pixiv: return VideoHTTP.uaChrome
        case .zhihu: return VideoHTTP.uaChrome
        case .yuanbao: return VideoHTTP.uaChrome
        // The desktop login page at phone width is either cropped or covered by popups: use a mobile UA with the mobile login page
        case .twitter, .instagram, .threads, .tiktok, .reddit, .facebook: return VideoHTTP.uaIPhone
        }
    }

    var capture: LoginCapture {
        switch self {
        case .quark: return .cookies([QuarkFamilyConfig.quark.cookieDomain])
        case .uc: return .cookies([QuarkFamilyConfig.uc.cookieDomain])
        case .baidu: return .cookies(["baidu.com"])
        case .xunlei: return .script(XunleiCredential.readScript)
        case .pan123: return .script("(function(){try{return localStorage.getItem('\(Pan123Resolver.tokenStorageKey)')||''}catch(e){return ''}})()")
        case .pan115: return .cookies(Pan115Resolver.cookieDomains)
        case .c139: return .cookies(C139Resolver.cookieDomains)
        case .lanzou: return .cookies(["woozooo.com"])
        case .aliyun: return .script(AliyunResolver.readScript)
        case .onedrive, .gdrive, .dropbox, .webdav, .pikpak: return .cookies([])
        case .cloud189: return .cookies(Cloud189Resolver.cookieDomains)
        case .guangya, .ilanzou: return .cookies([])
        case .bilibili: return .cookies(["bilibili.com"])
        case .douyin: return .cookies(["douyin.com"])
        case .xiaohongshu: return .cookies(["xiaohongshu.com"])
        case .pixiv: return .cookies(["pixiv.net"])
        case .zhihu: return .cookies(["zhihu.com"])
        case .yuanbao: return .cookies(["yuanbao.tencent.com", "tencent.com"])
        case .twitter, .instagram, .threads, .tiktok, .reddit, .facebook: return .cookies(OverseasAccount.cookieDomains(self))
        }
    }

    /// Sign-in completion criterion: the key credentials appear
    func looksLoggedIn(_ credential: String) -> Bool {
        switch self {
        case .quark, .uc: return credential.contains("__pus=")
        case .baidu: return BaiduResolver.isValidCookie(credential)
        case .xunlei: return XunleiCredential.parse(credential)?.accessToken.isEmpty == false
        case .pan123: return Pan123Resolver.normalizeToken(credential).count > 16
        case .pan115: return Pan115Resolver.isValidCookie(credential) && credential.contains("SEID=")
        case .c139: return C139Resolver.isValidCookie(credential)
        case .lanzou: return LanzouAccount.isValidCookie(credential)
        case .aliyun: return AliyunCredential.parse(credential) != nil
        case .onedrive, .gdrive: return OAuthCredential.parse(credential) != nil
        case .cloud189: return Cloud189Resolver.looksLoggedIn(cookie: credential)
        case .pikpak, .dropbox, .webdav: return false
        case .guangya, .ilanzou: return false
        case .bilibili: return credential.contains("SESSDATA=")
        case .douyin: return DouyinAccount.looksLoggedIn(cookie: credential)
        // Guests also get web_session; this is just the precondition for triggering validation, the real verdict comes from AccountValidator's probe
        case .xiaohongshu: return credential.contains("web_session=")
        // Guests also have PHPSESSID; only signed-in ones carry the "userID_" prefix
        case .pixiv: return PixivSession.isLoggedIn(cookie: credential)
        // Guests have d_c0 too; z_c0 only exists after signing in
        case .zhihu: return credential.contains("z_c0=") && credential.contains("d_c0=")
        case .yuanbao: return YuanbaoAccount.looksLoggedIn(cookie: credential)
        // X: auth_token + ct0; Instagram: sessionid + ds_user_id; TikTok: sessionid; Reddit: reddit_session; Facebook: c_user + xs
        case .twitter, .instagram, .threads, .tiktok, .reddit, .facebook: return OverseasAccount.looksLoggedIn(self, cookie: credential)
        }
    }

    var benefit: String {
        switch self {
        case .quark: return "Sign in to download large files (guests are limited to about 50MB)"
        case .uc: return "Sign in for original-quality video links and more stable downloads"
        case .baidu: return "Sign in to download (direct links via a temporary save, deleted right after)"
        case .xunlei: return "Sign in to download (direct links via a temporary save, deleted right after)"
        case .pan123: return "Sign in to download shared files"
        case .pan115: return "Sign in to download large files (guests are limited to small files)"
        case .c139: return "Sign in to download shared files"
        case .guangya: return "Sign in to download restricted shares (link fetched after a temporary save) and to save shares"
        case .ilanzou: return "Sign in to save shares to your own drive"
        case .lanzou: return "Sign in to manage your own Lanzou Cloud files"
        case .aliyun: return "Sign in to download and save shares, and manage your own Aliyun Drive"
        case .onedrive: return "Sign in to manage your own OneDrive and open links shared only with you"
        case .gdrive: return "Sign in to manage your own Google Drive and copy files from public shares to your drive"
        case .pikpak: return "Sign in to download and save shares, manage your own PikPak, and download magnet links offline"
        case .cloud189: return "Sign in to download and save shares, and manage your own Tianyi Cloud"
        case .dropbox: return "Sign in to manage your own Dropbox"
        case .webdav: return "Connect to WebDAV services like Jianguoyun or a NAS, and browse and download like a drive"
        case .bilibili: return "Sign in to parse 1080P and higher qualities"
        case .douyin: return "Sign in to get all posts on a creator's profile (usually only the first page without signing in)"
        case .xiaohongshu: return "The Xiaohongshu web requires signing in to view notes"
        case .pixiv: return "Sign in to parse R18 and restricted works"
        case .zhihu: return "The Zhihu API requires signing in to parse answers, articles and pins"
        case .yuanbao: return "Parsing WeChat Channels requires signing in to Tencent Yuanbao"
        case .twitter: return "Sign in to parse restricted posts and avoid guest limits"
        case .instagram: return "Sign in to parse restricted posts and reduce rate limiting"
        case .threads: return "Sign in to parse posts behind the login wall"
        case .tiktok: return "Sign in to parse posts that require login or are age-restricted"
        case .reddit: return "Sign in to parse posts from NSFW and restricted communities"
        case .facebook: return "Sign in to parse videos and posts visible only when signed in"
        }
    }

    /// Format notes for manual pasting
    var manualHint: String {
        switch self {
        case .quark, .uc: return "Must include __pus and __puus"
        case .baidu: return "Must include BDUSS (STOKEN recommended too)"
        case .xunlei: return "Paste the value (JSON) of credentials_\(XunleiCredential.webClientId) from the web's localStorage, or an access_token"
        case .pan123: return "Paste the value of authorToken from the web's localStorage"
        case .pan115: return "Must include UID, CID and SEID"
        case .c139: return "Must include authorization, or Os_SSo_Sid and RMKEY"
        case .guangya: return "Paste the access_token from the web's localStorage (password / SMS sign-in recommended instead)"
        case .ilanzou: return "Paste credentials in the form {\"appToken\":…,\"uuid\":…} (password sign-in recommended instead)"
        case .lanzou: return "Must include ylogin and phpdisk_info"
        case .aliyun: return "Paste the value (JSON) of token from the web's localStorage, or a refresh_token"
        case .onedrive: return "Use the \"Sign In\" button to sign in via Microsoft's official page"
        case .gdrive: return "Use the \"Sign In\" button to sign in via Google's official page"
        case .pikpak: return "Paste a refresh_token (password sign-in recommended instead)"
        case .cloud189: return "Must include COOKIE_LOGIN_USER (password sign-in recommended instead)"
        case .dropbox: return "Paste an access token, or authorize with the \"Sign In\" button"
        case .webdav: return "Enter the server address, username and password"
        case .bilibili: return "Must include SESSDATA"
        case .douyin: return "Must include sessionid"
        case .xiaohongshu: return "Must include web_session (the signed-in value)"
        case .pixiv: return "Sign in to pixiv.net in a desktop browser and copy the cookie; must include PHPSESSID"
        case .zhihu: return "Must include z_c0 and d_c0"
        case .yuanbao: return "Must include hy_user and hy_token"
        case .twitter, .instagram, .threads, .tiktok, .reddit, .facebook: return OverseasAccount.manualHint(self)
        }
    }

    var manualPlaceholder: String {
        switch self {
        case .xunlei, .pan123, .guangya, .ilanzou, .aliyun, .pikpak, .dropbox: return "Sign in with a desktop browser, then copy the login credentials from the developer tools"
        default: return "Sign in with a desktop browser, then copy the Cookie from the request headers"
        }
    }

    var symbol: String {
        switch self {
        case .quark: return "q.circle.fill"
        case .uc: return "u.circle.fill"
        case .baidu: return "b.circle.fill"
        case .xunlei: return "x.circle.fill"
        case .pan123: return "1.circle.fill"
        case .pan115: return "5.circle.fill"
        case .c139: return "m.circle.fill"
        case .guangya: return "g.circle.fill"
        case .ilanzou: return "y.circle.fill"
        case .lanzou: return "l.circle.fill"
        case .aliyun: return "a.circle.fill"
        case .onedrive: return "cloud.fill"
        case .gdrive: return "triangle.fill"
        case .pikpak: return "p.circle.fill"
        case .cloud189: return "t.circle.fill"
        case .dropbox: return "shippingbox.fill"
        case .webdav: return "server.rack"
        case .bilibili: return "play.tv.fill"
        case .douyin: return "music.note"
        case .xiaohongshu: return "book.closed.fill"
        case .pixiv: return "paintpalette.fill"
        case .zhihu: return "questionmark.bubble.fill"
        case .yuanbao: return "sparkles"
        case .twitter: return "at"
        case .instagram: return "camera.fill"
        case .threads: return "at"
        case .tiktok: return "music.note"
        case .reddit: return "bubble.left.and.bubble.right.fill"
        case .facebook: return "person.2.fill"
        }
    }

    /// GuangYa's and Lanzou Plus's web login states live in IndexedDB / encrypted storage that's hard to read, so only in-app password sign-in is offered.
    /// Pixiv's login page has reCAPTCHA; complete it in the page when it appears. Google / Apple account sign-in is blocked in embedded web pages, so a pixiv account and password are needed
    /// PikPak web sign-in requires a CAPTCHA and its credentials aren't in cookies, and WebDAV has no web page: both only use the in-app form
    var supportsWebLogin: Bool { ![.guangya, .ilanzou, .pikpak, .webdav, .dropbox].contains(self) && oauth == nil }

    /// Platforms that use the system sign-in page (OAuth): Microsoft / Google don't allow signing in inside embedded web pages
    var oauth: OAuthProvider? {
        switch self {
        case .onedrive: return .microsoft
        case .gdrive: return .google
        // nil when no App Key is configured, falling back to manually pasting a token
        case .dropbox: return OAuthProvider.dropbox
        default: return nil
        }
    }

    /// In-app password / SMS sign-in
    var passwordLogin: PasswordLogin? { PasswordLogins.provider(for: self) }

    /// Script injected after the login page loads: desktop layouts crop the form at phone width
    var loginPageScript: String? {
        switch self {
        case .xunlei: return LoginWebView.xunleiRenderFix
        case .xiaohongshu: return LoginWebView.viewportScript(width: 1280)
        // Only desktop login pages (115, 123, Lanzou Cloud) get their right half cut off at phone width and disable scrolling: scale to fit the page's actual width on one screen and restore scrolling and zoom
        case .pan115, .pan123, .lanzou, .zhihu, .aliyun, .douyin: return LoginWebView.fitToWidthScript
        default: return nil
        }
    }

    /// Platforms with in-app password sign-in whose web sign-in works poorly: tapping "Sign In" goes to password first
    var prefersPasswordLogin: Bool { [.ilanzou, .lanzou, .guangya, .pikpak, .cloud189].contains(self) && passwordLogin != nil }
}
