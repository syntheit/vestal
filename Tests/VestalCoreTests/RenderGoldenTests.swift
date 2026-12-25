import Foundation
import VestalCore
import XCTest

// Golden renders of examples/full.json from Fixtures/full,
// `vestal explain`, and the icons the presets use.

final class RenderGoldenTests: XCTestCase {
    private func full() throws -> FixtureRender {
        try FixtureRender(Fixture.example("full.json"), data: Fixture.url("full"))
    }

    func testFullJSONGolden() throws {
        let snapshot = try full().render()
        XCTAssertEqual(snapshot.diagnostics, [])
        XCTAssertEqual(snapshot.root.duplicateIds, [])
        try assertGolden(RenderCommands.jsonText(snapshot) + "\n", "render/full.golden.json")
        try assertGolden(RenderText.tree(snapshot), "render/full.golden.txt")
        // The v0.3 widgets are all there, in `order`.
        XCTAssertEqual(snapshot.root.children.map(\.id),
                       ["main/clock", "main/systemBar", "main/spotify", "main/agenda", "main/systems", "main/exchange", "main/weather"])
        // And the render model round-trips.
        let decoded = try RenderJSON.decoder.decode(RenderSnapshot.self, from: Data(RenderCommands.jsonText(snapshot).utf8))
        XCTAssertEqual(decoded, snapshot)
    }

    func testHostPopupGolden() throws {
        let full = try full()
        let session = full.session
        _ = full.render()
        XCTAssertEqual(session.widgetKeys["n"], "main/systems/1/@nas")
        XCTAssertEqual(session.widgetKeys["p"], "main/systemBar/2")
        XCTAssertEqual(session.key("n", data: full.data, now: full.now), [.changed])
        let snapshot = full.render()
        XCTAssertEqual(snapshot.diagnostics, [])
        XCTAssertEqual(snapshot.popup?.width, 520)
        try assertGolden(RenderCommands.jsonText(snapshot) + "\n", "render/full-popup.golden.json")
    }

    func testEveryIconInTheGoldensExists() throws {
        for name in IconMap.presetIcons {
            XCTAssertTrue(IconMap.contains(name), name)
        }
        for file in ["full.golden.json", "full-popup.golden.json"] {
            guard case .success(let json) = AnyJSON.parse(try Fixture.data("render/\(file)")) else { return XCTFail(file) }
            var names: Set<String> = []
            func walk(_ value: AnyJSON) {
                switch value {
                case .object(let members):
                    if members["type"] == .string("icon"), let name = members["name"]?.stringValue {
                        names.insert(name)
                        XCTAssertNotNil(members["glyph"], name)
                    }
                    members.values.forEach(walk)
                case .array(let items):
                    items.forEach(walk)
                default:
                    break
                }
            }
            walk(json)
            XCTAssertFalse(names.isEmpty)
            for name in names { XCTAssertTrue(IconMap.contains(name), "\(file): \(name)") }
        }
    }

    // MARK: vestal explain

    private func explain(_ arguments: [String], config: String) throws -> [String: AnyJSON] {
        let dir = try makeTemporaryDirectory()
        let path = dir.appendingPathComponent("config.json")
        try Data(config.utf8).write(to: path)
        let out = RenderCommands.explain(arguments + ["--config", path.path, "--json", "--data", dir.path],
                                         environment: [:], home: dir.path, platform: SourcePlatform(),
                                         client: { _, _ in throw IPCError.notRunning(path: "/nowhere") },
                                         cache: SnapshotCache(directory: dir.appendingPathComponent("cache").path))
        XCTAssertEqual(out.status, 0, out.stderr)
        guard case .success(let json) = AnyJSON.parse(Data(out.stdout.utf8)), let object = json.objectValue else {
            XCTFail("not JSON: \(out.stdout)")
            return [:]
        }
        return object
    }

    func testExplainAHiddenWidget() throws {
        let report = try explain(["gone"], config: """
            { "widgets": { "gone": { "type": "text", "text": "x", "vars": { "n": "2 + 2" }, "when": "$n > 10" } },
              "views": { "main": { "children": ["gone"] } } }
            """)
        XCTAssertEqual(report["id"], .string("main/gone"))
        XCTAssertEqual(report["shown"], .bool(false))
        let trace = report["trace"]?.objectValue ?? [:]
        XCTAssertEqual(trace["vars"], .object(["n": .int(4)]))
        XCTAssertEqual(trace["when"], .bool(false))
        XCTAssertEqual(trace["stoppedAt"], .string("when is false"))
        XCTAssertNil(report["resolved"])
        XCTAssertEqual(report["written"]?.objectValue?["when"], .string("$n > 10"))
    }

    func testExplainAListRow() throws {
        let report = try explain(["main/l/@b"], config: """
            { "widgets": { "l": { "type": "list", "items": [ {"n": "a"}, {"n": "b"} ], "rowId": ".n",
                                  "row": { "type": "text", "text": "{{ .n }}", "action": { "open": "https://x/{{ .n }}" } } } },
              "views": { "main": { "children": ["l"] } } }
            """)
        XCTAssertEqual(report["shown"], .bool(true))
        XCTAssertEqual(report["widget"], .string("l"))
        XCTAssertEqual(report["resolved"]?.objectValue?["text"], .string("b"))
        XCTAssertEqual(report["action"]?.objectValue?["."], .object(["n": .string("b")]))
        XCTAssertEqual(report["dependencies"]?.objectValue?["now"], .bool(false))
    }

    func testExplainUnknownTarget() throws {
        let dir = try makeTemporaryDirectory()
        let out = RenderCommands.explain(["nosuchwidget", "--data", dir.path], environment: [:], home: dir.path, platform: SourcePlatform(),
                                         client: { _, _ in throw IPCError.notRunning(path: "/nowhere") },
                                         cache: SnapshotCache(directory: dir.path))
        XCTAssertEqual(out.status, 4)
    }
}
