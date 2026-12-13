// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import SwiftUI

/// Settings: in-app network proxy (HTTP / SOCKS5)
struct NetworkProxyView: View {
    @Environment(AppModel.self) private var app
    @State private var host = ""
    @State private var port = ""
    @State private var testing = false
    /// Test result: milliseconds on success, error description on failure
    @State private var result: Result<Int, TestFailure>?

    struct TestFailure: Error { let message: String }

    var body: some View {
        @Bindable var settings = app.settings
        Form {
            Group {
                Section {
                    Toggle("Use Proxy", isOn: $settings.proxyEnabled)
                    if settings.proxyEnabled {
                        Picker("Type", selection: $settings.proxyKind) {
                            ForEach(NetworkProxy.Kind.allCases) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        LabeledContent("Host") {
                            TextField("127.0.0.1", text: $host)
                                .multilineTextAlignment(.trailing)
                                .font(.mono)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .keyboardType(.URL)
                                .onSubmit(commit)
                        }
                        LabeledContent("Port") {
                            // The number pad has no return key: save automatically after typing pauses briefly (see task(id: port) below)
                            TextField("7890", text: $port)
                                .multilineTextAlignment(.trailing)
                                .font(.mono)
                                .keyboardType(.numberPad)
                        }
                    }
                } footer: {
                    Text("When off, follows the system network (including VPN and system proxy). When on, resolving, downloads, uploads and web logins all use this proxy; open web pages need reopening, and background downloads take effect after reopening the app. Magnet (BT) doesn't use this proxy.")
                }

                if settings.proxyEnabled {
                    Section {
                        Button {
                            Task { await test() }
                        } label: {
                            HStack {
                                Text(testing ? "Testing…" : "Test Connection")
                                Spacer()
                                if testing {
                                    Spinner(size: 18)
                                } else if let result {
                                    switch result {
                                    case .success(let ms): Text("GitHub \(ms) ms").font(.figures).foregroundStyle(Color.success)
                                    case .failure(let f): Text(f.message).font(.footnote).foregroundStyle(Color.clayInk).lineLimit(2)
                                    }
                                }
                            }
                        }
                        .disabled(testing || draft == nil)
                    } footer: {
                        if draft == nil { Text("Enter a host and port (1–65535) to test.") }
                    }
                }
            }
            .listRowBackground(Color.surface)
        }
        .scrollContentBackground(.hidden)
        .readableWidth()
        .background(Color.paper)
        .navigationTitle("Network Proxy")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            host = app.settings.proxyHost
            port = String(app.settings.proxyPort)
        }
        .onDisappear(perform: commit)
        .onChange(of: app.settings.proxyKind) { result = nil }
        .onChange(of: host) { result = nil }
        .onChange(of: port) { result = nil }
        .task(id: port) {
            // Write the port to settings 0.8 seconds after typing stops (writing every keystroke would rebuild network sessions repeatedly)
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            commitPort()
        }
    }

    private var draft: NetworkProxy? {
        let p = NetworkProxy(kind: app.settings.proxyKind, host: host.trimmingCharacters(in: .whitespaces), port: Int(port) ?? 0)
        return p.isValid ? p : nil
    }

    /// Write host and port to settings once editing finishes (writing every keystroke would rebuild network sessions repeatedly)
    private func commit() {
        let trimmed = host.trimmingCharacters(in: .whitespaces)
        if trimmed != app.settings.proxyHost { app.settings.proxyHost = trimmed }
        commitPort()
    }

    private func commitPort() {
        if let p = Int(port), (1...65535).contains(p), p != app.settings.proxyPort { app.settings.proxyPort = p }
    }

    private func test() async {
        commit()
        testing = true
        defer { testing = false }
        let start = Date()
        do {
            let r = try await HTTPClient.shared.send(HTTPRequest(url: "https://github.com", method: "HEAD", timeout: 10))
            if r.status < 500 {
                result = .success(Int(Date().timeIntervalSince(start) * 1000))
            } else {
                result = .failure(TestFailure(message: "HTTP \(r.status)"))
            }
        } catch {
            result = .failure(TestFailure(message: "Connection failed: \(error.localizedDescription)"))
        }
    }
}
