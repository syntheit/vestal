import Foundation
@testable import VestalCore
import XCTest

/// check-config and the renderer agree on which literal values a field takes.
final class LiteralValuesTests: XCTestCase {
    private func load(_ widget: AnyJSON) -> LoadedConfig {
        ConfigLoader.load(data: Data(AnyJSON.object(["sources": .object(["s": .object(["type": .string("file"), "path": .string("/s")])]),
                                                     "widgets": .object(["w": widget])]).canonicalText().utf8), platform: .linux)
    }

    private func load(_ widget: String) -> LoadedConfig { load(AnyJSON.decode(Data(widget.utf8))!) }

    /// The widget drawn over `data`: its texts, and the problems.
    private func render(_ loaded: LoadedConfig, _ data: JQValue = .number(1_790_528_000)) -> (texts: [String], diagnostics: [RenderDiagnostic]) {
        let model = RenderConfigModel(loaded: loaded)
        let pass = RenderPass(model: model, data: RenderData(sources: ["s": data]), now: FixtureRender.at, view: "main",
                              timeZone: TimeZone(identifier: "UTC")!, locale: Locale(identifier: "en_US"))
        let child = pass.renderRootChild(.string("w"), index: 0)
        func texts(_ node: RenderNode) -> [String] {
            if case .text(let text) = node.content { return [text.text] }
            return node.children.flatMap(texts)
        }
        return (child.node.map(texts) ?? [], child.diagnostics)
    }

    // MARK: Format names

    /// Each name of the table, with the argument it needs.
    private let formats = VestalFunctions.formatNames.map {
        $0.replacingOccurrences(of: ":N", with: ":1").replacingOccurrences(of: "<pattern>", with: "HH:mm")
            .replacingOccurrences(of: "<skeleton>", with: "MMMd")
    }

    private func formatted(_ format: String) -> [String: String] {
        let format = AnyJSON.string(format).canonicalText()
        return [
            "text": #"{"type": "text", "source": "s", "value": ".", "format": \#(format)}"#,
            "stat": #"{"type": "stat", "source": "s", "value": ".", "format": \#(format)}"#,
            "table": #"{"type": "table", "source": "s", "items": "[.]", "header": false, "columns": [{"value": ".", "format": \#(format)}]}"#,
            "keyValueList": #"{"type": "keyValueList", "source": "s", "items": [{"label": "L", "pick": ".", "format": \#(format)}]}"#,
        ]
    }

    func testEveryFormatNameWorksEverywhere() throws {
        for format in formats {
            var shown: [String: String] = [:]
            for (widget, json) in formatted(format) {
                let loaded = load(json)
                XCTAssertEqual(loaded.warnings, [], json)
                let (texts, diagnostics) = render(loaded)
                XCTAssertEqual(diagnostics, [], json)
                shown[widget] = texts.last
            }
            XCTAssertEqual(shown.count, 4, "\(format): \(shown)")
            XCTAssertEqual(Set(shown.values).count, 1, "\(format): \(shown)")
        }
        XCTAssertEqual(render(load(formatted("%.2f")["text"]!)).texts, ["1790528000.00"])
        XCTAssertEqual(render(load(formatted("time:HH:mm")["table"]!)).texts, ["16:53"])
    }

    func testFormatNamesAreDocumented() throws {
        let prose = try XCTUnwrap(EmbeddedDocs.topics["functions"])
        for name in VestalFunctions.formatNames { XCTAssertTrue(prose.contains("`\(name)`"), name) }
    }

    // MARK: Every literal key

    /// Values a type takes, and one it doesn't; nil where another check looks.
    private func values(_ type: SchemaType) -> (good: [AnyJSON], bad: AnyJSON)? {
        switch type {
        case .integer(let low, _): return ([.int(max(low ?? 1, 1)), .string("2")], .string("two"))
        case .numeric: return ([.int(2), .double(0.5), .string("2"), .string("lg")], .string("wide"))
        case .boolean: return ([.bool(true), .bool(false)], .string("yes"))
        case .duration: return ([.string("5m")], .string("5 minutes"))
        case .oneOf(let names): return (names.map(AnyJSON.string), .string(names[0] + "x"))
        case .values(let values): return (values, .string("yes"))
        case .string: return ([.string("a")], .int(5))
        case .color:
            return ([.string("accent"), .string("#fff"), .string("accent@0.5"), .object(["expr": .string("\"good\"")]),
                     .object(["of": .string("1"), "steps": .array([.array([.int(0), .string("good")])])])], .string("nope"))
        case .icon: return ([.string("cpu")], .string("cpuu"))
        case .weight: return (TextStyle.weights.map(AnyJSON.string) + [.int(600), .string("600")], .string("heavyish"))
        case .format: return (formats.map(AnyJSON.string), .string("fixd:1"))
        case .size(let names): return (names.map(AnyJSON.string) + [.int(12), .string("12"), .string("sm")], .string("huge"))
        case .padding: return ([.int(4), .string("4"), .array([.int(1), .string("2"), .int(3), .int(4)])], .array([.int(4), .int(8)]))
        case .list(let element): return (values(element)?.good.first.map { [.array([$0, $0])] } ?? [], .string("a"))
        case .oneOrList(let one, let element):
            let (good, bad) = values(one)!
            return (good + values(element)!.good.map { .array([$0]) }, bad)
        case .shape(let name):
            let keys = SchemaRegistry.shape(name).keys
            let one = keys.filter { $0.kind == .literal }.compactMap { key in values(key.type)?.good.first.map { (key.name, $0) } }
            return ([.object(Dictionary(uniqueKeysWithValues: one.filter { $0.0 != "source" }))], .string("a"))
        default: return nil
        }
    }

    /// Tries `key` in `widget`, which puts a value of it into a widget; and
    /// where it is an object or a list of them, each key in that.
    private func tryKey(_ key: SchemaKey, _ path: String, _ checked: inout Int, _ widget: (AnyJSON) -> AnyJSON) {
        guard key.kind == .literal, var (good, bad) = values(key.type) else { return }
        // These name something in the config.
        if key.name == "source" { good = [.string("s")] } else if key.type != .list(.widget) { good += key.examples }
        if key.computed { good.append(.object(["expr": .string(good[0].canonicalText())])) }
        checked += 1
        func found(_ value: AnyJSON) -> [ConfigWarning] {
            load(widget(value)).warnings.filter { $0.path.hasPrefix(path) && $0.severity != .info }
        }
        for value in good {
            XCTAssertEqual(found(value), [], "\(path): \(value.canonicalText())")
            let wrong = render(load(widget(value))).diagnostics.filter { ["invalid-value", "unknown-color", "unknown-icon"].contains($0.code) }
            XCTAssertEqual(wrong, [], "\(path): \(value.canonicalText())")
        }
        XCTAssertNotEqual(found(bad), [], "\(path): \(bad.canonicalText())")
        if key.computed { XCTAssertNotEqual(found(.object(["expr": .string("1 |")])), [], path) }
        switch key.type {
        case .shape(let name):
            for inner in SchemaRegistry.shape(name).keys { tryKey(inner, "\(path).\(inner.name)", &checked) { widget(.object([inner.name: $0])) } }
        case .list(.shape(let name)), .oneOrList(_, of: .shape(let name)):
            for inner in SchemaRegistry.shape(name).keys {
                tryKey(inner, "\(path)[0].\(inner.name)", &checked) { widget(.array([.object([inner.name: $0, "value": .string("1")])])) }
            }
        default: break
        }
    }

    func testEveryLiteralKeyIsCheckedAsItIsDrawn() {
        var checked = 0
        func base(_ type: SchemaEntityType) -> [String: AnyJSON] {
            var widget: [String: AnyJSON] = ["type": .string(type.name), "source": .string("s")]
            for key in type.keys where key.required { widget[key.name] = key.examples[0] }
            for key in ["items", "values", "segments"] where type.keyNames.contains(key) && type.name != "sparkline" && type.name != "keyValue" {
                widget[key] = .array([.int(1), .object(["value": .int(2), "label": .string("a"), "start": .int(1_790_528_000)])])
            }
            return widget
        }
        for type in SchemaRegistry.v04WidgetTypes {
            var checkedHere = 0
            for key in type.keys + (type.name == "text" ? SchemaRegistry.commonWidgetKeys : []) {
                tryKey(key, "widgets.w.\(key.name)", &checkedHere) { .object(base(type).merging([key.name: $0]) { $1 }) }
            }
            XCTAssertTrue(checkedHere > 0 || type.name == "switch", type.name)
            checked += checkedHere
        }
        XCTAssertGreaterThan(checked, 150)
    }

    // MARK: Cases of their own

    private func found(_ widget: String) -> [String] {
        load(widget).warnings.map { "\($0.path.replacingOccurrences(of: "widgets.w", with: "")) \($0.code) \($0.severity == .error ? "error" : "warning")" }
    }

    func testSuggestions() {
        func suggestions(_ widget: String) -> [String] { load(widget).warnings.flatMap(\.suggestions) }
        XCTAssertEqual(suggestions(#"{"type": "stack", "align": "centre"}"#), ["center"])
        XCTAssertEqual(suggestions(#"{"type": "text", "format": "percnt"}"#).first, "percent")
        XCTAssertEqual(suggestions(#"{"type": "text", "width": "fil"}"#).first, "fill")
        XCTAssertEqual(suggestions(#"{"type": "text", "weight": "semibld"}"#), ["semibold"])
        XCTAssertEqual(suggestions(#"{"type": "clock", "face": "flp"}"#), ["flip"])
        XCTAssertEqual(suggestions(#"{"type": "stat", "value": ".", "format": "fixd:1"}"#).first, "fixed:N")
    }

    func testPresetValues() {
        XCTAssertEqual(found(#"{"type": "clock", "face": "flp", "ticks": "hrs", "date": 3, "hour12": "yes", "seconds": "fast"}"#).sorted(),
                       [".date type-mismatch warning", ".face invalid-value warning", ".hour12 type-mismatch warning",
                        ".seconds type-mismatch warning", ".ticks invalid-value warning"])
        XCTAssertEqual(found(#"{"type": "clock", "face": "ring", "span": "work", "hour12": "auto", "seconds": true, "date": {"expr": "\"none\""}}"#), [])
        // Written inside another widget too.
        XCTAssertEqual(found(#"{"type": "stack", "children": [{"type": "clock", "face": "flp"}]}"#), [".children[0].face invalid-value warning"])
        XCTAssertEqual(found(#"{"type": "stat", "value": ".", "deltaFormat": "percnt"}"#), [".deltaFormat invalid-value warning"])
    }

    func testMissingAndMisplacedValues() {
        XCTAssertEqual(found(#"{"type": "list", "source": "s", "items": {"a": 1}}"#), [".items type-mismatch warning", " missing-required warning"])
        XCTAssertEqual(found(#"{"type": "text", "when": 3}"#), [".when type-mismatch warning"])
        XCTAssertEqual(found(#"{"type": "stack", "children": "clock"}"#), [".children type-mismatch warning"])
        XCTAssertEqual(found(#"{"type": "sparkline", "value": ".", "history": {"sise": 3}}"#), [".history.sise unknown-key warning"])
        XCTAssertEqual(found(#"{"type": "text", "loading": true}"#), [".loading invalid-value warning"])
        XCTAssertEqual(found(#"{"type": "bars", "values": [1], "gap": "4", "labelWidth": "lg"}"#), [])
        XCTAssertEqual(found(#"{"type": "text", "lines": null, "align": null, "color": null}"#), [])
    }

    /// `{"param"}` in a template's body is a value given later.
    func testTemplateBodies() {
        func found(_ body: String) -> [String] {
            let text = #"{"templates": {"t": {"params": {"a": {"type": "any"}}, "widget": \#(body)}}}"#
            return ConfigLoader.load(data: Data(text.utf8), platform: .linux).warnings.map(\.path)
        }
        XCTAssertEqual(found(#"""
        {"type": "grid", "gap": {"param": "a"}, "columns": [{"width": {"param": "a"}}], "padding": [{"param": "a"}, 1, 1, 1], "children": [
          {"type": "text", "align": {"param": "a"}, "style": {"size": {"param": "a"}, "color": {"param": "a"}}, "border": {"width": {"param": "a"}}},
          {"type": "heatmap", "values": {"param": "a"}, "scale": {"param": "a"}, "steps": {"param": "a"}, "rows": {"param": "a"}},
          {"type": "image", "src": {"param": "a"}}, {"type": "icon", "name": {"param": "a"}, "when": {"param": "a"}}]}
        """#), [])
        XCTAssertEqual(found(#"{"type": "text", "align": "centre"}"#), ["templates.t.widget.align"])
    }

    func testViewsAndTheTheme() {
        func found(_ text: String) -> [String] { ConfigLoader.load(data: Data(text.utf8), platform: .linux).warnings.map(\.path) }
        XCTAssertEqual(found(#"{"views": {"main": {"padding": [4, 8], "gap": "big", "align": "middle", "maxWidth": "wide"}}, "theme": {"scale": "big"}}"#),
                       ["theme.scale", "views.main.gap", "views.main.align", "views.main.padding", "views.main.maxWidth"])
        XCTAssertEqual(found(#"{"views": {"main": {"padding": [4, 8, 4, 8], "gap": "8", "maxWidth": "900"}}}"#), [])
        XCTAssertEqual(found(##"{"theme": {"background": {"type": "mesh", "colors": ["#1e2a62", "prple"]}}}"##), ["theme.background.colors[1]"])
    }
}
