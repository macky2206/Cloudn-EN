// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import SwiftUI

extension View {
    /// Global toast: a capsule at the bottom that disappears after 2.5–8 seconds depending on text length (errors at least 4 seconds).
    /// Its window ignores touches (see ToastWindowPresenter), so there's no tap to dismiss
    func toastOverlay(_ toast: Binding<Toast?>, lift: CGFloat = 0) -> some View {
        overlay(alignment: .bottom) {
            if let t = toast.wrappedValue {
                HStack(spacing: 10) {
                    IconView(t.isError ? .warning : .check, size: 18)
                        .foregroundStyle(Color.claySoft)
                    Text(t.message)
                        .font(.subheadline)
                        .foregroundStyle(Color.paper)
                        .multilineTextAlignment(.leading)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 13)
                .background(Color.ink, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .floatingShadow()
                .padding(.horizontal, 24)
                .padding(.bottom, 64 + lift)
                .sensoryFeedback(t.isError ? .error : .success, trigger: t.id)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .id(t.id)
                .task(id: t.id) {
                    try? await Task.sleep(for: .seconds(Toast.duration(for: t)))
                    withAnimation { if toast.wrappedValue?.id == t.id { toast.wrappedValue = nil } }
                }
            }
        }
        .animation(.spring(duration: 0.35), value: toast.wrappedValue)
    }

    /// When a page has a floating action bar at the bottom (Download All, input box, etc.), register its height: while that page is shown, toasts are raised above the bar
    func liftsToast(_ height: CGFloat = 64) -> some View {
        modifier(ToastLift(height: height))
    }
}

private struct ToastLift: ViewModifier {
    let height: CGFloat
    @Environment(AppModel.self) private var app
    /// Registered per page: when going back, the new page may appear before the old one disappears, so each keeps its own entry without overwriting
    @State private var id = UUID()

    func body(content: Content) -> some View {
        content
            .onAppear { app.toastLifts[id] = height }
            .onDisappear { app.toastLifts[id] = nil }
    }
}

extension Toast {
    /// Duration: from 2.5 seconds, +0.06 seconds per character, up to 8 seconds; errors at least 4 seconds so there's time to read them
    static func duration(for toast: Toast) -> Double {
        let base = min(8, 2.5 + 0.06 * Double(toast.message.count))
        return toast.isError ? max(4, base) : base
    }
}
