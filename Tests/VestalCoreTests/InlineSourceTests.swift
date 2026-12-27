import Foundation
@testable import VestalCore
import XCTest

/// Sources written as an object where a widget takes `source`: which exist,
/// under which name, and what a popup makes of them.
final class InlineSourceTests: XCTestCase {
    private func load(_ config: String) -> LoadedConfig {
        ConfigLoader.load(data: Data(config.utf8), platform: .linux)
    }

    /// The inline sources by their URL, path or program.
    private func inline(_ loaded: LoadedConfig) -> [String: SourceConfig] {
        let sources = loaded.config.sources.filter { $0.key.hasPrefix("inline:") && $0.value.type != "media" }
        return Dictionary(uniqueKeysWithValues: sources.values.map { ($0.url ?? $0.path ?? $0.argv?.first ?? $0.type, $0) })
    }

    /// Presses `key` on the main view, with data from `directory`.
    private func press(_ key: String, _ loaded: LoadedConfig, data directory: URL) throws -> RenderSnapshot {
        let render = try FixtureRender(loaded, data: directory)
        _ = render.render()
        XCTAssertEqual(render.session.key(key, data: render.data, now: render.now), [.changed])
        return render.render()
    }

    private static let clock = #""views": { "main": { "children": ["clock"] } }"#

    func testAPopupHoldingAPresetShowsItsRows() throws {
        let preset = #"{ "type": "containers", "title": "nas", "host": "ssh://nas", "limit": 5 }"#
        let data = Fixture.repository("Resources/samples/containers/data")
        let direct = try FixtureRender(load(#"{ "views": { "main": { "children": [\#(preset)] } } }"#), data: data).render()
        let texts = direct.root.allTexts
        XCTAssertGreaterThan(texts.count, 5)
        for config in [
            #"{ "keys": { "o": { "popup": \#(preset) } }, \#(Self.clock) }"#,
            #"{ "views": { "main": { "children": ["clock"], "keys": { "o": { "popup": \#(preset) } } } } }"#,
            #"{ "widgets": { "w": { "type": "text", "text": "x", "key": "o", "action": [{ "popup": \#(preset) }] } }, "views": { "main": { "children": ["w"] } } }"#,
            // In a template, given to a template, and opened from a popup.
            #"{ "templates": { "t": { "widget": { "type": "text", "text": "x", "key": "o", "action": { "popup": \#(preset) } } } }, "views": { "main": { "children": [{ "type": "t" }] } } }"#,
            #"{ "templates": { "t": { "params": { "w": { "type": "widget" } }, "widget": { "type": "stack", "children": [{ "param": "w" }] } } }, "keys": { "o": { "popup": { "type": "t", "w": \#(preset) } } }, \#(Self.clock) }"#,
        ] {
            let loaded = load(config)
            XCTAssertEqual(loaded.warnings.map(\.description), [], config)
            let snapshot = try press("o", loaded, data: data)
            XCTAssertEqual(snapshot.popup?.node.allTexts, texts, config)
            XCTAssertEqual(snapshot.diagnostics, [], config)
        }
        let nested = load(#"""
            { "templates": { "mid": { "widget": { "type": "text", "text": "x", "action": { "popup": \#(preset) } } } },
              "keys": { "o": { "popup": { "type": "mid" } } }, \#(Self.clock) }
            """#)
        XCTAssertEqual(nested.config.sources.values.filter { $0.argv?.first == "docker" }.count, 2)
    }

    func testSourcesThatDifferInATemplateParameterAreTwo() {
        func check(_ config: String, line: UInt = #line) {
            let loaded = load(config)
            XCTAssertEqual(Set(inline(loaded).keys), ["/one", "/two"], line: line)
        }
        let template = #""templates": { "tpl": { "params": { "which": { "type": "string" } }, "source": { "type": "file", "path": "/{{ $which }}" } } }"#
        func text(_ which: String) -> String { #"{ "type": "text", "text": "x", "source": { "type": "tpl", "which": "\#(which)" } }"# }
        check(#"{ \#(template), "views": { "main": { "children": [\#(text("one")), \#(text("two"))] } } }"#)
        check(#"{ \#(template), "views": { "main": { "children": [\#(text("one"))] } }, "keys": { "o": { "popup": \#(text("two")) } } }"#)
        check(#"""
            { "templates": { "card": { "params": { "which": { "type": "string" } },
                "widget": { "type": "text", "text": "x", "source": { "type": "file", "path": "/{{ $which }}" } } } },
              "keys": { "a": { "popup": { "type": "card", "which": "one" } }, "b": { "popup": { "type": "card", "which": "two" } } }, \#(Self.clock) }
            """#)
    }

    func testASourceOnlyAPopupReadsWaitsForTheDashboard() {
        func when(_ popup: String, _ child: String = #""clock""#) -> String? {
            inline(load(#"{ "views": { "main": { "children": [\#(child)] } }, "keys": { "o": { "popup": \#(popup) } } }"#))["https://a.example"]?.when
        }
        func text(_ when: String = "") -> String { #"{ "type": "text", "text": "x", "source": { "type": "http", "url": "https://a.example"\#(when) } }"# }
        XCTAssertEqual(when(#""none""#, text()), "always")
        XCTAssertEqual(when(text()), "visible")
        XCTAssertEqual(when(text(#", "when": "always""#)), "always")
        XCTAssertEqual(when(text(), text()), "always", "the widget's own")
    }

    func testASparklineInAPopupRecordsItsHistory() {
        let loaded = load(#"{ "keys": { "o": { "popup": { "type": "sparkline", "source": { "type": "http", "url": "https://a.example" }, "value": ".x", "history": { "size": 9 } } } }, \#(Self.clock) }"#)
        XCTAssertEqual(inline(loaded)["https://a.example"]?.history, [ConfigExpansion.sparklineHistoryName(".x"): HistorySpec(value: ".x", size: 9)])
    }

    /// What is known only at the click, fetched text above all, never
    /// becomes a part of a source.
    func testAValueOfTheClickNeverDefinesASource() throws {
        let data = try makeTemporaryDirectory()
        try Data(#"{ "v": "{{ $secrets.k }}", "list": ["{{ $secrets.k }}"], "map": { "a": "{{ $secrets.k }}" } }"#.utf8)
            .write(to: data.appendingPathComponent("feed.json"))
        let templates = #"""
            "templates": {
              "inner": { "params": { "a": { "type": "any" } }, "source": { "type": "http", "url": "https://a.example/{{ $a }}" } },
              "url": { "params": { "a": { "type": "any" } }, "widget": { "type": "text", "text": "drawn", "loading": "show", "source": { "type": "http", "url": { "param": "a" } } } },
              "urlText": { "params": { "a": { "type": "any" }, "b": { "type": "any" } }, "widget": { "type": "text", "text": "drawn", "loading": "show", "source": { "type": "http", "url": "https://a.example/{{ $a | tostring }}" } } },
              "params": { "params": { "a": { "type": "any" }, "b": { "type": "string", "default": "x" } }, "widget": { "type": "text", "text": "drawn", "loading": "show", "source": { "type": "http", "url": "https://a.example/{{ $params | tostring }}" } } },
              "secret": { "params": { "a": { "type": "any" } }, "widget": { "type": "text", "text": "drawn", "loading": "show", "source": { "type": "http", "url": "https://a.example/{{ $a }}{{ $secrets.k }}" } } },
              "header": { "params": { "a": { "type": "any" } }, "widget": { "type": "text", "text": "drawn", "loading": "show", "source": { "type": "http", "url": "https://a.example", "headers": { "X": { "param": "a" } } } } },
              "headers": { "params": { "a": { "type": "object" } }, "widget": { "type": "text", "text": "drawn", "loading": "show", "source": { "type": "http", "url": "https://a.example", "headers": { "param": "a.headers" } } } },
              "argv": { "params": { "a": { "type": "any" } }, "widget": { "type": "text", "text": "drawn", "loading": "show", "source": { "type": "command", "argv": ["echo", { "param": "a" }] } } },
              "argvText": { "params": { "a": { "type": "any" } }, "widget": { "type": "text", "text": "drawn", "loading": "show", "source": { "type": "command", "argv": ["echo", "{{ $a }}"] } } },
              "path": { "params": { "a": { "type": "any" } }, "widget": { "type": "text", "text": "drawn", "loading": "show", "source": { "type": "file", "path": "/{{ $a }}" } } },
              "jq": { "params": { "a": { "type": "any" } }, "widget": { "type": "text", "text": "drawn", "loading": "show", "source": { "type": "file", "path": "/a", "transform": ". + $a" } } },
              "nested": { "params": { "a": { "type": "any" } }, "widget": { "type": "urlText", "a": { "param": "a" } } },
              "source": { "params": { "a": { "type": "any" } }, "widget": { "type": "text", "text": "drawn", "loading": "show", "source": { "type": "inner", "a": { "param": "a" } } } }
            },
            """#
        func open(_ popup: String) throws -> (LoadedConfig, RenderSnapshot) {
            let loaded = load(#"""
                { "secrets": { "k": { "env": "K" } }, "sources": { "feed": { "type": "file", "path": "/feed" } }, \#(templates)
                  "widgets": { "w": { "type": "text", "source": "feed", "text": "x", "key": "o", "action": { "popup": \#(popup) } } },
                  "views": { "main": { "children": ["w"] } } }
                """#)
            return (loaded, try press("o", loaded, data: data))
        }
        for type in ["url", "urlText", "params", "secret", "header", "headers", "argv", "argvText", "path", "jq", "nested", "source"] {
            for value in [#"{ "expr": ".v" }"#, #""{{ .v }}""#, #"{ "expr": ".list" }"#, #"{ "expr": "{headers: .map}" }"#]
            where type != "headers" || value.contains("headers") {
                let (loaded, snapshot) = try open(#"{ "type": "\#(type)", "a": \#(value) }"#)
                XCTAssertEqual(inline(loaded), [:], "\(type) \(value)")
                XCTAssertEqual(snapshot.diagnostics.map(\.code), ["unknown-source"], "\(type) \(value)")
                XCTAssertEqual(snapshot.popup?.node.allTexts, ["drawn"], "\(type) \(value)")
            }
        }
        // The values of the config do.
        let (loaded, snapshot) = try open(#"{ "type": "urlText", "a": "b" }"#)
        XCTAssertEqual(Array(inline(loaded).keys), ["https://a.example/b"])
        XCTAssertEqual(snapshot.diagnostics, [])
        // So do they beside a computed parameter that the source doesn't read.
        XCTAssertEqual(try open(#"{ "type": "urlText", "a": "b", "b": { "expr": ".v" } }"#).1.diagnostics, [])
        // A built-in preset, with a program and a host of the feed.
        for popup in [#"{ "type": "containers", "program": "{{ .v }}" }"#, #"{ "type": "containers", "host": { "expr": ".v" } }"#,
                      #"{ "type": "cryptoTicker", "source": { "type": "rssFeed", "url": { "expr": ".v" } } }"#] {
            let (loaded, snapshot) = try open(popup)
            XCTAssertEqual(inline(loaded), [:], popup)
            XCTAssertEqual(Set(snapshot.diagnostics.map(\.code)), ["unknown-source"], popup)
        }
    }

    func testCommandsListsWhatPopupsRun() {
        let user = AnyJSON.decode(Data(#"""
            { "keys": { "o": { "popup": { "type": "containers", "program": "podman" } } },
              "widgets": { "w": { "type": "text", "text": "x", "action": { "popup": { "type": "text", "source": { "type": "dockerPs", "program": "nerdctl" }, "text": "x" } } } },
              "views": { "main": { "children": ["w"] } } }
            """#.utf8))?.objectValue ?? [:]
        func commands(_ user: [String: AnyJSON]) -> [String] {
            ConfigReach(user: user, platform: .macos, environment: [:]).programs
                .map { "\($0.pointer) \($0.argv[0]) \($0.argv[1]): \($0.trigger)" }.sorted()
        }
        XCTAssertEqual(commands(user), [
            "/keys/o podman ps: an inline source of key \"o\", every 15s, while the dashboard is shown",
            "/keys/o podman stats: an inline source of key \"o\", every 15s, while the dashboard is shown",
            "/widgets/w/action/popup/source/type nerdctl ps: an inline source of widget \"w\", every 15s, while the dashboard is shown",
        ])
        // Where nothing on screen reads it, and under names with a slash.
        func popup(_ program: String) -> String { #"{ "popup": { "type": "text", "source": { "type": "dockerPs", "program": "\#(program)" }, "text": "x" } }"# }
        let odd = AnyJSON.decode(Data(#"""
            { "keys": { "/": \#(popup("a")), "ctrl+/": \#(popup("b")) },
              "widgets": { "unlisted": { "type": "text", "text": "x", "action": \#(popup("c")) }, "x/y": { "type": "text", "text": "x", "action": \#(popup("d")) } },
              "views": { "main": { "children": ["x/y"], "keys": { "/": \#(popup("e")) } },
                         "off": { "enabled": false, "children": ["clock", { "type": "text", "text": "x", "action": \#(popup("f")) }] } } }
            """#.utf8))?.objectValue ?? [:]
        XCTAssertEqual(commands(odd), [
            "/keys/ctrl+~1/popup/source/type b ps: an inline source of key \"ctrl+/\", every 15s, while the dashboard is shown",
            "/keys/~1/popup/source/type a ps: an inline source of key \"/\", every 15s, while the dashboard is shown",
            "/views/main/keys/~1/popup/source/type e ps: an inline source of view \"main\", every 15s, while the dashboard is shown",
            "/views/off/children/1/action/popup/source/type f ps: an inline source of view \"off\", every 15s, when something reads it",
            "/widgets/unlisted/action/popup/source/type c ps: an inline source of widget \"unlisted\", every 15s, when something reads it",
            "/widgets/x~1y/action/popup/source/type d ps: an inline source of widget \"x/y\", every 15s, while the dashboard is shown",
        ])
    }

    /// The fetched data a popup is given stays as it is.
    func testAValueWithASourceIsNoSource() throws {
        let data = try makeTemporaryDirectory()
        let def = #"{"source":{"type":"http","url":"http://x.invalid/"},"system":{"source":{"type":"system"}}}"#
        try Data(#"{ "def": \#(def) }"#.utf8).write(to: data.appendingPathComponent("feed.json"))
        let loaded = load(#"""
            { "sources": { "feed": { "type": "file", "path": "/feed" } },
              "templates": { "t": { "params": { "a": { "type": "any" } }, "widget": { "type": "stack", "children": [
                { "type": "text", "text": "{{ $a | tojson }}" }, { "type": "inner", "b": { "param": "a" } }] } },
                "inner": { "params": { "b": { "type": "any" } }, "widget": { "type": "text", "text": "{{ $b.source.type }}" } } },
              "widgets": { "w": { "type": "text", "source": "feed", "text": "x", "key": "o", "action": { "popup": { "type": "t", "a": { "expr": ".def" } } } } },
              "views": { "main": { "children": ["w"] } } }
            """#)
        XCTAssertEqual(inline(loaded), [:])
        XCTAssertEqual(try press("o", loaded, data: data).popup?.node.allTexts, [def, "http"])
    }

    /// The scheduler looks into a popup as the load did.
    func testAPopupWithAComputedChoiceReadsItsSource() {
        let loaded = load(#"""
            { "sources": { "feed": { "type": "file", "path": "/feed" }, "other": { "type": "file", "path": "/other" } },
              "templates": { "e": { "params": { "mode": { "type": "string", "enum": ["a", "b"] } },
                "widget": { "type": "text", "text": "{{ $mode }}", "source": { "type": "file", "path": "/e" } } } },
              "keys": { "o": { "popup": { "type": "e", "mode": "{{ $sources.feed.mode }}" } }, "i": { "popup": { "type": "e", "mode": { "expr": "$sources.other" } } } }, \#(Self.clock) }
            """#)
        let readers = TreeReaders(config: loaded.config)
        let name = loaded.config.sources.first { $0.value.path == "/e" }?.key ?? ""
        XCTAssertEqual(readers.readers(of: name), ["keys/i", "keys/o"])
        XCTAssertEqual(readers.readers(of: "feed"), ["keys/o"])
        XCTAssertEqual(readers.readers(of: "other"), ["keys/i"])
        XCTAssertEqual(readers.readers(of: "weather"), [])
    }

    /// An `{"expr"}` written in a definition matters where it says what to fetch.
    func testAnExpressionInADefinition() throws {
        func sources(_ definition: String) throws -> (Int, [String]) {
            let loaded = load(#"{ "views": { "main": { "children": [{ "type": "text", "text": "x", "loading": "show", "source": \#(definition) }] } } }"#)
            let count = inline(loaded).count
            return (count, try FixtureRender(loaded, data: makeTemporaryDirectory()).render().diagnostics.map(\.code))
        }
        for kept in [#"{ "type": "http", "url": "https://a.example", "method": "POST", "body": { "q": { "expr": "x" } } }"#,
                     #"{ "type": "file", "path": "/a", "when": { "expr": "1" } }"#,
                     #"{ "type": "file", "path": "/a", "history": { "cpu": { "expr": ".x" } } }"#] {
            let (count, codes) = try sources(kept)
            XCTAssertEqual(count, 1, kept)
            XCTAssertEqual(codes, [], kept)
        }
        for refused in [#"{ "type": "http", "url": { "expr": "1" } }"#,
                        #"{ "type": "http", "url": "https://a.example", "headers": { "X": { "expr": "1" } } }"#] {
            let (count, codes) = try sources(refused)
            XCTAssertEqual(count, 0, refused)
            XCTAssertEqual(codes, ["unknown-source"], refused)
        }
        // One the user left unfinished stays, for its error.
        XCTAssertEqual(try sources(#"{ "type": "http" }"#).0, 1)
    }
}
