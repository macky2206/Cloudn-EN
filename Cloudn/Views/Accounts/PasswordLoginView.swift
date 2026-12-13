// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import SwiftUI

/// In-app account password / SMS code login (GuangYa, Xunlei, 123, Lanzou Cloud, Lanzou Plus)
struct PasswordLoginView: View {
    let kind: AccountKind
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

    enum Mode: String, CaseIterable, Identifiable {
        case password = "Password", sms = "SMS Code"
        var id: String { rawValue }
    }

    @State private var mode: Mode = .password
    @State private var account = ""
    @State private var password = ""
    @State private var phone = ""
    @State private var code = ""
    @State private var challenge: SMSChallenge?
    @State private var countdown = 0
    @State private var working = false
    @State private var error: String?
    @State private var verification: VerificationItem?
    @FocusState private var field: Field?

    enum Field: Hashable { case account, password, phone, code }

    struct VerificationItem: Identifiable {
        let id = UUID()
        let challenge: LoginVerificationRequired
    }

    private var provider: PasswordLogin? { kind.passwordLogin }

    var body: some View {
        NavigationStack {
            Form {
                if provider?.supportsSMS == true {
                    Section {
                        Picker("Sign-in Method", selection: $mode) {
                            ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets())
                    }
                }
                Group {
                    switch mode {
                    case .password:
                        Section {
                            TextField(provider?.accountHint ?? "Account", text: $account)
                                .textContentType(.username)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .focused($field, equals: .account)
                                .submitLabel(.next)
                                .onSubmit { field = .password }
                            SecureField("Password", text: $password)
                                .textContentType(.password)
                                .focused($field, equals: .password)
                                .submitLabel(.go)
                                .onSubmit { if !account.isEmpty && !password.isEmpty { submit() } }
                        } footer: {
                            Text("The password is used only for this sign-in and isn't saved.")
                        }
                    case .sms:
                        Section {
                            TextField("Phone number", text: $phone)
                                .keyboardType(.phonePad)
                                .textContentType(.telephoneNumber)
                                .focused($field, equals: .phone)
                            HStack {
                                TextField("Code", text: $code)
                                    .keyboardType(.numberPad)
                                    .textContentType(.oneTimeCode)
                                    .focused($field, equals: .code)
                                Button(countdown > 0 ? "\(countdown)s" : (challenge == nil ? "Get Code" : "Resend")) { sendCode() }
                                    .disabled(phone.isEmpty || countdown > 0 || working)
                                    .buttonStyle(.borderless)
                            }
                        } footer: {
                            if let challenge { Text(challenge.message) }
                        }
                    }
                    if let error {
                        Section { Label(error, glyph: .warning).foregroundStyle(Color.clayInk) }
                    }
                }
                .listRowBackground(Color.surface)
            }
            .paperList()
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                // The number pad has no return key: provide a "Done" to dismiss the keyboard
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { field = nil }
                }
            }
            .navigationTitle("Sign in to \(kind.displayName)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if working { Spinner() } else {
                        Button("Sign In") { submit() }
                            .disabled(mode == .password ? (account.isEmpty || password.isEmpty) : (challenge == nil || code.isEmpty))
                    }
                }
            }
            .sheet(item: $verification) { item in
                LoginVerifyView(challenge: item.challenge) { ok in
                    if ok {
                        // The device passed verification: sign in again automatically
                        submit()
                    } else {
                        error = "Security verification wasn't completed; you can also sign in with an SMS code instead"
                    }
                }
            }
            // Switched sign-in method: the previous method's error message is no longer relevant
            .onChange(of: mode) { error = nil }
            .task(id: countdown > 0) {
                while countdown > 0 {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    countdown -= 1
                }
            }
        }
        // Don't allow swiping down to close while signing in (the page would be gone when the result returns, with no message)
        .interactiveDismissDisabled(working)
    }

    private func sendCode() {
        guard let provider, !working else { return }
        error = nil
        working = true
        Task {
            defer { working = false }
            do {
                challenge = try await provider.sendSMS(phone: phone)
                countdown = 60
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func submit() {
        // The keyboard's "Go" and the toolbar's "Sign In" may fire back to back: don't submit again while the previous one is still running
        guard let provider, !working else { return }
        error = nil
        working = true
        Task {
            defer { working = false }
            do {
                let credential: String
                switch mode {
                case .password: credential = try await provider.login(account: account, password: password)
                case .sms:
                    guard let challenge else { return }
                    credential = try await provider.loginSMS(challenge, code: code)
                }
                if let name = await app.accounts.login(kind, cookie: credential) {
                    app.show("Signed in: \(name)")
                    dismiss()
                } else {
                    error = "Signed in, but credential verification failed; try again later"
                }
            } catch let challenge as LoginVerificationRequired {
                verification = VerificationItem(challenge: challenge)
            } catch {
                // Tianyi Cloud new devices require SMS second verification: switch to the SMS page automatically and send a code to the linked phone
                if kind == .cloud189, mode == .password, error.localizedDescription.contains("verify the new device") {
                    phone = account
                    mode = .sms
                    Task { @MainActor in sendCode() }
                    return
                }
                self.error = error.localizedDescription
            }
        }
    }
}
