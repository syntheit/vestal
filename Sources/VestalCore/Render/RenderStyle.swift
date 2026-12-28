import Foundation

// MARK: - Styling
//
// The palette a config draws with, the color grammar and the
// text style that widgets inherit. Nodes carry a palette name when a
// color is one, so a palette change is a single `theme` op; anything else
// (hex, `name@alpha`) is sent resolved as `#rrggbbaa`.

public struct RenderPalette: Equatable, Sendable {
    /// Every name the config may use, resolved to `#rrggbbaa`.
    public let colors: [String: String]
    /// Problems with `theme.palette`, `theme.palettes` or `theme.colors`.
    public let problems: [String]

    public static let builtin = [
        "tokyo-night": RenderTheme.tokyoNight,
        "catppuccin": [
            "text": "#cdd6f4ff",
            "subtle": "#bac2deff",
            "dim": "#9399b2ff",
            "accent": "#89b4faff",
            "good": "#a6e3a1ff",
            "warn": "#f9e2afff",
            "bad": "#f38ba8ff",
            "bg": "#1e1e2eff",
            "track": "#ffffff0f",
            "scrim": "#000000a6",
            "blue": "#89b4faff",
            "green": "#a6e3a1ff",
            "yellow": "#f9e2afff",
            "red": "#f38ba8ff",
            "cyan": "#89dcebff",
            "purple": "#cba6f7ff",
            "teal": "#94e2d5ff",
            "orange": "#fab387ff",
        ],
        "gruvbox": [
            "text": "#fbf1c7ff",
            "subtle": "#d5c4a1ff",
            "dim": "#a89984ff",
            "accent": "#83a598ff",
            "good": "#b8bb26ff",
            "warn": "#fabd2fff",
            "bad": "#fb4934ff",
            "bg": "#282828ff",
            "track": "#ffffff0f",
            "scrim": "#000000a6",
            "blue": "#83a598ff",
            "green": "#b8bb26ff",
            "yellow": "#fabd2fff",
            "red": "#fb4934ff",
            "cyan": "#8ec07cff",
            "purple": "#d3869bff",
            "teal": "#689d6aff",
            "orange": "#fe8019ff",
        ],
        "nord": [
            "text": "#eceff4ff",
            "subtle": "#b8c0ceff",
            "dim": "#9aa3b2ff",
            "accent": "#88c0d0ff",
            "good": "#a3be8cff",
            "warn": "#ebcb8bff",
            // Lighter than Nord's own red, which is hard to read as text.
            "bad": "#d57d87ff",
            "bg": "#2e3440ff",
            "track": "#ffffff0f",
            "scrim": "#000000a6",
            "blue": "#81a1c1ff",
            "green": "#a3be8cff",
            "yellow": "#ebcb8bff",
            "red": "#bf616aff",
            "cyan": "#88c0d0ff",
            "purple": "#b48eadff",
            "teal": "#8fbcbbff",
            "orange": "#d08770ff",
        ],
    ]

    /// The palettes of the config (`theme.palettes`) that `name` is made of,
    /// itself first, and the one below them. `colors` is nil when that isn't a
    /// built-in one: it is unknown, or in `own` already.
    static func lineage(of name: String, in custom: [String: AnyJSON]) -> (own: [String], base: String, colors: [String: String]?) {
        var own: [String] = [], base = name
        while let palette = custom[base]?.objectValue,
              builtin[base] == nil || (base != own.last && NewerNames.current.palettes.contains(base)) {
            if own.contains(base) { return (own, base, nil) }
            own.append(base)
            base = palette["extends"]?.stringValue ?? "tokyo-night"
        }
        return (own, base, builtin[base])
    }

    /// From the config's `theme`: the chosen palette (built-in, or a
    /// key of `palettes` extending another), then `colors` over it.
    public init(theme: AnyJSON?) {
        let theme = theme?.objectValue ?? [:]
        let custom = theme["palettes"]?.objectValue ?? [:]
        var problems: [String] = []
        let (own, base, colors) = Self.lineage(of: theme["palette"]?.stringValue ?? "tokyo-night", in: custom)
        if colors == nil {
            problems.append((own.contains(base) ? "palette \"\(base)\" extends itself" : "unknown palette \"\(base)\"") + "; using tokyo-night")
        }
        var raw = colors ?? RenderTheme.tokyoNight
        for layer in own.reversed().map({ custom[$0]?.objectValue?["colors"] }) + [theme["colors"]] {
            for (key, value) in layer?.objectValue ?? [:] {
                if let text = value.stringValue { raw[key] = text }
            }
        }
        var resolved: [String: String] = [:]
        for name in raw.keys.sorted() {
            if let color = RGBA(name, palette: raw) {
                resolved[name] = color.hex
            } else {
                problems.append("color \"\(name)\": \"\(raw[name]!)\" is not a color")
            }
        }
        self.colors = resolved
        self.problems = problems
    }

    /// A color value as a node carries it: a palette name as is,
    /// anything else as `#rrggbbaa`. Nil when it isn't a color.
    public func resolve(_ text: String) -> String? {
        if colors[text] != nil { return text }
        if let color = RGBA(text, palette: colors) { return color.hex }
        // Trimming is slow, and hardly any color needs it.
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed == text ? nil : resolve(trimmed)
    }

    /// The color itself, for one computed from it.
    func rgba(_ text: String) -> RGBA? {
        resolve(text).flatMap { RGBA($0, palette: colors) }
    }
}

/// The inherited text style, resolved.
struct TextStyle: Equatable {
    var size: Double = 13
    var weight: Int = 400
    var font: String = "sans"
    var color: String = "text"
    var tracking: Double = 0
    var textCase: String = "none"
    /// `theme.scale` times every `style.scale` above.
    var scale: Double = 1

    static let sizeTokens: [String: Double] = [
        "xs": 10, "sm": 11, "md": 12, "base": 13, "lg": 14, "xl": 18, "2xl": 24, "3xl": 36, "display": 56,
    ]
    static let weightNames: [String: Int] = [
        "ultralight": 100, "thin": 200, "light": 300, "regular": 400, "medium": 500, "semibold": 600,
        "bold": 700, "heavy": 800, "black": 900,
    ]
    static let sizeNames = sizeTokens.sorted { $0.value < $1.value }.map(\.key)
    static let weights = weightNames.sorted { $0.value < $1.value }.map(\.key)
    static let fonts: Set<String> = Set(Typefaces.roles)

    /// What a node draws with for `style.font`: a role (`display`, `sans`,
    /// `mono`, `rounded`) or a family name, or a comma-separated list of them
    /// of which the first usable one counts. `display` is usable when the
    /// theme sets that role; a face names its own family after it
    /// (`"display, Inter Tight"`). Nothing usable: `sans`. Nil for an empty
    /// value.
    static func font(_ spec: String, display: String?) -> String? {
        if spec != "display", fonts.contains(spec) { return spec }
        var sawDisplay = false
        for part in spec.split(separator: ",") {
            let name = part.trimmingCharacters(in: .whitespaces)
            if name.isEmpty { continue }
            if name == "display" {
                if display != nil { return "display" }
                sawDisplay = true
                continue
            }
            return name
        }
        return sawDisplay ? "sans" : nil
    }

    static func size(_ value: AnyJSON?) -> Double? {
        if case .string(let s)? = value { return sizeTokens[s] ?? Double(s).flatMap { $0.isFinite ? $0 : nil } }
        return value?.numberValue
    }

    static func weight(_ value: AnyJSON?) -> Int? {
        switch value {
        case .int(let n)?: return min(max(n, 1), 1000)
        case .double(let d)?: return d.isFinite ? Int(clamping: d.rounded(), to: 1...1000) : nil
        case .string(let s)?: return weightNames[s] ?? Int(s).map { min(max($0, 1), 1000) }
        default: return nil
        }
    }

    /// `text` in this style's case.
    func cased(_ text: String) -> String {
        switch textCase {
        case "upper": return text.uppercased()
        case "lower": return text.lowercased()
        default: return text
        }
    }
}
