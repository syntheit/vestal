import XCTest
@testable import VestalCore

final class RGBATests: XCTestCase {
    private func palette(_ colors: [String: String]) -> RenderPalette {
        RenderPalette(theme: .object(["colors": .object(colors.mapValues(AnyJSON.string))]))
    }

    /// Every spelling of a color, and what the config, the color functions and
    /// the native UIs make of it.
    func testSpellings() throws {
        let palette = palette(["glass": "#abcd", "pane": "glass@0.5", "sheet": "pane", "a@0.5": "#010203"])
        let theme = RenderTheme(colors: palette.colors)
        var functions = JQFunctions()
        VestalFunctions.register(into: &functions)
        let context = JQEvalContext(userInfo: [VestalFunctions.paletteKey: palette.colors])
        let table: [(spec: String, hex: String?)] = [
            ("#abc", "#aabbccff"), ("#abcd", "#aabbccdd"), ("#aabbcc", "#aabbccff"), ("#aabbccdd", "#aabbccdd"), ("#ABCD", "#aabbccdd"),
            ("accent", "#7aa1f7ff"), ("glass", "#aabbccdd"), ("pane", "#aabbcc6f"), ("sheet", "#aabbcc6f"), ("a@0.5", "#010203ff"),
            ("accent@0.5", "#7aa1f780"), ("#abc@0.5", "#aabbcc80"), ("#abcf@0.5", "#aabbcc80"), ("accent@0.5@0.5", "#7aa1f740"),
            ("accent@2", "#7aa1f7ff"), ("accent@-1", "#7aa1f700"), (" accent ", "#7aa1f7ff"), ("\t#abcd ", "#aabbccdd"),
            ("", nil), ("#", nil), ("#ab", nil), ("#abcde", nil), ("#abcdefa", nil), ("#aabbccdde", nil), ("#abcg", nil), ("#+fffff", nil),
            ("abc", nil), ("nope", nil), ("nope@0.5", nil), ("accent@", nil), ("@0.5", nil), ("accent@half", nil), ("accent@nan", nil),
            ("accent@inf", nil), ("accent @0.5", nil),
        ]
        for (spec, hex) in table {
            XCTAssertEqual(palette.rgba(spec)?.hex, hex, spec)
            let mixed = try? JQExpression("color_mix(.; .; 0)", functions: functions).first(.string(spec), context: context)
            XCTAssertEqual(mixed, hex.map(JQValue.string), spec)
            if spec == spec.trimmingCharacters(in: .whitespaces) {
                XCTAssertEqual(theme.color(spec).hex, hex ?? "#ffffffff", "\(spec): an unknown color draws as text")
            }
        }
        XCTAssertEqual(palette.resolve(" accent "), "accent", "a node carries the name")
        XCTAssertEqual(palette.problems, [])
    }

    func testPaletteEntriesThatAreNotColors() {
        let palette = palette(["loop": "pool", "pool": "loop", "good": "#ggg", "brand": "nope@0.5"])
        XCTAssertEqual(palette.problems.count, 4, "\(palette.problems)")
        XCTAssertNil(palette.colors["loop"])
        XCTAssertEqual(RenderTheme(colors: ["text": "#010203"]).color("loop").hex, "#010203ff")
        XCTAssertEqual(RenderTheme(colors: [:]).color("good").hex, "#73cf8fff", "a theme without the name: tokyo-night's")
        XCTAssertEqual(RenderTheme(colors: ["text": "nope"]).color("nope").hex, "#ffffffff")
    }

    func testAlphaIsClamped() {
        let half = RGBA(r: 1, g: 0, b: 0, a: 0.5)
        XCTAssertEqual(half.withAlpha(0.5).a, 0.25)
        XCTAssertEqual(half.withAlpha(3).a, 0.5)
        XCTAssertEqual(half.withAlpha(-1).a, 0)
        XCTAssertEqual(half.mixed(with: .clear, t: 0.5).hex, "#80000040")
    }

    func testEveryByteSurvivesTheRoundTrip() {
        for byte in 0...255 {
            let hex = String(format: "#%02x%02x%02x%02x", byte, 255 - byte, byte, byte)
            XCTAssertEqual(RGBA(hex: hex)?.hex, hex)
        }
    }
}
