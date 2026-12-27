import Foundation
@testable import VestalCore
import XCTest

/// The `problems` function and preset, and the default widget that draws it.
final class ProblemsTests: XCTestCase {
    private func load(_ text: String) -> LoadedConfig { ConfigLoader.load(data: Data(text.utf8), platform: .linux, otherPlatforms: false) }

    private func data(_ model: RenderConfigModel, errors: [String: String], ages: [String: Double] = [:]) -> RenderData {
        let now = FixtureRender.at
        let inputs = model.sourceNames.map { name -> RenderSourceInput in
            let state = SourceSnapshot(data: nil, fetchedAt: ages[name].map { now.addingTimeInterval(-$0) }, lastError: errors[name])
            return RenderSourceInput(name: name, definition: model.sources[name], data: nil,
                                     meta: SourceMeta(name: name, snapshot: state, refresh: 60, now: now).json)
        }
        return RenderTransformCache().data(for: inputs, environment: model.environment, names: model.sourceNames)
    }

    /// A session of `config` whose sources `errors` failed; `ages` are those
    /// that still have data, with its age in seconds.
    private func render(_ config: String, errors: [String: String], ages: [String: Double] = [:], view: String? = nil,
                        press: String? = nil) -> (session: RenderSession, snapshot: RenderSnapshot, rows: [String]) {
        let model = RenderConfigModel(loaded: load(config)), now = FixtureRender.at
        let data = self.data(model, errors: errors, ages: ages)
        let session = RenderSession(model: model, view: view)
        var snapshot = session.render(data: data, now: now)
        if let press {
            _ = session.key(press, data: data, now: now)
            snapshot = session.render(data: data, now: now)
        }
        XCTAssertEqual(snapshot.diagnostics, [])
        var rows: [String] = []
        (press == nil ? snapshot.root : snapshot.popup?.node)?.walk { node in
            guard node.id.contains("/@"), press != nil || node.id.contains("/sourceProblems/") else { return }
            let texts = node.children.compactMap { child -> String? in if case .text(let text) = child.content { return text.text } else { return nil } }
            if !texts.isEmpty { rows.append(texts.joined(separator: " | ")) }
        }
        return (session, snapshot, rows)
    }

    private let everything = ["weather", "calendar", "system", "media", "claude", "codex"]

    func testTheDefaultDashboardNamesOnlyTheSourcesItReads() {
        let failed = render("{}", errors: Dictionary(uniqueKeysWithValues: everything.map { ($0, "HTTP 503") }), ages: ["weather": 10_900, "calendar": 5])
        XCTAssertEqual(failed.rows, ["calendar | HTTP 503", "system | HTTP 503", "weather | HTTP 503 | 3h old"])
        XCTAssertEqual(failed.snapshot.root.children.last?.id, "main/sourceProblems")
        XCTAssertTrue(failed.session.usesNow, "the age moves")
        XCTAssertEqual(render("{}", errors: [:]).rows, [])
        XCTAssertNil(render("{}", errors: [:]).snapshot.root.node(withId: "main/sourceProblems"))
    }

    /// Weather keeps being fetched when the config changes it, and may fail
    /// although nothing shows it.
    func testASourceThatNoViewReadsNeverAppears() {
        let config = { (more: String) in
            #"{ "sources": { "weather": { "refresh": "1h" } }, "views": { "main": { "children": ["clock", "sourceProblems"] }\#(more) } }"#
        }
        XCTAssertEqual(render(config(""), errors: ["weather": "HTTP 503"]).rows, [])
        XCTAssertEqual(render(config(#", "two": { "children": ["weather"] }"#), errors: ["weather": "HTTP 503"]).rows, ["weather | HTTP 503"])
    }

    @MainActor
    func testInlineSourcesHaveAName() throws {
        let sources = [
            #"{ "type": "file", "path": "~/notes/today.md", "parse": "lines" }"#, #"{ "type": "http", "url": "https://api.example.com:8443/x?y" }"#,
            #"{ "type": "command", "argv": ["/usr/bin/zpool", "status"] }"#, #"{ "type": "claude" }"#,
        ]
        let widgets = sources.map { #"{ "type": "text", "text": "{{ . }}", "source": \#($0) }"# }.joined(separator: ", ")
        let config = #"{ "views": { "main": { "children": [\#(widgets), "sourceProblems"] } } }"#
        let names = load(config).expanded.sources.keys.filter { $0.hasPrefix("inline:") }
        XCTAssertEqual(names.count, 5, "with that of the default media widget")
        let rows = render(config, errors: Dictionary(uniqueKeysWithValues: names.map { ($0, "no") })).rows
        XCTAssertEqual(rows, ["api.example.com:8443 | no", "claude | no", "today.md | no", "zpool | no"])
    }

    func testAFailedTransformIsAProblem() throws {
        let model = RenderConfigModel(loaded: load(#"{ "sources": { "weather": { "transform": "error(\"odd\")" } } }"#))
        let input = RenderSourceInput(name: "weather", definition: model.sources["weather"], data: Data("{}".utf8), meta: nil)
        let data = RenderTransformCache().data(for: [input], environment: model.environment, names: model.sourceNames)
        let result = EvalCommand.evaluate("problems[] | [.name, .label, .error, .age]", template: false, source: nil, model: model, data: data, now: Date())
        XCTAssertEqual(result.objectValue?["outputs"]?.canonicalText(), #"[["weather","weather","transform: odd",null]]"#)
        XCTAssertNil(result.objectValue?["warnings"])
    }

    /// Any source can change the list, and it is still no reader of one.
    func testItFollowsEverySourceAndReadsNone() {
        let model = RenderConfigModel(loaded: load(#"{ "views": { "main": { "children": ["sourceProblems"] } } }"#))
        XCTAssertEqual(TreeReaders(model: model).sources(in: "main"), [])
        XCTAssertEqual(EvalCommand.names("problems", source: nil, model: model), [])
        let session = render(#"{ "views": { "main": { "children": ["sourceProblems"] }, "two": { "children": ["weather"] } } }"#, errors: [:]).session
        XCTAssertEqual(session.sourcesRead, [])
        XCTAssertFalse(session.usesNow, "with nothing wrong the clock stands still")
        let next = session.render(data: data(session.model, errors: ["weather": "HTTP 503"]), now: FixtureRender.at, changed: ["weather"])
        XCTAssertNotNil(next.root.node(withId: "main/sourceProblems"))
    }

    func testTheRestIsCounted() {
        let sources = (1...7).map { #""s\#($0)": { "type": "file", "path": "/s\#($0)" }"# }.joined(separator: ", ")
        let widgets = (1...7).map { #"{ "type": "text", "source": "s\#($0)", "text": "x" }"# }.joined(separator: ", ")
        let failed = render(#"{ "sources": { \#(sources) }, "views": { "main": { "children": [\#(widgets), "sourceProblems"] } } }"#,
                            errors: Dictionary(uniqueKeysWithValues: (1...7).map { ("s\($0)", "gone") }))
        XCTAssertEqual(failed.rows.count, 5)
        XCTAssertTrue(RenderText.tree(failed.snapshot).contains("and 2 more: vestal sources"))
    }

    func testTheInfoPopupShowsTheSameRows() {
        let failed = render(#"{ "widgets": { "sourceProblems": null }, "templates": { "problems": { "widget": { "type": "spacer" } } } }"#,
                            errors: ["weather": "HTTP 503"], ages: ["weather": 120], press: "alt+i")
        XCTAssertEqual(failed.rows, ["weather | HTTP 503 | 2m old"])
        XCTAssertEqual(render("{}", errors: [:], press: "alt+i").snapshot.popup?.node.children.count, 2)
    }

    func testTheUsageOfOneServiceNamesOnlyThatOne() {
        let config = #"{ "widgets": { "u": { "type": "aiUsage", "show": ["claude"] } }, "views": { "main": { "children": ["u", "sourceProblems"] } } }"#
        XCTAssertEqual(render(config, errors: ["claude": "not logged in", "codex": "not found"]).rows, ["claude | not logged in"])
    }

    /// Those of a config from before there was a built-in `problems`.
    func testAConfigsOwnTemplateAndFunctionCalledProblems() {
        let own = """
            { "templates": { "problems": { "params": { "above": { "type": "number", "required": true } }, "widget": { "type": "text", "text": "above {{ $above }}" } } },
              "functions": { "problems": "\\"mine\\"" },
              "widgets": { "a": { "type": "problems", "above": 10 }, "b": { "type": "text", "text": "{{ problems }}" } },
              "views": { "two": { "children": ["a", "b"] } } }
            """
        let loaded = load(own)
        XCTAssertEqual(loaded.warnings, [])
        XCTAssertEqual(loaded.notes.map(\.path), ["templates.problems", "functions.problems"].sorted())
        let mine = RenderText.tree(render(own, errors: [:], view: "two").snapshot)
        XCTAssertTrue(mine.contains("above 10") && mine.contains("\"mine\""), mine)
        XCTAssertEqual(render(own, errors: ["weather": "HTTP 503"]).rows, ["weather | HTTP 503"], "the default list is vestal's")
    }

    func testAFunctionOfAConfigCalledLikeTheSecondName() {
        let own = #"{ "functions": { "_problems": "\"mine\"" }, "widgets": { "clock": { "type": "text", "text": "{{ _problems }}" } } }"#
        XCTAssertEqual(load(own).warnings + load(own).notes, [])
        let drawn = render(own, errors: ["weather": "HTTP 503"])
        XCTAssertEqual(drawn.rows, ["weather | HTTP 503"])
        XCTAssertTrue(RenderText.tree(drawn.snapshot).contains("\"mine\""))
    }

    func testATemplateWithOverrideReplacesTheDefaultList() {
        let own = #"{ "templates": { "problems": { "override": true, "widget": { "type": "text", "text": "mine" } } } }"#
        let drawn = render(own, errors: ["weather": "HTTP 503"]).snapshot.root.node(withId: "main/sourceProblems")
        guard case .text(let text)? = drawn?.content else { return XCTFail("no text") }
        XCTAssertEqual(text.text, "mine")
    }

    func testAHostGoesByItsName() {
        let config = #"{ "widgets": { "systems": { "hosts": [{ "name": "harbor", "url": "https://harbor.example" }] } } }"#
        XCTAssertEqual(render(config, errors: ["host:harbor": "HTTP 503"]).rows, ["harbor | HTTP 503"])
    }

    // MARK: Without the widget

    func testRemovingADefaultWidgetLeavesNothingBehind() throws {
        let starters = try StarterTests.ids.map { id in
            (id, try AnyJSON.parse(Data(contentsOf: Fixture.repository("Resources/starters/\(id)/config.json"))).get())
        }
        for (name, starter) in [("the defaults", json(#"{ "version": 1 }"#))] + starters {
            let data = Fixture.repository("Resources/samples/" + (name == "the defaults" ? "dashboard-default" : "starter-" + name) + "/data")
            let before = ConfigLoader.load(data: starter.canonicalData())
            let main = name == "homelab" ? "overview" : "main"
            let children = before.expanded.top["views"]?.objectValue?[main]?.objectValue?["children"]?.arrayValue
            XCTAssertEqual(children?.last, .string("sourceProblems"), name)
            for widget in ["sourceProblems", "media"] {
                var top = starter.objectValue ?? [:]
                top["widgets"] = .object((top["widgets"]?.objectValue ?? [:]).merging([widget: .null]) { _, null in null })
                let loaded = ConfigLoader.load(data: AnyJSON.object(top).canonicalData())
                XCTAssertEqual(loaded.warnings, before.warnings, "\(name) without \(widget)")
                XCTAssertEqual(loaded.notes, before.notes, "\(name) without \(widget)")
                for view in RenderConfigModel(loaded: loaded).viewNames {
                    XCTAssertEqual(try FixtureRender(loaded, data: data, view: view).render().diagnostics, [], "\(name)/\(view) without \(widget)")
                }
            }
        }
    }
}
