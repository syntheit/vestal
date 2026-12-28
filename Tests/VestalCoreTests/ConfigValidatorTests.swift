import Foundation
@testable import VestalCore
import XCTest

/// What `check-config` warns about.
final class ConfigValidatorTests: XCTestCase {
    /// Warnings for a user file layered on the defaults. Nothing is reported
    /// twice, and each original preset under `widgets` gets the same ones when
    /// it is written inside another widget instead.
    private func warnings(_ text: String, platform: ConfigPlatform = .macos, line: UInt = #line) -> [ConfigWarning] {
        let loaded = ConfigLoader.load(data: Data(text.utf8), platform: platform)
        XCTAssertEqual(Set(loaded.warnings.map(\.description)).count, loaded.warnings.count, "\(loaded.warnings)", line: line)
        let widgets = json(text).objectValue?["widgets"]?.objectValue ?? [:]
        for name in widgets.keys.sorted() {
            guard let widget = loaded.merged.objectValue?["widgets"]?.objectValue?[name], let type = widget.objectValue?["type"]?.stringValue,
                  OriginalWidgets.keysByType[OriginalWidgets.canonicalType(type)] != nil else { continue }
            func found(_ loaded: LoadedConfig, at place: String) -> [String] {
                (loaded.warnings + loaded.notes.filter { $0.code == "ignored" }).filter { $0.path == place || $0.path.hasPrefix(place + ".") }.map {
                    // An unknown source has always been an error there.
                    let severity = $0.code == "unknown-source" && $0.path == place + ".source" ? "" : "\($0.severity ?? .warning) "
                    return (severity + $0.description).replacingOccurrences(of: place, with: "")
                }.sorted()
            }
            var top = loaded.merged.objectValue!
            let deleted = DefaultConfig.tree.objectValue!["sources"]!.objectValue!.mapValues { _ in AnyJSON.null }
            top["sources"] = .object(deleted.merging(top["sources"]?.objectValue ?? [:]) { $1 })
            for (key, value) in ["widgets": #"{"\#(name)": null}"#,
                                 "views": #"{"inline": {"children": [{"type": "stack", "children": [\#(widget.canonicalText())]}]}}"#] {
                top[key] = .object((top[key]?.objectValue ?? [:]).merging(json(value).objectValue!) { $1 })
            }
            let inline = ConfigLoader.load(data: AnyJSON.object(top).canonicalData(), platform: platform)
            XCTAssertEqual(found(inline, at: "views.inline.children[0].children[0]"), found(loaded, at: "widgets.\(name)"), name, line: line)
        }
        return loaded.warnings
    }

    private func pairs(_ text: String) -> [String: ConfigWarning.Kind] {
        var result: [String: ConfigWarning.Kind] = [:]
        for warning in warnings(text) { result[warning.path] = warning.kind }
        return result
    }

    func testGesture() {
        XCTAssertEqual(warnings(#"{"gesture": "pinch"}"#), [])
        XCTAssertEqual(warnings(#"{"gesture": null}"#), [])
        XCTAssertEqual(warnings(#"{"gesture": "swipe"}"#).first?.kind, .invalidValue)
        XCTAssertEqual(warnings(#"{"gesture": 3}"#).first?.kind, .wrongType)
    }

    // MARK: Hotkey

    func testHotkeys() {
        XCTAssertEqual(warnings(#"{"hotkey": "f3"}"#), [])
        XCTAssertEqual(warnings(#"{"hotkey": "cmd+shift+space"}"#), [])
        XCTAssertEqual(warnings(#"{"hotkey": null}"#), [])
        let bad = warnings(#"{"hotkey": "shift+a"}"#)
        XCTAssertEqual(bad.map(\.description), [
            "hotkey: 'shift+a': 'a' needs cmd, ctrl or alt, or it would be taken from every app"
                + " (only f1-f20, home and end may stand alone); no hotkey is registered",
        ])
        XCTAssertEqual(bad.first?.kind, .invalidValue)
        XCTAssertEqual(warnings(#"{"hotkey": "cmd+"}"#).first?.kind, .invalidValue)
        XCTAssertEqual(warnings(#"{"hotkey": 3}"#).first?.kind, .wrongType)
    }

    // MARK: Unknown keys

    func testUnknownKeysAtEveryLevel() {
        let found = pairs("""
        {
          "extra": 1,
          "theme": {"typefce": "x"},
          "sources": {
            "h": {"type": "http", "url": "https://x.example", "cookies": {}},
            "c": {"type": "command", "argv": ["x"], "url": "https://x.example"},
            "k": {"type": "calendar", "parse": "raw"}
          },
          "widgets": {
            "clock": {"type": "clock", "title": "Now", "worldClocks": [{"label": "U", "tz": "UTC", "city": "x"}]},
            "media": {"type": "media", "sauce": "h"},
            "systems": {"type": "systemHealth", "hosts": [{"source": "local", "port": 1}]},
            "fx": {"type": "keyValueList", "source": "h", "items": [{"label": "A", "pick": "a", "unit": "x"}]},
            "systemBar": {"type": "systemBar", "privacy": {"script": "x"}},
            "weather": {"type": "weatherCard", "fields": {"humidity": ".h"}}
          },
          "views": {"main": {"colums": 2}}
        }
        """)
        XCTAssertEqual(found, [
            "extra": .unknownKey,
            "theme.typefce": .unknownKey,
            "sources.h.cookies": .unknownKey,
            "sources.c.url": .unknownKey,
            "sources.k.parse": .unknownKey,
            "widgets.clock.title": .unknownKey,
            "widgets.clock.worldClocks[0].city": .unknownKey,
            "widgets.media.sauce": .unknownKey,
            "widgets.systems.hosts[0].port": .unknownKey,
            "widgets.fx.items[0].unit": .unknownKey,
            "widgets.systemBar.privacy.script": .unknownKey,
            "widgets.weather.fields.humidity": .unknownKey,
            "views.main.colums": .unknownKey,
        ])
    }

    func testUnknownTypes() {
        // v0.4: an unknown widget type is an error from the template
        // expansion (gauge is a type now), with a did-you-mean.
        let found = warnings(#"{"sources": {"f": {"type": "ftp"}}, "widgets": {"g": {"type": "meter", "anything": 1}}}"#)
        XCTAssertEqual(found.map(\.path), ["sources.f.type", "widgets.g.type"])
        XCTAssertEqual(found.map(\.kind), [.unknownType, .unknownType])
        XCTAssertEqual(found[1].message, "unknown widget type \"meter\"; the widget is not shown")
        XCTAssertEqual(found[1].severity, .error)
    }

    func testAliasesAreKnownTypes() {
        XCTAssertEqual(warnings(#"{"sources": {"calendar": {"type": "eventkit"}}, "widgets": {"media": {"type": "spotify"}}}"#), [])
    }

    // MARK: References

    func testMissingReferences() {
        let found = warnings("""
        {
          "widgets": {
            "agenda": {"source": "cal"},
            "weather": {"source": "nope"},
            "fx": {"type": "keyValueList", "items": [{"label": "A", "source": "gone", "pick": "a"},
                                                     {"label": "B", "pick": "b"}]},
            "systems": {"hosts": [{"name": "box", "source": "health"}]}
          },
          "views": {"main": {"order": ["clock", "missing", "clock", "fx"]}}
        }
        """)
        XCTAssertEqual(found.map(\.path), [
            "views.main.order[1]", "views.main.order[2]",
            "widgets.agenda.source", "widgets.fx.items[0].source", "widgets.fx.items[1]",
            "widgets.systems.hosts[0].source", "widgets.weather.source",
        ])
        XCTAssertEqual(found.map(\.kind), [
            .missingReference, .invalidValue,
            .missingReference, .missingReference, .missingKey,
            .missingReference, .missingReference,
        ])
    }

    func testSourceKindsMustFitTheWidget() {
        // An agenda may read an http or command source that returns events
        // (Linux has no calendar backend yet); the other widgets read JSON,
        // never a calendar source.
        let found = warnings(#"{"widgets": {"agenda": {"source": "weather"}, "weather": {"source": "calendar"}}}"#)
        XCTAssertEqual(found.map(\.path), ["widgets.weather.source"])
        XCTAssertEqual(found.map(\.kind), [.invalidValue])
    }

    func testMissingMainView() {
        XCTAssertEqual(warnings(#"{"views": null}"#).map(\.path), ["views.main"])
        XCTAssertEqual(warnings(#"{"views": {"main": null, "other": {"order": []}}}"#).map(\.path), ["views.main"])
    }

    // MARK: Values

    func testInvalidDurations() {
        let found = warnings("""
        {"sources": {"weather": {"refresh": "5x"}, "c": {"type": "command", "argv": ["x"], "timeout": "10"}},
         "widgets": {"systems": {"hosts": [{"source": "local", "interval": "0s"}]}}}
        """)
        XCTAssertEqual(found.map(\.path), ["sources.c.timeout", "sources.weather.refresh", "widgets.systems.hosts[0].interval"])
        XCTAssertEqual(Set(found.map(\.kind)), [.invalidValue])
        XCTAssertTrue(found[1].message.hasSuffix("using 30m"), found[1].message)
        XCTAssertTrue(found[0].message.hasSuffix("using 10s"), found[0].message)
        XCTAssertTrue(found[2].message.hasSuffix("using 5s"), found[2].message)
    }

    func testUnknownEnumValues() {
        let found = warnings("""
        {"theme": {"palette": "dracula", "background": "glass"},
         "sources": {"weather": {"parse": "xml"}},
         "widgets": {"weather": {"units": "kelvin"}, "systems": {"provider": "netdata"},
                     "systemBar": {"show": ["uptime", "fan"]},
                     "fx": {"type": "keyValueList", "source": "weather", "items": [{"label": "A", "pick": "a", "format": "hex"}, {"label": "B", "pick": "b", "format": "fixed:2"}]}},
         "views": {"main": {"layout": "masonry"}}}
        """)
        XCTAssertEqual(found.map(\.path), [
            "sources.weather.parse", "theme.palette", "theme.background", "views.main.layout",
            "widgets.fx.items[0].format", "widgets.systemBar.show[1]", "widgets.systems.provider", "widgets.weather.units",
        ])
        XCTAssertEqual(Set(found.map(\.kind)), [.invalidValue])
        XCTAssertEqual(found[1].message, "unknown value \"dracula\" (expected catppuccin, gruvbox, nord or tokyo-night)")
        XCTAssertEqual(found[2].message, "unknown value \"glass\" (expected aurora, blur, none, mesh, topo, stars, flow, rain, plasma, grain, sky, weather, load or artmesh)")
    }

    func testAPaletteThatExtendsNoneOrItself() {
        XCTAssertEqual(warnings("""
            {"theme": {"palette": "c", "palettes": {"a": {"extends": "b"}, "b": {"extends": "a"}, "c": {"extends": "a"},
                                                    "d": {"extends": "d"}, "e": {"extends": "nrod"}, "f": {"extends": "e"}}}}
            """).map(\.description).sorted(), [
            "theme.palettes.a.extends: a extends b extends a: a circle; tokyo-night is used below them",
            "theme.palettes.d.extends: d extends d: a circle; tokyo-night is used below them",
            "theme.palettes.e.extends: unknown value \"nrod\" (expected a, b, c, catppuccin, d, e, f, gruvbox, nord or tokyo-night)",
        ])
    }

    func testWrongJSONTypes() {
        let found = warnings("""
        {"hotkey": 3, "version": "1", "theme": [],
         "widgets": {"agenda": {"maxEvents": "5"}, "media": {"hideWhenOff": "yes"},
                     "systemBar": {"show": ["uptime", 2]}}}
        """)
        XCTAssertEqual(found.map(\.path), [
            "hotkey", "theme", "version",
            "widgets.agenda.maxEvents", "widgets.media.hideWhenOff", "widgets.systemBar.show[1]",
        ])
        XCTAssertEqual(Set(found.map(\.kind)), [.wrongType])
        XCTAssertEqual(found[3].message,
                       "expected a whole number, found a string; treated as absent; the built-in value is not restored")
    }

    func testRequiredKeys() {
        let found = warnings("""
        {"sources": {"t": {"url": "https://x.example"}, "h": {"type": "http"}, "c": {"type": "command"}},
         "widgets": {"w": {"title": "x"},
                     "systems": {"hosts": [{"url": "https://x.example"}, {"name": "n"}]},
                     "clock": {"worldClocks": [{"label": "A"}]}}}
        """)
        XCTAssertEqual(found.map(\.path), [
            "sources.c", "sources.h", "sources.t",
            "widgets.clock.worldClocks[0]", "widgets.systems.hosts[0]", "widgets.systems.hosts[1]", "widgets.w",
        ])
        XCTAssertEqual(Set(found.map(\.kind)), [.missingKey])
    }

    func testHostKeys() {
        let found = warnings("""
        {"widgets": {"systems": {"hosts": [
          {"name": "a", "url": "https://a.example", "key": "A"},
          {"name": "b", "url": "https://b.example", "key": "a"},
          {"name": "c", "url": "https://c.example", "key": "p"},
          {"name": "d", "url": "https://d.example", "key": "dd"},
          {"name": "e", "url": "https://e.example", "key": "i"},
          {"name": "f", "url": "https://f.example", "key": "auto"},
          {"name": "g", "url": "https://g.example", "key": "esc"}
        ]}}}
        """)
        XCTAssertEqual(found.map(\.path), ["widgets.systems.hosts[1].key", "widgets.systems.hosts[3].key", "widgets.systems.hosts[6].key"])
        XCTAssertEqual(found.map { $0.severity ?? .warning }, [.warning, .warning, .warning])
        XCTAssertEqual(found[0].message, "\"a\" is already the key of widgets.systems.hosts[0]")
        // p is taken only when a system bar has a privacy toggle on it.
        func withPrivacy(_ more: String) -> [String] {
            warnings("""
            {"widgets": {"systems": {"hosts": [{"name": "c", "url": "https://c.example", "key": "p"}]},
                         "systemBar": {"show": ["privacy"], "privacy": {"command": ["t"], "stateFile": "/s"}\(more)}}}
            """).map(\.path)
        }
        XCTAssertEqual(withPrivacy(""), ["widgets.systems.hosts[0].key"])
        XCTAssertEqual(withPrivacy(#", "privacyKey": "x""#), [])
    }

    func testPrivacyNeedsCommandAndStateFile() {
        let listed = #"{"widgets": {"systemBar": {"show": ["privacy"], "privacy": {"command": ["t"]}}}}"#
        XCTAssertEqual(warnings(listed).map(\.path), ["widgets.systemBar.privacy"])
        XCTAssertEqual(warnings(#"{"widgets": {"systemBar": {"show": ["privacy"], "privacy": {"command": ["t"], "stateFile": "/s"}}}}"#), [])
        // Not listed in show: nothing to warn about.
        XCTAssertEqual(warnings(#"{"widgets": {"systemBar": {"privacy": {"command": ["t"]}}}}"#), [])
    }

    func testPlatformBlockShape() {
        let found = warnings(#"{"platform": {"windows": {}, "linux": 3}}"#)
        XCTAssertEqual(found.map(\.path), ["platform.linux", "platform.windows"])
        XCTAssertEqual(found.map(\.kind), [.wrongType, .unknownKey])
        XCTAssertEqual(warnings(#"{"platform": []}"#).map(\.kind), [.wrongType])
    }

    func testCountsBelowOneAreReplacedByTheDefault() throws {
        let text = """
        {"sources": {"calendar": {"days": 0}},
         "widgets": {"agenda": {"maxEvents": -1}}}
        """
        let found = warnings(text)
        XCTAssertEqual(found.map(\.path), ["sources.calendar.days", "widgets.agenda.maxEvents"])
        XCTAssertEqual(found.map(\.message), ["must be at least 1; using 1", "must be at least 1; using 5"])
        // Decoded as absent: the defaults apply, and nothing traps later.
        let config = ConfigLoader.load(data: Data(text.utf8)).config
        XCTAssertEqual(config.sources["calendar"]?.days, 1)
    }

    /// The v0.3 token-estimate options still load, and say they do nothing.
    func testOldClaudeOptionsAreIgnoredWithAnInfo() throws {
        let text = """
        {"sources": {"claude": {"type": "claude", "path": "~/.claude/projects", "weeklyLimit": 5}},
         "widgets": {"claude": {"type": "claudeUsage", "fiveHourLimit": 0, "weeklyLimit": 95000000}}}
        """
        let loaded = ConfigLoader.load(data: Data(text.utf8))
        let found = loaded.notes.filter { $0.code == "ignored" }
        XCTAssertEqual(found.map(\.path).sorted(), [
            "sources.claude.path", "sources.claude.weeklyLimit", "widgets.claude.fiveHourLimit", "widgets.claude.weeklyLimit",
        ])
        XCTAssertTrue(found.allSatisfy { $0.severity == .info && $0.message.contains("vestal docs ai-usage") })
        XCTAssertEqual(loaded.warnings, [], "infos are notes, never warnings")
        XCTAssertEqual(loaded.config.sources["claude"], SourceConfig(type: "claude"))
    }

    func testOverflowingDurationIsInvalid() {
        let found = warnings(#"{"sources": {"weather": {"refresh": "999999999999999999m"}}}"#)
        XCTAssertEqual(found.map(\.path), ["sources.weather.refresh"])
        XCTAssertEqual(found.map(\.kind), [.invalidValue])
    }

    func testUnsupportedVersion() {
        XCTAssertEqual(warnings(#"{"version": 2}"#).map(\.kind), [.invalidValue])
    }

    // MARK: Names in actions, keys and preset lists

    private let sources = #""sources": {"news": {"type": "file", "path": "/n"}, "gone": null}"#

    func testActionTargets() {
        func paths(_ action: String) -> [String] {
            let found = warnings(#"{\#(sources), "keys": {"x": \#(action)}, "views": {"work": {"children": []}}}"#)
            XCTAssertTrue(found.allSatisfy { ($0.severity ?? .warning) == .warning }, action)
            return found.map { $0.path + " " + $0.code }
        }
        // Every documented form of each.
        for good in [#"{"refresh": "news"}"#, #"{"refresh": ["news", "weather"]}"#, #"{"refresh": "*"}"#, #"{"refresh": true}"#,
                     #"{"refresh": ["*"]}"#, #"{"run": ["x"], "refreshAfter": "*"}"#, #"{"run": ["x"], "refreshAfter": ["*"]}"#,
                     #"{"refresh": "host:nas"}"#, #"{"run": ["x"], "refreshAfter": false}"#, #"{"run": ["x"], "refreshAfter": "news"}"#,
                     #"{"run": ["x"], "refreshAfter": ["news"]}"#, #"{"view": "work"}"#, #"{"view": "{{ .name }}"}"#,
                     #"{"media": "playPause"}"#, #"{"media": "next", "source": "media"}"#, #"{"media": "previous"}"#,
                     #"{"audio": "toggleMute"}"#, #"{"audio": "volumeUp"}"#, #"{"audio": "volumeDown"}"#,
                     #"{"open": "https://example.com"}"#, #"[{"copy": "x"}, {"hide": true}]"#] {
            XCTAssertEqual(paths(good), [], good)
        }
        XCTAssertEqual(paths(#"{"refresh": "nws"}"#), ["keys.x.refresh unknown-source"])
        XCTAssertEqual(paths(#"{"refresh": ["news", "nws"]}"#), ["keys.x.refresh[1] unknown-source"])
        XCTAssertEqual(paths(#"{"refresh": 3}"#), ["keys.x.refresh type-mismatch"])
        XCTAssertEqual(paths(#"{"run": ["x"], "refreshAfter": "nws"}"#), ["keys.x.refreshAfter unknown-source"])
        XCTAssertEqual(paths(#"{"media": "next", "source": "nws"}"#), ["keys.x.source unknown-source"])
        XCTAssertEqual(paths(#"{"view": "wrk"}"#), ["keys.x.view unknown-view"])
        XCTAssertEqual(paths(#"{"media": "play"}"#), ["keys.x.media invalid-value"])
        XCTAssertEqual(paths(#"[{"copy": "x"}, {"audio": "louder"}]"#), ["keys.x[1].audio invalid-value"])
        XCTAssertEqual(paths(#"{"open": {"url": "x"}}"#), ["keys.x.open type-mismatch"])
        // In a widget and in a popup too.
        let nested = warnings(#"""
        {"widgets": {"w": {"type": "text", "action": {"popup": {"type": "text", "action": {"view": "wrk"}}}}}}
        """#)
        XCTAssertEqual(nested.map(\.path), ["widgets.w.action.popup.action.view"])
    }

    func testActionTargetsInTemplates() {
        func paths(_ action: String) -> [String] {
            warnings(#"""
            {\#(sources), "templates": {"t": {"params": {"to": {"type": "string"}}, "widget": {"type": "text", "text": "x", "action": \#(action)}}}}
            """#).map { $0.path + " " + $0.code }
        }
        for good in [#"{"view": {"param": "to"}}"#, #"{"refresh": {"param": "to"}}"#, #"{"refresh": ["news", {"param": "to"}]}"#,
                     #"{"media": {"param": "to"}, "source": {"param": "to"}}"#, #"{"view": "{{ $to }}"}"#, #"{"view": "main"}"#] {
            XCTAssertEqual(paths(good), [], good)
        }
        XCTAssertEqual(paths(#"{"view": "nope"}"#), ["templates.t.widget.action.view unknown-view"])
        XCTAssertEqual(paths(#"[{"media": "play"}, {"refresh": [{"param": "to"}, "zz"]}, {"open": {"url": "x"}}]"#), [
            "templates.t.widget.action[0].media invalid-value", "templates.t.widget.action[1].refresh[1] unknown-source",
            "templates.t.widget.action[2].open type-mismatch",
        ])
    }

    func testAHostIsNoSourceOfAWidget() {
        XCTAssertEqual(warnings(#"{"widgets": {"weather": {"source": "host:nas"}}}"#).map(\.code), ["unknown-source"])
    }

    func testRefreshOfARemoteHost() {
        XCTAssertEqual(warnings(#"""
        {"widgets": {"systems": {"hosts": [{"name": "nas", "url": "https://nas.example"}]}}, "keys": {"r": {"refresh": "host:nas"}}}
        """#), [])
    }

    func testViewKeys() {
        func conflicts(_ views: String, keys: String = "{}") -> [String] {
            warnings(#"{"views": \#(views), "keys": \#(keys)}"#).map { $0.path + " " + $0.code }
        }
        XCTAssertEqual(conflicts(#"{"a": {"key": "1"}, "b": {"key": "2"}}"#), [])
        XCTAssertEqual(conflicts(#"{"a": {"key": "1"}, "b": {"key": "1"}}"#), ["views.b.key key-conflict"])
        XCTAssertEqual(conflicts(#"{"a": {"key": "shift+A"}, "b": {"key": "Shift+a"}}"#), ["views.b.key key-conflict"])
        XCTAssertEqual(conflicts(#"{"a": {"key": "1"}}"#, keys: #"{"1": {"hide": true}}"#), ["views.a.key key-conflict"])
        // One that is off has no key, and an expression can give a key to one view at a time.
        XCTAssertEqual(conflicts(#"{"a": {"key": "1", "enabled": false}, "b": {"key": "1"}}"#), [])
        XCTAssertEqual(conflicts(#"{"a": {"key": "1", "enabled": "$sources.media.playing"}, "b": {"key": "1"}}"#), [])
        // The first by name wins, so this one never gets the key.
        XCTAssertEqual(conflicts(#"{"a": {"key": "1"}, "b": {"key": "1", "enabled": "$sources.media.playing"}}"#), ["views.b.key key-conflict"])
        // A reserved key opens neither: one finding each.
        XCTAssertEqual(conflicts(#"{"a": {"key": "esc"}, "b": {"key": "esc"}}"#), ["views.a.key key-conflict", "views.b.key key-conflict"])
        XCTAssertEqual(conflicts(#"{"a": {"key": "1", "enabled": "$sources.media.playing"}}"#, keys: #"{"1": {"hide": true}}"#),
                       ["views.a.key key-conflict"])
    }

    func testPresetLists() {
        func paths(_ widget: String) -> [String] {
            let found = warnings(#"""
            {\#(sources), "secrets": {"homeAssistant": {"env": "HA"}}, "views": {"main": {"children": [\#(widget)]}}}
            """#)
            XCTAssertTrue(found.allSatisfy { ($0.severity ?? .warning) == .warning }, widget)
            return found.map { $0.path.replacingOccurrences(of: "views.main.children[0].", with: "") + " " + $0.code }
        }
        for good in [
            #"{"type": "aiUsage", "show": ["claude"]}"#, #"{"type": "aiPlan", "show": ["codex", "claude"]}"#, #"{"type": "aiUsage", "show": {"expr": "[]"}}"#,
            #"{"type": "worldClocks", "cities": [{"label": "NYC", "tz": "America/New_York"}, {"label": "L", "zone": "Europe/London"}]}"#,
            #"{"type": "countdowns", "items": [{"title": "T", "date": "2026-12-24", "since": "2026-09-01", "color": "good"}]}"#,
            #"{"type": "homeAssistant", "entities": ["sun.sun", {"id": "a.b", "since": true, "thresholds": [[0, "good"]], "colors": {"on": "bad"}, "precision": 0}]}"#,
            #"{"type": "diskBreakdown", "usage": "news"}"#, #"{"type": "diskBreakdown", "usage": ""}"#,
            #"{"type": "headlines", "also": ["news"], "refresh": "1h"}"#,
        ] {
            XCTAssertEqual(paths(good), [], good)
        }
        XCTAssertEqual(paths(#"{"type": "aiUsage", "show": ["gpt"]}"#), ["show[0] invalid-value"])
        XCTAssertEqual(paths(#"{"type": "worldClocks", "cities": [{"name": "NYC", "tz": "America/New_York"}]}"#),
                       ["cities[0].name unknown-key", "cities[0] missing-required"])
        XCTAssertEqual(paths(#"{"type": "countdowns", "items": [{"label": "T", "date": "2026-12-24"}]}"#),
                       ["items[0].label unknown-key", "items[0] missing-required"])
        XCTAssertEqual(paths(#"{"type": "homeAssistant", "entities": [{"id": "a.b", "lable": "x", "thresholds": "bogus"}]}"#),
                       ["entities[0].lable unknown-key", "entities[0].thresholds type-mismatch"])
        XCTAssertEqual(paths(#"{"type": "diskBreakdown", "usage": "nope"}"#), ["usage unknown-source"])
        XCTAssertEqual(paths(#"{"type": "headlines", "also": ["news", "gone"]}"#), ["also[1] unknown-source"])
        XCTAssertEqual(paths(#"{"type": "todoFile", "path": "/t", "refresh": "abc"}"#), ["refresh invalid-duration"])
    }

    func testTimerAndCalendarKeys() {
        XCTAssertEqual(warnings(#"""
        {"sources": {"t": {"type": "timer", "focus": "50m", "shortBreak": "5m", "longBreak": "1h", "rounds": 3, "task": "x", "autoStart": true, "notify": false},
                     "calendar": {"includePast": true, "remind": "5m", "ics": "~/a.ics", "caldav": ["https://dav.example.com"], "thunderbird": true}}}
        """#), [])
        XCTAssertEqual(pairs(#"""
        {"sources": {"t": {"type": "timer", "focus": "25", "rounds": 0, "task": 5, "autoStart": "yes", "notify": 1},
                     "calendar": {"includePast": "yes", "remind": 5, "ics": 3, "caldav": "dav.example.com"}}}
        """#), [
            "sources.t.focus": .invalidValue, "sources.t.rounds": .invalidValue, "sources.t.task": .wrongType,
            "sources.t.autoStart": .wrongType, "sources.t.notify": .wrongType, "sources.calendar.includePast": .wrongType, "sources.calendar.remind": .wrongType, "sources.calendar.ics": .wrongType,
            "sources.calendar.caldav": .invalidValue,
        ])
    }

    func testCoordinates() {
        func messages(_ latitude: String) -> [String] {
            warnings(#"{"sources": {"astro": {"type": "astro", "latitude": \#(latitude), "longitude": -9.14}}}"#).map(\.message)
        }
        XCTAssertEqual(messages("-90"), [])
        XCTAssertEqual(messages("91"), ["must be from -90 to 90; the source never fetches"])
        XCTAssertEqual(messages(#""52.5""#), ["expected a number, found a string; the source never fetches"])
        XCTAssertEqual(messages(#""lg""#), ["expected a number, found a string; the source never fetches"])
    }

    func testMethodInAnyCase() {
        func paths(_ method: String) -> [String] {
            warnings(#"{"sources": {"a": {"type": "http", "url": "https://a.example", "method": "\#(method)"}}}"#).map(\.path)
        }
        XCTAssertEqual(paths("post"), [])
        XCTAssertEqual(paths("put"), ["sources.a.method"])
    }

    func testEmptyArgv() {
        XCTAssertEqual(warnings(#"{"sources": {"a": {"type": "command", "argv": []}}, "secrets": {"s": {"command": []}}}"#).map(\.description),
                       ["secrets.s.command: must not be empty", "sources.a.argv: must not be empty"])
    }

    func testTitleOfAnOriginalWidget() {
        XCTAssertEqual(pairs(#"{"widgets": {"b": {"type": "systemBar", "title": 3}, "a": {"type": "agendaList", "source": "calendar", "title": 3}}}"#),
                       ["widgets.a.title": .wrongType, "widgets.b.title": .wrongType])
    }

    /// What the original presets got later: each once, by name as inline.
    func testNewerParametersOfTheOriginalPresets() {
        func found(_ widget: String, platform: ConfigPlatform = .macos) -> [String] {
            warnings(#"{"widgets": {"w": \#(widget)}}"#, platform: platform).map { "\($0.path.dropFirst("widgets.w".count)) \($0.code) \($0.severity ?? .warning)" }
        }
        XCTAssertEqual(found(#"{"type": "clock", "face": "nope", "ticks": 3, "source": "nosuch"}"#),
                       [".face invalid-value warning", ".ticks type-mismatch warning", ".source unknown-source warning"])
        XCTAssertEqual(found(#"{"type": "agendaList", "source": "calendar", "hour12": "yes"}"#), [".hour12 type-mismatch warning"])
        XCTAssertEqual(found(#"{"type": "systemBar", "privacyKey": 7, "claudeSource": 3, "trailing": [{"type": "icon"}]}"#),
                       [".claudeSource type-mismatch warning", ".privacyKey type-mismatch warning", ".trailing[0] missing-required warning"])
        XCTAssertEqual(found(#"{"type": "media", "refresh": "5x"}"#), [".refresh invalid-duration warning"])
        XCTAssertEqual(found(#"{"type": "weatherCard", "source": "weather", "title": "{{ .a | }}"}"#), [".title expr-syntax error"])
        XCTAssertEqual(found(#"{"type": "agendaList", "source": 3}"#), [".source type-mismatch warning"])
        XCTAssertEqual(found(#"{"type": "agendaList", "source": {"type": "system"}}"#), [".source invalid-value warning"])
        XCTAssertEqual(found(#"{"type": "keyValueList", "source": {"type": "file"}, "items": []}"#), [".source missing-required warning"])
        XCTAssertEqual(found(#"{"type": "agendaList", "source": {"type": "nosuch"}}"#), [".source.type unknown-type warning"])
        XCTAssertEqual(warnings(#"""
        {"templates": {"mine": {"source": {"type": "system"}}}, "widgets": {"w": {"type": "agendaList", "source": {"type": "mine"}}}}
        """#).map(\.path), ["widgets.w.source"])
        XCTAssertEqual(found(#"{"type": "weatherCard", "source": "weather", "size": "lg", "color": "blu"}"#), [".color unknown-color error"])
    }

    /// A popup's widgets, and the block of the OS that vestal doesn't run on.
    func testPresetsInPopupsAndOtherPlatforms() {
        let widget = #"{"type": "clock", "face": "nope", "worldClocks": 3}, {"type": "stat", "valeu": ".x"}, {"type": "badge", "text": 3}"#
        let expected = ["[0].worldClocks type-mismatch", "[0].face invalid-value", "[1].valeu unknown-key", "[1] missing-required",
                        "[2].text type-mismatch"]
        func found(_ text: String, at place: String) -> [String] {
            warnings(text).filter { $0.path.hasPrefix(place) }.map { "\($0.path.dropFirst(place.count)) \($0.code)" }
        }
        XCTAssertEqual(found(#"{"keys": {"x": {"popup": {"type": "stack", "children": [\#(widget)]}}}}"#, at: "keys.x.popup.children"), expected)
        for platform in ["macos", "linux"] {
            XCTAssertEqual(found(#"{"platform": {"\#(platform)": {"widgets": {"w": {"type": "stack", "children": [\#(widget)]}}}}}"#,
                                 at: "widgets.w.children"), expected, platform)
        }
        // What a popup computes may be anything.
        XCTAssertEqual(warnings(#"{"keys": {"x": {"popup": {"type": "clock", "face": "{{ .face }}", "size": {"expr": ".size"}}}}}"#), [])
        XCTAssertEqual(warnings(#"{"keys": {"x": {"popup": {"type": "keyValueList", "source": "{{ .s }}", "items": [{"label": "a", "pick": ".a"}]}}}}"#), [])
        XCTAssertEqual(found(#"{"keys": {"x": {"popup": {"type": "agendaList", "source": "{{ .s | }}"}}}}"#, at: "keys.x.popup"), [".source expr-syntax"])
    }

    /// A template of the user with the name of an original preset is theirs.
    func testATemplateInPlaceOfAnOriginalPreset() {
        XCTAssertEqual(warnings(#"""
        {"templates": {"agendaList": {"override": true, "params": {"n": {"type": "integer"}}, "widget": {"type": "text", "text": "{{ $n }}"}}},
         "widgets": {"agenda": null, "w": {"type": "agendaList", "n": "x"}, "v": {"type": "agendaList", "n": 1}},
         "views": {"main": {"children": ["w"]}}}
        """#).map(\.path), ["widgets.w.n"])
    }

    /// Hosts in one view can't share a key; each view has its own.
    func testKeysOfHostsInViews() {
        let systems = #"{"type": "systemHealth", "hosts": [{"name": "a", "url": "https://a.example", "key": "a"}]}"#
        XCTAssertEqual(warnings(#"{"views": {"x": {"children": [\#(systems)]}, "y": {"children": [\#(systems), \#(systems)]}}}"#).map(\.path),
                       ["views.y.children[1].hosts[0].key"])
        // So has each popup, where the page's keys and its privacy key don't count.
        let popup = systems.replacingOccurrences(of: #""key": "a""#, with: #""key": "p""#)
        let bar = #"{"type": "systemBar", "privacy": {"command": ["x"], "stateFile": "y"}}"#
        XCTAssertEqual(warnings(#"{"widgets": {"b": \#(bar)}, "keys": {"x": {"popup": \#(popup)}, "y": {"popup": \#(popup)}}}"#), [])
        XCTAssertEqual(warnings(#"""
        {"widgets": {"s": \#(systems), "t": {"type": "text", "text": "x", "action": {"popup": \#(systems)}}},
         "views": {"x": {"children": ["s", \#(systems), {"type": "text", "text": "x", "action": {"popup": \#(systems)}}]}}}
        """#), [])
        XCTAssertEqual(warnings(#"{"keys": {"x": {"popup": {"type": "stack", "children": [\#(systems), \#(systems)]}}}}"#).map(\.path),
                       ["keys.x.popup.children[1].hosts[0].key"])
    }

    /// A key that both a widget and its type have, and a variable used twice.
    func testAnExpressionIsReportedOnce() {
        XCTAssertEqual(warnings(#"{"widgets": {"w": {"type": "stack", "children": [{"type": "image", "src": "x", "radius": {"expr": "1 |"}}]}}}"#)
            .map(\.path), ["widgets.w.children[0].radius.expr"])
        XCTAssertEqual(warnings(#"{"widgets": {"w": {"type": "text", "text": "{{ $e.a + $e.b }}"}}}"#).map(\.path), ["widgets.w.text"])
    }

    /// What isn't a widget is an error in every container, once, where it is written.
    func testWhatIsNoWidget() {
        for type in ["stack", "row", "grid", "section"] {
            XCTAssertEqual(warnings(#"{"widgets": {"w": {"type": "\#(type)", "children": [null, {"type": "clock"}, 3]}}}"#).map(\.path),
                           ["widgets.w.children[0]", "widgets.w.children[2]"], type)
        }
        XCTAssertEqual(warnings(#"{"keys": {"x": {"popup": {"type": "stack", "children": [null]}}}}"#).map(\.path), ["keys.x.popup.children[0]"])
        func found(_ params: String, _ child: String, _ values: String) -> [String] {
            warnings(#"""
            {"templates": {"t": {"params": {\#(params)}, "widget": {"type": "stack", "children": [{"type": "clock"}, {"type": "row", "children": [\#(child)]}]}}},
             "widgets": {"w": {"type": "t", \#(values)}, "v": {"type": "t", \#(values)}}}
            """#).map { "\($0.path) \($0.code)" }
        }
        XCTAssertEqual(found(#""x": {}"#, "null", #""x": 1"#), ["templates.t.widget.children[1].children[0] type-mismatch"])
        XCTAssertEqual(found(#""x": {}"#, #"{"param": "x"}"#, #""x": 3"#),
                       ["widgets.v.children[1].children[0] type-mismatch", "widgets.w.children[1].children[0] type-mismatch"])
        XCTAssertEqual(found(#""x": {"type": "widget"}"#, #"{"param": "x"}"#, #""x": 3"#), ["widgets.v.x type-mismatch", "widgets.w.x type-mismatch"])
        XCTAssertEqual(found(#""c": {"type": "widgets"}"#, #"{"param": "c"}"#, #""c": [3, {"type": "stat"}]"#),
                       ["widgets.v.c[0] type-mismatch", "widgets.v.c[1] missing-required",
                        "widgets.w.c[0] type-mismatch", "widgets.w.c[1] missing-required"])
    }

    /// The same mistake made by a template is found next to one that is written.
    func testAMistakeOfATemplateNextToAWrittenOne() {
        XCTAssertEqual(warnings(#"""
        {"templates": {"t": {"widget": {"type": "stat"}}},
         "widgets": {"w": {"type": "stack", "children": [{"type": "stat"}, {"type": "t"}]},
                     "x": {"type": "section", "children": [{"type": "stat"}, {"type": "t"}]}}}
        """#).map { "\($0.path) \($0.code)" }.sorted(), ["w", "x"].flatMap { w in (0...1).map { "widgets.\(w).children[\($0)] missing-required" } })
    }

    /// The mistake of a section's child is named where the file has it, once.
    func testParametersInASection() {
        XCTAssertEqual(warnings(#"""
        {"templates": {"mine": {"params": {"n": {"type": "integer"}}, "widget": {"type": "stat", "value": {"param": "n"}, "bogus": 1}}},
         "widgets": {"w": {"type": "section", "title": "T", "children": [{"type": "stat"}, {"type": "mine", "n": "x"}, 3]}}}
        """#).map { "\($0.path) \($0.code)" }, ["templates.mine.widget.bogus unknown-key", "widgets.w.children[0] missing-required",
                                             "widgets.w.children[1].n type-mismatch", "widgets.w.children[2] type-mismatch"])
    }

    func testTemplateDefinitions() {
        XCTAssertEqual(warnings(#"""
        {"templates": {"t": {"description": "d", "params": {"a": {"type": "expr", "required": true, "default": ".x", "description": "d", "enum": [".x"]}},
                             "widget": {"type": "text", "text": "x"}, "override": false}}}
        """#), [])
        let found = warnings(#"""
        {"templates": {"t": {"widgte": {}, "params": {"a": {"tpye": "expr"}, "b": {"type": "txt"}, "c": "text"},
                             "widget": {"type": "text", "text": "x"}}}}
        """#)
        XCTAssertEqual(found.map(\.path), ["templates.t.widgte", "templates.t.params.a.tpye", "templates.t.params.b.type", "templates.t.params.c"])
        XCTAssertEqual(found.map { $0.severity ?? .warning }, [.warning, .warning, .warning, .warning])
        XCTAssertEqual(found[1].suggestions, ["type"])
    }

    func testSchemaKey() {
        XCTAssertEqual(warnings(##"{"$schema": "./vestal.schema.json", "version": 1}"##), [])
        XCTAssertEqual(warnings(##"{"$schema": 1}"##).map(\.kind), [.wrongType])
    }

    /// A default widget may lose its source; that matters only where it shows.
    func testDefaultWidgetsNobodyShows() {
        func paths(_ rest: String) -> [String] { warnings(#"{"sources": {"weather": null, "calendar": null}\#(rest)}"#).map(\.path) }
        XCTAssertEqual(paths(#", "views": {"main": {"children": ["clock"]}}"#), [])
        XCTAssertEqual(paths(#", "views": {"main": {"order": ["clock"]}}"#), [])
        XCTAssertEqual(paths(""), ["widgets.agenda.source", "widgets.weather.source"])
        XCTAssertEqual(paths(#", "views": {"main": {"children": [{"type": "stack", "children": ["weather"]}]}}"#), ["widgets.weather.source"])
        XCTAssertEqual(paths(#", "views": {"main": {"children": ["clock"]}}, "keys": {"w": {"popup": {"type": "stack", "children": ["weather"]}}}"#),
                       ["widgets.weather.source"])
        // The user's own widget is checked wherever it is.
        XCTAssertEqual(paths(#", "widgets": {"weather": {"units": "imperial"}}, "views": {"main": {"children": ["clock"]}}"#), ["widgets.weather.source"])
    }

    func testSeveritiesOfUnknownKeys() {
        XCTAssertEqual(warnings(#"{"pages": {"ordr": []}}"#).map { $0.severity ?? .warning }, [.warning])
    }

    func testASourcesWhenIsNoCondition() {
        XCTAssertTrue(warnings(#"{"sources": {"weather": {"when": ".x"}}}"#)[0].message.contains("a condition goes in a widget's \"when\""))
    }
}
