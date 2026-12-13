// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import SwiftUI
import UniformTypeIdentifiers

/// Export: set a passphrase → generate an encrypted backup file → share / save to Files
struct AuthExportView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var passphrase = ""
    @State private var confirm = ""
    @State private var file: URL?
    @State private var error: String?
    /// Deriving the key and encrypting (200,000 PBKDF2 rounds, computed in the background)
    @State private var generating = false

    private var canGenerate: Bool {
        passphrase.count >= 6 && passphrase == confirm && !app.accounts.accounts.isEmpty && !generating
    }

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Section {
                        SecureField("Passphrase", text: $passphrase)
                            .submitLabel(.next)
                        SecureField("Enter again", text: $confirm)
                            .submitLabel(.done)
                            .onSubmit { if canGenerate && file == nil { generate() } }
                    } footer: {
                        Text("Login credentials for \(app.accounts.accounts.count + app.accounts.extras.values.reduce(0) { $0 + $1.count }) accounts will be exported. Importing requires the same passphrase, so remember it.")
                    }
                    if let error { Section { Label(error, glyph: .warning).foregroundStyle(Color.clayInk) } }
                    if let file {
                        Section {
                            ShareLink(item: file) { Label("Share / Save to Files", glyph: .share) }
                        } footer: {
                            Text(file.lastPathComponent)
                        }
                    } else {
                        Section {
                            Button { generate() } label: {
                                HStack(spacing: 8) {
                                    Text(generating ? "Generating…" : "Generate Backup File")
                                    if generating { Spinner(size: 16) }
                                }
                            }
                            .disabled(!canGenerate)
                        } footer: {
                            // Explain why the button is disabled
                            if !confirm.isEmpty && passphrase != confirm {
                                Text("The passphrases don't match").foregroundStyle(Color.clayInk)
                            } else if !passphrase.isEmpty && passphrase.count < 6 {
                                Text("Passphrase must be at least 6 characters").foregroundStyle(Color.clayInk)
                            } else {
                                Text("Passphrase must be at least 6 characters")
                            }
                        }
                    }
                }
                .listRowBackground(Color.surface)
            }
            .paperList()
            .navigationTitle("Export Login Credentials")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
        // Changing either passphrase means the previously generated file no longer matches: discard and delete it, requiring regeneration
        .onChange(of: passphrase) { discardFile() }
        .onChange(of: confirm) { discardFile() }
        // Don't leave the backup file in the temp directory on this device
        .onDisappear { discardFile() }
    }

    private func generate() {
        guard canGenerate else { return }
        generating = true
        let accounts = app.accounts.accounts, extras = app.accounts.extras, secret = passphrase
        Task {
            defer { generating = false }
            do {
                let url = try await Task.detached(priority: .userInitiated) {
                    try AuthBackup.writeTemporaryFile(try AuthBackup.export(accounts, extras: extras, passphrase: secret))
                }.value
                // The passphrase changed again during generation: this one is void
                guard secret == passphrase, secret == confirm else {
                    try? FileManager.default.removeItem(at: url)
                    return
                }
                file = url
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func discardFile() {
        guard let file else { return }
        try? FileManager.default.removeItem(at: file)
        self.file = nil
    }
}

/// Import: pick a file → enter the passphrase → decrypt and overwrite accounts for the same platforms
struct AuthImportView: View {
    let data: Data
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var passphrase = ""
    @State private var error: String?
    @State private var working = false

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Section {
                        SecureField("Passphrase set when backing up", text: $passphrase)
                            .submitLabel(.go)
                            .onSubmit { if !passphrase.isEmpty && !working { Task { await restore() } } }
                    } footer: {
                        Text("Importing overwrites signed-in accounts for the same platforms on this device.")
                    }
                    if let error { Section { Label(error, glyph: .warning).foregroundStyle(Color.clayInk) } }
                    Section {
                        Button { Task { await restore() } } label: {
                            HStack(spacing: 8) {
                                Text(working ? "Importing…" : "Import")
                                if working { Spinner(size: 16) }
                            }
                        }
                        .disabled(passphrase.isEmpty || working)
                    }
                }
                .listRowBackground(Color.surface)
            }
            .paperList()
            .navigationTitle("Import Login Credentials")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }

    private func restore() async {
        working = true
        defer { working = false }
        do {
            // 200,000 PBKDF2 rounds, computed in the background
            let fileData = self.data, secret = self.passphrase
            let restored = try await Task.detached { try AuthBackup.decrypt(fileData, passphrase: secret) }.value
            await app.accounts.restore(restored.accounts, extras: restored.extras)
            app.show("Imported \(restored.count) accounts")
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
