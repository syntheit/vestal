#if os(macOS)
import AppKit
import SwiftUI
import VestalCore

// MARK: - Render style
//
// Colors and fonts for the render model's nodes: palette
// names resolved through the snapshot's `theme.colors`, font roles mapped to
// the system font's designs (or `theme.fonts`), and the icon mode. The GTK
// UI's ThemeState does the same for Pango.

extension RGBA {
    var color: Color { Color(.sRGB, red: r, green: g, blue: b, opacity: a) }
}

/// How icons are drawn on macOS (`theme.icons`): `native` draws the
/// names the table knows as the SF Symbols the original used, and everything else
/// in the bundled Phosphor font; `phosphor` always uses the font.
enum RenderIconMode: String {
    case native, phosphor
}

/// The resolved look of one snapshot's `theme`. A value: a theme op makes a
/// new one, and every node reads it from the environment.
struct RenderStyle {
    let theme: RenderTheme
    let iconMode: RenderIconMode
    private let palette: [String: RGBA]

    init(_ theme: RenderTheme, iconMode: RenderIconMode? = nil) {
        self.theme = theme
        self.iconMode = iconMode ?? theme.icons.mode.flatMap(RenderIconMode.init(rawValue:)) ?? .native
        // Every palette name, resolved once.
        let names = Set(theme.colors.keys).union(RenderTheme.tokyoNight.keys)
        palette = Dictionary(uniqueKeysWithValues: names.map { ($0, theme.color($0)) })
    }

    static let `default` = RenderStyle(RenderTheme())

    // MARK: Colors

    /// `RenderTheme.color`, with the palette's names looked up once.
    func rgba(_ spec: String?, default fallback: String = "text") -> RGBA {
        let spec = spec ?? fallback
        return palette[spec] ?? theme.color(spec)
    }

    func color(_ spec: String?, default fallback: String = "text") -> Color {
        rgba(spec, default: fallback).color
    }

    // MARK: Fonts

    /// The font for a text node: its role's family, absolute size and
    /// numeric weight. The system font by default, as the original draws: SF Pro,
    /// SF Mono for `mono`, SF Pro Rounded for `rounded`. `role` may also be a
    /// family name (`style.font`); one that is not installed draws as sans.
    func font(role: String, size: Double, weight: Int) -> Font {
        let w = Self.fontWeight(weight)
        let (family, design) = Self.family(role: role, fonts: theme.fonts)
        if let family, Self.hasFamily(family) {
            return Font.custom(family, fixedSize: CGFloat(size)).weight(w)
        }
        if let fallback = Self.fallback(role: role, fonts: theme.fonts), Self.hasFamily(fallback) {
            return Font.custom(fallback, fixedSize: CGFloat(size)).weight(w)
        }
        return .system(size: CGFloat(size), weight: w, design: design)
    }

    /// The family a role names in `fonts` (nil: the system font), with the
    /// system design that stands in for it. A name that is not a role is a
    /// family of its own.
    static func family(role: String, fonts: RenderTheme.Fonts) -> (String?, Font.Design) {
        switch role {
        case "mono": return (fonts.mono, .monospaced)
        case "rounded": return (fonts.rounded, .rounded)
        case "display": return (fonts.display ?? fonts.sans, .default)
        case "sans": return (fonts.sans, .default)
        default: return (role, .default)
        }
    }

    /// For a family name that is not installed: the sans role's family.
    static func fallback(role: String, fonts: RenderTheme.Fonts) -> String? {
        Typefaces.roles.contains(role) ? nil : fonts.sans
    }

    /// The weight names: 100 ultralight … 900 black; other numbers round to the
    /// nearest hundred.
    static func fontWeight(_ weight: Int) -> Font.Weight {
        switch (min(900, max(100, weight)) + 50) / 100 {
        case 1: return .ultraLight
        case 2: return .thin
        case 3: return .light
        case 4: return .regular
        case 5: return .medium
        case 6: return .semibold
        case 7: return .bold
        case 8: return .heavy
        default: return .black
        }
    }

    /// Whether the font of a text node in `role` at `weight` has one width
    /// for every glyph (SF Mono, a mono family), checked once per family
    /// and weight.
    @MainActor func isFixedPitch(role: String, weight: Int) -> Bool {
        let family = Self.family(role: role, fonts: theme.fonts).0
        let key = "\(role)|\(family ?? "")|\(Self.fallback(role: role, fonts: theme.fonts) ?? "")|\(weight)"
        if let known = Self.fixedPitch[key] { return known }
        let fixed = FrameCollector.nsFont(role: role, size: 12, weight: weight, style: self).isFixedPitch
        Self.fixedPitch[key] = fixed
        return fixed
    }

    @MainActor private static var fixedPitch: [String: Bool] = [:]

    /// Families checked once each; a missing one falls back to the role's
    /// default and is logged once.
    @MainActor private static var families: [String: Bool] = [:]

    private static func hasFamily(_ family: String) -> Bool {
        MainActor.assumeIsolated {
            if let known = families[family] { return known }
            let found = NSFontManager.shared.availableMembers(ofFontFamily: family) != nil
                || NSFont(name: family, size: 12) != nil
            if !found { NSLog("%@", "[vestal] font family \(family) not found; using the default") }
            families[family] = found
            return found
        }
    }
}

// MARK: - Environment

private struct RenderStyleKey: EnvironmentKey {
    static let defaultValue = RenderStyle.default
}

private struct RenderSendKey: EnvironmentKey {
    static let defaultValue: (RenderInput) -> Void = { _ in }
}

extension EnvironmentValues {
    /// The snapshot's theme, for every node under the stage.
    var renderStyle: RenderStyle {
        get { self[RenderStyleKey.self] }
        set { self[RenderStyleKey.self] = newValue }
    }

    /// Where clicks go (`invoke`, and `escape` from the scrim).
    var renderSend: (RenderInput) -> Void {
        get { self[RenderSendKey.self] }
        set { self[RenderSendKey.self] = newValue }
    }
}
#endif
