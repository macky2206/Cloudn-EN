// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import SwiftUI

/// Multiple accounts on one platform: set as primary, sign out a single account, add an account
struct AccountListView: View {
    let kind: AccountKind
    let onAdd: (AccountKind) -> Void
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var removing: Int?

    var body: some View {
        let list = app.accounts.list(kind)
        NavigationStack {
            List {
                Section {
                        if list.isEmpty {
                            Text("No signed-in accounts yet").font(.subheadline).foregroundStyle(Color.ink3)
                                .listRowBackground(Color.surface)
                        }
                        ForEach(Array(list.enumerated()), id: \.offset) { index, account in
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(account.nickname).foregroundStyle(Color.ink)
                                    Text("Updated \(account.updatedAt.formatted(date: .numeric, time: .shortened))")
                                        .font(.caption).foregroundStyle(Color.ink3)
                                }
                                Spacer()
                                if index == 0 {
                                    Text("Primary").font(.caption.weight(.medium)).foregroundStyle(.tint)
                                }
                            }
                            // Each account is its own rounded card: the whole card moves when swiping left, so no square row background shows on the right
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                            .background(Color.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay { RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.hairline, lineWidth: 1) }
                            .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                            // Not the destructive role: it triggers the list delete animation, dismissing the confirmation as soon as it appears
                            .swipeActions(allowsFullSwipe: false) {
                                Button { removing = index } label: { Label("Sign Out", systemImage: "rectangle.portrait.and.arrow.right") }
                                    .tint(Color.swipeDestructive)
                                if index > 0 {
                                    Button { Task { await app.accounts.makePrimary(index, for: kind) } } label: { Label("Set as Primary", glyph: .star) }
                                        .tint(Color.swipeNeutral)
                                }
                            }
                            .contextMenu {
                                if index > 0 {
                                    Button { Task { await app.accounts.makePrimary(index, for: kind) } } label: { Label("Set as Primary", glyph: .star) }
                                }
                                Button(role: .destructive) { removing = index } label: { Label("Sign Out of This Account", systemImage: "rectangle.portrait.and.arrow.right") }
                            }
                            .rowDialog("Sign out of this account?", isPresented: presenting($removing) { $0 == index }, message: "This account's login credentials saved on this device will be deleted") {
                                Button("Sign Out", role: .destructive) { Task { await app.accounts.remove(index, for: kind) } }
                            }
                        }
                    } footer: {
                        Text("Resolving, saving to drive and drive management use the primary account; with \"Multi-account Downloads\" on, batch downloads rotate through all accounts.")
                    }
                Section {
                    Button { onAdd(kind) } label: { Label("Add Account", glyph: .user) }
                        .listRowBackground(Color.surface)
                }
            }
            .paperList()
            .navigationTitle("\(kind.displayName) Accounts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
