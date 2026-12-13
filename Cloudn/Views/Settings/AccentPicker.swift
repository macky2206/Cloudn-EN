// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import SwiftUI

/// Accent color: preset swatches + the system color picker (any hue / saturation / brightness)
struct AccentPicker: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Accent Color")
            HStack(spacing: 0) {
                ForEach(AppSettings.accentPresets, id: \.hex) { preset in
                    let selected = app.settings.accentHex == preset.hex
                    Button { app.settings.accentHex = preset.hex } label: {
                        // Swatches show the color actually applied (those with too little contrast in light mode are darkened automatically)
                        Circle()
                            .fill(Color(uiColor: AppSettings.accentUIColor(hex: preset.hex) ?? UIColor(named: "AccentColor") ?? .systemOrange))
                            .frame(width: 28, height: 28)
                            .overlay {
                                Circle().strokeBorder(Color.ink, lineWidth: selected ? 2 : 0).padding(-4)
                            }
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(preset.name)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
                ColorPicker("Custom", selection: Binding(
                    get: { app.settings.accentColor },
                    set: { app.settings.accentHex = $0.hexString }
                ), supportsOpacity: false)
                .labelsHidden()
                .frame(maxWidth: .infinity, minHeight: 44)
            }
            .padding(.vertical, 2)
            .sensoryFeedback(.selection, trigger: app.settings.accentHex)
        }
    }
}
