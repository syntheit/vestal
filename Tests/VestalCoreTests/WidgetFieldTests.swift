import Foundation
@testable import VestalCore
import XCTest

/// Fields that check-config accepts, each with what it does to the render.
final class WidgetFieldTests: XCTestCase {
    private static let now = Date(timeIntervalSince1970: 1_790_528_602)

    private func session(_ config: String, line: UInt = #line) -> RenderSession {
        let loaded = ConfigLoader.load(data: Data(config.utf8), platform: .linux)
        XCTAssertEqual(loaded.warnings.map(\.description), [], line: line)
        let session = RenderSession(model: RenderConfigModel(loaded: loaded))
        session.timeZone = TimeZone(identifier: "UTC")!
        return session
    }

    /// The view `main` with the widget `w`, over the source `s`.
    private func config(_ widget: String, _ more: String = "") -> String {
        """
        { \(more) "sources": { "s": { "type": "file", "path": "/s" } }, "widgets": { "w": \(widget) },
          "views": { "main": { "children": ["w"] } } }
        """
    }

    private func data(_ s: String?, meta: String = "{}") throws -> RenderData {
        RenderData(sources: try s.map { ["s": try JQValue.parse($0)] } ?? [:], metas: ["s": try JQValue.parse(meta)], names: ["s", "system"])
    }

    /// `main/w` and what is under it, without a finding.
    private func render(_ widget: String, _ more: String = "", s: String? = "{}", line: UInt = #line) throws -> RenderSnapshot {
        let snapshot = session(config(widget, more), line: line).render(data: try data(s), now: Self.now)
        XCTAssertEqual(snapshot.diagnostics, [], line: line)
        return snapshot
    }

    private func node(_ snapshot: RenderSnapshot, _ id: String, line: UInt = #line) throws -> RenderNode {
        try XCTUnwrap(snapshot.root.node(withId: id) ?? snapshot.popup?.node.node(withId: id), id, line: line)
    }

    private func text(_ node: RenderNode, line: UInt = #line) throws -> RenderNode.Text {
        var text: RenderNode.Text?
        if case .text(let content) = node.content { text = content }
        return try XCTUnwrap(text, "\(node.id) is no text", line: line)
    }

    func testGaugeCenterTakesPresetsAndWidgetKeys() throws {
        let badge = try render(#"{ "type": "gauge", "value": "5", "center": { "type": "badge", "text": "HI" } }"#)
        XCTAssertTrue(badge.root.allTexts.contains("HI"))
        XCTAssertFalse(badge.root.allTexts.contains("5"))
        let nested = try render(#"{ "type": "gauge", "value": "5", "center": { "type": "stack", "children": [{ "type": "badge", "text": "IN" }] } }"#)
        XCTAssertTrue(nested.root.allTexts.contains("IN"))
        let named = ConfigLoader.load(data: Data("""
            { "widgets": { "w": { "type": "gauge", "value": "5", "center": "q" }, "q": { "type": "text", "text": "named" } },
              "views": { "main": { "children": ["w"] } } }
            """.utf8))
        let snapshot = RenderSession(model: RenderConfigModel(loaded: named)).render(data: try data("{}"), now: Self.now)
        XCTAssertEqual(snapshot.diagnostics, [])
        XCTAssertEqual(snapshot.root.allTexts, ["named"])
    }

    func testRowIdSeesTheOuterRow() throws {
        let s = try render("""
            { "type": "list", "items": "[{\\"id\\": \\"a\\"}, {\\"id\\": \\"b\\"}]", "rowId": ".id",
              "row": { "type": "list", "items": "[1]", "rowId": "$parent.id + (. | tostring)", "row": { "type": "text", "text": "x" } } }
            """)
        XCTAssertEqual(try node(s, "main/w/@a").children.map(\.id), ["main/w/@a/@a1"])
        XCTAssertEqual(try node(s, "main/w/@b").children.map(\.id), ["main/w/@b/@b1"])
    }

    /// `age` and `stale` come from the clock; the rest of `$meta` changes with
    /// a fetch, and needs no tick.
    func testAgeAndStaleMoveWithTheClock() throws {
        for (expression, ticks) in [
            ("$meta.age", true), ("$meta.stale", true), ("$meta | .age", true), (#"meta("s").age"#, true), ("old", true),
            ("$meta.fetchedAt", false), ("$meta.ok", false), ("$meta.error", false), (".v", false),
        ] {
            let session = self.session(config(#"{ "type": "text", "source": "s", "text": "{{ \#(expression) }}" }"#
                .replacingOccurrences(of: #"meta("s")"#, with: #"meta(\"s\")"#), #""functions": { "old": "$meta.age" },"#))
            let before = session.render(data: try data("{}", meta: #"{ "age": 1, "stale": false }"#), now: Self.now)
            XCTAssertEqual(session.usesNow, ticks, expression)
            let after = session.render(data: try data("{}", meta: #"{ "age": 2, "stale": true }"#), now: Self.now.addingTimeInterval(1),
                                       changed: [], tick: true)
            XCTAssertEqual(before.root != after.root, ticks, expression)
        }
        let hidden = session(config(#"{ "type": "text", "source": "s", "when": "$meta.stale", "text": "old" }"#))
        XCTAssertEqual(hidden.render(data: try data("{}", meta: #"{ "stale": false }"#), now: Self.now).root.allTexts, [])
        XCTAssertEqual(hidden.render(data: try data("{}", meta: #"{ "stale": true }"#), now: Self.now, changed: [], tick: true).root.allTexts, ["old"])
    }

    func testABackgroundMovesWithWhatItReads() throws {
        let session = self.session(config(#"{ "type": "text", "text": "x" }"#,
                                          #""theme": { "background": { "type": "load", "source": "s", "value": ".v + (now | floor % 10)" } },"#))
        func load(_ s: String, at second: Double, changed: Set<String>? = [], tick: Bool = false) throws -> Double? {
            session.render(data: try data(s), now: Date(timeIntervalSince1970: second), changed: changed, tick: tick).theme.backgroundParams?.load
        }
        XCTAssertEqual(try load(#"{ "v": 10 }"#, at: 1000, changed: nil), 0.1)
        XCTAssertTrue(session.usesNow)
        XCTAssertTrue(session.sourcesRead.contains("s"))
        XCTAssertEqual(try load(#"{ "v": 10 }"#, at: 1005, tick: true), 0.15)
        XCTAssertEqual(try load(#"{ "v": 20 }"#, at: 1005, changed: ["s"]), 0.25)
        // Nothing it reads changed.
        XCTAssertEqual(try load(#"{ "v": 30 }"#, at: 1006, changed: ["other"]), 0.25)
    }

    func testTableCellsKnowTheirValue() throws {
        let s = try render("""
            { "type": "table", "items": "[{\\"v\\": 80}, {\\"v\\": 10}]", "columns": [
              { "header": "A", "value": ".v", "style": { "color": { "expr": "if $value > 50 then \\"bad\\" else \\"good\\" end" } } },
              { "header": "B", "value": ".v", "style": { "color": { "steps": [[0, "good"], [50, "bad"]] } } },
              { "header": "C", "text": "{{ .v }}", "color": { "expr": "if $value == null then \\"warn\\" else \\"bad\\" end" } } ] }
            """)
        XCTAssertEqual(try (0...2).map { try text(node(s, "main/w/@0/\($0)")).color }, ["bad", "bad", "warn"])
        XCTAssertEqual(try (0...2).map { try text(node(s, "main/w/@1/\($0)")).color }, ["good", "good", "warn"])
    }

    /// A header is drawn once, outside any row.
    func testATableHeaderHasNoRow() {
        let all = diagnose(config(#"{ "type": "table", "items": "[1]", "columns": [{ "header": "{{ $item }}", "text": "{{ $item }}" }] }"#))
        XCTAssertEqual(all.map(\.pointer), ["/widgets/w/columns/0/header"])
        XCTAssertEqual(all.map(\.code), ["expr-unknown-variable"])
    }

    func testBarsKeepTheirSize() throws {
        let sized = #""width": 200, "height": 90"#
        for widget in [
            #"{ "type": "bars", "orientation": "horizontal", "values": "[1, 2]", \#(sized) }"#,
            #"{ "type": "bars", "values": "null", "placeholder": "n/a", \#(sized) }"#,
            #"{ "type": "bars", "orientation": "horizontal", "values": "null", "placeholder": "n/a", \#(sized) }"#,
            #"{ "type": "stackedBar", "segments": "null", "placeholder": "n/a", \#(sized) }"#,
            #"{ "type": "heatmap", "values": "null", "placeholder": "n/a", \#(sized) }"#,
        ] {
            let w = try node(try render(widget, #""theme": { "scale": 2 },"#), "main/w")
            XCTAssertEqual(w.width, .points(400), widget)
            XCTAssertEqual(w.height, .points(180), widget)
        }
        // Without a size: what the chart takes.
        let plain = try node(try render(#"{ "type": "bars", "orientation": "horizontal", "values": "[1, 2]" }"#), "main/w")
        XCTAssertEqual(plain.width, .fill)
        XCTAssertNil(plain.height)
        for values in ["null", "[1, 2]"] {
            let columns = try node(try render(#"{ "type": "bars", "values": "\#(values)", "placeholder": "n/a" }"#), "main/w")
            XCTAssertEqual(columns.width, .points(160), values)
            XCTAssertEqual(columns.height, .points(48), values)
        }
    }

    func testMinAndMaxHeightAreKnownEverywhere() throws {
        let heights = #""minHeight": 40, "maxHeight": { "expr": "50 + 10" }"#
        for widget in [
            #"{ "type": "text", "text": "x", \#(heights) }"#,
            #"{ "type": "stat", "label": "x", "value": "1", \#(heights) }"#,
            #"{ "type": "switch", "on": "1", "default": { "type": "text", "text": "x" }, \#(heights) }"#,
        ] {
            let w = try render(widget).root.children.first
            XCTAssertEqual(w?.minHeight, 40, widget)
            XCTAssertEqual(w?.maxHeight, 60, widget)
        }
        XCTAssertEqual(diagnose(config(#"{ "type": "text", "text": "x", "minHeight": { "expr": "rond" } }"#)).map(\.pointer), ["/widgets/w/minHeight/expr"])
    }

    func testNewlinesCountAsLines() throws {
        func drawn(_ text: String, lines: Int?) throws -> String {
            let widget = #"{ "type": "text", "source": "s", "text": "{{ . }}"\#(lines.map { ", \"lines\": \($0)" } ?? "") }"#
            return try self.text(node(render(widget, s: AnyJSON.string(text).canonicalText()), "main/w")).text
        }
        XCTAssertEqual(try drawn("one\ntwo\r\n\nthree\n", lines: 1), "one two three")
        XCTAssertEqual(try drawn("one\ntwo\nthree\nfour", lines: 2), "one\ntwo…")
        XCTAssertEqual(try drawn("one\r\ntwo\n\n", lines: 2), "one\ntwo", "nothing but empty lines is left out")
        XCTAssertEqual(try drawn("one\ntwo", lines: 5), "one\ntwo")
        XCTAssertEqual(try drawn("one\ntwo\n", lines: nil), "one\ntwo\n")
    }

    func testAPopupThatShowsNothingTakesNoEscape() throws {
        func open(_ popup: String) throws -> (RenderSession, RenderData) {
            let session = self.session(config(#"{ "type": "text", "text": "x" }"#, #""keys": { "o": { "popup": \#(popup) } },"#))
            let data = try self.data(nil)
            _ = session.render(data: data, now: Self.now)
            XCTAssertEqual(session.key("o", data: data, now: Self.now), [.changed])
            return (session, data)
        }
        for popup in [#"{ "type": "text", "text": "p", "when": "false" }"#, #"{ "type": "text", "text": "p", "source": "s" }"#] {
            let (session, data) = try open(popup)
            XCTAssertEqual(session.binding(for: "escape")?.action, .object(["close": .bool(true)]), "not drawn yet")
            XCTAssertNil(session.render(data: data, now: Self.now, changed: []).popup)
            XCTAssertEqual(session.binding(for: "escape")?.action, .object(["hide": .bool(true)]))
            XCTAssertEqual(session.key("escape", data: data, now: Self.now), [.hide])
            XCTAssertNil(session.popup)
        }
        let (session, data) = try open(#"{ "type": "text", "text": "p" }"#)
        XCTAssertNotNil(session.render(data: data, now: Self.now, changed: []).popup)
        XCTAssertEqual(session.key("escape", data: data, now: Self.now), [.changed])
        XCTAssertEqual(session.key("escape", data: data, now: Self.now), [.hide])
    }

    func testAViewNamedPopup() {
        func views(_ name: String) -> [ConfigDiagnostic] {
            diagnose(#"{ "views": { "\#(name)": { "children": ["clock"] } } }"#)
        }
        XCTAssertEqual(views("popup").map(\.code), ["reserved-name"])
        XCTAssertEqual(views("popup").map(\.severity), [.warning], "it still works, with no popup open")
        XCTAssertEqual(views("popup/a").map(\.code), ["reserved-name"])
        XCTAssertEqual(views("popups"), [])
        // A popup's patches leave the nodes of a view named "popups" alone.
        let node = RenderNode(id: "popups/w", .spacer(.init()))
        var ops: [RenderPatchOp] = [.replace(id: "popups/w", node: node), .replace(id: "popup/0", node: node)]
        RenderCoalescing.add(.popup(nil), to: &ops)
        XCTAssertEqual(ops, [.replace(id: "popups/w", node: node), .popup(nil)])
    }
}
