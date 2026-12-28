import Foundation

/// `theme` in a snapshot: the resolved palette, font families and icon fonts.
public struct RenderTheme: Equatable, Sendable, Codable {
    /// `aurora`, `blur`, `none` or a background of the shader library
    /// (`Backgrounds.names`).
    public var background: String
    /// Every color name a node may use, as `#rrggbbaa`.
    public var colors: [String: String]
    /// Family per role; nil means the platform default.
    public var fonts: Fonts
    public var icons: Icons
    /// `theme.dim`, 0 to 1: how much of the palette's `bg` lies over
    /// the blurred desktop for `aurora` and `blur`. Nil (omitted): the UI's
    /// default (`linuxDim` on Linux; none on macOS, where the material
    /// tints). See `windowAlpha`.
    public var dim: Double?
    /// `theme.backdrop`, the GTK UI's: `self` (vestal captures the
    /// output and blurs it), `compositor` (a translucent window over the
    /// compositor's blur) or `none` (translucent, no blur asked for). Nil
    /// (omitted): `self` where the compositor can capture, else
    /// `compositor`. The macOS UI ignores it.
    public var backdrop: String?
    /// `theme.blur`: the radius, in points, of `self`'s blur. Nil
    /// (omitted): `linuxBlur`.
    public var blur: Double?
    /// What the library background reads from the engine's data (see
    /// `RenderBackground`). Omitted when it has nothing.
    public var backgroundParams: RenderBackground?
    /// `theme.backgroundFPS`. Nil (omitted): `Backgrounds.defaultFPS`.
    public var backgroundFPS: Int?
    /// `theme.backgroundResolution`. Nil (omitted): the background's own
    /// (`Backgrounds.defaultResolution`).
    public var backgroundResolution: Double?

    public struct Fonts: Equatable, Sendable, Codable {
        public var sans: String?
        public var mono: String?
        public var rounded: String?
        /// The clock and big-number family. Written only when set: a nil
        /// `display` is the node's own default (`style.font`).
        public var display: String?

        public init(sans: String? = nil, mono: String? = nil, rounded: String? = nil, display: String? = nil) {
            self.sans = sans
            self.mono = mono
            self.rounded = rounded
            self.display = display
        }

        // Nulls are written out: `{"sans": null, …}` as in the protocol.
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(sans, forKey: .sans)
            try c.encode(mono, forKey: .mono)
            try c.encode(rounded, forKey: .rounded)
            try c.encodeIfPresent(display, forKey: .display)
        }
    }

    public struct Icons: Equatable, Sendable, Codable {
        public var set: String
        /// Font family per weight: `regular`, `fill`.
        public var fonts: [String: String]
        /// `theme.icons`: `"native"` lets the macOS UI draw the
        /// names it knows as SF Symbols, `"phosphor"` always uses the icon
        /// font. Nil (omitted): the platform's default, native on macOS.
        /// Other UIs always draw the font.
        public var mode: String?

        public init(set: String = "phosphor", fonts: [String: String] = ["regular": "Phosphor", "fill": "Phosphor-Fill"],
                    mode: String? = nil) {
            self.set = set
            self.fonts = fonts
            self.mode = mode
        }
    }

    public init(background: String = "aurora", colors: [String: String] = RenderTheme.tokyoNight,
                fonts: Fonts = Fonts(), icons: Icons = Icons(), dim: Double? = nil, backdrop: String? = nil,
                blur: Double? = nil, backgroundParams: RenderBackground? = nil, backgroundFPS: Int? = nil,
                backgroundResolution: Double? = nil) {
        self.backgroundParams = backgroundParams
        self.backgroundFPS = backgroundFPS
        self.backgroundResolution = backgroundResolution
        self.background = background
        self.colors = colors
        self.fonts = fonts
        self.icons = icons
        self.dim = dim
        self.backdrop = backdrop
        self.blur = blur
    }

    private enum CodingKeys: String, CodingKey {
        case background, colors, fonts, icons, dim, backdrop, blur, backgroundParams, backgroundFPS, backgroundResolution
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        background = try c.decodeIfPresent(String.self, forKey: .background) ?? "aurora"
        colors = try c.decodeIfPresent([String: String].self, forKey: .colors) ?? [:]
        fonts = try c.decodeIfPresent(Fonts.self, forKey: .fonts) ?? Fonts()
        icons = try c.decodeIfPresent(Icons.self, forKey: .icons) ?? Icons()
        dim = try c.decodeIfPresent(Double.self, forKey: .dim).map(Self.clampDim)
        backdrop = try c.decodeIfPresent(String.self, forKey: .backdrop).flatMap { ThemeConfig.backdrops.contains($0) ? $0 : nil }
        blur = try c.decodeIfPresent(Double.self, forKey: .blur).map(Self.clampBlur)
        backgroundParams = try c.decodeIfPresent(RenderBackground.self, forKey: .backgroundParams)
        backgroundFPS = try c.decodeIfPresent(Int.self, forKey: .backgroundFPS).map { min(max($0, Backgrounds.fpsRange.lowerBound), Backgrounds.fpsRange.upperBound) }
        backgroundResolution = try c.decodeIfPresent(Double.self, forKey: .backgroundResolution).map {
            min(max($0, Backgrounds.resolutionRange.lowerBound), Backgrounds.resolutionRange.upperBound)
        }
    }

    /// The `tokyo-night` palette, resolved to `#rrggbbaa`.
    public static let tokyoNight: [String: String] = [
        "text": "#ffffffff",
        "subtle": "#ffffffa6",
        "dim": "#ffffff76",
        "accent": "#7aa1f7ff",
        "good": "#73cf8fff",
        "warn": "#e3c975ff",
        "bad": "#f06b6bff",
        "bg": "#1a1c26ff",
        "track": "#ffffff0f",
        "scrim": "#000000a6",
        "blue": "#7aa1f7ff",
        "green": "#73cf8fff",
        "yellow": "#e3c975ff",
        "red": "#f06b6bff",
        "cyan": "#7dcfffff",
        "purple": "#ba99f7ff",
        "teal": "#73d6c2ff",
        "orange": "#ff9e64ff",
    ]
}

// MARK: - Window background (theme.dim)

extension RenderTheme {
    /// The Linux UI's `theme.dim`: half, so the blurred desktop reads
    /// through as it does under the macOS HUD material. It stays above
    /// Hyprland's default `ignore_alpha` (0.3), below which Hyprland blurs
    /// only the aurora's ribbons. Over a bright desktop that is not enough to
    /// read by, so vestal's own capture is also darkened to `backdropCap`.
    public static let linuxDim = 0.5

    /// The brightest (luma, 0...1) the GTK UI leaves its blurred capture under
    /// the background: `tokyo-night`'s `text` keeps 8:1 and
    /// `dim` 3:1 on it, the other palettes' `text` 5.9:1. 1, no limit, with
    /// `dim` set or a light palette.
    public var backdropCap: Double {
        func luma(_ name: String) -> Double {
            let c = color(name)
            return 0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b
        }
        let bg = luma("bg")
        return dim != nil || bg >= luma("text") ? 1 : max(0.30, bg)
    }

    /// A node color: a palette name, hex, or either with `@alpha`. An
    /// unknown name draws as `text`, as check-config promises.
    public func color(_ spec: String) -> RGBA {
        RGBA(spec, palette: colors) ?? RGBA(spec, palette: Self.tokyoNight) ?? (spec == "text" ? .white : color("text"))
    }

    /// `theme.dim` from the config: a number clamped to 0...1 (check-config
    /// warns outside it); nil when absent or not a finite number.
    public static func dim(_ value: AnyJSON?) -> Double? {
        value?.numberValue.map(clampDim)
    }

    static func clampDim(_ value: Double) -> Double {
        value.isFinite ? min(max(value, 0), 1) : 1
    }

    /// How much of the palette's `bg` covers the desktop behind the
    /// dashboard: all of it for `none`; `dim`, else the UI's `defaultDim`,
    /// for `aurora` and `blur` (over the compositor's blur). A `bg` with its
    /// own alpha is multiplied by it.
    public func windowAlpha(defaultDim: Double) -> Double {
        background == "none" ? 1 : (dim ?? defaultDim)
    }

    /// The GTK window's CSS rule: the palette's `bg` at
    /// `windowAlpha(defaultDim: linuxDim)`.
    ///
    /// With `selfBackdrop` (this show draws its own blurred capture, which
    /// lays the tint itself), the window is clear: the capture, tint and
    /// aurora are one opaque layer that fades in over the desktop.
    public func linuxWindowCSS(selfBackdrop: Bool = false) -> String {
        let bg = color("bg")
        let alpha = selfBackdrop ? 0 : bg.a * windowAlpha(defaultDim: Self.linuxDim)
        return "window.vestal { background-color: \(Format.cssRGBA(red: bg.r, green: bg.g, blue: bg.b, alpha: alpha)); }"
    }
}

// MARK: - Backdrop (theme.backdrop, theme.blur)

extension RenderTheme {
    /// The GTK UI's `theme.blur`: about the macOS HUD material's blur at
    /// scale 1, heavy enough that text behind the dashboard is gone.
    public static let linuxBlur = 48.0

    /// `theme.blur`'s range: from none to far more than anyone needs.
    public static let blurRange = 0.0...200.0

    /// `theme.blur` from the config: a number clamped to `blurRange`
    /// (check-config warns outside it); nil when absent or not a finite
    /// number.
    public static func blur(_ value: AnyJSON?) -> Double? {
        value?.numberValue.map(clampBlur)
    }

    static func clampBlur(_ value: Double) -> Double {
        value.isFinite ? min(max(value, blurRange.lowerBound), blurRange.upperBound) : linuxBlur
    }

    /// `theme.backdrop` from the config, nil unless one of `ThemeConfig.backdrops`.
    public static func backdrop(_ value: AnyJSON?) -> String? {
        value?.stringValue.flatMap { ThemeConfig.backdrops.contains($0) ? $0 : nil }
    }

    /// The backdrop the GTK UI wants: none for a `none` background (the
    /// opaque `bg`), else `backdrop`, else `self`. The UI falls back to
    /// `compositor` when the compositor can't capture the screen.
    public var linuxBackdrop: String {
        background == "none" ? "none" : (backdrop ?? "self")
    }
}
