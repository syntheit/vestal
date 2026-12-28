import Foundation
@testable import VestalCore
import XCTest

/// Ticks both ways: `toggleHabit`, and `toggleTodo` with `done`.
final class HabitsFileTests: XCTestCase {
    private func file(_ text: String, _ name: String) throws -> URL {
        let url = try makeTemporaryDirectory().appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func read(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

    /// `text` with Run's `day` marked or cleared; nil when nothing changes.
    private func marked(_ text: String, _ day: String, _ done: Bool) throws -> String? {
        try HabitsFile.marked(Data(text.utf8), "Run", on: day, done: done).map { String(decoding: $0, as: UTF8.self) }
    }

    // MARK: The text

    func testADayIsAddedAsTheListIsWritten() throws {
        for (before, after) in [
            (#"["a", "b"]"#, #"["a", "b", "2026-10-02"]"#), (#"["a","b"]"#, #"["a","b","2026-10-02"]"#), (#"["a"]"#, #"["a", "2026-10-02"]"#),
            (#"[ "a" ]"#, #"[ "a", "2026-10-02" ]"#), ("[]", #"["2026-10-02"]"#), ("[\n]", "[\"2026-10-02\"\n]"),
            ("[\r\n\t\"a\"\r\n]", "[\r\n\t\"a\",\r\n\t\"2026-10-02\"\r\n]"),
        ] {
            // Keys in the user's order, other habits, escapes and a name twice in one object.
            func whole(_ days: String) -> String {
                "{ \"note\":\t1.50, \"habits\" : [\n{\"name\": \"Read\", \"days\": [\"2026-10-02\"]},"
                    + "{\"days\": [\"x\", \"y\", \"z\"], \"days\" : \(days) , \"color\": \"good\", \"name\":\"R\\u0075n\" } ],\"é\":{} }\n\n"
            }
            XCTAssertEqual(try marked(whole(before), "2026-10-02", true), whole(after))
            XCTAssertEqual(try marked(whole(after), "2026-10-02", false), whole(before), "and taken out again")
            XCTAssertNil(try marked(whole(after), "2026-10-02", true))
            XCTAssertNil(try marked(whole(before), "2026-10-02", false))
        }
    }

    func testADayIsTakenOut() throws {
        func whole(_ days: String) -> String { #"{"habits": [{"name": "Run", "days": \#(days)}]}"# }
        for (before, after) in [(#"["d1", "d2", "d3"]"#, #"["d2", "d3"]"#), (#"["d2", "d1" , "d3"]"#, #"["d2" , "d3"]"#),
                                (#"[ "d1" ]"#, "[  ]"), (#"["d1", "d2", "d1"]"#, #"["d2"]"#)] {
            XCTAssertEqual(try marked(whole(before), "d1", false), whole(after))
        }
    }

    func testAHabitWithoutDaysGetsAList() throws {
        XCTAssertEqual(try marked(#"{"habits": [{"name": "Run" , "color": "good"}]}"#, "2026-10-02", true),
                       #"{"habits": [{"name": "Run", "days": ["2026-10-02"] , "color": "good"}]}"#)
        XCTAssertNil(try marked(#"{"habits": [{"name": "Run"}]}"#, "2026-10-02", false))
    }

    func testWhatCantBeMarkedIsRefused() throws {
        for (text, reason) in [
            (#"{"habits": [{"name": "Read", "days": []}]}"#, #"no habit is named "Run""#), ("[]", #"no habit is named "Run""#),
            (#"{"habits": [{"name": "Run"}, {"name": "Run"}]}"#, #"2 habits are named "Run""#),
            (#"{"habits": [{"name": "Run", "days": "x"}]}"#, #"the days of "Run" are not a list"#),
            ("{\"habits\": [\n{\"name\": \"Run\",}]}", "habits.json, line 2: trailing comma"),
        ] {
            let url = try file(text, "habits.json")
            XCTAssertThrowsError(try HabitsFile.mark("Run", on: "2026-10-02", done: true, path: url.path)) { XCTAssertEqual("\($0)", reason) }
            XCTAssertEqual(try read(url), text)
        }
        let url = try file(#"{"habits": [{"name": "Run"}]}"#, "habits.json")
        for date in ["", "today", "2026-02-30", "2026-10-02T10:00:00Z"] {
            XCTAssertThrowsError(try HabitsFile.mark("Run", on: date, done: true, path: url.path), date)
        }
        XCTAssertThrowsError(try HabitsFile.mark("Run", on: "2026-10-02", done: true, path: url.path + ".missing"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path), ["habits.json"])
    }

    // MARK: The file

    func testAnEditMadeMeanwhileIsKept() throws {
        let url = try file(#"{"habits": [{"name": "Run", "days": []}]}"#, "habits.json")
        var edits = 0
        try FileEdit.edit(url.path) { data in
            edits += 1
            // Somebody else writes it between the read and the rename.
            if edits == 1 { try Data(#"{"habits": [{"name": "Swim"}, {"name": "Run", "days": ["2026-10-01"]}]}"#.utf8).write(to: url) }
            return try HabitsFile.marked(data, "Run", on: "2026-10-02", done: true)
        }
        XCTAssertEqual(edits, 2)
        XCTAssertEqual(try read(url), #"{"habits": [{"name": "Swim"}, {"name": "Run", "days": ["2026-10-01", "2026-10-02"]}]}"#)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path), ["habits.json"])
    }

    func testClicksAtTheSameTimeAreAllKept() async throws {
        let names = (0..<12).map { "h\($0)" }
        let url = try file(#"{"habits": [\#(names.map { #"{"name": "\#($0)", "days": []}"# }.joined(separator: ","))]}"#, "habits.json")
        try await withThrowingTaskGroup(of: Void.self) { group in
            for name in names { group.addTask { try HabitsFile.mark(name, on: "2026-10-02", done: true, path: url.path) } }
            try await group.waitForAll()
        }
        XCTAssertEqual(try read(url).components(separatedBy: "2026-10-02").count, 13)
    }

    // MARK: The widgets

    @MainActor
    func testAHabitIsMarkedAndClearedInTheFileOfItsSource() async throws {
        let before = #"{"habits": [{"name": "Run \"5k\" {{ 1 }}", "days": ["2026-10-01"]}, {"name": "Read"}]}"#
        let url = try file(before, "elsewhere.json")
        let h = ViewsKeysActionsTests.Harness(config: """
            { "sources": { "mine": { "type": "file", "path": "\(url.path)" } }, "widgets": { "h": { "type": "habits", "source": "mine" } },
              "views": { "main": { "children": ["h"] } } }
            """)
        h.fetcher.reply("file", .data(before))
        h.resident.start(hidden: false)
        let row = "main/h/0/@Run \"5k\" {{ 1 }}"
        await waitUntil("shown") { h.engine.snapshot?.root.node(withId: row)?.action == true }
        // Twice before the file is read again.
        h.engine.invoke(id: row)
        h.engine.invoke(id: row)
        await waitUntil("read again") { h.fetcher.count("file") >= 3 }
        let after = try read(url)
        XCTAssertNotNil(after.range(of: #"^\{"habits": \[\{"name": "Run \\"5k\\" \{\{ 1 \}\}", "days": \["2026-10-01", "\d{4}-\d\d-\d\d"\]\}, \{"name": "Read"\}\]\}$"#,
                                    options: .regularExpression), after)
        XCTAssertEqual(h.engine.snapshot?.diagnostics, [])

        h.fetcher.reply("file", .data(after))
        h.engine.refresh(["mine"])
        await waitUntil("drawn as done") { h.text(row + "/2") == "1d" }
        h.engine.invoke(id: row)
        h.engine.invoke(id: row)
        await waitUntil("cleared") { (try? self.read(url)) == before }
    }

    @MainActor
    func testATaskIsUntickedOnce() async throws {
        let url = try file("- [X] a\n", "todo.md")
        let h = ViewsKeysActionsTests.Harness(config: """
            { "widgets": { "t": { "type": "todoFile", "path": "\(url.path)" } }, "views": { "main": { "children": ["t"] } } }
            """)
        h.fetcher.reply("file", .data(TodoChecklist.shape(try Data(contentsOf: url), path: url.path, modified: nil).canonicalText()))
        h.resident.start(hidden: false)
        let row = "main/t/2/@1/=done"
        await waitUntil("shown") { h.engine.snapshot?.root.node(withId: row)?.action == true }
        h.engine.invoke(id: row)
        h.engine.invoke(id: row)
        await waitUntil("the second is refused") { h.text("main/^notice") == "todo.md changed since it was read; nothing was ticked" }
        XCTAssertEqual(try read(url), "- [ ] a\n")
    }

    /// Where a click on a habit would write, in `config`.
    private func target(_ config: Data, habits name: String?, row: String, open: String? = nil) throws -> RenderActionEffect? {
        let session = RenderSession(model: RenderConfigModel(loaded: ConfigLoader.load(data: config, path: "/test/config.json")))
        session.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let source = try name ?? XCTUnwrap(session.model.sources.first { $0.value.path == "/p.json" }).key
        let data = RenderData(sources: [source: try JQValue.parse(#"{"habits": [{"name": "Run", "days": []}]}"#)], names: [source])
        _ = session.render(data: data, now: FixtureRender.at)
        if let open {
            _ = session.key(open, data: data, now: FixtureRender.at)
            _ = session.render(data: data, now: FixtureRender.at)
        }
        return session.invoke(row, data: data, now: FixtureRender.at).first
    }

    func testTheFileIsTheSourcesOwn() throws {
        func mark(_ path: String?, _ source: String) -> RenderActionEffect {
            .toggleHabit(name: "Run", date: "2026-09-27", done: true, path: path, source: source)
        }
        let starter = try Data(contentsOf: Fixture.repository("Resources/starters/focus/config.json"))
        XCTAssertEqual(try target(starter, habits: "habits", row: "focus/3/1/0/@Run"), mark("~/.local/share/vestal/habits.json", "habits"))
        // A `path` beside a source of the user's own says nothing.
        let http = Data(#"{"sources": {"s": {"type": "http", "url": "https://h.example"}}, "widgets": {"h": {"type": "habits", "source": "s", "path": "/no"}}, "views": {"main": {"children": ["h"]}}}"#.utf8)
        XCTAssertEqual(try target(http, habits: "s", row: "main/h/0/@Run"), mark(nil, "s"))
        let popup = Data(#"{"keys": {"h": {"popup": {"type": "habits", "path": "/p.json"}}}, "views": {"main": {"children": []}}}"#.utf8)
        guard case .toggleHabit(_, _, _, "/p.json", _)? = try target(popup, habits: nil, row: "popup/0/0/@Run", open: "h") else { return XCTFail() }
    }
}
