import Foundation
import VestalCore
import XCTest

/// `theme.dim`: read from the config and clamped, carried in the
/// snapshot's theme, the GTK window's CSS, and check-config's warnings.
final class ThemeDimTests: XCTestCase {
    private func theme(_ text: String) -> RenderTheme {
        guard case .success(let tree) = AnyJSON.parse(Data(text.utf8)) else {
            XCTFail("bad JSON: \(text)")
            return RenderTheme()
        }
        return RenderConfigModel(expanded: ConfigExpansion.expand(tree)).theme
    }

    private func diagnose(_ text: String, platform: ConfigPlatform) -> [ConfigDiagnostic] {
        VestalCoreTests.diagnose(text, platform: platform, otherPlatforms: false)
    }

    // MARK: Decoding

    func testReadFromTheConfigAndClamped() {
        XCTAssertNil(theme(#"{"theme": {}}"#).dim, "unset: the UI's default")
        XCTAssertEqual(theme(#"{"theme": {"dim": 0.8}}"#).dim, 0.8)
        XCTAssertEqual(theme(#"{"theme": {"dim": 1}}"#).dim, 1)
        XCTAssertEqual(theme(#"{"theme": {"dim": 0}}"#).dim, 0)
        XCTAssertEqual(theme(#"{"theme": {"dim": 1.7}}"#).dim, 1)
        XCTAssertEqual(theme(#"{"theme": {"dim": -0.2}}"#).dim, 0)
        XCTAssertNil(theme(#"{"theme": {"dim": "0.8"}}"#).dim, "a string is treated as absent")
        XCTAssertNil(theme(#"{"theme": {"dim": null}}"#).dim)
    }

    func testSnapshotCarriesDimOnlyWhenSet() throws {
        func encoded(_ theme: RenderTheme) throws -> [String: AnyJSON] {
            try XCTUnwrap(JSONDecoder().decode(AnyJSON.self, from: JSONEncoder().encode(theme)).objectValue)
        }
        XCTAssertNil(try encoded(RenderTheme())["dim"], "omitted when unset, so snapshots are unchanged")
        XCTAssertEqual(try encoded(RenderTheme(dim: 0.8))["dim"], .double(0.8))
        let decoded = try JSONDecoder().decode(RenderTheme.self, from: Data(#"{"background": "blur", "dim": 0.75}"#.utf8))
        XCTAssertEqual(decoded.dim, 0.75)
        XCTAssertEqual(decoded, RenderTheme(background: "blur", colors: [:], dim: 0.75))
        XCTAssertEqual(try JSONDecoder().decode(RenderTheme.self, from: Data(#"{"dim": 3}"#.utf8)).dim, 1)
        XCTAssertNil(try JSONDecoder().decode(RenderTheme.self, from: Data("{}".utf8)).dim)
    }

    func testWindowAlpha() {
        XCTAssertEqual(RenderTheme(background: "aurora").windowAlpha(defaultDim: 0.5), 0.5)
        XCTAssertEqual(RenderTheme(background: "blur", dim: 0.8).windowAlpha(defaultDim: 0.5), 0.8)
        XCTAssertEqual(RenderTheme(background: "aurora", dim: 0).windowAlpha(defaultDim: 0.5), 0)
        XCTAssertEqual(RenderTheme(background: "none", dim: 0.2).windowAlpha(defaultDim: 0.5), 1, "none is opaque")
        XCTAssertEqual(RenderTheme.linuxDim, 0.5)
    }

    // MARK: Contrast (theme.dim's cap, `dim` and `subtle`)

    private typealias RGB = [Double]

    private func color(_ name: String, in theme: RenderTheme) -> (rgb: RGB, alpha: Double) {
        let hex = theme.colors[name] ?? RenderTheme.tokyoNight[name]!
        let value = UInt64(hex.dropFirst(), radix: 16)!
        let c = [24, 16, 8, 0].map { Double((value >> UInt64($0)) & 0xff) / 255 }
        return (Array(c[0..<3]), c[3])
    }

    private func luma(_ c: RGB) -> Double { 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2] }

    /// The gray desktop as the GTK UI's shaders leave it: 8 % darker, `bg` at
    /// `dim` over it, no brighter than the cap.
    private func backdrop(_ gray: Double, _ theme: RenderTheme) -> RGB {
        let bg = color("bg", in: theme).rgb
        let tint = theme.windowAlpha(defaultDim: RenderTheme.linuxDim)
        let base = bg.map { gray * 0.92 * (1 - tint) + $0 * tint }
        let scale = min(1, theme.backdropCap / max(luma(base), 0.001))
        return base.map { $0 * scale }
    }

    /// WCAG 2 contrast of a palette color drawn on `background`.
    private func contrast(_ name: String, on background: RGB, _ theme: RenderTheme) -> Double {
        func luminance(_ c: RGB) -> Double { luma(c.map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }) }
        let (rgb, alpha) = color(name, in: theme)
        let drawn = zip(rgb, background).map { $0 * alpha + $1 * (1 - alpha) }
        let (a, b) = (luminance(drawn), luminance(background))
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    func testTextIsReadableOverAnyDesktop() {
        let theme = RenderTheme()
        let bg = color("bg", in: theme).rgb
        XCTAssertEqual(contrast("dim", on: bg, theme), 4.6, accuracy: 0.1)
        XCTAssertEqual(contrast("subtle", on: bg, theme), 7.8, accuracy: 0.1)
        for gray in [1, 0.5, 0.1] {
            let behind = backdrop(gray, theme)
            XCTAssertLessThanOrEqual(luma(behind), 0.3001)
            XCTAssertGreaterThan(contrast("text", on: behind, theme), 8, "\(gray)")
            XCTAssertGreaterThan(contrast("subtle", on: behind, theme), 4.5, "\(gray)")
            XCTAssertGreaterThan(contrast("dim", on: behind, theme), 3, "\(gray)")
        }
    }

    func testEveryPaletteIsReadable() {
        for (name, colors) in RenderPalette.builtin {
            XCTAssertEqual(Set(colors.keys), Set(RenderTheme.tokyoNight.keys), name)
            let theme = RenderTheme(colors: colors)
            func check(_ minima: [String: Double], on background: RGB, _ place: String) {
                for (color, minimum) in minima {
                    XCTAssertGreaterThan(contrast(color, on: background, theme), minimum, "\(name): \(color) on \(place)")
                }
            }
            check(["text": 10, "subtle": 6.5, "dim": 4.5, "accent": 4.5, "good": 4.5, "warn": 4.5, "bad": 4], on: color("bg", in: theme).rgb, "bg")
            for gray in [1, 0.5, 0.1] {
                check(["text": 5.8, "subtle": 4.5, "dim": 2.95], on: backdrop(gray, theme), "a desktop of \(gray)")
            }
        }
    }

    func testTheCapIsOffWithDimSetOrALightPalette() {
        XCTAssertEqual(RenderTheme().backdropCap, 0.3)
        XCTAssertEqual(RenderTheme(dim: 0.5).backdropCap, 1)
        let light = RenderTheme(colors: ["bg": "#f5f5f5ff", "text": "#111111ff"])
        XCTAssertEqual(light.backdropCap, 1)
        // A dark palette's own `bg` is never darkened.
        XCTAssertEqual(RenderTheme(colors: ["bg": "#666666ff"]).backdropCap, 0.4, accuracy: 0.001)
    }

    // MARK: The GTK window's CSS

    func testLinuxWindowCSSUsesDim() {
        XCTAssertEqual(theme(#"{"theme": {}}"#).linuxWindowCSS(),
                       "window.vestal { background-color: rgba(26, 28, 38, 0.500); }")
        XCTAssertEqual(theme(#"{"theme": {"dim": 0.8}}"#).linuxWindowCSS(),
                       "window.vestal { background-color: rgba(26, 28, 38, 0.800); }")
        XCTAssertEqual(theme(#"{"theme": {"background": "blur", "dim": 1.5}}"#).linuxWindowCSS(),
                       "window.vestal { background-color: rgba(26, 28, 38, 1.000); }")
        XCTAssertEqual(theme(#"{"theme": {"background": "none", "dim": 0.8}}"#).linuxWindowCSS(),
                       "window.vestal { background-color: rgba(26, 28, 38, 1.000); }")
        // A `bg` of the user's, with its own alpha (0x80), times dim.
        XCTAssertEqual(theme(##"{"theme": {"colors": {"bg": "#10203080"}, "dim": 0.8}}"##).linuxWindowCSS(),
                       "window.vestal { background-color: rgba(16, 32, 48, 0.402); }")
    }

    func testLinuxWindowCSSIsLocaleSafe() throws {
        // GTK's setlocale(LC_ALL, "") makes String(format:) write "0,800"
        // under a comma-decimal LC_NUMERIC, which breaks the CSS. The Nix
        // test build provides the locale (LOCALE_ARCHIVE in nix/checks.nix).
        let previous = setlocale(LC_NUMERIC, nil).map { String(cString: $0) } ?? "C"
        guard setlocale(LC_NUMERIC, "es_AR.UTF-8") != nil else { throw XCTSkip("no es_AR.UTF-8 locale") }
        defer { setlocale(LC_NUMERIC, previous) }
        XCTAssertEqual(RenderTheme(background: "blur", dim: 0.8).linuxWindowCSS(),
                       "window.vestal { background-color: rgba(26, 28, 38, 0.800); }")
        XCTAssertEqual(Format.cssRGBA(red: 1, green: 0, blue: 0.5, alpha: 0.25), "rgba(255, 0, 128, 0.250)")
    }

    // MARK: check-config

    func testOutOfRangeIsClampedWithAWarning() throws {
        for platform in ConfigPlatform.allCases {
            let high = diagnose(#"{"theme": {"dim": 1.5}}"#, platform: platform)
            let finding = try XCTUnwrap(high.first { $0.pointer == "/theme/dim" }, "\(platform)")
            XCTAssertEqual(finding.code, "invalid-value")
            XCTAssertEqual(finding.severity, .warning)
            XCTAssertTrue(finding.message.contains("using 1"), finding.message)
            XCTAssertEqual(finding.found, "1.5")
            let low = diagnose(#"{"theme": {"dim": -1}}"#, platform: platform).filter { $0.pointer == "/theme/dim" }
            XCTAssertEqual(low.count, 1, "the range warning only")
            XCTAssertTrue(low.first?.message.contains("using 0") == true)
        }
        let wrong = diagnose(#"{"theme": {"dim": "0.8"}}"#, platform: .macos).first { $0.pointer == "/theme/dim" }
        XCTAssertEqual(wrong?.code, "type-mismatch")
        XCTAssertEqual(wrong?.expected, "number")
        XCTAssertEqual(wrong?.found, "string")
    }

    func testInRangeIsClean() {
        for platform in ConfigPlatform.allCases {
            for value in ["0.3", "0.5", "0.8", "1", "0"] {
                XCTAssertEqual(diagnose(#"{"theme": {"dim": \#(value)}}"#, platform: platform).filter { $0.pointer.hasPrefix("/theme") }, [],
                               "\(platform) \(value)")
            }
        }
    }

    /// Below Hyprland's default ignore_alpha, Linux blurs nothing behind the
    /// dashboard: a warning there, with the compositor's blur only (the
    /// default self backdrop blurs its own capture, at any dim).
    func testBelowIgnoreAlphaWarnsOnLinux() throws {
        let compositor = #""backdrop": "compositor", "#
        let linux = try XCTUnwrap(diagnose(#"{"theme": {\#(compositor)"dim": 0.2}}"#, platform: .linux)
            .first { $0.pointer == "/theme/dim" })
        XCTAssertEqual(linux.severity, .warning)
        XCTAssertTrue(linux.message.contains("ignore_alpha"), linux.message)
        XCTAssertEqual(diagnose(#"{"theme": {\#(compositor)"background": "blur", "dim": 0}}"#, platform: .linux)
            .filter { $0.pointer == "/theme/dim" }.count, 1)
        XCTAssertEqual(diagnose(#"{"theme": {\#(compositor)"dim": 0.2}}"#, platform: .macos).filter { $0.pointer == "/theme/dim" }, [])
        XCTAssertEqual(diagnose(#"{"theme": {\#(compositor)"background": "none", "dim": 0.2}}"#, platform: .linux)
            .filter { $0.pointer == "/theme/dim" }, [])
        for backdrop in ["", #""backdrop": "self", "#, #""backdrop": "none", "#] {
            XCTAssertEqual(diagnose(#"{"theme": {\#(backdrop)"dim": 0.2}}"#, platform: .linux)
                .filter { $0.pointer == "/theme/dim" }, [], backdrop)
        }
        // Set in the Linux block, it points there.
        let block = diagnose(#"{"platform": {"linux": {"theme": {\#(compositor)"dim": 0.1}}}}"#, platform: .linux)
        XCTAssertEqual(block.map(\.pointer), ["/platform/linux/theme/dim"])
    }
}
