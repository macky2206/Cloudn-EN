// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import SwiftUI

struct BrowserHistoryView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var confirmingClear = false
    let openPage: (String) -> Void

    var body: some View {
        @Bindable var settings = app.settings
        let visits = app.browserHistory.visits.filter {
            query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) ||
                $0.address.localizedCaseInsensitiveContains(query)
        }
        NavigationStack {
            List {
                Section {
                    Toggle("Save Browsing History", isOn: $settings.saveBrowserHistory)
                } footer: {
                    Text("Cloudn keeps up to 100 recent pages on this device. Turning this off keeps existing history.")
                }
                if app.browserHistory.saveFailed {
                    Text("History changes couldn’t be saved. Older entries may return when you reopen Cloudn.")
                        .foregroundStyle(.red)
                }
                if visits.isEmpty {
                    Text(query.isEmpty ? "No browsing history" : "No matching pages")
                        .foregroundStyle(Color.ink2)
                }
                ForEach(visits) { visit in
                    Button {
                        dismiss()
                        openPage(visit.address)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(visit.title).foregroundStyle(Color.ink).lineLimit(2)
                            Text(visit.address).lineLimit(1).truncationMode(.middle)
                            Text(visit.date.formatted(date: .abbreviated, time: .shortened))
                        }
                        .font(.subheadline)
                        .foregroundStyle(Color.ink2)
                    }
                }
                .onDelete { offsets in
                    app.browserHistory.remove(Set(offsets.map { visits[$0].address }))
                }
            }
            .paperList()
            .navigationTitle("History")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "Search history")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Clear All", role: .destructive) { confirmingClear = true }
                        .disabled(app.browserHistory.visits.isEmpty)
                }
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
            .alert("Clear all browsing history?", isPresented: $confirmingClear) {
                Button("Clear All", role: .destructive) { app.browserHistory.clear() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Bookmarks, Resolve recents and website data will stay on this device.")
            }
        }
    }
}
