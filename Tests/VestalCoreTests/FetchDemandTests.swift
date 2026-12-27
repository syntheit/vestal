import Foundation
@testable import VestalCore
import XCTest

/// Which sources a started and then shown dashboard fetches: what can be on
/// screen, and nothing else. Counted at the fetcher.
final class FetchDemandTests: XCTestCase {
    private static let builtins: Set<String> = ["weather", "calendar", "system", "media", "claude", "codex"]

    /// The sources `config` (merged over the defaults) fetches while hidden,
    /// then the ones it adds when shown, by name; inline ones as their type or
    /// program. Waits for the expected ones, and checks that each was fetched
    /// once.
    @MainActor
    private func check(_ config: String, view: String? = nil, hidden: Set<String> = [], shown: Set<String>? = nil,
                       file: StaticString = #filePath, line: UInt = #line) async {
        let loaded = ConfigLoader.load(data: Data(config.utf8))
        XCTAssertEqual(loaded.warnings.map(\.description), [], file: file, line: line)
        await check(loaded, view: view, hidden: hidden, shown: shown, file: file, line: line)
    }

    @MainActor
    @discardableResult
    private func check(_ loaded: LoadedConfig, view: String? = nil, hidden: Set<String>? = nil, shown: Set<String>? = nil,
                       file: StaticString = #filePath, line: UInt = #line) async -> Set<String> {
        let fetcher = FakeFetcher(), clock = FakeClock()
        let runtime = AppRuntime(config: loaded.config, fetcher: fetcher, cache: nil,
                                 secrets: { _ in SecretStore([:]) }, now: { clock.now })
        runtime.setView(view ?? RenderConfigModel(loaded: loaded).defaultView)
        func fetched() -> Set<String> {
            Set(runtime.keys.filter { runtime.snapshot($0)?.data != nil }.map { key in
                guard let source = runtime.source(key), key.hasPrefix("inline:") else { return key }
                return source.argv?.joined(separator: " ") ?? "inline " + source.type
            })
        }
        runtime.start()
        await waitUntil("the hidden fetches", file: file, line: line) { fetched().isSuperset(of: hidden ?? []) }
        await settle()
        if let hidden { XCTAssertEqual(fetched(), hidden, "hidden", file: file, line: line) }
        let before = fetched()
        runtime.setVisible(true)
        await waitUntil("the shown fetches", file: file, line: line) { fetched().isSuperset(of: shown ?? []) }
        await settle()
        if let shown { XCTAssertEqual(fetched().subtracting(before), shown, "shown", file: file, line: line) }
        XCTAssertEqual(fetcher.sources.count, fetched().count, file: file, line: line)
        runtime.shutdown()
        return fetched()
    }

    // MARK: The built-in sources

    @MainActor
    func testTheDefaults() async {
        await check("{}", hidden: ["weather", "calendar"], shown: ["system", "inline media"])
    }

    /// The list of failing sources makes none of them fetched.
    @MainActor
    func testTheDefaultsWithoutTheListOfFailingSources() async {
        await check(#"{ "widgets": { "sourceProblems": null } }"#, hidden: ["weather", "calendar"], shown: ["system", "inline media"])
        await check(#"{ "views": { "main": { "children": ["sourceProblems"] } } }"#, shown: [])
    }

    @MainActor
    func testAViewOfItsOwnLeavesTheDefaultWidgetsSourcesAlone() async {
        await check(#"{ "views": { "main": { "children": ["clock"] } } }"#, shown: [])
    }

    @MainActor
    func testHomelabNeedsNoWeatherOrCalendar() async throws {
        let config = Fixture.repository("Resources/starters/homelab/config.json")
        let fetched = await check(ConfigLoader.load(path: config.path), hidden: [], shown: nil)
        XCTAssertTrue(fetched.isSuperset(of: ["system", "status", "usage", "host:nas"]), "\(fetched)")
        XCTAssertEqual(fetched.intersection(Self.builtins), ["system"])
    }

    @MainActor
    func testOnlyTheItemsShownAreFetched() async {
        for density in ["comfortable", "compact"] {
            func config(_ widget: String) -> String {
                #"{ "theme": { "density": "\#(density)" }, "widgets": { "w": \#(widget) }, "views": { "main": { "children": ["w"] } } }"#
            }
            await check(config(#"{ "type": "systemBar", "show": ["codexUsage"] }"#), shown: ["system", "codex"])
            await check(config(#"{ "type": "systemBar", "show": [] }"#), shown: ["system", "claude"])
            await check(config(#"{ "type": "systemBar" }"#), shown: ["system", "claude"])
            await check(config(#"{ "type": "aiUsage", "show": ["claude"] }"#), shown: ["claude"])
            await check(config(#"{ "type": "aiUsage" }"#), shown: ["claude", "codex"])
            await check(config(#"{ "type": "aiPlan", "show": ["codex"] }"#), shown: ["codex"])
        }
    }

    @MainActor
    func testAUsersOwnSystemBarIsNotSecondGuessed() async {
        await check("""
            { "templates": { "systemBar": { "override": true, "params": { "show": { "type": "array", "default": [] } },
                "widget": { "type": "list", "items": "[\\"codexUsage\\"]", "row": { "type": "switch", "on": ".",
                  "cases": { "codexUsage": { "type": "text", "source": "codex", "text": "{{ .plan }}" } } } } } },
              "widgets": { "w": { "type": "systemBar", "show": ["disk"] } }, "views": { "main": { "children": ["w"] } } }
            """, shown: ["codex"])
    }

    @MainActor
    func testContainersWithoutStatsNeverRunDockerStats() async {
        func fetched(_ stats: Bool) async -> Set<String> {
            await check(ConfigLoader.load(data: Data("""
                { "widgets": { "w": { "type": "containers", "stats": \(stats) } }, "views": { "main": { "children": ["w"] } } }
                """.utf8)))
        }
        let without = await fetched(false), with = await fetched(true)
        XCTAssertEqual(without.count, 1)
        XCTAssertFalse(without.contains { $0.contains("stats") }, "\(without)")
        XCTAssertTrue(with.contains { $0.contains("stats") }, "\(with)")
    }

    /// Hidden or shown, `weather` stays fresh wherever it can come on screen.
    @MainActor
    func testWeatherOnAPageInAPopupOrAsTheBackground() async {
        let main = #""main": { "children": ["clock"] }"#
        let popup = #"{ "popup": "# + #"{ "type": "text", "source": "weather", "text": "{{ .x }}" } }"#
        for config in [
            #"{ "views": { \#(main), "two": { "children": ["weather"] } } }"#,
            #"{ "views": { \#(main), "two": { "key": "2", "children": ["weather"] } }, "pages": { "order": ["main"] } }"#,
            #"{ "views": { \#(main) }, "keys": { "w": \#(popup) } }"#,
            #"{ "views": { "main": { "children": ["clock"], "keys": { "w": \#(popup) } } } }"#,
            #"{ "views": { "main": { "children": [{ "type": "text", "text": "x", "action": \#(popup) }] } } }"#,
            #"{ "views": { \#(main) }, "theme": { "background": "weather" } }"#,
            #"{ "views": { \#(main), "two": { "enabled": "$sources.weather != null", "children": [] } } }"#,
            // The default view, which the next show opens.
            #"{ "defaultView": "two", "views": { \#(main), "two": { "children": ["weather"] } }, "pages": { "order": ["main"] } }"#,
        ] {
            await check(config, view: "main", hidden: ["weather"], shown: [])
        }
        // No page, no key: only once it is the view.
        let named = #"{ "views": { \#(main), "two": { "children": ["weather"] } }, "pages": { "order": ["main"] } }"#
        await check(named, shown: [])
        await check(named, view: "two", hidden: ["weather"], shown: [])
    }

    /// A view that is no page and has no key, opened by an action.
    @MainActor
    func testWeatherInAViewThatAnActionOpens() async {
        func click(_ action: String) -> String { #"{ "type": "text", "text": "x", "action": \#(action) }"# }
        func config(_ main: String, keys: String = "{}", three: String = "[]") -> String {
            """
            { "views": { "main": \(main), "two": { "children": ["weather"] }, "three": { "children": \(three) } },
              "keys": \(keys), "pages": { "order": ["main"] } }
            """
        }
        let two = #"{ "view": "two" }"#, clock = #"{ "children": ["clock"] }"#
        for config in [
            config(clock, keys: #"{ "w": \#(two) }"#),
            config(#"{ "children": ["clock"], "keys": { "w": \#(two) } }"#),
            config(#"{ "children": [\#(click(two))] }"#),
            config(#"{ "children": [\#(click(#"{ "popup": \#(click(two)) }"#))] }"#),
            config(#"{ "children": [\#(click(#"{ "view": "{{ .name }}" }"#))] }"#),
            config(clock, keys: #"{ "w": { "view": "three" } }"#, three: "[\(click(two))]"),
        ] {
            await check(config, hidden: ["weather"], shown: [])
        }
        // Only the view nobody can open links to it.
        await check(config(clock, three: "[\(click(two))]"), shown: [])
    }

    @MainActor
    func testSourcesOfTheUsersOwnAreFetchedUnread() async {
        await check("""
            { "sources": { "mine": { "type": "http", "url": "https://example.com" }, "weather": { "refresh": "1h" } },
              "views": { "main": { "children": ["clock"] } } }
            """, hidden: ["mine", "weather"], shown: [])
    }

    // MARK: What reads a source

    /// `reader` (a widget) over a clock-less view, with the visible sources
    /// `a` and `b`; `more` goes beside `widgets`.
    @MainActor
    private func check(reading: Set<String>, _ reader: String, more: String = "",
                       file: StaticString = #filePath, line: UInt = #line) async {
        await check("""
            { "sources": { "a": { "type": "command", "argv": ["a"], "when": "visible" },
                           "b": { "type": "command", "argv": ["b"], "when": "visible" } }, \(more)
              "views": { "main": { "children": [\(reader)] } } }
            """, shown: reading, file: file, line: line)
    }

    private func text(_ expression: String) -> String { #"{ "type": "text", "text": "{{ \#(expression) }}" }"# }

    @MainActor
    func testExpressionsAndFunctions() async {
        await check(reading: ["a"], text("$sources.a.x"))
        await check(reading: ["a", "b"], text(#"meta(\"a\").ok, $history.b.x"#))
        await check(reading: ["b"], text("count_b"), more: #""functions": { "count_b": "$sources.b | length" },"#)
        await check(reading: [], text("$sources | keys | map(meta(.)) | length"))
        await check(reading: [], text("health"), more: #""functions": { "health": "$sources | keys | map(meta(.).ok)" },"#)
        let all: Set<String> = ["a", "b", "system", "media", "inline media", "claude", "codex"]
        for computed in ["$sources[$widget].x", "$sources as $s | $s.a.x"] {
            await check(#"""
                { "sources": { "a": { "type": "command", "argv": ["a"], "when": "visible" },
                               "b": { "type": "command", "argv": ["b"], "when": "visible" } },
                  "views": { "main": { "children": [\#(text(computed))] } } }
                """#, hidden: ["weather", "calendar"], shown: all)
        }
    }

    @MainActor
    func testActionsPopupsAndKeys() async {
        func click(_ action: String) -> String { #"{ "type": "text", "text": "x", "action": \#(action) }"# }
        await check(reading: ["a"], click(#"{ "media": "playPause", "source": "a" }"#))
        await check(reading: ["a"], click(#"{ "copy": "{{ $sources.a.x }}" }"#))
        await check(reading: ["a"], click("{ \"popup\": \(text("$sources.a.x")) }"))
        await check(reading: ["b"], text("1"), more: #""keys": { "m": { "media": "playPause", "source": "b" } },"#)
        // A template, expanded only when the popup opens, and a popup that opens itself.
        await check(reading: ["b"], click(#"{ "popup": { "type": "card", "from": "b" } }"#), more: """
            "templates": { "card": { "params": { "from": { "type": "source" } },
              "widget": { "type": "stack", "source": { "param": "from" }, "children": ["again"] } } },
            "widgets": { "again": \(click(#"{ "popup": { "type": "card", "from": "b" } }"#)) },
            """)
    }

    @MainActor
    func testAPopupsOwnSources() async {
        for popup in [#"{ "type": "text", "text": "x", "source": { "type": "command", "argv": ["a"] } }"#, #"{ "type": "card", "program": "a" }"#] {
            await check("""
                { "templates": { "card": { "params": { "program": { "type": "string" } },
                    "widget": { "type": "text", "text": "x", "source": { "type": "command", "argv": [{ "param": "program" }] } } } },
                  "keys": { "o": { "popup": \(popup) } }, "views": { "main": { "children": ["clock"] } } }
                """, shown: ["a"])
        }
    }

    @MainActor
    func testAPopupsComputedSourceMayBeAnySource() async {
        for from in [#""{{ .which }}""#, #"{ "expr": ".which" }"#] {
            // check-config takes both for a wrong name, but the popup draws.
            await check(ConfigLoader.load(data: Data(#"""
                { "templates": { "card": { "params": { "from": { "type": "source" } },
                    "widget": { "type": "text", "source": { "param": "from" }, "text": "x" } } },
                  "keys": { "w": { "popup": { "type": "card", "from": \#(from) } } }, "views": { "main": { "children": ["clock"] } } }
                """#.utf8)), hidden: ["weather", "calendar"], shown: ["system", "media", "inline media", "claude", "codex"])
        }
    }

    /// Popups that never end, or whose paths are too many to walk one by one.
    func testPopupsThatOpenPopups() {
        func readers(_ templates: String, _ popup: String) -> TreeReaders {
            let loaded = ConfigLoader.load(data: Data("""
                { "sources": { "a": { "type": "command", "argv": ["a"] }, "b": { "type": "command", "argv": ["b"] } },
                  "templates": { \(templates) }, "keys": { "o": { "popup": \(popup) } }, "views": { "main": { "children": ["clock"] } } }
                """.utf8))
            XCTAssertEqual(loaded.warnings.map(\.description), [])
            return TreeReaders(config: loaded.config)
        }
        // Every popup holds the one before in one more stack.
        let growing = readers("""
            "card": { "params": { "child": { "type": "widget" } }, "widget": { "type": "stack", "children": [{ "param": "child" }],
              "action": { "popup": { "type": "card", "child": { "type": "stack", "children": [{ "param": "child" }] } } } } }
            """, #"{ "type": "card", "child": { "type": "text", "source": "a", "text": "x" } }"#)
        XCTAssertEqual(growing.readers(of: "a"), ["keys/o"])
        // Twenty popups that each open all the others.
        let names = (0..<20).map { "card\($0)" }
        let linked = readers(names.map { name in
            let links = names.map { #"{ "type": "text", "text": "x", "action": { "popup": { "type": "\#($0)", "\#($0)": 1 } } }"# }
            return """
                "\(name)": { "params": { "\(name)": { "type": "number" } },
                  "widget": { "type": "stack", "source": "\(name == "card19" ? "b" : "a")", "children": [\(links.joined(separator: ", "))] } }
                """
        }.joined(separator: ", "), #"{ "type": "card0" }"#)
        XCTAssertEqual(linked.readers(of: "a"), ["keys/o"])
        XCTAssertEqual(linked.readers(of: "b"), ["keys/o"])
        XCTAssertEqual(linked.readers(of: "claude"), [], "each was scanned, so nothing is guessed")
    }

    @MainActor
    func testAParameterThatTurnsAPartOff() async {
        func card(_ part: String) -> String {
            """
            "templates": { "card": { "params": { "off": { "type": "boolean", "default": false } },
              "widget": { "type": "stack", "children": [\(part)] } } },
            """
        }
        let unless = card(#"{ "type": "text", "source": "a", "text": "x", "when": "$off | not" }"#)
        await check(reading: ["a"], #"{ "type": "card" }"#, more: unless)
        await check(reading: [], #"{ "type": "card", "off": true }"#, more: unless)
        await check(reading: [], #"{ "type": "card" }"#, more: card(#"{ "type": "text", "source": "a", "text": "x", "when": "$off" }"#))
        // A variable of the same name is not the parameter.
        await check(reading: ["a"], #"{ "type": "card" }"#, more: card(
            #"{ "type": "text", "source": "a", "text": "x", "vars": { "off": "true" }, "when": "$off" }"#))
    }

    @MainActor
    func testCombinedHeadlinesFetchEverySource() async {
        await check(reading: ["a", "b"], #"{ "type": "headlines", "source": "a", "also": ["b"] }"#)
    }

    @MainActor
    func testAHostIsPolledOnlyWhereItIsShown() async {
        await check("""
            { "widgets": { "here": { "type": "systemHealth", "hosts": [{ "name": "nas", "url": "https://nas.example.com" }] },
                           "there": { "type": "systemHealth", "hosts": [{ "source": "local" }, { "name": "pi", "url": "https://pi.example.com" }] } },
              "views": { "main": { "children": ["here"] }, "two": { "key": "2", "children": ["there"] } } }
            """, shown: ["host:nas"])
    }

    /// The presets that read sources by the names in their parameters.
    @MainActor
    func testHealthAndKeyValueListsFetchOnlyWhatTheyName() async {
        for density in ["comfortable", "compact"] {
            let more = #""theme": { "density": "\#(density)" },"#
            await check(reading: ["a", "b"], #"{ "type": "keyValueList", "source": "a", "items": [{ "label": "x", "pick": "x" }, { "label": "y", "pick": "y", "source": "b" }] }"#, more: more)
            await check(reading: ["b"], #"{ "type": "keyValueList", "items": [{ "label": "y", "pick": "y", "source": "b" }] }"#, more: more)
            await check(reading: ["a"], #"{ "type": "systemHealth", "hosts": [{ "name": "x", "source": "a" }] }"#, more: more)
        }
        await check(reading: ["a"], #"{ "type": "text", "text": "x", "action": { "popup": { "type": "hostDetail", "host": { "name": "x", "source": "a" } } } }"#)
    }

    /// An item of `show` that is known only when the popup opens may be any.
    func testAnItemWorkedOutInAPopupHidesNone() {
        for item in [#"{ "expr": "\"claude\"" }"#, #""{{ \"claude\" }}""#] {
            let loaded = ConfigLoader.load(data: Data(#"""
                { "templates": { "t": { "params": { "q": { "type": "string" } }, "widget": { "type": "aiUsage", "show": ["codex", { "param": "q" }] } } },
                  "keys": { "o": { "popup": { "type": "t", "q": \#(item) } } }, "views": { "main": { "children": ["clock"] } } }
                """#.utf8))
            XCTAssertTrue(TreeReaders(config: loaded.config).sources(in: "main").isSuperset(of: ["claude", "codex"]), item)
        }
    }

    /// `vestal render` loads what a popup reads only when keys are pressed.
    func testRenderLoadsAPopupsSourceWithPress() throws {
        let directory = try makeTemporaryDirectory(), config = directory.appendingPathComponent("config.json")
        try Data("{\"x\": 7}".utf8).write(to: directory.appendingPathComponent("a.json"))
        try Data("""
            { "sources": { "a": { "type": "file", "path": "\(directory.path)/a.json", "when": "visible" } },
              "keys": { "o": { "popup": { "type": "text", "source": "a", "text": "seven {{ .x }}" } } },
              "views": { "main": { "children": [\(text("1"))] } } }
            """.utf8).write(to: config)
        let output = RenderCommands.render(
            ["--config", config.path, "--press", "o"], platform: SourcePlatform(),
            client: { _, _ in throw IPCError.notRunning(path: "") }, cache: SnapshotCache(directory: directory.path))
        XCTAssertTrue(output.stdout.contains("seven 7"), output.stdout + output.stderr)
        let model = RenderConfigModel(loaded: ConfigLoader.load(path: config.path))
        XCTAssertEqual(TreeReaders(model: model, actions: false).sources(in: "main"), [])
    }

    // MARK: Showing and reloading

    @MainActor
    func testAReloadChangesWhatIsFetched() async {
        func config(_ children: String) -> Config {
            ConfigLoader.load(data: Data(#"{ "views": { "main": { "children": [\#(children)] } } }"#.utf8)).config
        }
        let fetcher = FakeFetcher(), clock = FakeClock()
        let runtime = AppRuntime(config: config(#""clock""#), fetcher: fetcher, cache: nil, now: { clock.now })
        defer { runtime.shutdown() }
        runtime.start()
        runtime.setVisible(true)
        await settle()
        XCTAssertEqual(fetcher.calls, [])
        runtime.apply(config(#""clock", { "type": "aiUsage", "show": ["codex"] }"#))
        await waitUntil { runtime.snapshot("codex")?.data != nil }
        XCTAssertEqual(fetcher.calls, ["codex"])
        runtime.apply(config(#""clock""#))
        clock.advance(86_400)
        runtime.startDueJobs()
        await settle()
        XCTAssertEqual(fetcher.calls, ["codex"])
    }

    // MARK: vestal sources

    func testTheListingCoversEveryView() throws {
        let config = ConfigLoader.load(data: Data("""
            { "defaultView": "lab",
              "widgets": { "net": { "type": "networkRates" },
                           "hosts": { "type": "systemHealth", "hosts": [{ "name": "nas", "url": "https://nas.example.com" }] } },
              "keys": { "w": { "popup": { "type": "text", "source": "weather", "text": "x" } } },
              "views": { "main": { "children": ["clock"] }, "lab": { "children": ["net"] }, "ship": { "children": ["hosts", "net"] } } }
            """.utf8)).config
        let listed = SourceListing.cached(config: config, cache: SnapshotCache(directory: try makeTemporaryDirectory().path))
        let usedBy = Dictionary(uniqueKeysWithValues: listed.map { ($0.name, $0.usedBy) })
        XCTAssertEqual(usedBy["system"], ["lab/net", "ship/net"])
        XCTAssertEqual(usedBy["host:nas"], ["ship/hosts"])
        XCTAssertEqual(usedBy["weather"], ["keys/w"])
        XCTAssertEqual(usedBy["claude"], [])
    }
}
