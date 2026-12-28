import XCTest
@testable import VestalCore

/// `up`, `down` and `enter`, and the list of keys on `?`.
final class KeyboardTests: XCTestCase {
    private let now = FixtureRender.at

    private func session(_ config: String) -> RenderSession {
        let loaded = ConfigLoader.load(data: Data(config.utf8), path: "/test/config.json")
        XCTAssertFalse(loaded.hasErrors, "\(loaded.warnings)")
        return RenderSession(model: RenderConfigModel(loaded: loaded))
    }

    private func data(_ session: RenderSession, rows: String = #"["a", "b", "c"]"#) throws -> RenderData {
        RenderData(sources: ["s": try JQValue.parse(rows)], metas: [:], names: session.model.sourceNames)
    }

    /// The nodes that look selected.
    private func marked(_ snapshot: RenderSnapshot) -> [String] {
        var ids: [String] = []
        for root in [snapshot.root, snapshot.popup?.node].compactMap({ $0 }) {
            root.walk { if $0.background == "accent@0.25" || $0.border?.color == "accent" { ids.append($0.id) } }
        }
        return ids
    }

    private static let rows = """
        { "sources": { "s": { "type": "file", "path": "/s" } },
          "widgets": {
            "list": { "type": "list", "source": "s", "items": ".", "rowId": ".",
                      "row": { "type": "text", "text": "{{ . }}", "action": { "copy": "{{ . }}" } } },
            "more": { "type": "text", "text": "More", "background": "track", "action": { "popup": { "type": "stack", "children": [
              { "type": "text", "text": "x", "action": { "copy": "x" } }, { "type": "text", "text": "y", "action": { "copy": "y" } } ] } } }
          },
          "views": { "main": { "children": ["list", "more"] }, "other": { "children": ["list"] } } }
        """

    func testArrowsSelectAndEnterOpens() throws {
        let session = session(Self.rows)
        let d = try data(session)
        XCTAssertEqual(marked(session.render(data: d, now: now)), [])
        XCTAssertEqual(session.key("enter", data: d, now: now), [], "nothing is selected")
        XCTAssertEqual(session.key("down", data: d, now: now), [.selected("main/list/@a")])
        XCTAssertEqual(marked(session.render(data: d, now: now, changed: [])), ["main/list/@a"])
        XCTAssertEqual(session.key("up", data: d, now: now), [], "the first one")
        // Held, the arrow moves on to the last and stays there; enter acts once.
        for _ in 0..<5 { _ = session.key("down", isRepeat: true, data: d, now: now) }
        let last = session.render(data: d, now: now, changed: [])
        XCTAssertEqual(marked(last), ["main/more"])
        // It keeps its own background and gets a border.
        let more = try XCTUnwrap(last.root.node(withId: "main/more"))
        XCTAssertEqual(more.background, "track")
        XCTAssertEqual(more.border?.color, "accent")
        _ = session.key("up", isRepeat: true, data: d, now: now)
        XCTAssertEqual(session.binding(for: "enter")?.id, "main/list/@c")
        XCTAssertEqual(session.key("enter", data: d, now: now), [.copy("c")])
        XCTAssertEqual(session.key("enter", isRepeat: true, data: d, now: now), [])
    }

    func testAHeldEnterRepeatsWhatAKeyWould() throws {
        let session = session("""
            { "widgets": { "w": { "type": "text", "text": "Louder", "action": [{ "audio": "volumeUp" }, { "copy": "w" }] } },
              "views": { "main": { "children": ["w"] } } }
            """)
        let d = RenderData(sources: [:], metas: [:], names: [])
        _ = session.render(data: d, now: now)
        _ = session.key("down", data: d, now: now)
        XCTAssertEqual(session.key("enter", data: d, now: now), [.audio("volumeUp", source: nil), .copy("w")])
        XCTAssertEqual(session.key("enter", isRepeat: true, data: d, now: now), [.audio("volumeUp", source: nil)])
    }

    func testATableRowIsOneStep() throws {
        let session = session("""
            { "sources": { "s": { "type": "file", "path": "/s" } },
              "widgets": {
                "table": { "type": "table", "source": "s", "items": ".", "rowId": ".", "rowAction": { "copy": "{{ . }}" }, "columns": [
                  { "header": "A", "text": "{{ . }}" }, { "header": "B", "text": "b" }, { "header": "C", "text": "c" } ] },
                "list": { "type": "list", "source": "s", "items": ".[:1]", "row": { "type": "row", "children": [
                  { "type": "text", "text": "x", "action": { "copy": "x" } }, { "type": "text", "text": "y", "action": { "copy": "y" } } ] } } },
              "views": { "main": { "children": ["table", "list"] } } }
            """)
        let d = try data(session)
        _ = session.render(data: d, now: now)
        for row in ["a", "b", "c"] {
            XCTAssertEqual(session.key("down", data: d, now: now), [.selected("main/table/@\(row)/0")])
            XCTAssertEqual(marked(session.render(data: d, now: now, changed: [])), (0..<3).map { "main/table/@\(row)/\($0)" })
            XCTAssertEqual(session.key("enter", data: d, now: now), [.copy(row)])
        }
        // What a list's row holds is clicked one by one.
        XCTAssertEqual(session.key("down", data: d, now: now), [.selected("main/list/@0/0")])
        XCTAssertEqual(session.key("down", data: d, now: now), [.selected("main/list/@0/1")])
    }

    func testAPopupHasItsOwnSelection() throws {
        let session = session(Self.rows)
        let d = try data(session)
        _ = session.render(data: d, now: now)
        XCTAssertEqual(session.key("up", data: d, now: now), [.selected("main/more")], "up starts at the last one")
        XCTAssertEqual(session.key("enter", data: d, now: now), [.changed])
        _ = session.render(data: d, now: now)
        // What is selected behind the popup is not in reach, and still there after it.
        XCTAssertEqual(session.key("enter", data: d, now: now), [])
        _ = session.key("escape", data: d, now: now)
        XCTAssertEqual(marked(session.render(data: d, now: now)), ["main/more"])
        _ = session.key("enter", data: d, now: now)
        _ = session.render(data: d, now: now)
        XCTAssertEqual(session.key("down", data: d, now: now), [.selected("popup/0/0")])
        XCTAssertEqual(session.key("enter", data: d, now: now), [.copy("x")])
        XCTAssertEqual(marked(session.render(data: d, now: now, changed: [])), ["popup/0/0"])
        _ = session.key("escape", data: d, now: now)
        XCTAssertEqual(marked(session.render(data: d, now: now)), [])
    }

    func testAPopupThatTakesAnothersPlaceHasNothingSelected() throws {
        let session = session("""
            { "widgets": { "w": { "type": "text", "text": "w", "key": "w", "action": { "popup": { "type": "stack", "children": [
                { "type": "text", "text": "Restart", "action": { "popup": { "type": "stack", "children": [
                  { "type": "text", "text": "Yes", "action": { "run": ["restart"] } } ] } } } ] } } } },
              "views": { "main": { "children": ["w"] } } }
            """)
        let d = RenderData(sources: [:], metas: [:], names: [])
        _ = session.render(data: d, now: now)
        for key in ["w", "down", "enter"] {
            _ = session.key(key, data: d, now: now)
            _ = session.render(data: d, now: now, changed: [])
        }
        XCTAssertEqual(session.popupChild?.node?.allTexts, ["Yes"])
        XCTAssertEqual(session.key("enter", data: d, now: now), [])
        XCTAssertEqual(session.key("down", data: d, now: now), [.selected("popup/0/0")])
    }

    func testTheSelectionFollowsItsRowAndGoesWithIt() throws {
        let session = session(Self.rows)
        let d = try data(session)
        _ = session.render(data: d, now: now)
        _ = session.key("down", data: d, now: now)
        _ = session.key("down", data: d, now: now)
        _ = session.render(data: d, now: now, changed: [])
        let moved = session.render(data: try data(session, rows: #"["z", "a", "b"]"#), now: now, changed: ["s"])
        XCTAssertEqual(marked(moved), ["main/list/@b"])
        // A tick, or a source it doesn't read, keeps it too.
        XCTAssertEqual(marked(session.render(data: d, now: now, changed: [], tick: true)), ["main/list/@b"])
        XCTAssertEqual(marked(session.render(data: try data(session, rows: #"["a"]"#), now: now, changed: ["s"])), [])
        XCTAssertEqual(marked(session.render(data: d, now: now, changed: ["s"])), [], "it doesn't come back with the row")
        _ = session.key("down", data: d, now: now)
        session.setView("other")
        session.setView("main")
        XCTAssertEqual(marked(session.render(data: d, now: now)), [], "a change of view clears it")
    }

    func testTheKeptNodesStayUnmarked() throws {
        let session = session(Self.rows)
        let d = try data(session)
        let plain = session.render(data: d, now: now)
        let kept = session.children.map(\.node)
        _ = session.key("down", data: d, now: now)
        let selected = session.render(data: d, now: now, changed: [])
        XCTAssertNotEqual(selected.root, plain.root)
        XCTAssertEqual(session.children.map(\.node), kept)
        session.selected = nil
        XCTAssertEqual(session.render(data: d, now: now, changed: []).root, plain.root)
        // And a UI hears of the marked node only.
        XCTAssertEqual(RenderDiff.ops(from: plain.root, to: selected.root),
                       [.replace(id: "main/list/@a", node: try XCTUnwrap(selected.root.node(withId: "main/list/@a")))])
    }

    func testTheConfigsOwnKeysWin() throws {
        let session = session("""
            { "widgets": { "w": { "type": "text", "text": "w", "key": "enter", "action": { "copy": "w" } } },
              "keys": { "up": { "copy": "up" }, "?": [] },
              "views": { "main": { "children": ["w"], "keys": { "down": { "copy": "down" } } } } }
            """)
        let d = RenderData(sources: [:], metas: [:], names: [])
        _ = session.render(data: d, now: now)
        for (key, effects) in ["up": [.copy("up")], "down": [.copy("down")], "enter": [.copy("w")], "?": []] as [String: [RenderActionEffect]] {
            XCTAssertEqual(session.key(key, data: d, now: now), effects, key)
        }
        XCTAssertNil(session.popup)
        // Without anything to click there is nothing to select.
        let empty = self.session(#"{ "widgets": { "w": { "type": "text", "text": "w" } }, "views": { "main": { "children": ["w"] } } }"#)
        _ = empty.render(data: d, now: now)
        for key in ["up", "down", "enter"] { XCTAssertNil(empty.binding(for: key), key) }
    }

    @MainActor
    func testHidingClearsTheSelection() async {
        let h = ViewsKeysActionsTests.Harness()
        h.resident.start(hidden: false)
        await waitUntil("shown") { h.engine.snapshot != nil }
        h.engine.key("down")
        await waitUntil("selected") { h.engine.snapshot.map { !self.marked($0).isEmpty } == true }
        h.resident.hide()
        h.resident.show(view: nil)
        await waitUntil("cleared") { h.engine.snapshot.map { self.marked($0).isEmpty } == true }
    }

    // MARK: The list of keys

    /// The rows of the `?` popup, and how high it is at most: 1.5 times the
    /// size for a line of text.
    private func list(_ snapshot: RenderSnapshot, scale: Double = 1) throws -> (rows: [(key: String, label: String)], height: Double) {
        let popup = try XCTUnwrap(snapshot.popup)
        XCTAssertEqual(snapshot.diagnostics.filter { $0.id?.hasPrefix("popup") == true }.map(\.message), [])
        XCTAssertLessThanOrEqual(popup.width, 1280)
        let columns = popup.node.children[1].children
        let rows = columns.flatMap(\.children).map { row in (row.allTexts[0], row.allTexts[1]) }
        let longest = Double(columns.map(\.children.count).max() ?? 0)
        return (rows, 40 + 27 * scale + 16 + longest * (18 * scale + 6))
    }

    func testTheListMatchesTheBindingsOnEveryStarterPage() throws {
        let names = (32..<127).map { String(UnicodeScalar(UInt8($0))) } + WidgetValidator.namedKeys.sorted()
        let all = Set((names + names.map { "shift+" + $0 } + ["alt+i"]).map(RenderKeyMap.normalize))
        for starter in StarterLibrary.load(StarterTests.directory).starters {
            let sample = try XCTUnwrap(SampleTests.library.samples.first { $0.name == "starter-" + starter.id })
            for page in starter.pages {
                let render = try FixtureRender(sample, view: page.name)
                let session = render.session
                _ = render.render()
                let bound = all.filter { session.binding(for: $0) != nil }
                XCTAssertEqual(session.key("?", data: render.data, now: render.now), [.changed])
                let (rows, height) = try list(session.render(data: render.data, now: render.now))
                XCTAssertEqual(rows.map(\.key).sorted(), bound.sorted(), "\(starter.id)/\(page.name)")
                XCTAssertFalse(rows.contains { $0.label.isEmpty }, "\(starter.id)/\(page.name)")
                XCTAssertLessThan(height, 720, "\(starter.id)/\(page.name)")
            }
        }
    }

    func testTheListSaysWhatAKeyDoes() throws {
        let session = session("""
            { "sources": { "s": { "type": "file", "path": "/s" } },
              "widgets": {
                "a": { "type": "text", "source": "s", "text": "{{ .[0] }}", "key": "d", "action": { "copy": "d" } },
                "b": { "type": "icon", "name": "x", "key": "b", "action": { "run": ["lights", "off"] } } },
              "keys": { "up": [], "x": [], "r": { "refresh": "*" }, "d": { "copy": "never" }, "h": { "open": "https://a.example/{{ $view }}" }, "p": [ { "popup": { "type": "text", "text": "p", "key": "b", "action": { "close": true } } } ] },
              "views": { "main": { "key": "1", "children": ["a", "b"], "keys": { "z": { "view": "other" } } },
                         "other": { "key": "2", "title": "Second", "children": ["a"] } } }
            """)
        // Fetched text is shown as it is, not evaluated.
        let d = try data(session, rows: ##"["{{ .[1] }} {{{", "never"]"##)
        _ = session.render(data: d, now: now)
        // From a popup too: the list takes its place, and its keys go.
        _ = session.key("p", data: d, now: now)
        _ = session.render(data: d, now: now)
        XCTAssertEqual(session.binding(for: "b")?.level, "popup")
        XCTAssertEqual(session.key("?", isRepeat: true, data: d, now: now), [])
        _ = session.key("?", data: d, now: now)
        let rows = try list(session.render(data: d, now: now)).rows
        XCTAssertEqual(rows.prefix(8).map { "\($0.key): \($0.label)" }, [
            "d: {{ .[1] }} {{{", "b: run lights off", "z: Show Second", "h: open https://a.example/{{ $view }}", "p: Open a popup",
            "r: refresh *", "1: Show Main", "2: Show Second"])
        XCTAssertFalse(rows.contains { ["up", "x"].contains($0.key) }, "they are off")
        XCTAssertTrue(rows.contains { $0.key == "down" })
        XCTAssertEqual(session.key("?", data: d, now: now), [.changed])
        XCTAssertNil(session.popup, "? closes it again")
    }

    func testALongListStaysOnTheScreen() throws {
        let keys = (33..<127).filter { $0 != 63 && !(65...90).contains($0) }.map { String(UnicodeScalar(UInt8($0))) }
        for scale in [1, 1.5, 3] {
            let bound = keys.flatMap { [$0, "ctrl+" + $0] }
                .map { "\(AnyJSON.string($0).canonicalText()): { \"copy\": \"x\" }" }.joined(separator: ", ")
            let session = session("""
                { "theme": { "scale": \(scale) }, "keys": { \(bound) },
                  "widgets": { "w": { "type": "text", "text": "w" } }, "views": { "main": { "children": ["w"] } } }
                """)
            let d = RenderData(sources: [:], metas: [:], names: [])
            _ = session.render(data: d, now: now)
            _ = session.key("?", data: d, now: now)
            let (rows, height) = try list(session.render(data: d, now: now), scale: scale)
            XCTAssertLessThan(height, 720, "\(scale)")
            XCTAssertTrue(try XCTUnwrap(rows.last).label.hasSuffix(" more"), "\(scale)")
        }
    }
}
