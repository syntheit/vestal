import Foundation
@testable import VestalCore
import XCTest

// `vestal explain` says what the render did, and `vestal render` names what it
// left out for lack of data.

final class ExplainTests: XCTestCase {
    private var dir: URL!
    private var config: String { dir.path + "/config.json" }
    private let notRunning: SourceCommands.Client = { _ in throw IPCError.notRunning(path: "/nowhere") }

    override func setUpWithError() throws {
        dir = try makeTemporaryDirectory()
    }

    private func write(_ json: String) throws { try Data(json.utf8).write(to: URL(fileURLWithPath: config)) }

    private func explain(_ target: String, _ options: String..., data: String? = nil) throws -> [String: AnyJSON] {
        let out = RenderCommands.explain([target, "--config", config, "--json", "--data", data ?? dir.path] + options,
                                         environment: ["VESTAL_LOCALE": "en_US@hours=h23"], home: dir.path, platform: SourcePlatform(),
                                         client: notRunning)
        XCTAssertEqual(out.status, 0, "\(target): \(out.stderr)")
        return try XCTUnwrap(AnyJSON.parse(Data(out.stdout.utf8)).get().objectValue)
    }

    private func render(_ options: String..., client: SourceCommands.Client? = nil) -> ConfigCommands.Output {
        RenderCommands.render(options, environment: ["VESTAL_CONFIG": config], home: dir.path, platform: SourcePlatform(),
                              client: client ?? notRunning, cache: SnapshotCache(directory: dir.path + "/cache"))
    }

    /// Every named widget of every sample: whether it is drawn, the values of
    /// its `vars` and its diagnostics are the render's. An action on each
    /// widget shows the values the render had there.
    func testEveryWidgetOfEverySampleIsAsRendered() throws {
        var drawn = 0, compared = 0
        for sample in SampleTests.library.samples {
            var top = try XCTUnwrap(AnyJSON.parse(Data(contentsOf: URL(fileURLWithPath: sample.configPath))).get().objectValue)
            top["widgets"] = .object((top["widgets"]?.objectValue ?? [:]).mapValues { widget in
                .object((widget.objectValue ?? [:]).merging(["action": .object(["copy": .string("x")])]) { own, _ in own })
            })
            try write(AnyJSON.object(top).canonicalText())
            let at = try XCTUnwrap(sample.atDate)
            let real = try FixtureRender(ConfigLoader.load(path: config), data: URL(fileURLWithPath: sample.dataPath), at: at,
                                         zone: TimeZone.current.identifier, locale: "en_US@hours=h23", allowErrors: true)
            let snapshot = real.render()
            for key in (top["widgets"]?.objectValue ?? [:]).keys {
                let label = "\(sample.name): \(key)"
                let report = try explain(key, "--at", String(at.timeIntervalSince1970), data: sample.dataPath)
                guard let id = report["id"]?.stringValue else {
                    XCTAssertEqual(report["shown"], .bool(false), label)
                    XCTAssertFalse(real.session.actions.values.contains { $0.variables["widget"] == .string(key) }, label)
                    continue
                }
                let root = snapshot.root
                let node = try root.node(withId: id) ?? root.node(withId: XCTUnwrap(report["resolved"]?.objectValue?["id"]?.stringValue ?? id))
                XCTAssertEqual(report["shown"], .bool(node != nil), label)
                XCTAssertEqual(report["resolved"], node.flatMap { RenderJSON.tree($0) }, label)
                XCTAssertEqual(report["diagnostics"]?.arrayValue?.count,
                               snapshot.diagnostics.filter { $0.id == id || $0.id?.hasPrefix(id + "/") == true }.count, label)
                guard let node else { continue }
                drawn += 1
                let variables = try XCTUnwrap(real.session.actions[node.id], label).variables
                for (name, value) in report["trace"]?.objectValue?["vars"]?.objectValue ?? [:] {
                    XCTAssertEqual(value, variables[name]?.anyJSON, "\(label): \(name)")
                    compared += 1
                }
            }
        }
        XCTAssertGreaterThan(drawn, 50)
        XCTAssertGreaterThan(compared, 50)
    }

    /// Named widgets inside a stack, a list, a switch, a hidden stack and a popup.
    private let nested = """
        { "sources": { "prs": { "type": "command", "argv": ["gh"] }, "nas": { "type": "file", "path": "/n.json" } },
          "widgets": {
            "today": { "type": "section", "title": "T", "children": ["ok", "bad", { "type": "list", "source": "prs", "items": ".", "row": "ok" }] },
            "ok": { "type": "text", "text": "{{ $a }}", "vars": { "a": "$longNameOfAVar + 1", "longNameOfAVar": "41" }, "key": "o", "action": { "open": "https://x" } },
            "bad": { "type": "text", "text": "{{ \\"n\\" | tonumber }}" },
            "rows": { "type": "list", "items": [1, 2, 3], "row": "each" }, "each": { "type": "text", "when": ". != 1", "text": "{{ . }}" },
            "choice": { "type": "switch", "on": "1", "cases": { "1": "one", "2": "two" } },
            "one": { "type": "text", "text": "1" }, "two": { "type": "text", "text": "2" },
            "gone": { "type": "stack", "when": "1 > 2", "children": ["inner"] }, "inner": { "type": "text", "text": "i" },
            "late": { "type": "text", "source": "nas", "input": ".x", "text": "x" }, "loose": { "type": "text", "text": "l" },
            "slow": { "type": "text", "source": "prs", "text": "x", "loading": { "type": "text", "text": "wait" } },
            "facts": { "type": "keyValue", "items": [{ "label": "a", "value": "1" }, { "label": "b", "source": "prs", "value": "." }] },
            "empty": { "type": "section", "title": "E", "children": [{ "type": "text", "source": "prs", "text": "x" }] },
            "seasonal": { "type": "text", "text": "s" } },
          "keys": { "p": { "popup": { "type": "stack", "children": [{ "type": "text", "text": "P" }, "late"] } } },
          "views": { "main": { "children": ["today", "rows", "choice", "gone"] },
                     "other": { "children": [{ "type": "row", "children": ["late"] }] },
                     "more": { "children": ["slow", "facts", "empty"] },
                     "off": { "enabled": "1 > 2", "children": ["seasonal"] } } }
        """

    func testAWidgetInsideAnother() throws {
        try write(nested)
        let ok = try explain("ok")
        XCTAssertEqual(ok["id"], .string("main/today/1"))
        XCTAssertEqual(ok["shown"], .bool(true))
        XCTAssertEqual(ok["resolved"]?.objectValue?["text"], .string("42"))
        XCTAssertEqual(ok["trace"]?.objectValue?["vars"], .object(["a": .int(42), "longNameOfAVar": .int(41)]))
        XCTAssertEqual(ok["key"], .string("o"))
        XCTAssertNotNil(ok["action"])
        XCTAssertEqual(ok["dependencies"], .object(["sources": .array([.string("prs")]), "now": .bool(false)]))
        XCTAssertEqual(try explain("bad")["diagnostics"]?.arrayValue?.count, 1)
        XCTAssertEqual(try explain("today")["diagnostics"]?.arrayValue?.count, 1)
        let each = try explain("each")
        // The first that is drawn.
        XCTAssertEqual(each["id"], .string("main/rows/@1"))
        XCTAssertEqual(each["places"], .int(3))
        let choice = try explain("choice")
        XCTAssertEqual(choice["shown"], .bool(true))
        XCTAssertEqual(choice["resolved"]?.objectValue?["id"], .string("main/choice/=1"))

        // Not the text drawn in its place while it has no data.
        let slow = try explain("more/slow", "--view", "more")
        XCTAssertEqual(slow["shown"], .bool(true))
        XCTAssertEqual(slow["trace"]?.objectValue?["source"], .string("prs"))

        let text = RenderCommands.explain(["ok", "--config", config, "--data", dir.path], environment: [:], home: dir.path,
                                          platform: SourcePlatform(), client: notRunning).stdout
        XCTAssertTrue(text.contains("\nvars.longNameOfAVar 41\n"), text)
        XCTAssertFalse(text.contains("\nwritten"), text)
        XCTAssertTrue(text.hasSuffix("\n(--json adds the widget as written, its templates expanded.)\n"), text)
    }

    func testWhyAWidgetIsNotReached() throws {
        try write(nested)
        func reason(_ target: String, view: String = "main") throws -> String? {
            let report = try explain(target, "--view", view)
            XCTAssertEqual(report["shown"], .bool(false), target)
            return report["trace"]?.objectValue?["stoppedAt"]?.stringValue
        }
        XCTAssertEqual(try reason("inner"), "it is in main/gone, hidden: when is false")
        XCTAssertEqual(try reason("two"), "it is in main/choice, which doesn't draw it now")
        XCTAssertEqual(try reason("late"), #"it is not in view "main" but in "other": give that with --view"#)
        XCTAssertEqual(try reason("loose"), "it is in no view that is on; if a popup has it, open that with --press")
        XCTAssertEqual(try reason("seasonal", view: "off"), #"it is only in view "off", not enabled now"#)
        XCTAssertEqual(try reason("more/facts/1", view: "more"), "source prs: no fixture (prs.json)")
        XCTAssertEqual(try reason("empty", view: "more"),
                       "nothing to draw: no rows, no matching case, or everything in it (or around it) is hidden")
        XCTAssertEqual(try reason("main/today/3"), #"source "prs" has no data yet (loading: hide)"#)
        XCTAssertNil(try explain("inner")["id"])
        XCTAssertEqual(try explain("late", "--view", "other")["id"], .string("other/0/0"))

        try write(#"""
            { "widgets": { "one": { "type": "text", "text": "1" }, "wrong": { "type": "txt" } },
              "views": { "main": { "enabled": "1 > 2", "children": ["one", "wrong"] } } }
            """#)
        XCTAssertEqual(try reason("one"), #"it is only in view "main", not enabled now"#)
        XCTAssertEqual(try reason("wrong"), #"unknown widget type "txt""#)
    }

    func testRenderNamesWhatHasNoData() throws {
        try write(nested)
        let draft = render("--config", config)
        XCTAssertTrue(draft.stdout.hasSuffix("""
            hidden: main/today/3, source prs: not loaded (draft: pass --allow-commands)
            diagnostics: 1
              error expr-runtime [main/today/2] text: Invalid numeric literal at EOF at line 1, column 1 (while parsing 'n')

            """), draft.stdout)
        XCTAssertFalse(draft.stdout.contains("main/gone"))
        let more = render("--config", config, "--view", "more").stdout
        XCTAssertTrue(more.contains("\nhidden: more/facts/1, source prs: not loaded (draft: pass --allow-commands)\n"), more)

        try Data("offline\n".utf8).write(to: dir.appendingPathComponent("nas.error"))
        let failed = render("--data", dir.path, "--view", "other")
        XCTAssertTrue(failed.stdout.hasSuffix("hidden: other/0/0, source nas: offline\ndiagnostics: 0\n"), failed.stdout)
        XCTAssertEqual(render("--data", dir.path, "--view", "other", "--strict").status, 0)
        let popup = render("--data", dir.path, "--press", "p").stdout
        XCTAssertTrue(popup.contains("\nhidden: popup/0/1, source nas: offline\n"), popup)

        let json = try AnyJSON.parse(Data(render("--data", dir.path, "--view", "other", "--json").stdout.utf8)).get()
        XCTAssertEqual(json.objectValue?["hidden"],
                       .array([.object(["id": .string("other/0/0"), "source": .string("nas"), "reason": .string("offline")])]))
        XCTAssertEqual(json.decoded(as: RenderSnapshot.self)?.root.id, "other")

        let text = render("--data", dir.path, "--view", "other", "--format", "text")
        XCTAssertFalse(text.stdout.contains("hidden"))
        XCTAssertEqual(text.stderr, "hidden: other/0/0, source nas: offline\ndiagnostics: 0\n")
    }

    /// The running instance says what it hid, with why its fetch failed.
    @MainActor
    func testTheInstanceNamesThemToo() async throws {
        try write(nested)
        let loaded = ConfigLoader.load(path: config)
        let resident = Resident(loaded: loaded, runtime: AppRuntime(config: loaded.config, fetcher: FakeFetcher(), cache: nil),
                                surface: HeadlessSurface())
        let replies = Locked<[IPCResponse]>([])
        resident.handle(IPCRequest(.render, view: "other")) { replies.append($0) }
        await waitUntil { replies.value.count == 1 }
        let reply = try XCTUnwrap(replies.value.first)
        XCTAssertEqual(reply.hidden, [HiddenWidget(id: "other/0/0", source: "nas")])
        XCTAssertNil(reply.data?.objectValue?["hidden"])

        let status = IPCResponse.status(IPCStatus(pid: 1, version: "", visible: false, configPath: config))
        let out = render("--view", "other") { request in
            switch request.command {
            case .status: status
            case .fetch: .failure("offline")
            default: reply
            }
        }
        XCTAssertTrue(out.stdout.hasSuffix("hidden: other/0/0, source nas: offline\ndiagnostics: 0\n"), out.stdout + out.stderr)
    }
}
