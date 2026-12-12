import SwiftUI
import UIKit

/// Design tokens from the Claude Design mockups. Colours are the mockups' oklch values converted to sRGB;
/// each has a light and a dark variant and follows the system appearance.
enum Theme {
    static let bg     = Color(light: 0xFBFAF7, dark: 0x0F0E0C)
    static let panel  = Color(light: 0xFFFFFF, dark: 0x1A1917)
    static let ink    = Color(light: 0x171613, dark: 0xEDEBE7)
    static let muted  = Color(light: 0x5D5A56, dark: 0xA6A4A0)
    static let line   = Color(light: 0xDCDAD6, dark: 0x31302D)
    /// Text and status accent. Lighter in dark mode so it stays readable.
    static let accent = Color(light: 0xC9241B, dark: 0xFD755F)
    /// Fill of the record button and switches. The same in both appearances.
    static let rec    = Color(hex: 0xD02D23)

    // Typography. The mockups use Geist and Geist Mono; we use the system faces (SF Pro and SF Mono),
    // which are close in character. Every font in the app comes from here, so switching to a bundled Geist
    // only needs changes in this file. Text styles keep Dynamic Type working.
    static func text(_ style: Font.TextStyle, _ weight: Font.Weight = .regular) -> Font {
        .system(style, design: .default, weight: weight)
    }
    static func mono(_ style: Font.TextStyle, _ weight: Font.Weight = .regular) -> Font {
        .system(style, design: .monospaced, weight: weight)
    }

    static let screenPadding: CGFloat = 16
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
    init(light: UInt32, dark: UInt32) {
        self.init(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(Color(hex: dark)) : UIColor(Color(hex: light)) })
    }
}

// MARK: - Labels

/// Small uppercase monospaced label used for section headings ("TODAY", "DELIVERY", ...).
struct SectionLabel: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text.uppercased())
            .font(Theme.mono(.caption2, .medium)).tracking(0.8)
            .foregroundStyle(Theme.muted)
            .accessibilityAddTraits(.isHeader)
    }
}

/// Muted explanatory text under a card.
struct Footnote: View {
    let text: String
    var color: Color = Theme.muted
    init(_ text: String, color: Color = Theme.muted) { self.text = text; self.color = color }
    var body: some View {
        Text(text).font(Theme.text(.caption)).foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4)
    }
}

// MARK: - Containers

/// A bordered panel whose direct children are rows separated by hairlines.
struct Card<Content: View>: View {
    var horizontalPadding: CGFloat = 14
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            Group(subviews: content) { rows in
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    if index > 0 { Rectangle().fill(Theme.line).frame(height: 1) }
                    row
                }
            }
        }
        .padding(.horizontal, horizontalPadding)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line))
    }
}

/// A labelled group: section label, card, optional footnote.
struct CardSection<Content: View>: View {
    let title: String
    var footer: String? = nil
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel(title).padding(.horizontal, 4)
            Card { content }
            if let footer { Footnote(footer) }
        }
    }
}

/// A standard 52pt row inside a `Card`: title (with optional mono subtitle) on the left, accessory on the right.
struct CardRow<Accessory: View>: View {
    let title: String
    var subtitle: String? = nil
    var titleColor: Color = Theme.ink
    @ViewBuilder var accessory: Accessory

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(Theme.text(.body)).foregroundStyle(titleColor)
                if let subtitle {
                    Text(subtitle).font(Theme.mono(.caption2)).foregroundStyle(Theme.muted).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            accessory
        }
        .frame(minHeight: 52)
        .contentShape(Rectangle())
    }
}

extension CardRow where Accessory == EmptyView {
    init(title: String, subtitle: String? = nil, titleColor: Color = Theme.ink) {
        self.init(title: title, subtitle: subtitle, titleColor: titleColor) { EmptyView() }
    }
}

/// Right-hand mono value, as in "Audio quality   Standard".
struct RowValue: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(Theme.mono(.footnote)).foregroundStyle(Theme.muted).lineLimit(1) }
}

/// A row with a menu picker whose current value is shown like `RowValue`.
struct MenuRow<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let options: [(label: String, value: Value)]

    var body: some View {
        Menu {
            Picker(title, selection: $selection) {
                ForEach(options, id: \.value) { Text($0.label).tag($0.value) }
            }
        } label: {
            CardRow(title: title) { RowValue(options.first { $0.value == selection }?.label ?? "") }
        }
        .accessibilityLabel(title)
        .accessibilityValue(options.first { $0.value == selection }?.label ?? "")
    }
}

/// A row that toggles a switch, styled like the mockups.
struct ToggleRow: View {
    let title: String
    var subtitle: String? = nil
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(Theme.text(.body)).foregroundStyle(Theme.ink)
                if let subtitle { Text(subtitle).font(Theme.mono(.caption2)).foregroundStyle(Theme.muted).lineLimit(1) }
            }
        }
        .toggleStyle(CaptureToggleStyle())
        .frame(minHeight: 52)
    }
}

// MARK: - Header

/// The top bar used on every screen instead of the system navigation bar.
struct HeaderBar<Leading: View, Trailing: View>: View {
    var title: String? = nil
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing

    var body: some View {
        ZStack {
            if let title {
                Text(title).font(Theme.text(.body, .medium)).foregroundStyle(Theme.ink).lineLimit(1)
                    .padding(.horizontal, 96).accessibilityAddTraits(.isHeader)
            }
            HStack { leading; Spacer(); trailing }
        }
        .frame(minHeight: 44)
        .padding(.horizontal, Theme.screenPadding)
        .padding(.top, 8).padding(.bottom, 12)
    }
}

// MARK: - Buttons

/// 44pt square, bordered icon button (settings, back, share).
struct IconButtonLabel: View {
    let systemImage: String
    var body: some View {
        Image(systemName: systemImage).font(.system(size: 18, weight: .regular))
            .foregroundStyle(Theme.ink)
            .frame(width: 44, height: 44)
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line))
            .contentShape(RoundedRectangle(cornerRadius: 12))
    }
}

/// Header text buttons: "Cancel" / "Done" (plain) and "Save" (filled with ink).
struct HeaderButtonStyle: ButtonStyle {
    enum Kind { case plain, prominent, done }
    var kind: Kind = .plain
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.text(.body, kind == .plain ? .regular : .semibold))
            .foregroundStyle(kind == .prominent ? Theme.bg : Theme.muted)
            .padding(.horizontal, 14).frame(minWidth: 44, minHeight: 44)
            .background(kind == .prominent ? Theme.ink : .clear, in: RoundedRectangle(cornerRadius: 12))
            .opacity(isEnabled ? (configuration.isPressed ? 0.6 : 1) : 0.35)
    }
}

/// Full-width bordered button ("Add a destination", "Delete from this iPhone", "Test connection").
struct OutlineButtonStyle: ButtonStyle {
    var foreground: Color = Theme.ink
    var border: Color = Theme.line
    var height: CGFloat = 52
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.text(.body, .medium)).foregroundStyle(foreground)
            .frame(maxWidth: .infinity, minHeight: height)
            .contentShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(border))
            .opacity(isEnabled ? (configuration.isPressed ? 0.6 : 1) : 0.4)
    }
}

/// Fades the label while pressed; for custom-drawn buttons.
struct PressableButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.7 : 1)
    }
}

// MARK: - Controls

/// The mockups' switch: red when on, muted grey when off.
struct CaptureToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 12) {
                configuration.label.frame(maxWidth: .infinity, alignment: .leading)
                Capsule()
                    .fill(configuration.isOn ? Theme.rec : Theme.muted)
                    .frame(width: 51, height: 31)
                    .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                        Circle().fill(.white).frame(width: 27, height: 27).padding(2)
                            .shadow(color: .black.opacity(0.3), radius: 1.5, y: 1)
                    }
                    .animation(.snappy(duration: 0.2), value: configuration.isOn)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
    }
}

/// Bordered input field with a mono uppercase label above it.
struct LabeledField<Field: View>: View {
    let label: String
    @ViewBuilder var field: Field

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionLabel(label)
            field
                .font(Theme.mono(.subheadline)).foregroundStyle(Theme.ink).tint(Theme.accent)
                .padding(.horizontal, 14).frame(minHeight: 48)
                .background(Theme.panel, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line))
        }
    }
}

// MARK: - Shared glyphs

/// A row of rounded bars. Used for the live level meter and the playback waveform.
struct BarsView: View {
    /// Values in 0...1.
    let values: [CGFloat]
    var barWidth: CGFloat = 6
    var spacing: CGFloat = 6
    var minHeight: CGFloat = 4
    var color: Color
    /// Bars before this fraction of the width use `playedColor`.
    var progress: Double? = nil
    var playedColor: Color = Theme.ink

    var body: some View {
        Canvas { context, size in
            guard !values.isEmpty else { return }
            let slot = barWidth + spacing
            // Show as many of the most recent values as fit, centred.
            let fit = min(values.count, max(1, Int((size.width + spacing) / slot)))
            let shown = values.suffix(fit)
            let total = CGFloat(fit) * slot - spacing
            var x = (size.width - total) / 2
            for (i, v) in shown.enumerated() {
                let h = max(minHeight, min(1, v) * size.height)
                let rect = CGRect(x: x, y: (size.height - h) / 2, width: barWidth, height: h)
                let played = progress.map { Double(i) / Double(fit) < $0 } ?? false
                context.fill(Path(roundedRect: rect, cornerRadius: barWidth / 2), with: .color(played ? playedColor : color))
                x += slot
            }
        }
    }
}

// MARK: - Navigation

// The app draws its own headers, so the system navigation bar is hidden. That also disables UIKit's
// edge-swipe-back gesture; re-enable it whenever there is something to pop to.
extension UINavigationController: @retroactive UIGestureRecognizerDelegate {
    override open func viewDidLoad() {
        super.viewDidLoad()
        interactivePopGestureRecognizer?.delegate = self
    }
    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        viewControllers.count > 1
    }
}
