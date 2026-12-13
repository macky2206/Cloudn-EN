// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import SwiftUI
import UniformTypeIdentifiers

/// Speed limit steps (KB/s, 0 is unlimited)
enum SpeedLimitOption: Int, CaseIterable, Identifiable {
    case unlimited = 0, k512 = 512, m1 = 1024, m2 = 2048, m5 = 5120, m10 = 10240, m20 = 20480

    var id: Int { rawValue }
    var title: String { rawValue == 0 ? "Unlimited" : ByteFormat.speed(Double(rawValue) * 1024) }
}

/// Per-platform override of connections per task (key is the download source, i.e. the platform display name)
struct PlatformConnectionsView: View {
    @Environment(AppModel.self) private var app

    private var sources: [String] {
        SharePlatform.allCases.map(\.displayName) + VideoPlatform.allCases.map(\.displayName) + ["GitHub", "Direct link"]
    }

    var body: some View {
        Form {
            Group {
                Section {
                    ForEach(sources, id: \.self) { source in
                        Picker(source, selection: binding(source)) {
                            Text("Default (\(DownloadSettings().connections(for: source)))").tag(0)
                            ForEach(1...16, id: \.self) { Text("\($0)").tag($0) }
                        }
                    }
                } footer: {
                    Text("How many connections each task opens at once; more is faster. Default is \(DownloadSettings().connectionsPerTask); Baidu and 115 are sensitive to concurrency and default to at most 2. Lower it if you hit 403s or frequent failures.")
                }
            }
            .listRowBackground(Color.surface)
        }
        .paperList()
        .navigationTitle("Connections per Platform")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func binding(_ source: String) -> Binding<Int> {
        Binding(
            get: { app.settings.connectionsBySource[source] ?? 0 },
            set: { value in
                if value == 0 { app.settings.connectionsBySource[source] = nil } else { app.settings.connectionsBySource[source] = value }
            }
        )
    }
}

