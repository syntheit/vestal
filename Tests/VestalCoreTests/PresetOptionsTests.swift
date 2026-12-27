import Foundation
@testable import VestalCore
import XCTest

/// The options that mean the same on every preset: `title`, `refresh`,
/// `limit`, `tz` and the ones handed to the default source.
final class PresetOptionsTests: XCTestCase {
    private func load(_ widget: String, _ more: String = "") -> LoadedConfig {
        ConfigLoader.load(data: Data(#"{ \#(more) "widgets": { "media": null, "w": \#(widget) }, "views": { "main": { "children": ["w", \#(widget)] } } }"#.utf8),
                          platform: .linux)
    }

    /// The sources that a clean config's `widget` reads, by type.
    private func sources(_ widget: String, line: UInt = #line) -> [String: [String: AnyJSON]] {
        let loaded = load(widget)
        XCTAssertEqual(loaded.warnings.map(\.description), [], widget, line: line)
        var found: [String: [String: AnyJSON]] = [:]
        for (name, source) in loaded.expanded.top["sources"]?.objectValue ?? [:] where name.hasPrefix("inline:") {
            guard let source = source.objectValue, let type = source["type"]?.stringValue else { continue }
            XCTAssertNil(found[type], "two \(type) sources: \(widget)", line: line)
            found[type] = source
        }
        return found
    }

    func testDefaultSourcesTakeTheOptionsOfTheWidget() throws {
        let url = { (widget: String) in self.sources(widget)["http"]?["url"]?.stringValue ?? "" }
        XCTAssertTrue(url(#"{ "type": "watchlist", "symbols": ["VWRL.L"] }"#).contains("symbols=VWRL.L&"))
        XCTAssertTrue(url(#"{ "type": "cryptoTicker", "coins": ["monero"] }"#).contains("ids=monero&"))
        // Without them the source, and so its name, is the pack's own.
        for (preset, pack) in [("watchlist", "yahooQuotes"), ("cryptoTicker", "coingecko"), ("headlines", "hackerNews")] {
            XCTAssertEqual(sources(#"{ "type": "\#(preset)" }"#), sources(#"{ "type": "text", "source": { "type": "\#(pack)" }, "text": "x" }"#))
        }
    }

    func testRefreshReachesEveryPresetsOwnSource() {
        for widget in ["watchlist", "cryptoTicker", "headlines", "containers", "tailnet", "backups", "reviewQueue", "nowPlaying", "media",
                       "topProcesses", "todoFile", "habits", #"homeAssistant", "entities": ["sun.sun"], "url": "http://ha"#,
                       #"ciStatus", "repos": ["a/b"], "runs": "#, #"commitActivity", "paths": ["/a"], "weeks": "#, #"flakeInputs", "path": "/a"#] {
            let widget = widget.hasSuffix(": ") ? widget + "3" : widget + "\""
            let definitions = load(#"{ "type": "\#(widget), "refresh": "1h" }"#)
            XCTAssertEqual(definitions.warnings.map(\.description).filter { !$0.contains("secret") }, [], widget)
            let own = (definitions.expanded.top["sources"]?.objectValue ?? [:]).filter { $0.key.hasPrefix("inline:") }
            XCTAssertFalse(own.isEmpty, widget)
            for source in own.values { XCTAssertEqual(source.objectValue?["refresh"], .string("1h"), widget) }
        }
    }

    func testAnOptionForTheDefaultSourceWarnsBesideAnotherSource() {
        for source in [#""mine""#, #"{ "type": "yahooQuotes" }"#] {
            let loaded = load(#"{ "type": "watchlist", "source": \#(source), "symbols": ["A"], "limit": 3 }"#,
                              #""sources": { "mine": { "type": "yahooQuotes" } },"#)
            XCTAssertEqual(loaded.warnings.map(\.path), ["widgets.w.symbols", "views.main.children[1].symbols"], "\(loaded.warnings)")
        }
    }

    // MARK: title

    /// The first widget of `main`, over `data`.
    private func draw(_ config: [String: AnyJSON], _ widget: [String: AnyJSON], data: SourceData, at now: Date) throws -> RenderNode? {
        let views = json(#"{ "main": { "children": ["w"] } }"#)
        let loaded = ConfigLoader.load(data: AnyJSON.object(config.merging(["widgets": .object(["w": .object(widget)]), "views": views]) { $1 })
            .canonicalData(), platform: .linux)
        XCTAssertEqual(loaded.warnings.map(\.description), [], "\(widget)")
        let snapshot: RenderSnapshot
        switch data {
        case .files(let directory):
            snapshot = try FixtureRender(loaded, data: directory, at: now).render()
        case .value(let value):
            let model = RenderConfigModel(loaded: loaded)
            snapshot = RenderSession(model: model).render(
                data: RenderData(sources: try model.sourceNames.reduce(into: [:]) { $0[$1] = try JQValue.parse(value) }, names: model.sourceNames), now: now)
        }
        XCTAssertEqual(snapshot.diagnostics, [], "\(widget)")
        return snapshot.root.children.first
    }

    private enum SourceData { case files(URL), value(String) }

    /// `"title"` draws what a `section` around the preset does, takes the
    /// preset's place in the view and hides with it.
    func testEveryBlockPresetTakesATitle() throws {
        let nothing = try makeTemporaryDirectory()
        var seen = 0
        for sample in SampleTests.library.samples where sample.preset == sample.name {
            let config = try XCTUnwrap(AnyJSON.parse(Data(contentsOf: URL(fileURLWithPath: sample.configPath))).get().objectValue)
            guard let template = TemplateRegistry.standard.lookup(sample.name), template.takesTitle,
                  let widget = config["widgets"]?.objectValue?.values.compactMap(\.objectValue).first(where: { $0["type"] == .string(sample.name) })
            else { continue }
            seen += 1
            let now = try XCTUnwrap(sample.atDate), data = SourceData.files(URL(fileURLWithPath: sample.dataPath))
            let titled = widget.merging(["title": .string("T")]) { $1 }
            let own = try draw(config, titled, data: data, at: now)
            let section = try draw(config, ["type": .string("section"), "title": .string("T"), "children": .array([.object(widget)])], data: data, at: now)
            if let space = template.widget?.objectValue?["spaceBefore"] {
                XCTAssertEqual(own?.spaceBefore.map(AnyJSON.double), space.numberValue.map(AnyJSON.double), sample.name)
                XCTAssertNil(own?.children.last?.spaceBefore, sample.name)
            } else {
                XCTAssertEqual(own, section, sample.name)
            }
            let untouched = try draw(config, widget.merging(["title": .string("")]) { $1 }, data: data, at: now)
            XCTAssertEqual(untouched, try draw(config, widget, data: data, at: now), sample.name)
            // These say something without data.
            if ["claudeUsage", "countdowns", "systemBar", "todoFile", "worldClocks"].contains(sample.name) { continue }
            XCTAssertNil(try draw(config, titled, data: .files(nothing), at: now), sample.name)
        }
        XCTAssertGreaterThan(seen, 25)
        // Data without a row.
        for (preset, empty) in [("backups", "[]"), ("tailnet", "{}"), ("uptimeMonitors", "{}"), ("headlines", "[]"), ("cryptoTicker", "[]")] {
            let source = preset == "uptimeMonitors" ? #""source": "s", "# : ""
            let widget = try XCTUnwrap(json(#"{ \#(source)"type": "\#(preset)", "title": "T" }"#).objectValue)
            XCTAssertNil(try draw(["sources": json(#"{ "s": { "type": "file", "path": "/s" } }"#)], widget, data: .value(empty), at: FixtureRender.at), preset)
        }
    }

    func testATitleReadsTheDataAndIsOnlyAHeaderWhereThereIsNoParameter() throws {
        let widget = try XCTUnwrap(json(#"{ "type": "headlines", "title": "{{ length }} stories", "limit": 1, "when": "length > 1" }"#).objectValue)
        let one = #"{ "title": "A", "link": "https://a" }"#, two = #"{ "title": "B", "link": "https://b" }"#
        let drawn = try draw([:], widget, data: .value("[\(one), \(two)]"), at: FixtureRender.at)
        guard case .text(let title)? = drawn?.children.first?.children.first?.content else { return XCTFail("no title") }
        XCTAssertEqual(title.text, "2 STORIES")
        XCTAssertNil(try draw([:], widget, data: .value("[\(one)]"), at: FixtureRender.at))
        for name in ["containers", "agendaList", "section"] { XCTAssertEqual(TemplateRegistry.standard.lookup(name)?.takesTitle, false, name) }
    }

    func testATitleGoesToThePresetInsideATemplate() throws {
        let story = #"{ "title": "A", "url": "https://a" }"#, event = #"{ "title": "E", "start": 1790530001, "end": 1790540000 }"#
        for (type, data) in [("headlines", story), ("agendaList", event)] {
            let config: [String: AnyJSON] = [
                "sources": json(#"{ "mine": { "type": "file", "path": "/s" } }"#),
                "templates": json(#"{ "my": { "widget": { "type": "\#(type)", "source": "mine", "when": "length > 0" } } }"#),
            ]
            let drawn = try draw(config, ["type": .string("my"), "title": .string("{{ length }} new")], data: .value("[\(data)]"), at: FixtureRender.at)
            XCTAssertEqual(drawn, try draw(config, XCTUnwrap(json(#"{ "type": "\#(type)", "source": "mine", "title": "1 new" }"#).objectValue),
                                           data: .value("[\(data)]"), at: FixtureRender.at), type)
            XCTAssertNotNil(drawn, type)
        }
    }

    func testATitleThatIsNotTextIsLeftOut() {
        for title in ["false", #"{ "expr": "1" }"#] {
            let loaded = load(#"{ "type": "headlines", "title": \#(title) }"#)
            XCTAssertEqual(loaded.warnings.map(\.path), ["widgets.w.title", "views.main.children[1].title"])
            XCTAssertEqual(loaded.expanded.top["widgets"]?.objectValue?["w"], load(#"{ "type": "headlines" }"#).expanded.top["widgets"]?.objectValue?["w"])
        }
    }

    func testASectionStaysAroundWhatCanBeSeenOrPressed() throws {
        let empty = #""type": "stack", "children": []"#
        for (child, stays) in [("", false), (#", "background": "track""#, true), (#", "border": { "color": "accent" }"#, true), (#", "height": 40"#, true),
                               (#", "minHeight": 40"#, true), (#", "key": "x", "action": { "open": "https://a" }"#, true)] {
            let section = try XCTUnwrap(json(#"{ "type": "section", "title": "T", "children": [{ \#(empty)\#(child) }] }"#).objectValue)
            XCTAssertEqual(try draw([:], section, data: .value("{}"), at: FixtureRender.at) != nil, stays, child)
        }
        // `loading: show`: a titled list says so before its first data.
        let model = RenderConfigModel(loaded: load(#"{ "type": "todoFile", "title": "T" }"#))
        let waiting = RenderSession(model: model).render(data: RenderData(sources: [:], names: model.sourceNames), now: FixtureRender.at)
        XCTAssertEqual(waiting.root.children.count, 2)
    }

    // MARK: limit and tz

    func testTzStaysTheLocalZoneOnAClockWithItsOwn() throws {
        for key in ["tz", "zone"] {
            let clock = try XCTUnwrap(json(#"{ "type": "clockAnalog", "\#(key)": "Pacific/Kiritimati", "when": "$tz != \"Pacific/Kiritimati\"" }"#).objectValue)
            XCTAssertNotNil(try draw([:], clock, data: .value("{}"), at: FixtureRender.at), key)
        }
    }

    /// check-config reports such a name, but 0.5.0 draws the template with it.
    func testAParameterOfYourOwnTemplateMayHaveAReservedName() throws {
        let loaded = ConfigLoader.load(data: Data(#"""
            { "templates": { "my": { "params": { "value": { "type": "number" }, "tz": { "type": "string" }, "item": { "type": "string" } },
                                     "widget": { "type": "text", "text": "{{ $value }} {{ $tz }} {{ $item }} {{ $params.value }}" } } },
              "widgets": { "w": { "type": "my", "value": 42, "tz": "Pacific/Kiritimati", "item": "I" } }, "views": { "main": { "children": ["w"] } } }
            """#.utf8), platform: .linux)
        let snapshot = RenderSession(model: RenderConfigModel(loaded: loaded)).render(data: RenderData(sources: [:], names: []), now: FixtureRender.at)
        XCTAssertEqual(snapshot.diagnostics, [])
        guard case .text(let text)? = snapshot.root.children.first?.content else { return XCTFail("no text") }
        XCTAssertEqual(text.text, "42 Pacific/Kiritimati I 42")
    }

    func testALimitBelowOneIsReportedAsMaxEventsIs() {
        for key in ["limit", "maxEvents"] {
            XCTAssertTrue(load(#"{ "type": "agendaList", "\#(key)": 0 }"#).warnings.contains { $0.path == "widgets.w.\(key)" }, key)
        }
    }

    func testLimitAndTzWorkBesideTheOlderNames() throws {
        let events = "[" + (1...8).map { #"{ "title": "E\#($0)", "start": \#(1_790_530_000 + $0), "end": \#(1_790_540_000 + $0) }"# }.joined(separator: ",") + "]"
        let calendar = json(#"{ "s": { "type": "file", "path": "/s" } }"#)
        for (options, rows) in [(#""limit": 3"#, 3), (#""maxEvents": 3"#, 3), (#""limit": 2, "maxEvents": 6"#, 2), (#""a": null"#, 5)] {
            let widget = try XCTUnwrap(json(#"{ "type": "agendaList", "source": "s", \#(options) }"#).objectValue).filter { $0.key != "a" }
            XCTAssertEqual(try draw(["sources": calendar], widget, data: .value(events), at: FixtureRender.at)?.children.last?.children.count, rows, options)
        }
        for (options, count) in [(#", "limit": 7"#, 7), (#", "count": 7"#, 7), ("", 5)] {
            XCTAssertEqual(sources(#"{ "type": "topProcesses"\#(options) }"#)["system"]?["processes"], .int(count), options)
        }
        for widget in [#"{ "type": "analog", "KEY": "Asia/Tokyo" }"#, #"{ "type": "clockAnalog", "KEY": "Asia/Tokyo" }"#,
                       #"{ "type": "worldClocks", "cities": [{ "label": "TYO", "KEY": "Asia/Tokyo" }] }"#] {
            let drawn = try ["tz", "zone"].map { key in
                try draw([:], XCTUnwrap(json(widget.replacingOccurrences(of: "KEY", with: key)).objectValue), data: .value("{}"), at: FixtureRender.at)
            }
            XCTAssertEqual(drawn[0], drawn[1])
            XCTAssertNotEqual(drawn[0], try draw([:], XCTUnwrap(json(widget.replacingOccurrences(of: "Asia/Tokyo", with: "Europe/Paris")
                .replacingOccurrences(of: "KEY", with: "tz")).objectValue), data: .value("{}"), at: FixtureRender.at))
        }
    }
}
