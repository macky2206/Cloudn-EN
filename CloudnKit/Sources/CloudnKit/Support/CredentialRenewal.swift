// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// Coordinates login credential renewal: the same credential renews only once at a time, and concurrent requests share the result.
/// Aliyun Drive, Xunlei and others issue a new refresh_token on every renewal and invalidate the old one immediately: if several requests renew with the old token at once,
/// all but the first fail and are misreported as "Login expired". Requests that read the old credential before renewal but arrive after it completes also use this result directly.
actor CredentialRenewal {
    static let shared = CredentialRenewal()
    /// How long renewal results are kept
    static let reuseWindow: TimeInterval = 120

    private var running: [String: Task<String, Error>] = [:]
    private var recent: [String: (value: String, at: Date)] = [:]
    private var validated: [String: String] = [:]

    private static func key(_ kind: AccountKind, _ s: String) -> String { kind.rawValue + "\n" + s }

    /// raw is the credential string saved before renewal; work renews and writes back, returning the new credential string. Failures aren't cached, so the next call renews again
    func renew(_ kind: AccountKind, raw: String, _ work: @escaping @Sendable () async throws -> String) async throws -> String {
        let key = Self.key(kind, raw)
        let now = Date()
        recent = recent.filter { now.timeIntervalSince($0.value.at) < Self.reuseWindow }
        if let done = recent[key] { return done.value }
        if let task = running[key] { return try await task.value }
        let task = Task { try await work() }
        running[key] = task
        do {
            let value = try await task.value
            running[key] = nil
            recent[key] = (value, Date())
            return value
        } catch {
            running[key] = nil
            throw error
        }
    }

    /// Login verification (before the credential is saved) already used the old refresh_token to renew: record the new credential so parsers reading the old one switch to it
    func recordValidated(_ kind: AccountKind, consumedRefreshToken: String, renewed: String) {
        guard !consumedRefreshToken.isEmpty else { return }
        validated[Self.key(kind, consumedRefreshToken)] = renewed
    }

    func validatedRenewal(_ kind: AccountKind, refreshToken: String) -> String? {
        validated[Self.key(kind, refreshToken)]
    }
}
