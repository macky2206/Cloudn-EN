// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import SwiftUI

struct AdExceptionsView: View {
    @Environment(AppModel.self) private var app
    @State private var input = ""
    @FocusState private var editing: Bool

    var body: some View {
        let hosts = app.settings.adExceptions.sorted()
        let host = BrowserAdBlock.exceptionHost(input)
        Form {
            Section {
                TextField("example.com or website URL", text: $input)
                    .focused($editing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .submitLabel(.done)
                    .onSubmit { add(host) }
                Button("Add Website") { add(host) }
                    .disabled(host == nil || hosts.contains(host ?? ""))
            } header: {
                Text("Allow Ads on a Website")
            } footer: {
                if let host {
                    Text(hosts.contains(host) ? "\(host) is already on the list." : "Allow ads on \(host) only.")
                } else if !input.isEmpty {
                    Text("Enter a valid website, such as video.example.com.")
                } else {
                    Text("Only the exact hostname is saved. Add subdomains separately.")
                }
            }
            .listRowBackground(Color.surface)

            Section("Allowed Websites") {
                if hosts.isEmpty {
                    Text("No website exceptions").foregroundStyle(Color.ink2)
                }
                ForEach(hosts, id: \.self) { website in
                    HStack {
                        Text(website)
                        Spacer()
                        Button(role: .destructive) {
                            app.settings.adExceptions.remove(website)
                        } label: {
                            Image(systemName: "minus.circle").frame(width: 44, height: 44)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove \(website)")
                    }
                }
                .onDelete { offsets in
                    app.settings.adExceptions.subtract(offsets.map { hosts[$0] })
                }
            }
            .listRowBackground(Color.surface)
        }
        .scrollContentBackground(.hidden)
        .readableWidth()
        .background(Color.paper)
        .navigationTitle("Website Exceptions")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func add(_ host: String?) {
        guard let host, app.settings.adExceptions.insert(host).inserted else { return }
        input = ""
        editing = false
    }
}
