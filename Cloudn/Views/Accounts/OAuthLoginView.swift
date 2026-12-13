// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import AuthenticationServices
import CloudnKit
import SwiftUI

/// Microsoft / Google account login: OAuth via the system auth page (ASWebAuthenticationSession), since both block embedded web views.
/// After getting the authorization code, exchange it for tokens and verify/save like a regular account (parsers renew tokens automatically afterwards)
struct OAuthLoginView: View {
    let kind: AccountKind
    let provider: OAuthProvider
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var working = false
    @State private var errorText: String?
    @State private var started = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Spacer()
                PlatformTile(mark: .account(kind), size: 64)
                VStack(spacing: 8) {
                    Text("Sign in to \(kind.displayName)").font(.cardTitle).foregroundStyle(Color.ink)
                    Text("Opens the official \(provider.name) sign-in page. Cloudn only gets permission to access files and never sees your password.")
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(Color.ink2)
                }
                if let errorText {
                    Text(errorText)
                        .font(.footnote)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(Color.clayInk)
                }
                Button {
                    Task { await start() }
                } label: {
                    HStack(spacing: 8) {
                        if working { Spinner(size: 16) }
                        Text(working ? "Signing in…" : "Sign in with \(provider.name)")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(PillButtonStyle(kind: .primary, height: 50))
                .disabled(working)
                Spacer()
                Text(kind.benefit).font(.footnote).foregroundStyle(Color.ink3).multilineTextAlignment(.center)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.paper)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .task {
                // Show the system sign-in page right away to save a tap
                guard !started else { return }
                started = true
                await start()
            }
        }
    }

    private func start() async {
        guard !working else { return }
        working = true
        errorText = nil
        defer { working = false }
        let request = provider.makeRequest()
        do {
            let callback = try await OAuthWebSession.authenticate(url: request.url, scheme: provider.callbackScheme)
            let code = try provider.code(from: callback, request: request)
            let credential = try await provider.exchange(code: code, request: request)
            guard let name = await app.accounts.login(kind, cookie: credential.serialized) else {
                errorText = "Signed in, but account verification failed. Please try again"
                return
            }
            app.show("Signed in to \(kind.displayName) · \(name)")
            dismiss()
        } catch is CancellationError {
        } catch {
            errorText = error.localizedDescription
        }
    }
}

/// async wrapper for ASWebAuthenticationSession: returns the callback URL; throws CancellationError when the user closes the sign-in page
@MainActor
enum OAuthWebSession {
    private final class Anchor: NSObject, ASWebAuthenticationPresentationContextProviding {
        func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).first { $0.isKeyWindow }
                ?? ASPresentationAnchor()
        }
    }

    private static let anchor = Anchor()
    /// The session must be held until it finishes, or it's released when it leaves scope and the sign-in page closes immediately
    private static var current: ASWebAuthenticationSession?

    static func authenticate(url: URL, scheme: String) async throws -> URL {
        try await withCheckedThrowingContinuation { cont in
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme) { callback, error in
                Task { @MainActor in current = nil }
                if let callback {
                    cont.resume(returning: callback)
                } else if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                    cont.resume(throwing: CancellationError())
                } else {
                    cont.resume(throwing: CloudnError("Couldn't open the sign-in page: \(error?.localizedDescription ?? "unknown error")"))
                }
            }
            session.presentationContextProvider = anchor
            // Don't share Safari's login state: you can pick an account every time, and adding a second account won't reuse the first
            session.prefersEphemeralWebBrowserSession = true
            current = session
            if !session.start() {
                current = nil
                cont.resume(throwing: CloudnError("Couldn't open the sign-in page"))
            }
        }
    }
}
