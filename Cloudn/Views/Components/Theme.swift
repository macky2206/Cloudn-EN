// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import SwiftUI
import UIKit

// MARK: - Colors: paper and clay

/// Dynamic color with light / dark values
private func dynamic(_ light: UInt32, _ dark: UInt32) -> Color {
    Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(hex: dark) : UIColor(hex: light) })
}

extension UIColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    /// Body ink color (for UIKit views, same value as Color.ink)
    static let cloudnInk = UIColor { $0.userInterfaceStyle == .dark ? UIColor(hex: 0xEDEAE3) : UIColor(hex: 0x1F1E1B) }
}

extension Color {
    /// Page background
    static let paper = dynamic(0xF7F5EF, 0x161513)
    /// Card
    static let surface = dynamic(0xFFFEFB, 0x23221F)
    /// Weak fill for icon backgrounds, input fields, etc.
    static let fillMuted = dynamic(0xEFEBE2, 0x2E2C28)
    /// 1pt hairline
    static let hairline = dynamic(0xE3DED3, 0x3A3833)
    /// Divider inside cards (lighter than the outer border)
    static let divider = dynamic(0xECE8DE, 0x302E2A)
    /// Base track of progress bars / rings: one step darker than the hairline, visible on cards; accent progress still has 3:1+ against it
    static let track = dynamic(0xD6CFC2, 0x4A4740)
    static let ink = dynamic(0x1F1E1B, 0xEDEAE3)
    static let ink2 = dynamic(0x66625A, 0xA8A397)
    /// Tertiary text: contrast against paper and card backgrounds is at least 4.5:1 in both appearances
    static let ink3 = dynamic(0x736E66, 0x8F8A80)
    /// Video platform icon background (light clay)
    static let claySoft = dynamic(0xF2E2D7, 0x3A2A22)
    static let clayInk = dynamic(0x8E3F22, 0xF0A383)
    /// Background of swipe action buttons: the system draws white text on it, so it must be dark enough in both modes (clayInk / ink2 are too light in dark mode for white text)
    static let swipeDestructive = dynamic(0x8E3F22, 0x9A4A2A)
    static let swipeNeutral = dynamic(0x66625A, 0x5A554C)
    static let swipePositive = dynamic(0x3F7D52, 0x3E7350)
    static let success = dynamic(0x3F7D52, 0x7FB38E)
}

// MARK: - Fonts

extension Font {
    /// Serif titles (bundled Source Han Serif subset, follows Dynamic Type)
    static func serif(_ size: CGFloat, relativeTo style: Font.TextStyle = .title2) -> Font {
        .custom(Typeface.serifName, size: size, relativeTo: style)
    }

    static let pageTitle = Font.serif(30, relativeTo: .largeTitle)
    static let cardTitle = Font.serif(19, relativeTo: .title3)
    /// Strings copied "verbatim" like links, access codes, direct links, hashes and branch names. Not for numbers: monospaced fonts space Chinese very loosely
    static let mono = Font.system(.footnote, design: .monospaced)
    static let monoSmall = Font.system(.caption, design: .monospaced)
    /// Sizes, speeds, durations, counts: system font + monospaced digits (no jumping when they change), with normal spacing next to Chinese
    static let figures = Font.footnote.monospacedDigit()
    static let figuresSmall = Font.caption.monospacedDigit()
}

enum Typeface {
    static let serifName = "NotoSerifSC-SemiBold"

    /// Navigation bar titles also use the serif
    static func applyNavigationBarFonts() {
        guard let large = UIFont(name: serifName, size: 30), let inline = UIFont(name: serifName, size: 17) else { return }
        let metrics = UIFontMetrics(forTextStyle: .largeTitle)
        let bar = UINavigationBar.appearance()
        bar.largeTitleTextAttributes = [.font: metrics.scaledFont(for: large)]
        bar.titleTextAttributes = [.font: UIFontMetrics(forTextStyle: .headline).scaledFont(for: inline)]
    }
}

// MARK: - Icons

enum Icon: String {
    case link, arrowUp = "arrow-up", plus, paste, download, folder, file, video, image, music, archive, doc, text, cloud, star
    case save, user, gear, search, clock, check, checkCircle = "check-circle", chevronRight = "chevron-right", pause, play
    case close, trash, lock, refresh, pencil, folderPlus = "folder-plus", move, share, eye, warning, filter, branch, tag, more, magnet
}

extension Image {
    /// In-app line icons (template rendering, follows the foreground color)
    init(icon: Icon) { self.init("i.\(icon.rawValue)") }
}

/// Line icon with a uniform size
struct IconView: View {
    let icon: Icon
    var size: CGFloat = 20

    init(_ icon: Icon, size: CGFloat = 20) {
        self.icon = icon
        self.size = size
    }

    var body: some View {
        Image(icon: icon).resizable().scaledToFit().frame(width: size, height: size)
    }
}

// MARK: - Platform marks

/// Platform icon asset names and categories (drives on warm gray, video platforms on light clay)
struct PlatformMark: Equatable {
    let name: String
    let isVideo: Bool

    static func share(_ p: SharePlatform) -> PlatformMark { PlatformMark(name: p.rawValue, isVideo: false) }
    static func video(_ p: VideoPlatform) -> PlatformMark { PlatformMark(name: p.rawValue, isVideo: true) }
    static let github = PlatformMark(name: "github", isVideo: false)
    static let magnet = PlatformMark(name: "magnet", isVideo: false)

    static func account(_ kind: AccountKind) -> PlatformMark {
        PlatformMark(name: kind.rawValue, isVideo: !kind.isDrive)
    }

    /// Line icons in Platforms/p.*, solid in PlatformsSolid/ps.*
    func asset(_ style: PlatformIconStyle) -> String { (style == .solid ? "ps." : "p.") + name }
}

/// Platform icon tile
struct PlatformTile: View {
    let mark: PlatformMark
    var size: CGFloat = 36
    var dimmed = false
    var badge = false
    @AppStorage(PlatformIconStyle.key) private var style: PlatformIconStyle = .line

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.29, style: .continuous)
            .fill(mark.isVideo ? Color.claySoft : Color.fillMuted)
            .frame(width: size, height: size)
            .overlay {
                // Solid shapes look heavier, so shrink a bit to align with line icons
                Image(mark.asset(style))
                    .resizable()
                    .scaledToFit()
                    .frame(width: size * (style == .solid ? 0.54 : 0.58), height: size * (style == .solid ? 0.54 : 0.58))
                    .foregroundStyle(mark.isVideo ? Color.clayInk : (dimmed ? Color.ink3 : Color.ink))
            }
            .overlay(alignment: .bottomTrailing) {
                if badge {
                    Circle()
                        .fill(Color.success)
                        .frame(width: size * 0.34, height: size * 0.34)
                        .overlay { Image(icon: .check).resizable().scaledToFit().padding(size * 0.08).foregroundStyle(Color.surface) }
                        .overlay { Circle().stroke(Color.surface, lineWidth: 2) }
                        .offset(x: size * 0.08, y: size * 0.08)
                }
            }
            .accessibilityHidden(true)
    }
}

/// Small inline icon (in tags and captions)
struct PlatformGlyph: View {
    let mark: PlatformMark
    var size: CGFloat = 14
    @AppStorage(PlatformIconStyle.key) private var style: PlatformIconStyle = .line

    var body: some View {
        Image(mark.asset(style)).resizable().scaledToFit().frame(width: size, height: size).accessibilityHidden(true)
    }
}

typealias Glyph = Icon

extension Label where Title == Text, Icon == Image {
    /// Label using the line icon set (menus, buttons)
    init(_ title: String, glyph: Glyph) {
        self.init { Text(title) } icon: { Image(icon: glyph) }
    }
}

// MARK: - Cards and lists

extension View {
    /// Card: warm white background + 1pt hairline
    func card(radius: CGFloat = 16, padding: CGFloat? = nil) -> some View {
        self
            .padding(padding ?? 0)
            .background(Color.surface, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Color.hairline, lineWidth: 1) }
    }

    /// Put a List / Form on the paper background
    func paperList() -> some View {
        self.scrollContentBackground(.hidden).background(Color.paper)
    }

    /// Grouped list row: card background + light divider
    func paperRow() -> some View {
        self.listRowBackground(Color.surface).listRowSeparatorTint(Color.divider)
    }

    /// On wide screens like iPad, narrow and center the main content so lines don't get too long; iPhone widths are under the limit and unaffected
    func readableWidth(_ maxWidth: CGFloat = 700) -> some View {
        self.frame(maxWidth: maxWidth).frame(maxWidth: .infinity)
    }

    /// Extend the tap area vertically (horizontally) without changing appearance or layout: small capsules and text buttons get a 44pt-tall tap area too
    func expandedHitArea(_ vertical: CGFloat, horizontal: CGFloat = 0) -> some View {
        self
            .padding(.vertical, vertical)
            .padding(.horizontal, horizontal)
            .contentShape(Rectangle())
            .padding(.vertical, -vertical)
            .padding(.horizontal, -horizontal)
    }

    /// Floating shadow (menus, action bars, toasts): a faint warm brown in light mode; warm brown is invisible on dark backgrounds, so use a deeper black shadow to lift the layer
    func floatingShadow() -> some View {
        self.shadow(color: Color.floatingShadow, radius: 12, y: 6)
    }

    /// Paper backing behind the bottom floating bar: softly fades upward and fills the bottom safe area downward, so scrolling lists and platform icons don't show through behind the floating tab bar
    func bottomBarBackdrop() -> some View {
        self.background(alignment: .top) {
            VStack(spacing: 0) {
                LinearGradient(colors: [Color.paper.opacity(0), Color.paper], startPoint: .top, endPoint: .bottom)
                    .frame(height: 16)
                Color.paper
            }
            .padding(.top, -12)
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false)
        }
    }
}

private extension Color {
    static let floatingShadow = Color(UIColor {
        $0.userInterfaceStyle == .dark
            ? UIColor(white: 0, alpha: 0.45)
            : UIColor(red: 0.24, green: 0.18, blue: 0.12, alpha: 0.10)
    })
}

extension View {
    /// Attach the confirmation dialog to the row / card that triggers it: since iOS 26 confirmation dialogs are popovers pointing at the source view, and attaching to the whole page sends them to the top of the screen
    func rowDialog<A: View>(_ title: String, isPresented: Binding<Bool>, message: String? = nil,
                            @ViewBuilder actions: () -> A) -> some View {
        let content = actions()
        return confirmationDialog(title, isPresented: isPresented, titleVisibility: .visible) {
            content
        } message: {
            if let message { Text(message) }
        }
    }
}

/// true when the optional state is "exactly this item"; clears it when closing
func presenting<T>(_ value: Binding<T?>, _ matches: @escaping (T) -> Bool) -> Binding<Bool> {
    Binding(get: { value.wrappedValue.map(matches) ?? false }, set: { if !$0 { value.wrappedValue = nil } })
}

/// Horizontal normally, vertical at accessibility sizes (AX1 and up): so buttons and text don't get squeezed into one character per line
struct AdaptiveStack<Content: View>: View {
    var spacing: CGFloat?
    var rowAlignment: VerticalAlignment
    var columnAlignment: HorizontalAlignment
    let content: Content
    @Environment(\.dynamicTypeSize) private var typeSize

    init(spacing: CGFloat? = nil, rowAlignment: VerticalAlignment = .center, columnAlignment: HorizontalAlignment = .leading,
         @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.rowAlignment = rowAlignment
        self.columnAlignment = columnAlignment
        self.content = content()
    }

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: columnAlignment, spacing: spacing))
            : AnyLayout(HStackLayout(alignment: rowAlignment, spacing: spacing))
        layout { content }
    }
}

/// Divider between rows inside a card (starting right of the icon)
struct RowDivider: View {
    var leading: CGFloat = 62

    var body: some View {
        Rectangle().fill(Color.divider).frame(height: 1).padding(.leading, leading)
    }
}

/// Section heading (small secondary color)
struct SectionLabel: View {
    let title: String
    var trailing: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(Color.ink)
            Spacer()
            if let trailing { Text(trailing).font(.caption).foregroundStyle(Color.ink2) }
        }
        .padding(.horizontal, 4)
    }
}

// MARK: - Buttons

/// Primary button (solid capsule) / secondary button (hairline capsule)
struct PillButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, dark }
    var kind: Kind = .primary
    var height: CGFloat = 48

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(kind == .secondary ? .medium : .semibold))
            .padding(.horizontal, 20)
            .frame(minHeight: height)
            .modifier(OnAccentForeground(fallback: kind == .secondary ? Color.ink : (kind == .dark ? Color.paper : nil)))
            .background(background, in: Capsule())
            .overlay { if kind == .secondary { Capsule().strokeBorder(Color.hairline, lineWidth: 1) } }
            // Short capsules (30pt ones like "Sign In") get their tap area padded to 44pt
            .expandedHitArea(max(0, (44 - height) / 2))
            .modifier(PressScale(pressed: configuration.isPressed, scale: 0.96))
            .opacity(configuration.isPressed ? 0.9 : 1)
            .modifier(DimWhenDisabled())
            .animation(.spring(response: 0.3, dampingFraction: 0.7), value: configuration.isPressed)
    }

    private var background: AnyShapeStyle {
        switch kind {
        case .primary: return AnyShapeStyle(.tint)
        case .secondary: return AnyShapeStyle(Color.surface)
        case .dark: return AnyShapeStyle(Color.ink)
        }
    }
}

/// Current accent color (dynamic UIColor with light / dark versions, injected by the root view)
private struct AccentTintKey: EnvironmentKey {
    static let defaultValue = UIColor(named: "AccentColor") ?? .systemOrange
}

extension EnvironmentValues {
    var accentTint: UIColor {
        get { self[AccentTintKey.self] }
        set { self[AccentTintKey.self] = newValue }
    }
}

/// When fallback is nil, use the foreground color on the accent background (white or dark ink by contrast); otherwise use fallback
struct OnAccentForeground: ViewModifier {
    let fallback: Color?
    @Environment(\.accentTint) private var accentTint
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content.foregroundStyle(fallback ?? Self.readable(on: accentTint, dark: colorScheme == .dark))
    }

    /// Explicitly take the accent for the current light / dark mode, then choose the text color by contrast.
    /// It can't be left to the dynamic color to resolve: Color(uiColor:)'s dynamic callback often gets light traits,
    /// which would produce unreadable white text on the brightened clay of dark mode
    static func readable(on accent: UIColor, dark: Bool) -> Color {
        let resolved = accent.resolvedColor(with: UITraitCollection(userInterfaceStyle: dark ? .dark : .light))
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        resolved.getRed(&r, green: &g, blue: &b, alpha: &a)
        func lin(_ c: CGFloat) -> CGFloat { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        let l = 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
        let onWhite = 1.05 / (l + 0.05), onDark = (l + 0.05) / 0.0575
        return onWhite >= onDark ? .white : Color(red: 0x16 / 255, green: 0x15 / 255, blue: 0x13 / 255)
    }
}

/// Text button ("All", "Clear", "Select" next to section headings, etc.): accent-colored text.
/// When the accent is almost the same as the body ink (Ink Black theme), make it bold so it doesn't blend with regular text
struct TextLinkButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        TextLinkLabel(configuration: configuration)
    }
}

private struct TextLinkLabel: View {
    let configuration: ButtonStyleConfiguration
    @Environment(\.accentTint) private var accentTint
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        configuration.label
            .foregroundStyle(.tint)
            .bold(Self.looksLikeInk(accentTint, dark: colorScheme == .dark))
            .expandedHitArea(12, horizontal: 8)
            .opacity(configuration.isPressed ? 0.5 : (isEnabled ? 1 : 0.45))
    }

    /// Contrast between the accent and the body ink is under 1.6:1
    static func looksLikeInk(_ accent: UIColor, dark: Bool) -> Bool {
        let traits = UITraitCollection(userInterfaceStyle: dark ? .dark : .light)
        func luminance(_ color: UIColor) -> CGFloat {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            color.resolvedColor(with: traits).getRed(&r, green: &g, blue: &b, alpha: &a)
            func lin(_ c: CGFloat) -> CGFloat { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
            return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
        }
        let a = luminance(accent), b = luminance(.cloudnInk)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05) < 1.6
    }
}

/// Circular icon button (hairline)
struct CircleIconButtonStyle: ButtonStyle {
    var size: CGFloat = 36
    var filled = false
    /// Icon color for the hairline style (ink by default)
    var foreground: Color?

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: size, height: size)
            .modifier(OnAccentForeground(fallback: filled ? nil : (foreground ?? Color.ink)))
            .background(filled ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.clear), in: Circle())
            .overlay { if !filled { Circle().strokeBorder(Color.hairline, lineWidth: 1) } }
            // Visually smaller, with a tap area of at least 44pt
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
            .modifier(PressScale(pressed: configuration.isPressed, scale: 0.92))
            .modifier(DimWhenDisabled())
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

/// Shrink slightly when pressed; no scaling with "Reduce Motion" on (the fade-on-press feedback remains)
private struct PressScale: ViewModifier {
    let pressed: Bool
    let scale: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.scaleEffect(pressed && !reduceMotion ? scale : 1)
    }
}

/// Uniform fade when a button is disabled (shared by all button styles, so call sites don't each set opacity)
private struct DimWhenDisabled: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        content.opacity(isEnabled ? 1 : 0.45)
    }
}

/// Filter capsule
struct FilterChip: View {
    let title: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.footnote)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .frame(minHeight: 32)
                .foregroundStyle(selected ? Color.paper : Color.ink)
                .background(selected ? Color.ink : Color.clear, in: Capsule())
                .overlay { if !selected { Capsule().strokeBorder(Color.hairline, lineWidth: 1) } }
                .expandedHitArea(6)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .sensoryFeedback(.selection, trigger: selected)
    }
}

// MARK: - Progress

/// 3pt progress line
struct ProgressLine: View {
    let value: Double?
    var tint: Color?

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.track)
                if let value {
                    Capsule()
                        .fill(tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.tint))
                        .frame(width: max(3, geo.size.width * min(1, max(0, value))))
                        .animation(.easeOut(duration: 0.4), value: value)
                } else {
                    IndeterminateBar(tint: tint)
                }
            }
        }
        .frame(height: 3)
        .accessibilityElement()
        .accessibilityValue(value.map { "\(Int($0 * 100))%" } ?? "In progress")
    }
}

private struct IndeterminateBar: View {
    var tint: Color?

    var body: some View {
        GeometryReader { geo in
            TimelineView(.animation) { context in
                // Slides left to right in 1.1 seconds, position computed with an easing curve
                let p = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.1) / 1.1
                let eased = p < 0.5 ? 2 * p * p : 1 - pow(-2 * p + 2, 2) / 2
                Capsule()
                    .fill(tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.tint))
                    .frame(width: geo.size.width * 0.3)
                    .offset(x: geo.size.width * (-0.3 + 1.3 * eased))
            }
        }
        .clipShape(Capsule())
    }
}

/// Progress ring (the download button turns into it in place)
struct ProgressRing: View {
    let value: Double?
    var size: CGFloat = 26
    var lineWidth: CGFloat = 2.4
    var paused = false
    /// Whether to draw the pause / resume symbol in the middle (off when it only means "processing")
    var glyph = true

    var body: some View {
        ZStack {
            Circle().stroke(Color.track, lineWidth: lineWidth)
            if let value {
                Circle()
                    .trim(from: 0, to: max(0.04, min(1, value)))
                    .stroke(.tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.easeOut(duration: 0.4), value: value)
            } else {
                // Unknown progress: rotate over time, without repeatForever (in a list it would drag the whole row along)
                TimelineView(.animation) { context in
                    let t = context.date.timeIntervalSinceReferenceDate
                    Circle()
                        .trim(from: 0, to: 0.25)
                        .stroke(.tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                        .rotationEffect(.degrees(t.truncatingRemainder(dividingBy: 1) * 360))
                }
            }
            if glyph {
                Image(icon: paused ? .play : .pause)
                    .resizable()
                    .scaledToFit()
                    .frame(width: size * 0.36, height: size * 0.36)
                    .foregroundStyle(.tint)
            }
        }
        .frame(width: size, height: size)
    }
}
