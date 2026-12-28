import XCTest
@testable import VestalCore

/// `confirm` on an action: the question, and what a yes does.
final class ConfirmTests: XCTestCase {
    private let now = FixtureRender.at
    private let yes = "popup/0/yes"

    private func session(_ action: String) -> RenderSession {
        let loaded = ConfigLoader.load(data: Data("""
            { "sources": { "s": { "type": "file", "path": "/s" } },
              "widgets": { "list": { "type": "list", "source": "s", "items": ".", "rowId": ".id",
                "row": { "type": "text", "text": "{{ .name }}", "action": \(action) } } },
              "views": { "main": { "children": ["list"], "key": "1" }, "other": { "children": [], "key": "2" } } }
            """.utf8), path: "/test/config.json")
        XCTAssertEqual(loaded.warnings.map(\.description), [])
        return RenderSession(model: RenderConfigModel(loaded: loaded))
    }

    private func data(_ rows: String) throws -> RenderData {
        RenderData(sources: ["s": try JQValue.parse(rows)], names: ["s"])
    }

    private func run(_ argv: [String], optimistic: String? = nil) throws -> RenderActionEffect {
        .run(argv: argv, env: [:], timeout: nil, refreshAfter: ["s"], optimistic: try optimistic.map(JQValue.parse), source: "s")
    }

    private static let restart = """
        { "run": ["restart", "{{ .name }}", "{{ $data | length }}"], "confirm": "Restart {{ .name }}?",
          "optimistic": "$data | map(if .id == $item.id then . + {name: \\"…\\"} else . end)" }
        """

    func testARowThatChangesUnderTheQuestionStillRunsWhatWasAsked() throws {
        for answer in ["enter", "click"] {
            let session = session(Self.restart)
            let before = try data(#"[{"id": 1, "name": "web {{ 1 }}"}, {"id": 2, "name": "db"}]"#)
            _ = session.render(data: before, now: now)
            XCTAssertEqual(session.invoke("main/list/@1", data: before, now: now), [.changed])
            XCTAssertEqual(session.render(data: before, now: now).popup?.node.allTexts,
                           ["Restart web {{ 1 }}?", "esc", "run restart web {{ 1 }} 2", "Yes", "enter"])

            // Another name by now, and a row more; `optimistic` keeps both.
            let after = try data(#"[{"id": 1, "name": "x"}, {"id": 2, "name": "db"}, {"id": 3, "name": "new"}]"#)
            XCTAssertEqual(session.render(data: after, now: now, changed: ["s"]).popup?.node.allTexts.first, "Restart web {{ 1 }}?")
            XCTAssertEqual(session.key("enter", isRepeat: true, data: after, now: now), [], "a held key doesn't answer")
            let effects = answer == "enter" ? session.key("enter", data: after, now: now) : session.invoke(yes, data: after, now: now)
            XCTAssertEqual(effects, [.changed, try run(["restart", "web {{ 1 }}", "2"],
                                                       optimistic: #"[{"id": 1, "name": "…"}, {"id": 2, "name": "db"}, {"id": 3, "name": "new"}]"#)])
            XCTAssertNil(session.render(data: after, now: now).popup)
            XCTAssertEqual(session.invoke(yes, data: after, now: now), [], "only once")
        }
    }

    func testALongQuestionWrapsBesideEsc() throws {
        let session = session(Self.restart)
        let d = try data(#"[{"id": 1, "name": "acme-web-frontend-1"}]"#)
        _ = session.render(data: d, now: now)
        _ = session.invoke("main/list/@1", data: d, now: now)
        XCTAssertEqual(session.render(data: d, now: now).popup?.node.node(withId: "popup/0/0/0")?.width, .fill)
    }

    func testARowThatIsGoneStillRunsWhatWasAsked() throws {
        let session = session(#"{ "run": ["restart", "{{ .name }}"], "confirm": "Restart?" }"#)
        let before = try data(#"[{"id": 1, "name": "web"}]"#), after = try data("[]")
        _ = session.render(data: before, now: now)
        _ = session.invoke("main/list/@1", data: before, now: now)
        _ = session.render(data: after, now: now, changed: ["s"])
        XCTAssertEqual(session.key("enter", data: after, now: now), [.changed, try run(["restart", "web"])])
    }

    func testInAListItHoldsItselfAndWhatFollows() throws {
        let session = session("""
            [ { "copy": "a" }, { "run": ["b"], "confirm": "B?" }, { "open": "file:///{{ .name }}" }, { "refresh": true, "confirm": "R?" },
              { "audio": "volumeUp" } ]
            """)
        let d = try data(#"[{"id": 1, "name": "web"}]"#)
        _ = session.render(data: d, now: now)
        XCTAssertEqual(session.invoke("main/list/@1", data: d, now: now), [.copy("a"), .changed])
        XCTAssertEqual(session.render(data: d, now: now).popup?.node.allTexts, ["B?", "esc", "run b", "open file:///web", "Yes", "enter"])
        XCTAssertEqual(session.key("enter", data: d, now: now),
                       [try run(["b"]), .openRefused("file:///web"), .changed])
        XCTAssertEqual(session.render(data: d, now: now).popup?.node.allTexts, ["R?", "esc", "refresh", "audio volumeUp", "Yes", "enter"])
        XCTAssertEqual(session.key("enter", data: d, now: now), [.changed, .refresh(["s"]), .audio("volumeUp", source: "s")])
        XCTAssertNil(session.render(data: d, now: now).popup)
    }

    func testAHeldKeyNeverGetsPastAQuestion() throws {
        let session = session(#"[ { "audio": "volumeDown" }, { "copy": "b", "confirm": "B?", "repeat": true }, { "audio": "volumeUp" } ]"#)
        let d = try data(#"[{"id": 1, "name": "web"}]"#)
        _ = session.render(data: d, now: now)
        _ = session.key("down", data: d, now: now)
        XCTAssertEqual(session.key("enter", isRepeat: true, data: d, now: now), [.audio("volumeDown", source: "s")])
        XCTAssertNil(session.render(data: d, now: now).popup)
    }

    func testEscapeAnotherPopupAndAChangeOfPageDropIt() throws {
        for key in ["escape", "?", "alt+i", "2", "1"] {
            let session = session(Self.restart)
            let d = try data(#"[{"id": 1, "name": "web"}]"#)
            _ = session.render(data: d, now: now)
            _ = session.invoke("main/list/@1", data: d, now: now)
            _ = session.render(data: d, now: now)
            XCTAssertNotNil(session.asked)
            XCTAssertEqual(session.key(key, data: d, now: now), [.changed], key)
            XCTAssertNil(session.asked, key)
            XCTAssertEqual(session.invoke(yes, data: d, now: now), [], key)
        }
    }

    @MainActor
    func testHidingDropsIt() async {
        let h = ViewsKeysActionsTests.Harness(config: """
            { "widgets": { "w": { "type": "text", "text": "w", "key": "w", "action": { "run": ["w"], "confirm": "Run it?" } } },
              "views": { "main": { "children": ["w"] } } }
            """)
        h.resident.start(hidden: false)
        await waitUntil("shown") { h.text("main/w") == "w" }
        h.engine.key("w")
        await waitUntil("asked") { h.engine.snapshot?.popup != nil }
        h.resident.hide()
        h.resident.show()
        await waitUntil("closed") { h.engine.snapshot?.popup == nil }
        h.engine.invoke(id: yes)
        h.engine.key("enter")
        h.engine.key("w")
        await waitUntil("asked again") { h.engine.snapshot?.popup != nil }
        XCTAssertEqual(h.commands, [])
        h.engine.key("enter")
        await waitUntil("ran") { h.commands == [["w"]] }
    }
}
