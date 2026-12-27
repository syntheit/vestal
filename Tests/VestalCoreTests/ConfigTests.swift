import Foundation
import VestalCore
import XCTest

final class ConfigTests: XCTestCase {
    private func decode(_ json: String) throws -> Config {
        try JSONDecoder().decode(Config.self, from: Data(json.utf8))
    }

    func testEmptyObjectDecodesToDefaults() throws {
        let config = try decode("{}")
        XCTAssertEqual(config.version, 1)
        XCTAssertNil(config.hotkey)
        XCTAssertEqual(config.theme, ThemeConfig(palette: "tokyo-night", background: "aurora"))
        XCTAssertTrue(config.sources.isEmpty)
    }

    func testMissingOptionalFieldsFallBack() throws {
        let config = try decode("""
        {
          "sources": {"weather": {"type": "http", "url": "https://example.com/w"}},
          "theme": {"palette": "other"}
        }
        """)
        XCTAssertEqual(config.sources["weather"], SourceConfig(
            type: "http", url: "https://example.com/w", refresh: "30m", parse: "json"))
        XCTAssertEqual(config.theme.palette, "other")
        XCTAssertEqual(config.theme.background, "aurora")
    }

    func testUnknownKeysAreIgnored() throws {
        let config = try decode(#"{"version": 1, "futureKey": [1, 2], "sources": {"m": {"type": "media", "someday": true}}}"#)
        XCTAssertEqual(config.sources["m"], SourceConfig(type: "media"))
    }

    func testEntriesWithoutTypeAreDroppedAlone() throws {
        let config = try decode("""
        {"sources": {"x": {"url": "https://example.com"}, "y": {"type": "http"}}}
        """)
        XCTAssertEqual(Set(config.sources.keys), ["y"])
    }

    func testWrongTypedValuesCountAsAbsent() throws {
        let config = try decode("""
        {"version": "1", "theme": {"palette": 3},
         "sources": {"s": {"type": "http", "refresh": 5, "days": "2"}}}
        """)
        XCTAssertEqual(config.version, 1)
        XCTAssertEqual(config.theme.palette, "tokyo-night")
        XCTAssertEqual(config.sources["s"], SourceConfig(type: "http"))
    }

    func testTypeAliases() throws {
        XCTAssertEqual(try decode(#"{"sources": {"cal": {"type": "eventkit"}}}"#).sources["cal"]?.type, "calendar")
    }

    func testSchemaAdditionsDecode() throws {
        let config = try decode("""
        {
          "sources": {
            "cmd": {"type": "command", "argv": ["foo", "--bar"], "timeout": "3s", "refresh": "1m",
                    "parse": "raw", "env": {"A": "1"}},
            "cal": {"type": "calendar", "days": 3, "calendars": ["Work"]}
          }
        }
        """)
        XCTAssertEqual(config.sources["cmd"], SourceConfig(
            type: "command", refresh: "1m", parse: "raw", argv: ["foo", "--bar"], timeout: "3s", env: ["A": "1"]))
        XCTAssertEqual(config.sources["cal"], SourceConfig(type: "calendar", days: 3, calendars: ["Work"]))
    }

    func testLocalHostNameIsShort() {
        XCTAssertFalse(LocalHost.shortName.isEmpty)
        XCTAssertFalse(LocalHost.shortName.contains("."))
    }

    // MARK: Theme

    func testPaletteNames() {
        XCTAssertEqual(ThemeConfig().paletteName, "tokyo-night")
        XCTAssertEqual(ThemeConfig(palette: "solarized").paletteName, "tokyo-night")
        XCTAssertEqual(ThemeConfig(palette: "").paletteName, ThemeConfig.defaultPalette)
    }

    func testBackgrounds() {
        XCTAssertEqual(ThemeConfig(background: "aurora").backgroundStyle, .aurora)
        XCTAssertEqual(ThemeConfig(background: "blur").backgroundStyle, .blur)
        XCTAssertEqual(ThemeConfig(background: "none").backgroundStyle, .solid)
        XCTAssertEqual(ThemeConfig(background: "video").backgroundStyle, .aurora)
    }

    // MARK: AnyJSON

    func testAnyJSONDecodesEachScalarKind() throws {
        let values = try JSONDecoder().decode(
            [String: AnyJSON].self,
            from: Data(#"{"s": "blue", "i": 7, "d": 2.5, "b": false, "n": null}"#.utf8))
        XCTAssertEqual(values, ["s": .string("blue"), "i": .int(7), "d": .double(2.5), "b": .bool(false), "n": .null])
    }

    func testAnyJSONDecodesContainers() throws {
        let value = try JSONDecoder().decode(AnyJSON.self, from: Data(#"{"a": [1, 2.5, "x", null, {"b": true}], "o": {}}"#.utf8))
        XCTAssertEqual(value, .object([
            "a": .array([.int(1), .double(2.5), .string("x"), .null, .object(["b": .bool(true)])]),
            "o": .object([:]),
        ]))
        XCTAssertEqual(try JSONDecoder().decode(AnyJSON.self, from: JSONEncoder().encode(value)), value)
    }

    // MARK: Durations

    func testDurationUnits() {
        XCTAssertEqual(ConfigDuration.parse("30s"), .seconds(30))
        XCTAssertEqual(ConfigDuration.parse("5m"), .seconds(300))
        XCTAssertEqual(ConfigDuration.parse("4h"), .seconds(14_400))
        XCTAssertEqual(ConfigDuration.parse("1d"), .seconds(86_400))
        XCTAssertEqual(ConfigDuration.parse(" 2h "), .seconds(7_200))
        XCTAssertEqual(ConfigDuration.seconds("5m"), 300)
    }

    func testInvalidDurations() {
        // The last one overflows an Int in seconds; it used to trap.
        for input in ["", "5", "m", "5x", "0s", "-5m", "1.5h", "5 m", "5M", "h5", "9223372036854775807d"] {
            XCTAssertNil(ConfigDuration.parse(input), "\"\(input)\" should not parse")
            XCTAssertNil(ConfigDuration.seconds(input))
        }
        XCTAssertEqual(ConfigDuration.parse("9223372036854775807s"), .seconds(36_525 * 86_400), "a century at most")
        let calendar = try? JSONDecoder().decode(SourceConfig.self, from: Data(#"{"type": "calendar", "days": 9000000000000000000}"#.utf8))
        XCTAssertEqual(calendar?.days, 36_525)
    }
}
