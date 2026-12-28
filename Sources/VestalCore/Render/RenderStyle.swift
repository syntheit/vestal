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

    public static let builtin = ["tokyo-night": RenderTheme.tokyoNight]

    /// From the config's `theme`: the chosen palette (built-in, or a
    /// key of `palettes` extending another), then `colors` over it.
    public init(theme: AnyJSON?) {
        let theme = theme?.objectValue ?? [:]
        let custom = theme["palettes"]?.objectValue ?? [:]
        var problems: [String] = []
        var raw: [String: String] = [:]
        func load(_ name: String, depth: Int, for child: String? = nil) {
            if let builtin = Self.builtin[name], custom[name] == nil || name == child || !NewerNames.current.palettes.contains(name) {
                raw.merge(builtin) { _, new in new }
                return
            }
            guard depth < 8, let palette = custom[name]?.objectValue else {
                problems.append("unknown palette \"\(name)\"; using tokyo-night")
                raw.merge(RenderTheme.tokyoNight) { _, new in new }
                return
            }
            load(palette["extends"]?.stringValue ?? "tokyo-night", depth: depth + 1, for: name)
            for (key, value) in palette["colors"]?.objectValue ?? [:] {
                if let text = value.stringValue { raw[key] = text }
            }
        }
        load(theme["palette"]?.stringValue ?? "tokyo-night", depth: 0)
        for (key, value) in theme["colors"]?.objectValue ?? [:] {
            if let text = value.stringValue { raw[key] = text }
        }
        var resolved: [String: String] = [:]
        for name in raw.keys.sorted() {
            if let color = RGBA(name, palette: raw) {
                resolved[name] = color.hex
            } else {
                problems.append("color \"\(name)\": \"\(raw[name]!)\" is not a color")
            }
        }
        colors = resolved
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
