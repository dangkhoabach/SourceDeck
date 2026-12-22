import AppKit
import SwiftUI

/// The app's colours, from the icon's coral gradient, on greys tinted the
/// same way; each has a light and a dark value. Text colours reach 4.5:1 on
/// every background here.
enum Theme {
    static let window = color(light: 0xFBF9FA, dark: 0x161314)
    static let sidebar = color(light: 0xF3EFF0, dark: 0x1D191A)
    static let card = color(light: 0xFFFFFF, dark: 0x221E1F)
    /// A strip across a card: a hunk's header.
    static let strip = color(light: 0xF1EEEF, dark: 0x2E292A)
    static let line = color(light: 0xE5E0E2, dark: 0x332E2F)

    static let text = color(light: 0x1F191B, dark: 0xF3F4F6)
    static let secondaryText = color(light: 0x494143, dark: 0xCECACB)
    static let mutedText = color(light: 0x645B5D, dark: 0xB0A9AA)

    /// Coral as text, icons and lines.
    static let accent = color(light: 0xBE1238, dark: 0xFF8FA0)
    /// Coral as the fill of the one main button, with `onPrimary` on it. The
    /// toolbar's glass darkens it, so it starts lighter than the icon's.
    static let primary = color(light: 0xFB5C76, dark: 0xFB6F85)
    static let onPrimary = color(light: 0x2B0610, dark: 0x2B0610)
    /// The chosen half of a segmented control, whose label is white.
    static let segment = color(light: 0xC4284A, dark: 0x8F4150)
    /// Behind a selected row.
    static let selection = color(light: 0xFF8FA0, dark: 0xFF8FA0).opacity(0.16)

    static let green = color(light: 0x126B33, dark: 0x4ADE80)
    static let amber = color(light: 0x964608, dark: 0xFDBA4D)
    static let red = color(light: 0xB92525, dark: 0xFF8080)
    static let blue = color(light: 0x1A62A3, dark: 0x7CC4FF)
    static let purple = color(light: 0x6D45C9, dark: 0xC7B2FF)
    static let teal = color(light: 0x0D6962, dark: 0x5EEAD4)

    private static func color(light: Int, dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })
    }
}

extension View {
    /// A rounded panel on the window's background.
    func card(cornerRadius: CGFloat = 16) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius)
        return background(Theme.card, in: shape)
            .clipShape(shape)
            .overlay(shape.strokeBorder(Theme.line).allowsHitTesting(false))
    }

    /// Liquid Glass from macOS 26, the bordered button before it. A tint
    /// from above would fill it like the main button.
    @ViewBuilder
    func glassButton() -> some View {
        if #available(macOS 26, *) {
            buttonStyle(.glass).tint(nil as Color?)
        } else {
            buttonStyle(.bordered).tint(nil as Color?)
        }
    }

    /// The screen's main button, filled with coral. Its label takes its
    /// colour from `PrimaryLabel`.
    @ViewBuilder
    func primaryButton() -> some View {
        if #available(macOS 26, *) {
            buttonStyle(.glassProminent).tint(Theme.primary)
        } else {
            buttonStyle(.borderedProminent).tint(Theme.primary)
        }
    }

    /// A list row's background: coral, faint, while selected, so the row
    /// keeps its own text colours, in place of the system's solid highlight.
    func softSelection(_ isSelected: Bool, inset: CGFloat = 0) -> some View {
        listRowBackground(
            RoundedRectangle(cornerRadius: 9)
                .fill(isSelected ? Theme.selection : .clear)
                .padding(.horizontal, inset)
                .background(SystemHighlightRemover())
        )
        .listRowSeparator(.hidden)
        .listSectionSeparator(.hidden)
    }

    /// A list inside a card, on the card's own background.
    func cardList() -> some View {
        listStyle(.plain).scrollContentBackground(.hidden).padding(.horizontal, 8)
    }
}

extension View {
    /// A sheet's content gets neither the app's language nor its tint from
    /// the window it is over (see `AppLocale`).
    func sheetStyle() -> some View {
        environment(\.locale, AppLocale.current.locale).tint(Theme.accent)
    }

    /// A sheet's default button: the system writes white on the tint, and in
    /// dark mode white on `accent` can't be read.
    func defaultButtonTint() -> some View {
        tint(Theme.segment)
    }
}

/// Dark on coral; the system's grey while the button is disabled.
struct PrimaryLabel<Content: View>: View {
    @Environment(\.isEnabled) private var isEnabled
    @ViewBuilder var content: Content

    var body: some View {
        content
            .fontWeight(.semibold)
            .foregroundStyle(isEnabled ? AnyShapeStyle(Theme.onPrimary) : AnyShapeStyle(.secondary))
    }
}

/// "6 changes", "Merging", "v1.2.0": a few words on their own colour, faint.
struct Chip: View {
    let text: Text
    var systemImage: String?
    var color: Color = Theme.accent

    var body: some View {
        HStack(spacing: 4) {
            if let systemImage { Image(systemName: systemImage).imageScale(.small) }
            text
        }
        .font(.system(size: 11.5, weight: .semibold))
        .monospacedDigit()
        .foregroundStyle(color)
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 8)
        .frame(height: 21)
        .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
    }
}

/// Turns off the highlight AppKit draws on the selected rows of the list it
/// sits in: SwiftUI has no way to choose its colour.
private struct SystemHighlightRemover: NSViewRepresentable {
    final class Finder: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            var view = superview
            while let current = view {
                if let table = current as? NSTableView {
                    if table.selectionHighlightStyle != .none { table.selectionHighlightStyle = .none }
                    return
                }
                view = current.superview
            }
        }
    }

    func makeNSView(context: Context) -> Finder { Finder() }
    func updateNSView(_ view: Finder, context: Context) {}
}
