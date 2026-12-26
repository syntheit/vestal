import Foundation
@testable import VestalCore
import XCTest

/// Resolution, layering, merge and parse errors.
final class ConfigLoaderTests: XCTestCase {
    private func object(_ text: String) -> [String: AnyJSON] {
        json(text).objectValue ?? [:]
    }

    // MARK: Merge

    func testObjectsMergeKeyByKey() {
        let merged = ConfigLoader.merge(
            json(#"{"a": {"x": 1, "y": {"deep": 1, "keep": true}}, "b": 1}"#),
            json(#"{"a": {"y": {"deep": 2}, "z": 3}, "c": "new"}"#))
        XCTAssertEqual(merged, json(#"{"a": {"x": 1, "y": {"deep": 2, "keep": true}, "z": 3}, "b": 1, "c": "new"}"#))
    }

    func testArraysAndScalarsReplace() {
        let merged = ConfigLoader.merge(
            json(#"{"list": [1, 2, 3], "n": 1, "o": {"k": 1}, "s": "x"}"#),
            json(#"{"list": [4], "n": "one", "o": [1], "s": {"now": "object"}}"#))
        XCTAssertEqual(merged, json(#"{"list": [4], "n": "one", "o": [1], "s": {"now": "object"}}"#))
    }

    func testNullDeletes() {
        let merged = ConfigLoader.merge(
            json(#"{"widgets": {"media": {"type": "media"}, "clock": {"type": "clock", "title": "t"}}}"#),
            json(#"{"widgets": {"media": null, "clock": {"title": null}, "gone": null}}"#))
        XCTAssertEqual(merged, json(#"{"widgets": {"clock": {"type": "clock"}}}"#))
    }

    func testNullsInsideNewObjectsAreStrippedButListsAreKept() {
        let merged = ConfigLoader.merge(
            json(#"{"a": 1}"#),
            json(#"{"b": {"x": null, "y": {"z": null, "w": 1}, "l": [null, {"m": null}]}}"#))
        XCTAssertEqual(merged, json(#"{"a": 1, "b": {"y": {"w": 1}, "l": [null, {"m": null}]}}"#))
    }

    // MARK: Layering

    func testPlatformBlockOverridesAndIsStripped() {
        let user = object("""
        {"hotkey": "f3", "theme": {"background": "blur"},
         "platform": {"macos": {"hotkey": "cmd+space", "theme": {"palette": "p"}},
                      "linux": {"hotkey": "home", "widgets": {"clock": null}}}}
        """)
        let defaults = json(#"{"version": 1, "theme": {"palette": "tokyo-night", "background": "aurora"}, "widgets": {"clock": {"type": "clock"}}}"#)

        let mac = ConfigLoader.layer(defaults: defaults, user: user, platform: .macos)
        XCTAssertEqual(mac, json("""
        {"version": 1, "hotkey": "cmd+space", "theme": {"palette": "p", "background": "blur"},
         "widgets": {"clock": {"type": "clock"}}}
        """))
        let linux = ConfigLoader.layer(defaults: defaults, user: user, platform: .linux)
        XCTAssertEqual(linux, json("""
        {"version": 1, "hotkey": "home", "theme": {"palette": "tokyo-night", "background": "blur"}, "widgets": {}}
        """))
        XCTAssertNil(mac.objectValue?["platform"])
        XCTAssertNil(linux.objectValue?["platform"])
    }

    func testPlatformNeverReachesTheDecoder() {
        let loaded = ConfigLoader.load(data: Data("""
        {"platform": {"macos": {"platform": {"linux": {}}, "version": 1}, "linux": {"version": 1}}}
        """.utf8), platform: .macos)
        XCTAssertNil(loaded.merged.objectValue?["platform"])
        XCTAssertEqual(loaded.warnings.map(\.path), ["platform.macos.platform"])
    }

    func testOtherPlatformWarningsAreTagged() {
        let text = """
        {"platform": {"macos": {"widgets": {"clock": {"mac": 1}}}, "linux": {"widgets": {"clock": {"lin": 1}}}}}
        """
        let onMac = ConfigLoader.load(data: Data(text.utf8), platform: .macos).warnings
        XCTAssertEqual(onMac.map(\.path), ["widgets.clock.mac", "widgets.clock.lin"])
        XCTAssertEqual(onMac.map(\.platform), [nil, .linux])
        XCTAssertTrue(onMac[1].description.hasPrefix("[linux] widgets.clock.lin: unknown key"))
        let onLinux = ConfigLoader.load(data: Data(text.utf8), platform: .linux).warnings
        XCTAssertEqual(onLinux.map(\.path), ["widgets.clock.lin", "widgets.clock.mac"])
        XCTAssertEqual(onLinux.map(\.platform), [nil, .macos])
    }

    // MARK: Resolution

    func testALinkWithoutItsTargetIsAnUnreadableConfig() throws {
        let dir = try makeTemporaryDirectory().path
        let environment = ["XDG_CONFIG_HOME": dir]
        try FileManager.default.createDirectory(atPath: dir + "/vestal", withIntermediateDirectories: true)
        XCTAssertNil(ConfigLoader.load(environment: environment, home: "/home/me").path)

        try FileManager.default.createSymbolicLink(atPath: dir + "/vestal/config.json", withDestinationPath: "../gone.json")
        let loaded = ConfigLoader.load(environment: environment, home: "/home/me")
        XCTAssertEqual(loaded.path, dir + "/vestal/config.json")
        XCTAssertEqual(loaded.warnings.map(\.kind), [.unreadable])
        XCTAssertEqual(loaded.warnings.first?.message,
                       "a link to \(dir)/vestal/../gone.json, which is missing")
        XCTAssertEqual(ConfigCommands.checkConfig([], environment: environment, home: "/home/me").status, 1)
    }

    func testARelativeLinkWithoutItsTargetLeadsToItsOwnFolder() throws {
        let link = "vestal-test-\(UUID().uuidString).json"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "gone.json")
        defer { try? FileManager.default.removeItem(atPath: link) }
        XCTAssertEqual(ConfigLoader.watchedEntries(link), [link, "gone.json"])
    }

    func testVestalConfigWinsEvenWhenMissing() {
        let path = ConfigLoader.resolvePath(
            environment: ["VESTAL_CONFIG": "~/cfg/vestal.json", "XDG_CONFIG_HOME": "/xdg"],
            home: "/home/me", fileExists: { _ in true })
        XCTAssertEqual(path, "/home/me/cfg/vestal.json")
    }

    func testXDGThenHomeFallback() throws {
        let root = try makeTemporaryDirectory()
        let home = root.appendingPathComponent("home").path
        let xdg = root.appendingPathComponent("xdg").path
        let exists = { (path: String) in FileManager.default.fileExists(atPath: path) }

        // Nothing on disk: no file, whichever base applies.
        XCTAssertNil(ConfigLoader.resolvePath(environment: [:], home: home, fileExists: exists))
        XCTAssertNil(ConfigLoader.resolvePath(environment: ["XDG_CONFIG_HOME": xdg], home: home, fileExists: exists))

        let homeFile = try write("{}", to: "\(home)/.config/vestal/config.json")
        XCTAssertEqual(ConfigLoader.resolvePath(environment: [:], home: home, fileExists: exists), homeFile)
        XCTAssertEqual(ConfigLoader.resolvePath(environment: ["XDG_CONFIG_HOME": "", "VESTAL_CONFIG": ""],
                                                home: home, fileExists: exists), homeFile)
        // A set XDG_CONFIG_HOME is used alone, without falling back to ~/.config.
        XCTAssertNil(ConfigLoader.resolvePath(environment: ["XDG_CONFIG_HOME": xdg], home: home, fileExists: exists))

        let xdgFile = try write("{}", to: "\(xdg)/vestal/config.json")
        XCTAssertEqual(ConfigLoader.resolvePath(environment: ["XDG_CONFIG_HOME": xdg], home: home, fileExists: exists), xdgFile)
        // A relative XDG_CONFIG_HOME is invalid per the spec and ignored.
        XCTAssertEqual(ConfigLoader.resolvePath(environment: ["XDG_CONFIG_HOME": "rel"], home: home, fileExists: exists), homeFile)

        let explicit = try write("{}", to: "\(root.path)/explicit.json")
        XCTAssertEqual(ConfigLoader.resolvePath(environment: ["XDG_CONFIG_HOME": xdg, "VESTAL_CONFIG": explicit],
                                                home: home, fileExists: exists), explicit)
    }

    func testLoadReadsTheResolvedFile() throws {
        let root = try makeTemporaryDirectory()
        let file = try write(#"{"hotkey": "f3"}"#, to: "\(root.path)/xdg/vestal/config.json")
        let loaded = ConfigLoader.load(environment: ["XDG_CONFIG_HOME": "\(root.path)/xdg"], home: root.path)
        XCTAssertEqual(loaded.path, file)
        XCTAssertEqual(loaded.config.hotkey, "f3")
        XCTAssertEqual(loaded.warnings, [])

        let none = ConfigLoader.load(environment: [:], home: root.path)
        XCTAssertNil(none.path)
        XCTAssertEqual(none.config, DefaultConfig.config)
        XCTAssertEqual(none.merged, DefaultConfig.tree)
    }

    func testMissingVestalConfigFileWarnsAndUsesDefaults() throws {
        let root = try makeTemporaryDirectory()
        let loaded = ConfigLoader.load(environment: ["VESTAL_CONFIG": "\(root.path)/nope.json"], home: root.path)
        XCTAssertEqual(loaded.path, "\(root.path)/nope.json")
        XCTAssertEqual(loaded.warnings.map(\.kind), [.unreadable])
        XCTAssertTrue(loaded.hasErrors)
        XCTAssertEqual(loaded.config, DefaultConfig.config)
    }

    // MARK: Parse errors

    func testParseErrorKeepsDefaultsAndReportsLineAndColumn() {
        let loaded = ConfigLoader.load(data: Data("{\n  \"version\": 1,\n  \"hotkey\": x\n}\n".utf8), path: "/c.json")
        XCTAssertEqual(loaded.config, DefaultConfig.config)
        XCTAssertEqual(loaded.merged, DefaultConfig.tree)
        XCTAssertEqual(loaded.warnings.count, 1)
        let warning = loaded.warnings[0]
        XCTAssertEqual(warning.kind, .invalidJSON)
        XCTAssertTrue(warning.isError)
        XCTAssertEqual(warning.line, 3)
        XCTAssertNotNil(warning.column)
        XCTAssertTrue(warning.description.hasPrefix("line 3, column "), warning.description)
    }

    func testTruncatedFilePointsAtTheEnd() {
        let result = AnyJSON.parse(Data("{\n \"a\": [1, 2\n".utf8))
        guard case .failure(let error) = result else { return XCTFail("parsed a truncated document") }
        #if os(Linux)
        // corelibs reports no position for a truncated file; the end is where it broke.
        XCTAssertEqual(error.line, 3)
        XCTAssertEqual(error.column, 1)
        #endif
        XCTAssertFalse(error.message.isEmpty)
    }

    func testPositionsFromEachFoundationErrorForm() {
        let data = Data("{\n  \"a\": x\n}".utf8)
        func locate(_ info: [String: Any]) -> JSONParseError {
            AnyJSON.locate(NSError(domain: NSCocoaErrorDomain, code: 3840, userInfo: info), in: data)
        }
        // corelibs: a byte offset in the message.
        XCTAssertEqual(locate([NSDebugDescriptionErrorKey: "Invalid value around character 9."]),
                       JSONParseError(message: "invalid value", line: 2, column: 8))
        // Darwin: the offset in userInfo wins over the message's line and column.
        XCTAssertEqual(locate([NSDebugDescriptionErrorKey: "Unexpected character 'x' around line 2, column 8.",
                               "NSJSONSerializationErrorIndex": 9]),
                       JSONParseError(message: "unexpected character 'x'", line: 2, column: 8))
        // Darwin's message alone: its columns count from 0.
        XCTAssertEqual(locate([NSDebugDescriptionErrorKey: "Invalid value around line 2, column 7."]),
                       JSONParseError(message: "invalid value", line: 2, column: 8))
        XCTAssertEqual(locate([NSDebugDescriptionErrorKey: "Unexpected end of file during JSON parse."]),
                       JSONParseError(message: "unexpected end of file during JSON parse", line: 3, column: 2))
        XCTAssertEqual(locate([NSDebugDescriptionErrorKey: "Something else."]),
                       JSONParseError(message: "something else"))
    }

    func testTrailingCommasAreErrorsEverywhere() {
        func failure(_ text: String) -> JSONParseError? {
            guard case .failure(let error) = AnyJSON.parse(Data(text.utf8)) else { return nil }
            return error
        }
        XCTAssertEqual(failure("{\"a\": [1, 2,]}"), JSONParseError(message: "trailing comma", line: 1, column: 12))
        XCTAssertEqual(failure("{\n  \"a\": 1 ,\n}"), JSONParseError(message: "trailing comma", line: 2, column: 10))
        // Commas inside strings, escaped quotes included, are data.
        XCTAssertNil(failure(#"{"a": "x,]", "b": "q\",}", "c": [1, 2]}"#))
        let loaded = ConfigLoader.load(data: Data("{\"hotkey\": null,}".utf8))
        XCTAssertEqual(loaded.warnings.map(\.kind), [.invalidJSON])
        XCTAssertEqual(loaded.warnings.first?.description,
                       "line 1, column 16: invalid JSON: trailing comma")
        XCTAssertEqual(loaded.runtimeWarnings,
                       ["line 1, column 16: invalid JSON: trailing comma; using the built-in defaults"])
    }

    func testByteOrderMarkIsSkipped() {
        let loaded = ConfigLoader.load(data: Data([0xEF, 0xBB, 0xBF] + Array("{\"hotkey\": \"f3\"}".utf8)))
        XCTAssertEqual(loaded.warnings, [])
        XCTAssertEqual(loaded.config.hotkey, "f3")
    }

    func testTopLevelMustBeAnObject() {
        for text in ["[1]", "\"x\"", "3", "null"] {
            let loaded = ConfigLoader.load(data: Data(text.utf8))
            XCTAssertEqual(loaded.warnings.map(\.kind), [.invalidJSON], text)
            XCTAssertEqual(loaded.config, DefaultConfig.config, text)
        }
    }

    func testLineAndColumnFromOffset() {
        let data = Data("{\n  \"é\": x\n}".utf8)
        XCTAssertEqual(AnyJSON.lineAndColumn(ofOffset: 0, in: data).line, 1)
        XCTAssertEqual(AnyJSON.lineAndColumn(ofOffset: 0, in: data).column, 1)
        // "x" is byte 10 ("é" takes two bytes) but the 8th character of line 2.
        XCTAssertEqual(AnyJSON.lineAndColumn(ofOffset: 10, in: data).line, 2)
        XCTAssertEqual(AnyJSON.lineAndColumn(ofOffset: 10, in: data).column, 8)
        XCTAssertEqual(AnyJSON.lineAndColumn(ofOffset: 99, in: data).line, 3)
        XCTAssertEqual(AnyJSON.lineAndColumn(ofOffset: 99, in: data).column, 2)
    }

    // MARK: Defaults and the example

    func testDefaultsParseAndValidateWithoutWarnings() {
        XCTAssertNotEqual(DefaultConfig.tree, .object([:]))
        let loaded = ConfigLoader.load(data: Data(DefaultConfig.json.utf8))
        XCTAssertEqual(loaded.warnings, [])
        XCTAssertEqual(loaded.merged, DefaultConfig.tree)
        var config = loaded.config
        XCTAssertEqual(config.expanded?.userViews, ["main"])
        config.expanded?.userViews = nil
        XCTAssertEqual(config, DefaultConfig.config)
    }

    func testDefaultsAreGeneric() {
        let config = DefaultConfig.config
        XCTAssertNil(config.hotkey)
        XCTAssertEqual(config.theme, ThemeConfig(palette: "tokyo-night", background: "aurora"))
        XCTAssertEqual(config.views["main"]?.order, ["clock", "systemBar", "media", "agenda", "systems", "weather"])
        XCTAssertEqual(config.widgets["clock"], WidgetConfig(type: "clock"))
        XCTAssertEqual(config.widgets["systemBar"]?.show, ["uptime", "disk", "battery", "network"])
        XCTAssertEqual(config.widgets["media"], WidgetConfig(type: "media", hideWhenOff: true))
        XCTAssertEqual(config.widgets["agenda"], WidgetConfig(type: "agendaList", source: "calendar", maxEvents: 5))
        XCTAssertEqual(config.widgets["systems"]?.hosts, [HostConfig(name: LocalHost.shortName, source: "local")])
        XCTAssertEqual(config.sources["calendar"]?.type, "calendar")
        XCTAssertEqual(config.sources["weather"]?.url, "https://wttr.in/?m&format=j1")
        // Plus the media preset's inline source (v0.4 expansion).
        XCTAssertEqual(Set(config.sources.keys.filter { !$0.hasPrefix("inline:") }),
                       ["weather", "calendar", "system", "media", "claude", "codex"])
        let spotify = SourceConfig(type: "media", player: ["Spotify"])
        XCTAssertEqual(config.sources[spotify.inlineName], spotify)
    }

    /// `examples/full.json` is 9c17bfc's DefaultConfig, value for value, plus
    /// the documented deltas: `eventkit` is now `calendar`; the exchange
    /// widget is titled "Currencies" (what the view showed, whatever the
    /// config said); `spotify` is a `media` widget naming its player; and the
    /// Claude limits, privacy command and state file that were hardcoded are
    /// options. Titles and units spell out their defaults.
    func testFullExampleIsTheOldDashboard() throws {
        let config = ConfigLoader.load(path: Fixture.example("full.json").path, platform: .macos).config
        func rate(_ code: String) -> PickItem {
            PickItem(label: code, pick: "rates.\(code)", format: "decimal")
        }
        let expected = Config(
            version: 1,
            hotkey: nil,
            theme: ThemeConfig(palette: "tokyo-night", background: "aurora"),
            sources: [
                "weather": SourceConfig(type: "http", url: "https://wttr.in/Lisbon?m&format=j1", refresh: "30m", parse: "json"),
                "rates": SourceConfig(
                    type: "http",
                    url: "https://api.frankfurter.dev/v1/latest?base=USD&symbols=EUR,GBP,JPY",
                    refresh: "4h", parse: "json"),
                "calendar": SourceConfig(type: "calendar", refresh: "5m", days: 1),
                "system": SourceConfig(type: "system"),
                "media": SourceConfig(type: "media", player: ["auto"]),
                "claude": SourceConfig(type: "claude"),
                "codex": SourceConfig(type: "codex"),
            ],
            widgets: [
                "clock": WidgetConfig(type: "clock", worldClocks: [
                    WorldClock(label: "LIS", tz: "Europe/Lisbon"),
                    WorldClock(label: "NYC", tz: "America/New_York"),
                    WorldClock(label: "TYO", tz: "Asia/Tokyo"),
                ]),
                "systemBar": WidgetConfig(
                    type: "systemBar",
                    show: ["uptime", "disk", "battery", "claudeUsage", "network", "privacy"],
                    privacy: PrivacyConfig(command: ["bash", "~/bin/toggle-privacy"],
                                           stateFile: "~/.cache/privacy-mode")),
                "claude": WidgetConfig(type: "claudeUsage"),
                "spotify": WidgetConfig(type: "media", player: "Spotify", hideWhenOff: true),
                "agenda": WidgetConfig(type: "agendaList", title: "Today", source: "calendar", maxEvents: 5),
                "systems": WidgetConfig(
                    type: "systemHealth", title: "Systems",
                    hosts: [
                        HostConfig(name: "atlas", source: "local"),
                        HostConfig(name: "nas", url: "https://nas.example.com"),
                        HostConfig(name: "edge", url: "https://edge.example.com"),
                        HostConfig(name: "backup", url: "https://backup.example.com"),
                    ],
                    provider: "foyer"),
                "exchange": WidgetConfig(
                    type: "keyValueList", title: "Currencies", source: "rates",
                    items: [rate("EUR"), rate("GBP"), rate("JPY")]),
                "weather": WidgetConfig(
                    type: "weatherCard", title: "Weather", source: "weather",
                    fields: [
                        "location": ".nearest_area[0].areaName[0].value",
                        "region": ".nearest_area[0].region[0].value",
                        "condition": ".current_condition[0].weatherDesc[0].value",
                        "temp": ".current_condition[0].temp_C",
                        "sunrise": ".weather[0].astronomy[0].sunrise",
                        "sunset": ".weather[0].astronomy[0].sunset",
                    ],
                    units: "metric"),
            ],
            views: [
                "main": ViewConfig(order: ["clock", "systemBar", "spotify", "agenda", "systems", "exchange", "weather"],
                                   layout: "stack"),
            ])
        // Key by key, so a failure names what differs.
        XCTAssertEqual(config.version, expected.version)
        XCTAssertEqual(config.hotkey, expected.hotkey)
        XCTAssertEqual(config.theme, expected.theme)
        XCTAssertEqual(config.views, expected.views)
        // v0.4: the presets' inline sources and the adapter's `host:<name>`
        // sources come in with the expansion.
        let named = config.sources.filter { !$0.key.hasPrefix("inline:") && !$0.key.hasPrefix("host:") }
        XCTAssertEqual(Set(named.keys), Set(expected.sources.keys))
        XCTAssertEqual(Set(config.sources.keys.filter { $0.hasPrefix("host:") }), ["host:nas", "host:edge", "host:backup"])
        for (name, source) in expected.sources { XCTAssertEqual(config.sources[name], source, name) }
        XCTAssertEqual(Set(config.widgets.keys), Set(expected.widgets.keys))
        for (key, widget) in expected.widgets { XCTAssertEqual(config.widgets[key], widget, key) }
        var plain = config
        plain.sources = named
        plain.expanded = nil
        XCTAssertEqual(plain, expected)
    }

    // MARK: Helpers

    @discardableResult
    private func write(_ text: String, to path: String) throws -> String {
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return path
    }
}
