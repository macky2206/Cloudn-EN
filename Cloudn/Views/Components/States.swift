// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import SwiftUI

/// Empty / error state card: outline icon + serif title + description, with an optional next-step button
struct EmptyStateCard: View {
    let icon: Icon
    let title: String
    var detail: String?
    var actionTitle: String?
    var action: (() -> Void)?

    var body: some View {
        VStack(spacing: 8) {
            IconView(icon, size: 26).foregroundStyle(Color.ink3)
            Text(title).font(.cardTitle).foregroundStyle(Color.ink)
            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(Color.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(PillButtonStyle(kind: .secondary, height: 38))
                    .padding(.top, 6)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .padding(.horizontal, 20)
        .card()
    }

    /// Remove row background and insets when placed in a List / Form
    func inList() -> some View {
        self
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
            .listRowSeparator(.hidden)
    }
}

/// Spinner for toolbars, inline and full-page loading. Angle is computed from time rather than repeatForever, so it doesn't drift inside lists
struct Spinner: View {
    var size: CGFloat = 20
    /// Use the current foreground color (when inside a filled button) instead of the accent color
    var usesForeground = false

    var body: some View {
        TimelineView(.animation) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            Circle()
                .trim(from: 0, to: 0.72)
                .stroke(usesForeground ? AnyShapeStyle(.foreground) : AnyShapeStyle(.tint),
                        style: StrokeStyle(lineWidth: max(1.6, size * 0.1), lineCap: .round))
                .rotationEffect(.degrees(t.truncatingRemainder(dividingBy: 0.9) / 0.9 * 360))
        }
        .frame(width: size, height: size)
        .accessibilityLabel("Loading")
    }
}
