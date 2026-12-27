import Foundation
@testable import VestalCore
import XCTest

/// `theme.density`: `comfortable` (the default) keeps the presets as
/// they are; `compact` swaps in DefaultPresets.compactJSON's bodies, with
/// the same parameters, and halves the views' default gap.
final class ThemeDensityTests: XCTestCase {
    static let at = Date(timeIntervalSince1970: 1_790_528_602)  // 2026-09-27T17:03:22Z

    /// examples/full.json with `theme.density` set (nil: as written).
    private func fullConfig(density: String?) throws -> LoadedConfig {
        var data = try Data(contentsOf: Fixture.example("full.json"))
        if let density {
            var top = try XCTUnwrap(json(String(decoding: data, as: UTF8.self)).objectValue)
            var theme = try XCTUnwrap(top["theme"]?.objectValue)
            theme["density"] = .string(density)
            top["theme"] = .object(theme)
            data = Data(AnyJSON.object(top).canonicalText().utf8)
        }
        return ConfigLoader.load(data: data, platform: .macos, otherPlatforms: false)
    }

    private func render(_ loaded: LoadedConfig) throws -> RenderSnapshot {
        try FixtureRender(loaded, data: Fixture.url("full")).render()
    }

    func testCompactBodiesKeepTheParameters() {
        let compact = DefaultPresets.compactTree.objectValue ?? [:]
        XCTAssertFalse(compact.isEmpty, "compactJSON parses")
        let standard = TemplateRegistry(userTemplates: nil)
        let dense = TemplateRegistry(userTemplates: nil, density: "compact")
        XCTAssertEqual(standard.names, dense.names)
        for name in standard.names {
            let a = standard.lookup(name)!, b = dense.lookup(name)!
            XCTAssertEqual(a.params, b.params, name)
            XCTAssertEqual(a.description, b.description, name)
            XCTAssertEqual(a.source, b.source, name)
            if compact[name] != nil {
                XCTAssertNotEqual(a.widget, b.widget, "\(name): compact body in use")
            } else {
                XCTAssertEqual(a.widget, b.widget, "\(name): standard body kept")
            }
        }
        for name in compact.keys { XCTAssertNotNil(standard.builtins[name], "\(name) is a built-in template") }
    }

    /// Both bodies of a preset, and of each clock face, use the same parameters.
    func testBothDensitiesReadTheSameParameters() throws {
        // What the compact look leaves out on purpose.
        let left: [String: Set<String>] = [
            "keyValueList": ["title"], "systemHealth": ["title"], "weatherCard": ["title"], "rounded": ["worldStyle"],
        ]
        func references(_ json: AnyJSON) -> Set<String> {
            switch json {
            case .array(let items): return items.reduce(into: []) { $0.formUnion(references($1)) }
            case .object(let members):
                if members.count == 1, let name = members["param"]?.stringValue { return [String(name.prefix { $0 != "." })] }
                return members.values.reduce(into: []) { $0.formUnion(references($1)) }
            default: return []
            }
        }
        let builtins = TemplateRegistry.standard.builtins
        func parameters(_ body: AnyJSON, _ template: String) -> Set<String> {
            references(body).union(builtins[template]!.params.keys.filter { TemplateDefinition.reads($0, in: body, popups: true) })
        }
        for (name, body) in DefaultPresets.compactTree.objectValue ?? [:] {
            let standard = try XCTUnwrap(builtins[name]?.widget)
            XCTAssertEqual(parameters(body, name), parameters(standard, name).subtracting(left[name] ?? []), name)
        }
        for (face, body) in ClockFaces.compactBodies {
            let standard = try XCTUnwrap(ClockFaces.bodies[face])
            XCTAssertEqual(parameters(body, "clock"), parameters(standard, "clock").subtracting(left[face] ?? []), face)
        }
    }

    /// `seconds`, `date`, `hour12` and `size` change every face that
    /// presets.md says reads them, at both densities.
    func testClockParametersAtBothDensities() throws {
        let ignored: [String: Set<String>] = ["stacked": ["seconds"], "analog": ["hour12"], "ring": ["seconds", "date"]]
        for density in ["comfortable", "compact"] {
            for face in ClockFaces.names {
                func clock(_ parameter: String, _ value: String) throws -> RenderNode {
                    try snapshot(#""w": { "type": "clock", "face": "\#(face)", "\#(parameter)": \#(value) }"#, density: density).root
                }
                for (parameter, one, other) in [("seconds", "false", "true"), ("date", #""none""#, #""full""#),
                                                ("hour12", "false", "true"), ("size", "50", "90")] {
                    let same = try clock(parameter, one) == clock(parameter, other)
                    XCTAssertEqual(same, ignored[face]?.contains(parameter) == true, "\(density) \(face) \(parameter)")
                }
            }
        }
        let widget = #""w": { "type": "clock", "seconds": false, "date": "none", "size": 90 }"#
        XCTAssertEqual(texts(try snapshot(widget)), ["14:03"])
        XCTAssertEqual(texts(try snapshot(widget, density: "comfortable")), ["14:03"])
    }

    func testCompactSystemBarKeepsTrailingWidgets() throws {
        let bar = #""w": { "type": "systemBar", "show": ["cpu", "memory", "temperature"], "trailing": [{ "type": "text", "text": "mic" }] }"#
        let system = try JQValue.parse(#"{"cpu": {"percent": 6.6}, "memory": {"percent": 40.2}, "temperature": {"cpu": 81}}"#)
        for density in ["comfortable", "compact"] {
            XCTAssertEqual(texts(try snapshot(bar, ["system": system], density: density)), ["7%", "40%", "81°", "mic"], density)
            XCTAssertEqual(texts(try snapshot(bar, density: density)), ["–", "–", "mic"], density)
        }
    }

    /// A section is hidden with its children, and keeps its ids and its title otherwise.
    func testSectionHidesWithItsChildren() throws {
        let hidden = #"{ "type": "text", "source": "claude", "text": "{{ .a }}" }"#
        for density in ["comfortable", "compact"] {
            func section(_ rest: String, _ sources: [String: JQValue] = [:]) throws -> RenderNode {
                try snapshot(#""w": { "type": "section", "title": "Plan" \#(rest) }"#, sources, density: density).root
            }
            XCTAssertEqual(try section(#", "children": [\#(hidden), \#(hidden)]"#).children.count, 0, density)
            XCTAssertEqual(try section(#", "children": [{ "type": "section", "title": "In", "children": [\#(hidden)] }]"#).children.count, 0, density)
            XCTAssertEqual(try section("").node(withId: "main/w/0") != nil, true, density)
            let one = try section(#", "children": [\#(hidden), { "type": "text", "text": "b" }]"#)
            XCTAssertEqual(one.node(withId: "main/w")?.children.map(\.id), ["main/w/0", "main/w/2"], density)
            let loaded = try section(#", "children": [\#(hidden)]"#, ["claude": ["a": "b"]])
            XCTAssertEqual(loaded.node(withId: "main/w")?.children.map(\.id), ["main/w/0", "main/w/1"], density)
        }
        // The heading itself may be hidden, or have an id.
        let stack = #""w": { "type": "stack", "hideEmpty": true, "children": [{ "type": "text", "id": "h", "text": "h", "when": "\#("$sources.system != null")" }, \#(hidden)] }"#
        XCTAssertEqual(try snapshot(stack).root.children.count, 0)
        XCTAssertEqual(try snapshot(stack, ["system": ["a": 1]]).root.children.count, 0)
        XCTAssertEqual(texts(try snapshot(stack, ["claude": ["a": "b"]])), ["b"])
    }

    func testMediaRowWithNothingPlaying() throws {
        for density in ["comfortable", "compact"] {
            XCTAssertEqual(texts(try snapshot(#""w": { "type": "media", "hideWhenOff": false }"#, density: density)).first, "Nothing playing", density)
            XCTAssertEqual(texts(try snapshot(#""w": { "type": "media", "player": "mpv", "hideWhenOff": false }"#, density: density)).first, "mpv", density)
        }
    }

    /// The items may name sources of their own.
    func testKeyValueListWithoutASourceOfItsOwn() throws {
        let list = #""w": { "type": "keyValueList", "title": "", "items": [{ "label": "A", "source": "claude", "pick": "a" }] }"#
        for density in ["comfortable", "compact"] {
            XCTAssertEqual(texts(try snapshot(list, ["claude": ["a": 3]], density: density)).suffix(2), ["A", "3"], density)
        }
    }

    func testComfortableIsTheDefault() throws {
        let plain = try fullConfig(density: nil)
        let comfortable = try fullConfig(density: "comfortable")
        let unknown = try fullConfig(density: "cozy")
        XCTAssertEqual(plain.expanded.tree.objectValue?["widgets"], comfortable.expanded.tree.objectValue?["widgets"])
        XCTAssertEqual(plain.expanded.tree.objectValue?["widgets"], unknown.expanded.tree.objectValue?["widgets"])
        XCTAssertEqual(ThemeConfig.density(nil), "comfortable")
        XCTAssertEqual(ThemeConfig.density(.object(["density": .string("cozy")])), "comfortable")
        XCTAssertEqual(ThemeConfig.density(.object(["density": .string("compact")])), "compact")
    }

    func testCompactRendersFullJSON() throws {
        let loaded = try fullConfig(density: "compact")
        XCTAssertFalse(loaded.hasErrors, "\(loaded.warnings)")
        let snapshot = try render(loaded)
        XCTAssertEqual(snapshot.diagnostics, [])
        XCTAssertEqual(snapshot.root.duplicateIds, [])
        XCTAssertEqual(snapshot.root.children.map(\.id),
                       ["main/clock", "main/systemBar", "main/spotify", "main/agenda", "main/systems", "main/exchange", "main/weather"])
        var sizes: [String: Double] = [:]
        var icons: Set<String> = []
        var dividers = 0
        snapshot.root.walk { node in
            switch node.content {
            case .text(let text): sizes[text.text] = text.size
            case .icon(let icon): icons.insert(icon.name)
            case .divider: dividers += 1
            default: break
            }
        }
        XCTAssertEqual(sizes["14:03:22"], 38, "the clock, two thirds of 56")
        XCTAssertEqual(sizes["TODAY"], 9, "the agenda keeps a small title")
        XCTAssertNil(sizes["SYSTEMS"], "no host title")
        XCTAssertNil(sizes["CURRENCIES"])
        XCTAssertNil(sizes["WEATHER"])
        XCTAssertEqual(dividers, 0, "no rules")
        for name in icons { XCTAssertTrue(IconMap.presetIcons.contains(name), "\(name) is a preset icon") }

        // The date and the world clocks share a row.
        let clock = try XCTUnwrap(snapshot.root.node(withId: "main/clock"))
        guard case .stack(let stack) = clock.content else { return XCTFail("clock is a stack") }
        XCTAssertEqual(stack.children.count, 2)
    }

    /// The snapshot of a compact (or `density`) config with the given source data.
    private func snapshot(_ widgets: String, _ sources: [String: JQValue] = [:], density: String = "compact") throws -> RenderSnapshot {
        let model = RenderConfigModel(expanded: ConfigExpansion.expand(json("""
            { "theme": { "density": "\(density)" }, "widgets": { \(widgets) },
              "sources": { "claude": { "type": "claude" }, "codex": { "type": "codex" }, "system": { "type": "system" } },
              "views": { "main": { "children": ["w"] } } }
            """)))
        let session = RenderSession(model: model)
        session.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Argentina/Buenos_Aires"))
        let snapshot = session.render(data: RenderData(sources: sources, metas: [:], names: model.sourceNames), now: Self.at)
        XCTAssertEqual(snapshot.diagnostics, [])
        return snapshot
    }

    private func texts(_ snapshot: RenderSnapshot) -> [String] {
        var texts: [String] = []
        snapshot.root.walk { node in
            if case .text(let text) = node.content { texts.append(text.text) }
        }
        return texts
    }

    /// Compact aiUsage (the claude source's shape, `extra` included): a
    /// service without data is left out, and each window says when it
    /// resets beside its bar ("new" once it has reset, nothing when the
    /// reset time couldn't be read).
    func testCompactAIUsage() throws {
        XCTAssertEqual(texts(try snapshot(#""w": { "type": "aiUsage" }"#)), [])
        let at = Int(Self.at.timeIntervalSince1970)
        let claude = try JQValue.parse("""
            {"session": {"percent": 18, "resetsAt": \(at + 3 * 3600 + 60), "resetsText": "7:10pm"},
             "weekly": {"percent": 0, "resetsAt": null, "resetsText": null},
             "extra": [{"label": "Fable", "percent": 3, "resetsAt": null, "resetsText": "Oct 3"}],
             "updatedAt": \(at), "source": "cli", "plan": null}
            """)
        XCTAssertEqual(texts(try snapshot(#""w": { "type": "aiUsage" }"#, ["claude": claude])),
                       ["Claude", "5h", "18%", "in 3h", "wk", "0%", "new"])
        let unread = try JQValue.parse(#"{"session": {"percent": 40, "resetsAt": null, "resetsText": "someday"}, "weekly": null}"#)
        XCTAssertEqual(texts(try snapshot(#""w": { "type": "aiUsage", "show": ["claude"] }"#, ["claude": unread])),
                       ["Claude", "5h", "40%", "wk", "–"])
    }

    /// A plan without a 5-hour window (higher Claude Max tiers: `session`
    /// is null) shows only the weekly one, at both densities: no empty 5h
    /// bar in aiUsage, no "– /" in the claudeUsage item.
    func testAIUsageWithoutFiveHourWindow() throws {
        let at = Int(Self.at.timeIntervalSince1970)
        let claude = try JQValue.parse("""
            {"session": null, "weekly": {"percent": 34, "resetsAt": \(at + 5 * 86400 + 60), "resetsText": null},
             "extra": [], "updatedAt": \(at), "source": "api", "plan": null}
            """)
        for density in ["comfortable", "compact"] {
            let usage = texts(try snapshot(#""w": { "type": "aiUsage", "show": ["claude"] }"#, ["claude": claude], density: density))
            XCTAssertFalse(usage.contains("5h"), "\(density): \(usage)")
            XCTAssertTrue(usage.contains("wk") && usage.contains("34%"), "\(density): \(usage)")
            XCTAssertEqual(texts(try snapshot(#""w": { "type": "claudeUsage" }"#, ["claude": claude], density: density)), ["34%"], density)
        }
    }

    /// Up to three world clocks share the date's line; more get their own.
    func testCompactWorldClocks() throws {
        func clock(_ count: Int) throws -> [RenderNode] {
            let clocks = (0..<count).map { #"{"label": "C\#($0)", "tz": "America/New_York"}"# }.joined(separator: ", ")
            let root = try snapshot(#""w": { "type": "clock", "worldClocks": [\#(clocks)] }"#).root
            guard case .stack(let stack)? = root.node(withId: "main/w")?.content else { return [] }
            return stack.children
        }
        func count(_ node: RenderNode) -> Int {
            if case .stack(let stack) = node.content { return stack.children.count }
            return 0
        }
        let three = try clock(3)
        XCTAssertEqual(three.count, 2, "the time, then the date with the clocks")
        XCTAssertEqual(three.last.map(count), 2)
        let four = try clock(4)
        XCTAssertEqual(four.count, 3, "the time, the date, the clocks")
        XCTAssertEqual(count(four[1]), 1, "the date alone")
    }

    func testCompactHalvesTheViewGap() throws {
        func gap(_ density: String, _ viewGap: String = "") throws -> Double? {
            let model = RenderConfigModel(expanded: ConfigExpansion.expand(json("""
                { "theme": { "density": "\(density)" }, "views": { "main": { "children": [] \(viewGap) } } }
                """)))
            return model.views["main"]?.gap
        }
        XCTAssertEqual(try gap("comfortable"), 24)
        XCTAssertEqual(try gap("compact"), 12)
        XCTAssertEqual(try gap("compact", #", "gap": 30"#), 30, "a gap given wins")
    }

    func testUserOverrideWinsInCompact() throws {
        let expanded = ConfigExpansion.expand(json("""
            { "theme": { "density": "compact" },
              "templates": { "clock": { "override": true, "widget": { "type": "text", "text": "mine" } } },
              "widgets": { "clock": { "type": "clock" } } }
            """))
        XCTAssertEqual(expanded.top["widgets"]?.objectValue?["clock"]?.objectValue?["text"], .string("mine"))
        // The presets not overridden keep their compact bodies.
        XCTAssertEqual(expanded.registry.lookup("media")?.widget, DefaultPresets.compactTree.objectValue?["media"])
        XCTAssertEqual(expanded.registry.lookup("clock")?.widget?.objectValue?["text"], .string("mine"))
    }

    /// Every clock face has a compact body, and each renders on its own.
    func testCompactClockDrawsEveryFace() throws {
        XCTAssertEqual(Set(ClockFaces.compactBodies.keys), Set(ClockFaces.names))
        var seen: [String: String] = [:]
        for face in ClockFaces.names {
            let text = """
            {"version": 1, "theme": {"density": "compact"},
             "widgets": {"clock": {"type": "clock", "face": "\(face)", "worldClocks": [{"label": "NYC", "tz": "America/New_York"}]}},
             "views": {"main": {"children": ["clock"]}}}
            """
            let loaded = ConfigLoader.load(data: Data(text.utf8), platform: .macos, otherPlatforms: false)
            XCTAssertFalse(loaded.hasErrors, "\(face): \(loaded.warnings)")
            let snapshot = try render(loaded)
            XCTAssertEqual(snapshot.diagnostics, [], face)
            XCTAssertEqual(snapshot.root.duplicateIds, [], face)
            let body = "\(loaded.expanded.tree.objectValue?["widgets"] as Any)"
            XCTAssertNil(seen[body], "\(face) differs from \(seen[body] ?? "")")
            seen[body] = face
        }
    }

    func testCheckConfig() throws {
        func warnings(_ density: String) -> [ConfigWarning] {
            let data = Data(#"{"theme": {"density": "\#(density)"}}"#.utf8)
            return ConfigLoader.load(data: data, platform: .linux, otherPlatforms: false).warnings
                .filter { $0.path.hasPrefix("theme") }
        }
        XCTAssertEqual(warnings("compact"), [])
        XCTAssertEqual(warnings("comfortable"), [])
        let unknown = warnings("compakt")
        XCTAssertEqual(unknown.map(\.path), ["theme.density"])
        XCTAssertEqual(unknown.first?.suggestions.first, "compact")
    }
}
