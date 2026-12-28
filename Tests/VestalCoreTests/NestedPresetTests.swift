import Foundation
@testable import VestalCore
import XCTest

/// Presets inside presets, and preset parameters computed with `{"expr"}`.
final class NestedPresetTests: XCTestCase {
    private func load(_ config: String) -> LoadedConfig {
        ConfigLoader.load(data: Data(config.utf8), platform: .linux)
    }

    /// `main` with `widget` over the source `s`, whose data is `s`.
    private func render(_ widget: String, _ more: String = "", s: String = "{}", clean: Bool = true, line: UInt = #line) throws -> RenderSnapshot {
        let loaded = load("""
            { \(more) "sources": { "s": { "type": "file", "path": "/s" } }, "views": { "main": { "children": [\(widget)] } } }
            """)
        if clean { XCTAssertEqual(loaded.warnings.map(\.description), [], line: line) }
        let model = RenderConfigModel(loaded: loaded)
        let snapshot = RenderSession(model: model).render(
            data: RenderData(sources: ["s": try JQValue.parse(s)], names: model.sourceNames), now: FixtureRender.at)
        if clean { XCTAssertEqual(snapshot.diagnostics, [], line: line) }
        return snapshot
    }

    /// The badges of a render: text, color, pill.
    private func badges(_ snapshot: RenderSnapshot) -> [[String]] {
        var found: [[String]] = []
        func walk(_ node: RenderNode) {
            if case .text(let text) = node.content, let pill = node.background { found.append([text.text, text.color, pill]) }
            node.children.forEach(walk)
        }
        walk(snapshot.root)
        return found
    }

    // MARK: Computed parameters

    func testAComputedColorReachesABadge() throws {
        let plain = try ["good", "bad"].map { try badges(render(#"{ "type": "badge", "text": "x", "color": "\#($0)" }"#))[0] }
        let bySize = #"{ "expr": "if . > 2 then \"bad\" else \"good\" end" }"#
        // In a row, on the badge's own source, by steps, and through another template.
        XCTAssertEqual(try badges(render(#"{ "type": "list", "items": "[1, 5]", "row": { "type": "badge", "text": "x", "color": \#(bySize) } }"#)), plain)
        for (s, expected) in [("1", plain[0]), ("5", plain[1])] {
            for widget in [
                #"{ "type": "badge", "source": "s", "text": "x", "color": \#(bySize) }"#,
                #"{ "type": "badge", "source": "s", "text": "x", "color": { "steps": [[0, "good"], [3, "bad"]], "of": "." } }"#,
                #"{ "type": "badge", "source": "s", "text": "x", "vars": { "limit": "2" }, "color": { "expr": "if . > $limit then \"bad\" else \"good\" end" } }"#,
                #"{ "type": "named", "source": "s", "tone": \#(bySize) }"#,
            ] {
                XCTAssertEqual(try badges(render(widget, #"""
                    "templates": { "named": { "params": { "tone": { "type": "color" } },
                      "widget": { "type": "stack", "children": [{ "type": "badge", "text": "x", "color": { "expr": "$tone" } }] } } },
                    """#, s: s)), [expected], widget)
            }
        }
        // What the inner preset is given wins over what the outer one was.
        let inner = try render(#"{ "type": "outer", "color": \#(bySize), "source": "s" }"#, #"""
            "templates": { "outer": { "params": { "color": { "type": "color" } },
              "widget": { "type": "badge", "text": "{{ $color }}", "color": "good" } } },
            """#, s: "5")
        XCTAssertEqual(badges(inner), [["good"] + plain[0].dropFirst()])
    }

    /// A template whose body is a preset shares its root, and may have a
    /// parameter of the same name.
    func testAComputedParameterReadsTheOuterOneOfItsName() throws {
        let templates = #"""
            "templates": {
              "tag": { "params": { "color": { "type": "color" } },
                "widget": { "type": "badge", "text": "x", "color": { "expr": "$color" } } },
              "worse": { "params": { "color": { "type": "color" } },
                "widget": { "type": "badge", "text": "x", "color": { "expr": "if $color == \"bad\" then \"warn\" else \"good\" end" } } },
              "boxedWorse": { "params": { "color": { "type": "color" } }, "widget": { "type": "stack", "children": [
                { "type": "badge", "text": "x", "color": { "expr": "if $color == \"bad\" then \"warn\" else \"good\" end" } }] } },
              "stepped": { "params": { "color": { "type": "any" } },
                "widget": { "type": "badge", "text": "x", "color": { "steps": [[0, "good"], [70, "warn"]], "of": "$color" } } },
              "figure": { "params": { "color": { "type": "color" } }, "widget": { "type": "stat", "value": "1", "color": { "expr": "$color" } } },
              "boxed": { "params": { "color": { "type": "color" } },
                "widget": { "type": "stack", "children": [{ "type": "stat", "value": "1", "color": { "expr": "$color" } }] } },
              "sized": { "params": { "size": { "type": "any" } },
                "widget": { "type": "stat", "value": "1", "size": { "expr": "if $size > 5 then \"lg\" else \"sm\" end" } } },
              "limit": { "params": { "lim": { "type": "any" } }, "widget": { "type": "text", "text": "{{ $lim }}" } },
              "twice": { "params": { "lim": { "type": "any" } }, "widget": { "type": "limit", "lim": { "expr": "$lim * 2" } } },
              "fourfold": { "params": { "lim": { "type": "any" } }, "widget": { "type": "twice", "lim": { "expr": "$lim * 2" } } } },
            """#
        func valueColor(_ snapshot: RenderSnapshot) throws -> String {
            func colors(_ node: RenderNode) -> [String] {
                if case .text(let text) = node.content, text.text == "1" { return [text.color] }
                return node.children.flatMap(colors)
            }
            return try XCTUnwrap(colors(snapshot.root).first)
        }
        let stat = try valueColor(render(#"{ "type": "stat", "value": "1", "color": "bad" }"#))
        let warn = try badges(render(#"{ "type": "badge", "text": "x", "color": "warn" }"#))
        XCTAssertEqual(try badges(render(#"{ "type": "stepped", "color": 80 }"#, templates)), warn)
        for color in [#""bad""#, #"{ "expr": "if . > 2 then \"bad\" else \"good\" end" }"#] {
            XCTAssertEqual(try badges(render(#"{ "type": "tag", "source": "s", "color": \#(color) }"#, templates, s: "5")),
                           try badges(render(#"{ "type": "badge", "text": "x", "color": "bad" }"#)), color)
            // A badge both reads its color and puts it in place: both are the result.
            for type in ["worse", "boxedWorse"] {
                XCTAssertEqual(try badges(render(#"{ "type": "\#(type)", "source": "s", "color": \#(color) }"#, templates, s: "5")), warn, "\(type) \(color)")
            }
            // A stat only puts its color in place; on the same root and in a stack.
            for type in ["figure", "boxed"] {
                XCTAssertEqual(try valueColor(render(#"{ "type": "\#(type)", "source": "s", "color": \#(color) }"#, templates, s: "5")),
                               stat, "\(type) \(color)")
            }
        }
        for size in ["7", #"{ "expr": ". + 2" }"#] {
            XCTAssertEqual(try render(#"{ "type": "sized", "source": "s", "size": \#(size) }"#, templates, s: "5").root,
                           try render(#"{ "type": "stat", "source": "s", "value": "1", "size": "lg" }"#, s: "5").root, size)
        }
        for lim in ["5", #"{ "expr": "." }"#] {
            XCTAssertEqual(try render(#"{ "type": "fourfold", "source": "s", "lim": \#(lim) }"#, templates, s: "5").root.allTexts, ["20"], lim)
        }
    }

    func testAComputedSizeReachesAStat() throws {
        let computed = try render(#"{ "type": "stat", "source": "s", "label": "x", "value": ".", "size": { "expr": "if . > 2 then \"lg\" else \"sm\" end" } }"#, s: "5")
        XCTAssertEqual(computed.root, try render(#"{ "type": "stat", "source": "s", "label": "x", "value": ".", "size": "lg" }"#, s: "5").root)
        // A color that stat only puts in place may still use $value.
        let color = try render(#"{ "type": "stat", "source": "s", "value": ".", "color": { "expr": "if $value > 2 then \"bad\" else \"good\" end" } }"#, s: "5")
        XCTAssertEqual(color.root, try render(#"{ "type": "stat", "source": "s", "value": ".", "color": "bad" }"#, s: "5").root)
    }

    /// The parameters that a preset's body reads as `$name`, computed and as they are.
    func testEveryPresetTakesComputedParameters() throws {
        // Those that end up in a source, pick the body, or are the `items` or
        // `on` of a widget, which take no `{"expr"}`.
        let settled: Set = ["systemHealth.hosts", "clock.face", "clock.worldClocks", "clock.worldStyle", "clock.date", "diskBreakdown.usage",
                            "ciStatus.repos", "commitActivity.author", "commitActivity.weeks"]
        var tried = Set<String>()
        for sample in SampleTests.library.samples {
            func compute(_ json: AnyJSON) -> AnyJSON {
                switch json {
                case .array(let items): return .array(items.map(compute))
                case .object(var members):
                    guard let template = members["type"]?.stringValue.flatMap(TemplateRegistry.standard.lookup), !template.isSource else {
                        return .object(members.mapValues(compute))
                    }
                    for name in template.params.keys where !settled.contains("\(template.name).\(name)") {
                        guard let value = members[name] ?? template.defaultValue(name, members), value != .null else { continue }
                        let computed = AnyJSON.object(["expr": .string(value.canonicalText())])
                        guard template.expression(for: name, computed) != nil else { continue }
                        members[name] = computed
                        tried.insert("\(template.name).\(name)")
                    }
                    return .object(members)
                default: return json
                }
            }
            let written = try XCTUnwrap(AnyJSON.decode(Data(contentsOf: URL(fileURLWithPath: sample.configPath))))
            let config = try makeTemporaryDirectory().appendingPathComponent("config.json")
            try Data(compute(written).canonicalText().utf8).write(to: config)
            let computed = try FixtureRender(ConfigLoader.load(path: config.path), data: URL(fileURLWithPath: sample.dataPath),
                                             at: XCTUnwrap(sample.atDate), zone: "UTC", locale: "en_US@hours=h23")
            let snapshot = computed.session.render(data: computed.data, now: computed.now)
            let expected = try FixtureRender(sample).render()
            XCTAssertEqual(snapshot.diagnostics, [], sample.name)
            XCTAssertEqual(RenderText.tree(snapshot), RenderText.tree(expected), sample.name)
        }
        XCTAssertGreaterThan(tried.count, 50, "\(tried.sorted())")
    }

    func testAComputedParameterThatNeedsAValueIsReported() {
        func codes(_ color: String) -> [String] {
            diagnose(#"{ "views": { "main": { "children": [{ "type": "badge", "text": "x", "color": \#(color) }] } } }"#)
                .map { "\($0.severity.rawValue) \($0.pointer)" }
        }
        let pointer = "warning /views/main/children/0/color"
        XCTAssertEqual(codes(#"{ "steps": [[0, "good"], [3, "bad"]] }"#), [pointer])
        XCTAssertEqual(codes(#"{ "expr": "if $value > 3 then \"bad\" else \"good\" end" }"#), [pointer])
        XCTAssertEqual(codes(#"{ "steps": [[0, "good"], [3, { "expr": "\"bad\"" }]], "of": "3" }"#), [pointer])
        XCTAssertEqual(codes(#"{ "steps": [[0, "good"], [3, "bad"]], "of": "3" }"#), [])
        XCTAssertEqual(diagnose(#"{ "views": { "main": { "children": [{ "type": "stat", "value": "1", "size": { "expr": "rond" } }] } } }"#)
            .map(\.code), ["expr-unknown-function"])
    }

    // MARK: Nesting

    func testASectionHoldsSectionsAndWhatIsMadeOfThem() throws {
        let nested = try render("""
            { "type": "section", "title": "outer", "children": [
              { "type": "section", "title": "inner", "children": [{ "type": "section", "title": "deep", "children": [{ "type": "text", "text": "x" }] }] },
              { "type": "systemHealth", "title": "hosts", "hosts": [{ "source": "local" }] },
              { "type": "agendaList", "source": "calendar" }] }
            """)
        XCTAssertEqual(Set(nested.root.allTexts).intersection(["OUTER", "INNER", "DEEP", "HOSTS", "x"]).count, 5, "\(nested.root.allTexts)")
    }

    func testATemplateThatUsesItselfIsStillACycle() {
        for templates in [
            #""a": { "widget": { "type": "section", "children": [{ "type": "a" }] } }"#,
            #""a": { "widget": { "type": "b" } }, "b": { "widget": { "type": "stack", "children": [{ "type": "a" }] } }"#,
            #""a": { "params": { "w": { "type": "widget", "default": { "type": "a" } } }, "widget": { "type": "stack", "children": [{ "param": "w" }] } }"#,
        ] {
            let loaded = load(#"{ "templates": { \#(templates) }, "views": { "main": { "children": [{ "type": "a" }] } } }"#)
            XCTAssertEqual(loaded.warnings.map(\.code), ["template-cycle"], templates)
            XCTAssertTrue(loaded.warnings.first?.message.contains("uses itself") == true, "\(loaded.warnings)")
        }
    }

    func testRemoteHostsWorkAtAnyDepth() {
        func hosts(_ name: String) -> String { #""hosts": [{ "name": "\#(name)", "url": "https://\#(name).example", "interval": "9s" }]"# }
        let config = """
            { "templates": { "mine": { "params": { "list": { "type": "array" } }, "widget": { "type": "systemHealth", "hosts": { "param": "list" } } } },
              "sources": { "host:own": { "type": "http", "url": "https://x.example" } },
              "widgets": { "named": { "type": "systemHealth", \(hosts("a")) },
                           "box": { "type": "stack", "children": [{ "type": "systemHealth", \(hosts("b")) }] } },
              "keys": { "o": { "popup": { "type": "systemHealth", \(hosts("c")) } } },
              "views": { "main": { "children": [
                "named", "box", { "type": "section", "children": [{ "type": "systemHealth", \(hosts("d")) }] },
                { "type": "mine", "list": [{ "name": "e", "url": "https://e.example" }] },
                { "type": "systemHealth", \(hosts("own")) }] } } }
            """
        let loaded = load(config)
        XCTAssertEqual(loaded.warnings.map(\.description), [])
        for name in ["a", "b", "c", "d", "e"] {
            let source = loaded.config.sources["host:\(name)"]
            XCTAssertEqual(source?.argv, ["foyer-api", "--host", "https://\(name).example", "/api/health"], name)
            XCTAssertEqual(source?.refresh, name == "e" ? "5s" : "9s", name)
        }
        XCTAssertEqual(loaded.config.sources["host:own"]?.type, "http", "the config's own source stays")
        // Whoever asks what the config runs is told of each.
        let listed = ConfigReach(user: json(config).objectValue ?? [:], platform: .linux, environment: [:]).programs
            .filter { $0.argv.first == "foyer-api" }
        XCTAssertEqual(listed.map(\.pointer), ["/keys/o/popup/hosts/0/url", "/views/main/children/2/children/0/hosts/0/url", "/views/main/children/3/type",
                                               "/widgets/box/children/0/hosts/0/url", "/widgets/named/hosts/0/url"])
    }

    // MARK: Sources

    func testAPresetWhoseDefaultSourceIsMissingIsReported() {
        func found(_ widget: String, _ more: String = "") -> [ConfigDiagnostic] {
            diagnose(#"{ \#(more) "views": { "main": { "children": [\#(widget)] } } }"#)
        }
        for (type, source) in [("sunMoon", "astro"), ("forecast", "forecast")] {
            let all = found(#"{ "type": "\#(type)" }"#)
            XCTAssertEqual(all.map(\.pointer), ["/views/main/children/0"], type)
            XCTAssertEqual(all.map(\.code), ["unknown-source"], type)
            XCTAssertTrue(all.first?.message.contains(#"no source named "\#(source)""#) == true, "\(all)")
        }
        let astro = #""sources": { "astro": { "type": "astro", "latitude": 1, "longitude": 2 } },"#
        XCTAssertEqual(found(#"{ "type": "sunMoon" }"#, astro), [])
        // Sources a preset does without.
        XCTAssertEqual(found(#""systemBar", { "type": "aiUsage" }"#, #""sources": { "claude": null, "codex": null },"#), [])
    }

    func testAnInlineSourceIsCheckedOnceWhereItIs() {
        let source = #"{ "type": "http", "url": "{{ rond }}", "transform": ". |", "refresh": "often" }"#
        for (config, path) in [
            (#"{ "widgets": { "w": { "type": "text", "text": "x", "source": \#(source) } } }"#, "/widgets/w/source"),
            (#"{ "widgets": { "w": { "type": "agendaList", "source": \#(source) } } }"#, "/widgets/w/source"),
            (#"{ "widgets": { "w": { "type": "stack", "children": [{ "type": "headlines", "source": \#(source) }] } } }"#, "/widgets/w/children/0/source"),
            (#"{ "templates": { "t": { "widget": { "type": "text", "text": "x", "source": \#(source) } } } }"#, "/templates/t/widget/source"),
        ] {
            XCTAssertEqual(diagnose(config).map(\.pointer).sorted(), ["\(path)/refresh", "\(path)/transform", "\(path)/url"], config)
        }
        XCTAssertEqual(diagnose(#"{ "widgets": { "w": { "type": "text", "text": "x", "source": { "type": "foyer", "url": "https://a.example", "urll": 1 } } } }"#)
            .map(\.pointer), ["/widgets/w/source/urll"])
        // A widget template's parameters are in scope.
        XCTAssertEqual(diagnose(#"""
            { "templates": { "t": { "params": { "dir": { "type": "string", "default": "/d" } },
              "widget": { "type": "text", "text": "x", "source": { "type": "file", "path": "{{ $dir }}/x" } } } } }
            """#), [])
    }

    func testNoTwoFindingsAreTheSame() throws {
        let broken = #"""
            { "widgets": {
                "a": { "type": "agendaList", "source": { "type": "http", "url": "{{ rond }}", "refresh": "often" } },
                "b": { "type": "weatherCard", "source": "nope", "fields": {} },
                "c": { "type": "stack", "children": [{ "type": "badge", "colour": "red", "color": "redd", "source": { "type": "foyer", "urll": 1 } }] },
                "d": { "type": "text", "text": "{{ rond }}", "action": { "popup": { "type": "stat", "source": "nope", "size": "xs" } } } },
              "views": { "main": { "order": ["a", "b", "c", "d", "e"] } } }
            """#
        for (name, json) in try CompatibilityTests.configs().map({ ($0.0, $0.1) }) + [("broken", Data(broken.utf8))] {
            for platform in ConfigPlatform.allCases {
                let all = diagnose(String(decoding: json, as: UTF8.self), platform: platform).map { $0.json.canonicalText() }
                XCTAssertEqual(all.count, Set(all).count, "\(name): \(all.joined(separator: "\n"))")
                if name == "broken" { XCTAssertGreaterThan(all.count, 8) }
            }
        }
    }
}
