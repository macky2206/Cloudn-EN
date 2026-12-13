// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import SwiftUI

/// Connect to a WebDAV server (Jianguoyun, NAS, OpenList, etc.): address + username + password, saved after verifying the root folder can be listed
struct WebDAVLoginView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var url = ""
    @State private var username = ""
    @State private var password = ""
    @State private var working = false
    @State private var error: String?
    @FocusState private var field: Field?

    enum Field: Hashable { case url, username, password }

    /// Addresses of common services; tap to fill in
    private let presets: [(String, String)] = [
        ("Jianguoyun (Nutstore)", "https://dav.jianguoyun.com/dav/"),
        ("OpenList / Alist", "http://192.168.1.2:5244/dav/"),
    ]

    private var canSubmit: Bool {
        !working && URL(string: url.trimmingCharacters(in: .whitespaces))?.scheme?.hasPrefix("http") == true && !username.isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Section {
                        TextField("Server address, e.g. https://dav.example.com/dav/", text: $url)
                            .keyboardType(.URL)
                            .textContentType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .focused($field, equals: .url)
                            .submitLabel(.next)
                            .onSubmit { field = .username }
                        TextField("Username", text: $username)
                            .textContentType(.username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .focused($field, equals: .username)
                            .submitLabel(.next)
                            .onSubmit { field = .password }
                        SecureField("Password / app password", text: $password)
                            .textContentType(.password)
                            .focused($field, equals: .password)
                            .submitLabel(.go)
                            .onSubmit { if canSubmit { submit() } }
                    } footer: {
                        Text("Jianguoyun requires generating an app password under Account Info › Security Options on its website. The address, username and password are stored only in this device's Keychain.")
                    }
                    Section("Common Addresses") {
                        ForEach(presets, id: \.1) { name, address in
                            Button {
                                url = address
                                field = .username
                            } label: {
                                LabeledContent(name) {
                                    Text(address).font(.footnote).foregroundStyle(Color.ink3).lineLimit(1)
                                }
                            }
                            .foregroundStyle(Color.ink)
                        }
                    }
                    if let error {
                        Section { Text(error).foregroundStyle(Color.clayInk) }
                    }
                }
                .listRowBackground(Color.surface)
            }
            .paperList()
            .navigationTitle("Connect WebDAV")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if working { Spinner() } else {
                        Button("Connect") { submit() }.disabled(!canSubmit)
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .onAppear { field = .url }
        }
        .interactiveDismissDisabled(working)
    }

    private func submit() {
        guard canSubmit else { return }
        working = true
        error = nil
        let credential = WebDAVResolver.makeCredential(url: url.trimmingCharacters(in: .whitespaces), username: username, password: password)
        Task {
            defer { working = false }
            if let name = await app.accounts.login(.webdav, cookie: credential) {
                app.show("Connected: \(name)")
                dismiss()
            } else {
                error = "Connection failed: check the address, username and password"
            }
        }
    }
}
