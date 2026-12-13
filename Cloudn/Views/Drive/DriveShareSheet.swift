// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import SwiftUI

/// Share settings: who can access, permission, expiry, password; copy the link after creating; existing share links are listed below and can be copied or revoked
struct DriveShareSheet: View {
    let manager: DriveManager
    let file: ShareFile
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var options = ShareOptions()
    @State private var usePassword = false
    @State private var existing: [DriveShareInfo] = []
    @State private var loadingExisting = false
    @State private var creating = false
    @State private var revoking: DriveShareInfo?

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Section {
                        if manager.shareAudienceOptions.count > 1 {
                            Picker("Who Can Access", selection: $options.audience) {
                                ForEach(manager.shareAudienceOptions) { Text($0.label).tag($0) }
                            }
                        }
                        if manager.shareRoleOptions.count > 1 {
                            Picker("Permission", selection: $options.role) {
                                ForEach(manager.shareRoleOptions) { Text($0.label).tag($0) }
                            }
                        }
                        if manager.shareExpiryOptions.count > 1 {
                            Picker("Expires", selection: $options.expiry) {
                                ForEach(manager.shareExpiryOptions) { Text($0.label).tag($0) }
                            }
                        }
                        if manager.supportsSharePassword {
                            Toggle("Set Password", isOn: $usePassword.animation())
                            if usePassword {
                                SecureField("Access password", text: $options.password)
                                    .textContentType(.newPassword)
                            }
                        }
                    } header: {
                        Text(file.name).textCase(nil).lineLimit(1)
                    } footer: {
                        if !manager.shareOptionsNote.isEmpty { Text(manager.shareOptionsNote) }
                    }

                    Section {
                        Button(action: create) {
                            HStack {
                                Label("Create Link and Copy", glyph: .link)
                                Spacer()
                                if creating { Spinner(size: 16) }
                            }
                        }
                        .disabled(creating || (usePassword && options.password.isEmpty))
                    }

                    if manager.supportsShareManagement {
                        Section {
                            if loadingExisting && existing.isEmpty {
                                HStack { Spinner(size: 16); Text("Loading…").foregroundStyle(Color.ink3) }
                            } else if existing.isEmpty {
                                Text("No share links yet").foregroundStyle(Color.ink3)
                            }
                            ForEach(existing) { share in row(share) }
                        } header: {
                            Text("Existing Shares")
                        } footer: {
                            Text("After revoking, people with this link can no longer open it.")
                        }
                    }
                }
                .listRowBackground(Color.surface)
            }
            .scrollContentBackground(.hidden)
            .background(Color.paper)
            .navigationTitle("Share")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
            .task { await loadExisting() }
            // Use a centered alert: a confirmation menu in a form page pops up as a bubble next to the top toolbar
            .alert("Revoke this share link?", isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } }),
                   presenting: revoking) { share in
                Button("Revoke Share", role: .destructive) { revoke(share) }
                Button("Keep", role: .cancel) {}
            } message: { share in
                if let folder = share.inheritedFrom {
                    Text("This share comes from the parent folder \"\(folder)\"; after revoking, that folder and all files in it are no longer public via link.")
                } else {
                    Text("After revoking, people with this link can no longer open it.")
                }
            }
            .onAppear {
                if let first = manager.shareExpiryOptions.first { options.expiry = first }
            }
        }
    }

    private func row(_ share: DriveShareInfo) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(share.url).font(.footnote).foregroundStyle(Color.ink).lineLimit(1).truncationMode(.middle)
            let details = [share.audience, share.role, share.expires.isEmpty ? "Never expires" : "Expires \(share.expires)",
                           share.hasPassword ? "Password" : nil].compactMap { $0 }
            Text(details.joined(separator: " · ")).font(.caption).foregroundStyle(Color.ink3)
            if let folder = share.inheritedFrom {
                Text("From parent folder \"\(folder)\"").font(.caption).foregroundStyle(Color.clayInk)
            }
        }
        .contentShape(Rectangle())
        .contextMenu {
            Button { Clipboard.copy(share.url); app.show("Link copied") } label: { Label("Copy Link", glyph: .link) }
            Button(role: .destructive) { revoking = share } label: { Label("Revoke Share", glyph: .trash) }
        }
        .swipeActions {
            Button { revoking = share } label: { Label("Revoke", glyph: .trash) }.tint(Color.swipeDestructive)
            Button { Clipboard.copy(share.url); app.show("Link copied") } label: { Label("Copy", glyph: .link) }.tint(Color.swipeNeutral)
        }
    }

    private func loadExisting() async {
        guard manager.supportsShareManagement else { return }
        loadingExisting = true
        defer { loadingExisting = false }
        do {
            existing = try await manager.existingShares(file)
        } catch {
            app.show(error.localizedDescription, error: true)
        }
    }

    private func create() {
        guard !creating else { return }
        creating = true
        var chosen = options
        if !usePassword { chosen.password = "" }
        Task {
            defer { creating = false }
            do {
                let link = try await manager.createShare([file], options: chosen)
                Clipboard.copy(link.text)
                app.show(chosen.password.isEmpty ? "Share link copied" : "Share link and password copied")
                await loadExisting()
            } catch {
                app.show(error.localizedDescription, error: true)
            }
        }
    }

    private func revoke(_ share: DriveShareInfo) {
        Task {
            do {
                try await manager.revokeShare(file, id: share.id)
                existing.removeAll { $0.id == share.id }
                app.show("Share revoked")
            } catch {
                app.show(error.localizedDescription, error: true)
            }
        }
    }
}
