import Foundation
@testable import VestalCore
import XCTest

// What the one-shot commands load: the sources their render read, wherever
// those turn up; fixtures; and `render --record`.

final class RenderLoaderTests: XCTestCase {
    private var dir: URL!
    private let notRunning: SourceCommands.Client = { _ in throw IPCError.notRunning(path: "/nowhere") }

    override func setUpWithError() throws {
        dir = try makeTemporaryDirectory()
    }

    private func write(_ name: String, _ text: String) throws -> String {
        let url = dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url.path
    }

    /// Runs `vestal <arguments>` on the user's own config, the file `config`.
    private func run(_ arguments: [String], _ config: String, environment: [String: String] = [:],
                     client: SourceCommands.Client? = nil) -> ConfigCommands.Output {
        let rest = Array(arguments.dropFirst()), client = client ?? notRunning
        let environment = environment.merging(["VESTAL_CONFIG": config]) { own, _ in own }
        let home = dir.path, platform = SourcePlatform(), cache = SnapshotCache(directory: dir.path + "/cache")
        switch arguments[0] {
        case "render": return RenderCommands.render(rest, environment: environment, home: home, platform: platform, client: client, cache: cache)
        case "explain": return RenderCommands.explain(rest, environment: environment, home: home, platform: platform, client: client, cache: cache)
        case "eval": return EvalCommand.run(rest, environment: environment, home: home, platform: platform, client: client, cache: cache)
        case "press": return PressCommand.run(rest, environment: environment, home: home, platform: platform, client: client)
        default: return ScreenshotCommand.run(rest, environment: environment, home: home, platform: platform, client: client,
                                              renderer: drawsNothing)
        }
    }

    /// A `command` source that prints `json` and adds its name to `ran`.
    private func command(_ name: String, _ json: String) -> String {
        #""\#(name)": { "type": "command", "cache": false, "argv": ["sh", "-c", "echo \#(name) >> \#(dir.path)/ran; echo '\#(json)'"] }"#
    }

    private var ran: [String] {
        (try? String(contentsOfFile: dir.path + "/ran", encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
    }

    /// `names` as sources that print their place, each drawn inside the one before.
    private func nested(_ names: [String]) throws -> String {
        let widget = names.reversed().reduce(#"{ "type": "text", "text": "end" }"#) { inner, name in
            #"{ "type": "stack", "source": "\#(name)", "children": [{ "type": "text", "text": "\#(name) {{ . }}" }, \#(inner)] }"#
        }
        let sources = (names + ["undrawn"]).enumerated().map { command($1, "\($0)") }.joined(separator: ",\n")
        return try write("nested.json", """
            { "sources": { \(sources) },
              "views": { "main": { "children": [\(widget), { "type": "stack", "when": "false", "children": [{ "type": "text", "source": "undrawn", "text": "x" }] }] } } }
            """)
    }

    // MARK: What is loaded

    func testASourceUnderAnotherLoads() throws {
        let config = try nested(["a", "b", "c", "d"])
        let out = run(["render"], config)
        XCTAssertTrue(out.stdout.contains(#"text "d 3""#), out.stdout)
        XCTAssertEqual(out.stderr, "")
        XCTAssertEqual(ran, ["a", "b", "c", "d"], "each once, in turn, and nothing that isn't drawn")
    }

    func testItGivesUpAfterFourRounds() throws {
        let out = run(["render"], try nested(["a", "b", "c", "d", "e", "f"]))
        XCTAssertTrue(out.stdout.contains(#"text "d 3""#), out.stdout)
        XCTAssertFalse(out.stdout.contains(#"text "e"#))
        XCTAssertEqual(out.stderr, "vestal: e: not loaded: only read after 4 rounds of fetches\n")
    }

    func testAViewAKeyOpensHasItsData() throws {
        let config = try write("c.json", """
            { "sources": { \(command("a", "1")), \(command("b", "2")) }, "keys": { "2": { "view": "two" } },
              "views": { "main": { "children": [{ "type": "text", "source": "a", "text": "a {{ . }}" }] },
                         "two": { "children": [{ "type": "text", "source": "b", "text": "b {{ . }}" }] } } }
            """)
        XCTAssertTrue(run(["render", "--press", "2"], config).stdout.contains(#"text "b 2""#))
        XCTAssertEqual(run(["render"], config).stderr, "")
        XCTAssertEqual(ran.filter { $0 == "b" }.count, 1)
        // `explain` of a widget that isn't in the view.
        let other = try write("d.json", """
            { "sources": { \(command("a", "1")) }, "widgets": { "w": { "type": "text", "source": "a", "text": "x" } },
              "views": { "main": { "children": [] } } }
            """)
        XCTAssertTrue(run(["explain", "w"], other).stdout.contains(#""loaded":true"#))
    }

    func testAskingForEveryNameLoadsNothing() throws {
        let config = try write("c.json", """
            { "sources": { \(command("a", "1")) },
              "views": { "main": { "children": [{ "type": "text", "text": "{{ $sources | keys | map(meta(.).ok) | length > 0 }}" }] } } }
            """)
        let out = run(["render"], config)
        XCTAssertTrue(out.stdout.contains(#"text "true""#), out.stdout)
        XCTAssertEqual(ran, [])
        XCTAssertEqual(out.stderr, "")
    }

    /// The list of failing sources reads none, so what a hidden widget would
    /// read stays unread.
    func testTheListOfFailingSourcesLoadsNothing() throws {
        let config = try write("c.json", """
            { "sources": { \(command("gate", #"{\"on\": false}"#)), \(command("slow", "1")) },
              "widgets": { "w": { "type": "stack", "source": "gate", "when": ".on", "children": [{ "type": "text", "source": "slow", "text": "x" }] } },
              "views": { "main": { "children": ["w", "sourceProblems"] } } }
            """)
        XCTAssertEqual(run(["render"], config).stderr, "")
        XCTAssertEqual(ran, ["gate"])
        XCTAssertEqual(run(["eval", "problems"], config), .init(status: 0, stdout: "[]\n"))
        XCTAssertEqual(ran, ["gate"])
    }

    func testANameTheScanCantSeeLoads() throws {
        for expression in [#"[\"a\"] | map(meta(.).ok)"#, #"\"a\" as $n | [meta($n).ok]"#] {
            let config = try write("c.json", """
                { "sources": { \(command("a", "1")), \(command("b", "2")) },
                  "views": { "main": { "children": [{ "type": "text", "text": "{{ \(expression) }}" }] } } }
                """)
            XCTAssertTrue(run(["render"], config).stdout.contains(#"text "[true]""#), expression)
        }
        XCTAssertEqual(ran, ["a", "a"])
    }

    func testAWidgetThatAsksForEveryNameLeavesTheOthersTheirs() throws {
        let config = try write("c.json", """
            { "sources": { \(command("a", "1")), \(command("b", "2")) },
              "views": { "main": { "children": [{ "type": "text", "text": "{{ [\\"a\\"] | map(meta(.).ok) }}" },
                                                { "type": "text", "text": "{{ $sources | keys | length > 0 }}" }] } } }
            """)
        XCTAssertTrue(run(["render"], config).stdout.contains(#"text "[true]""#))
        XCTAssertEqual(ran, ["a"])
    }

    func testEvalLoadsAComputedName() throws {
        let others = #""claude": null, "codex": null, "system": null, "media": null, "calendar": null, "weather": null"#
        let config = try write("c.json", #"{ "sources": { \#(others), \#(command("a", "1")), \#(command("b", "2")) } }"#)
        XCTAssertEqual(run(["eval", #"["a"] | map(meta(.).ok)"#], config), .init(status: 0, stdout: "[true]\n"))
        XCTAssertEqual(ran, ["a"])
        // The name may be any source's.
        XCTAssertEqual(run(["eval", #""a" as $n | $sources[$n]"#], config), .init(status: 0, stdout: "1\n"))
        XCTAssertEqual(ran.sorted(), ["a", "a", "b"])
        XCTAssertEqual(run(["eval", #"["a"] | map(meta(.).ok)"#, "--cached"], config),
                       .init(status: 0, stdout: "[false]\n", stderr: "vestal: a: no data yet\n"))
    }

    func testEveryRoundPressesTheKeysAnew() throws {
        let popup = #"{ "type": "stack", "source": "b", "children": [{ "type": "text", "text": "b {{ . }}" }, { "type": "text", "source": "c", "text": "c {{ . }}" }] }"#
        let config = try write("c.json", """
            { "sources": { \(command("a", #"\"two\""#)), \(command("b", "2")), \(command("c", "3")) },
              "keys": { "o": { "popup": \(popup) }, "v": { "view": "{{ $sources.a }}" } },
              "views": { "main": { "children": [{ "type": "text", "source": "b", "text": "b" }] }, "two": { "children": [{ "type": "text", "text": "second view" }] },
                         "empty": { "children": [] } } }
            """)
        let opened = run(["render", "--view", "empty", "--press", "o"], config)
        XCTAssertTrue(opened.stdout.contains(#"text "c 3""#), opened.stdout + opened.stderr)
        // Pressed a second time, this key closes the popup it opened.
        let info = run(["render", "--press", "alt+i"], config)
        XCTAssertTrue(info.stdout.contains(#"text "VESTAL""#), info.stdout + info.stderr)
        XCTAssertEqual(ran, ["b", "c", "b"])
        // What the action itself reads.
        let moved = run(["render", "--view", "empty", "--press", "v"], config)
        XCTAssertTrue(moved.stdout.contains(#"text "second view""#), moved.stdout + moved.stderr)
        XCTAssertEqual(ran.last, "a")
    }

    func testADryPressLoadsWhatItsActionReads() throws {
        let config = try write("c.json", """
            { "sources": { "claude": null, "codex": null, "system": null, "media": null, "calendar": null, "weather": null,
                           "url": { "type": "file", "path": "\(try write("url.txt", "https://a.example"))", "parse": "raw" }, \(command("a", "1")) },
              "keys": { "o": { "open": "{{ $sources.url }}" }, "c": { "copy": "{{ $sources.a }}" },
                        "n": { "copy": "{{ \\"url\\" as $n | $sources[$n] }}" }, "k": { "copy": "{{ $sources | keys | length }}" } }, "views": { "main": { "children": [] } } }
            """)
        XCTAssertTrue(run(["press", "o", "--dry-run"], config).stdout.contains("does: open https://a.example"))
        XCTAssertEqual(run(["press", "c", "--dry-run"], config).stderr, "vestal: a: not loaded (a dry run runs no commands)\n")
        // By a computed name; and asking for every name takes none.
        XCTAssertEqual(run(["press", "n", "--dry-run"], config).stdout.components(separatedBy: "\n").dropLast().last, #"does: copy "https://a.example""#)
        XCTAssertEqual(run(["press", "n", "--dry-run"], config).stderr, "vestal: a: not loaded (a dry run runs no commands)\n")
        XCTAssertEqual(run(["press", "k", "--dry-run"], config).stderr, "")
        XCTAssertEqual(ran, [])
    }

    func testPressingTheKeysThatSelectAndList() throws {
        let config = try write("c.json", #"{ "views": { "main": { "children": [{ "type": "text", "text": "a", "action": { "copy": "a" } }] } } }"#)
        XCTAssertTrue(run(["press", "down", "--dry-run"], config).stdout.contains("does: select main/0"))
        XCTAssertTrue(run(["press", "?", "--dry-run"], config).stdout.contains("does: open the list of keys"))
        XCTAssertFalse(run(["render", "--json"], config).stdout.contains("accent@0.25"))
        XCTAssertTrue(run(["render", "--json", "--press", "down"], config).stdout.contains("accent@0.25"))
    }

    func testASlowSourceEndsAtTheTimeout() throws {
        let config = try write("c.json", """
            { "sources": { \(command("a", "1")), "slow": { "type": "command", "argv": ["sleep", "30"], "timeout": "1m" } },
              "widgets": { "w": { "type": "stack", "source": "a", "children": [{ "type": "text", "text": "a {{ . }}" }, { "type": "text", "source": "slow", "text": "x" }] } },
              "views": { "main": { "children": ["w"] } } }
            """)
        for command in [["render"], ["screenshot", dir.path + "/x.png"], ["explain", "w"]] {
            let start = Date()
            let out = run(command + ["--timeout", "2s"], config)
            XCTAssertEqual(out.status, 0, "\(command): \(out.stderr)")
            XCTAssertLessThan(Date().timeIntervalSince(start), 10)
            XCTAssertEqual(out.stderr, "vestal: slow: not loaded within 2s\n", "\(command)")
        }
    }

    func testAllRoundsShareOneDeadline() throws {
        func slow(_ name: String) -> String { #""\#(name)": { "type": "command", "cache": false, "argv": ["sh", "-c", "sleep 1.8; echo 1"] }"# }
        let config = try write("c.json", """
            { "sources": { \(slow("a")), \(slow("b")) },
              "views": { "main": { "children": [{ "type": "stack", "source": "a", "children": [{ "type": "text", "text": "a {{ . }}" }, { "type": "text", "source": "b", "text": "b {{ . }}" }] }] } } }
            """)
        let out = run(["render", "--timeout", "3s"], config)
        XCTAssertTrue(out.stdout.contains(#"text "a 1""#), out.stdout)
        XCTAssertEqual(out.stderr, "vestal: b: not loaded within 3s\n")
    }

    // MARK: A running instance

    /// A running instance of `config`, which it reads from `fetcher`, and the
    /// requests made to it.
    @MainActor
    private func instance(_ config: String, _ fetcher: FakeFetcher, hidden: Bool = false) -> (client: SourceCommands.Client, asked: Locked<[String]>, Resident) {
        let loaded = ConfigLoader.load(path: config)
        let resident = Resident(loaded: loaded, runtime: AppRuntime(config: loaded.config, fetcher: fetcher, cache: nil), surface: HeadlessSurface())
        resident.start(hidden: hidden)
        let asked = Locked<[String]>([])
        let client: SourceCommands.Client = { request in
            if request.command != .status { asked.append(([request.command.rawValue] + [request.source].compactMap { $0 }).joined(separator: " ")) }
            let done = DispatchSemaphore(value: 0), reply = Locked<[IPCResponse]>([])
            DispatchQueue.main.async {
                MainActor.assumeIsolated { resident.handle(request) { reply.append($0); done.signal() } }
            }
            guard done.wait(timeout: .now() + 15) == .success else { throw IPCError.timedOut(seconds: 15) }
            return reply.value[0]
        }
        return (client, asked, resident)
    }

    @MainActor
    func testTheInstanceFetchesWhatAnotherViewReads() async throws {
        let config = try write("c.json", """
            { "sources": { "one": { "type": "command", "argv": ["one"], "when": "visible" }, "two": { "type": "command", "argv": ["two"], "when": "visible" },
                           "three": { "type": "command", "argv": ["three"], "when": "visible" }, "slow": { "type": "command", "argv": ["slow"], "when": "visible" } },
              "views": { "main": { "children": [{ "type": "text", "source": "one", "text": "1" }] },
                         "two": { "children": [{ "type": "stack", "source": "two", "children": [{ "type": "text", "source": "three", "text": "x {{ .x }}" }] }] },
                         "slow": { "children": [{ "type": "text", "source": "slow", "text": "x" }] } } }
            """)
        let fetcher = FakeFetcher()
        for name in ["one", "two", "three"] { fetcher.reply(name, .data(#"{ "x": "\#(name)" }"#)) }
        fetcher.reply("slow", .hold)
        let (client, asked, resident) = instance(config, fetcher)
        defer { resident.shutdown() }
        func ask(_ arguments: String...) async -> ConfigCommands.Output {
            asked.mutate { $0 = [] }
            return await Task.detached { [self] in run(arguments, config, client: client) }.value
        }
        let out = await ask("render", "--view", "two")
        XCTAssertTrue(out.stdout.contains(#"text "x three""#), out.stdout + out.stderr)
        XCTAssertEqual(out.stderr, "")
        XCTAssertEqual(asked.value, ["render", "fetch two", "render", "fetch three", "render"])
        XCTAssertEqual(resident.engine.view, "main", "the dashboard stays where it was")

        let again = await ask("render", "--view", "two")
        XCTAssertEqual(again.stdout, out.stdout)
        XCTAssertEqual(asked.value, ["render"], "it has the data now")

        let slow = await ask("render", "--view", "slow", "--timeout", "1s")
        XCTAssertEqual(slow.stderr, "vestal: slow: not loaded within 1s\n")
        XCTAssertEqual(asked.value, ["render", "fetch slow", "render"])
        let offline = await ask("render", "--view", "slow", "--no-network")
        XCTAssertEqual(offline.stderr, "vestal: slow: no data yet\n")
        XCTAssertEqual(asked.value, ["render"])
    }

    @MainActor
    func testTheInstanceFetchesWhatEvalReads() async throws {
        let config = try write("c.json", #"{ "sources": { "hn": { "type": "command", "argv": ["hn"], "when": "visible" }, "b": { "type": "command", "argv": ["b"], "when": "visible" } }, "views": { "main": { "children": ["clock"] } } }"#)
        let fetcher = FakeFetcher()
        fetcher.reply("hn", .data("[7]"))
        fetcher.reply("b", .data("1"))
        let (client, asked, resident) = instance(config, fetcher)
        defer { resident.shutdown() }
        let out = await Task.detached { [self] in run(["eval", "length", "--source", "hn"], config, client: client) }.value
        XCTAssertEqual(out, .init(status: 0, stdout: "1\n"))
        XCTAssertEqual(asked.value, ["eval hn", "fetch hn", "eval hn"])
        let named = await Task.detached { [self] in run(["eval", #"["b"] | map(meta(.).ok)"#], config, client: client) }.value
        XCTAssertEqual(named, .init(status: 0, stdout: "[true]\n"))
    }

    /// Hidden, the instance fetches the `always` copy of `system`, not `system` itself.
    @MainActor
    func testFollowWhileHidden() async throws {
        let config = try write("c.json", #"{ "sources": { "stats": { "type": "system", "when": "always", "refresh": "1s" } } }"#)
        let (client, asked, resident) = instance(config, FakeFetcher(), hidden: true)
        defer { resident.shutdown() }
        func follow(_ source: String, lines: Int) async -> [ConfigCommands.Output] {
            await Task.detached { [environment = ["VESTAL_CONFIG": config], home = dir.path] in
                var turns: [ConfigCommands.Output] = []
                let deadline = Date().addingTimeInterval(20)
                _ = EvalCommand.run([".n", "--source", source, "--follow"], environment: environment, home: home, platform: SourcePlatform(), client: client,
                                    write: { turns.append($0) }, pause: { _ in
                    Thread.sleep(forTimeInterval: 0.1)
                    return turns.filter { !$0.stdout.isEmpty }.count < lines && turns.count < 200 && Date() < deadline
                })
                return turns
            }.value
        }
        let stats = await follow("stats", lines: 3)
        XCTAssertEqual(stats.filter { !$0.stdout.isEmpty }.count, 3)
        XCTAssertEqual(Set(stats.map(\.stdout)).count, 4, "each line is another value")
        XCTAssertEqual(stats.map(\.stderr).joined(), "")
        let system = await follow("system", lines: 1)
        XCTAssertEqual(system.count, 1)
        XCTAssertTrue(system[0].stderr.hasPrefix("vestal: fetched only while the dashboard is shown: system. "), system[0].stderr)
        XCTAssertEqual(asked.value.filter { $0.hasPrefix("fetch") }, ["fetch system"])
    }

    func testEvalSaysWhyTheInstanceHasNoData() throws {
        let config = try write("c.json", #"{ "sources": { "hn": { "type": "command", "argv": ["hn"] } } }"#)
        let answer = json(#"{ "ok": true, "outputs": [null], "warnings": ["hn: no data yet", "no source named \"x\""] }"#)
        let out = run(["eval", ".", "--source", "hn"], config) { request in
            switch request.command {
            case .eval: return IPCResponse(ok: true, data: answer, missing: ["hn"])
            case .fetch: return IPCResponse(ok: false, error: "hn: exited with 1")
            default: return .status(IPCStatus(pid: 1, version: "", visible: false, configPath: config))
            }
        }
        XCTAssertEqual(out, .init(status: 0, stdout: "null\n", stderr: "vestal: hn: exited with 1\nvestal: no source named \"x\"\n"))
    }

    // MARK: Fixtures

    func testAMissingFolderIsAnError() throws {
        let config = try nested(["a"]), missing = dir.path + "/missing"
        for command in [["render"], ["explain", "x"], ["eval", "1", "-n"], ["press", "o", "--dry-run"], ["screenshot", "x.png"]] {
            for path in [missing, config] {
                XCTAssertEqual(run(command + ["--data", path], config),
                               .init(status: 1, stderr: "vestal: --data: no such folder: \(path)\n"), "\(command)")
            }
        }
    }

    func testEachMissingFixtureIsNamed() throws {
        let config = try write("c.json", """
            { "sources": { "raw": { "type": "file", "path": "/r", "parse": "raw" }, "bad": { "type": "file", "path": "/b" } },
              "widgets": { "box": { "type": "containers" }, "usage": { "type": "aiUsage", "show": ["claude"] },
                           "raw": { "type": "text", "source": "raw", "text": "raw {{ . }}" }, "bad": { "type": "text", "source": "bad", "text": "x" },
                           "own": { "type": "text", "source": { "type": "file", "path": "/o" }, "text": "x" } },
              "views": { "main": { "children": ["box", "usage", "raw", "bad", "own"] } } }
            """)
        _ = try write("data/bad.error", "HTTP 500")
        func render() -> ConfigCommands.Output { run(["render", "--data", dir.path + "/data"], config) }
        func notes() -> [String] {
            render().stderr.replacingOccurrences(of: "inline:[0-9a-f]{8}", with: "inline:#", options: .regularExpression)
                .split(separator: "\n").map(String.init).sorted()
        }
        XCTAssertEqual(notes(), [
            "vestal: claude: no fixture (claude.json)",
            "vestal: inline:# (main/box): no fixture (inline:#.txt or dockerPs.txt or command.txt)",
            "vestal: inline:# (main/own): no fixture (inline:#.json or file.json)",
            "vestal: raw: no fixture (raw.txt)",
        ])
        XCTAssertEqual(run(["eval", ".", "--source", "raw", "--data", dir.path + "/data"], config).stderr, "vestal: raw: no fixture (raw.txt)\n")
        let samples = Fixture.repository("Resources/samples/containers/data").path
        func copy(_ name: String) throws { _ = try write("data/" + name, String(contentsOfFile: "\(samples)/\(name)", encoding: .utf8)) }
        // The next one is read once the first is there.
        try copy("dockerPs.txt")
        XCTAssertTrue(notes().contains("vestal: inline:# (main/box): no fixture (inline:#.txt or dockerStats.txt or command.txt)"), "\(notes())")
        try copy("dockerStats.txt")
        XCTAssertFalse(notes().contains { $0.contains("main/box") }, "\(notes())")
        XCTAssertTrue(render().stdout.contains("[main/box/"), render().stdout)
        XCTAssertEqual(ran, [])
    }

    func testAFixtureIsNamedAfterTheTemplateTheConfigUses() throws {
        let config = try write("c.json", """
            { "templates": { "nasPs": { "source": { "type": "dockerPs" } } },
              "views": { "main": { "children": [{ "type": "text", "source": { "type": "nasPs" }, "text": "{{ . }}" }] } } }
            """)
        _ = try write("data/nasPs.txt", "from the fixture")
        XCTAssertTrue(run(["render", "--data", dir.path + "/data"], config).stdout.contains("from the fixture"))
    }

    func testFixturesAreReadOnce() throws {
        let model = RenderConfigModel(loaded: ConfigLoader.load(path: try nested(["a", "b"])))
        let loader = RenderLoader(model: model, mode: .fixtures(dir.path), now: Date())
        var evaluations = 0
        loader.settle { _ in evaluations += 1; return ((), ["a"]) }
        XCTAssertEqual(evaluations, 1)
        XCTAssertEqual(loader.missing, ["a": "no fixture (a.json)"])
    }

    // MARK: Recording

    private func mode(_ path: String) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int)
    }

    func testARecordingRendersTheSame() throws {
        let secret = #"to"k/en\1234"#, number = "987654321"
        let token = try write("token", secret + "\n")
        let answer = try write("answer.json", #"""
            { "said": "you sent to\"k/en\\1234", "to\"k\/en\\1234": [987654321, 1.5], "n": 12, "text": "a\nb" }
            """#)
        let config = try write("c.json", """
            { "secrets": { "t": { "file": "\(token)" }, "n": { "command": ["echo", "\(number)"] } },
              "sources": { "api": { "type": "command", "argv": ["cat", "\(answer)"], "transform": ". + {m: (.n * 2)}" },
                           "log": { "type": "command", "argv": ["echo", "it is \(number)"], "parse": "raw" },
                           "a/b": { "type": "command", "argv": ["echo", "[1, 2]"] },
                           "down": { "type": "command", "argv": ["false"] }, "undrawn": { "type": "command", "argv": ["echo", "1"] } },
              "views": { "main": { "children": [
                { "type": "text", "source": "api", "text": "{{ .m }} {{ .text }} {{ now | fmt_time(\\"HH:mm:ss\\") }}" },
                { "type": "text", "source": "log", "text": "log" }, { "type": "text", "source": "a/b", "text": "{{ length }}" },
                { "type": "text", "source": "down", "loading": "show", "text": "{{ $meta.error }}" }] } } }
            """)
        let folder = dir.path + "/recorded"
        let live = run(["render", "--record", folder], config)
        XCTAssertEqual(live.status, 0, live.stderr)
        XCTAssertTrue(live.stderr.contains("recorded 4 sources"), live.stderr)
        XCTAssertTrue(live.stderr.contains("real data"), live.stderr)

        let files = try FileManager.default.contentsOfDirectory(atPath: folder).sorted()
        XCTAssertEqual(files, ["a_b.json", "api.json", "down.error", "log.txt"])
        XCTAssertEqual(try mode(folder), 0o700)
        for file in files {
            XCTAssertEqual(try mode("\(folder)/\(file)"), 0o600, file)
            let text = try String(contentsOfFile: "\(folder)/\(file)", encoding: .utf8)
            for value in [secret, number, #"to\"k/en"#, #"to\"k\/en"#] { XCTAssertFalse(text.contains(value), "\(file): \(text)") }
        }
        XCTAssertEqual(AnyJSON.decode(try Data(contentsOf: URL(fileURLWithPath: folder + "/api.json"))),
                       json(#"{ "said": "you sent <secret>", "<secret>": ["<secret>", 1.5], "n": 12, "text": "a\nb" }"#))

        let words = live.stderr.split(whereSeparator: \.isWhitespace).map(String.init)
        let at = words[try XCTUnwrap(words.lastIndex(of: "--at")) + 1]
        let replayed = run(["render", "--data", folder, "--at", at], config)
        XCTAssertEqual(replayed, .init(status: 0, stdout: live.stdout))
        XCTAssertTrue(live.stdout.contains(#"text "24 a"#), live.stdout)
    }

    func testARecordingHasItsHistories() throws {
        let config = try write("c.json", """
            { "sources": { "s": { "type": "command", "argv": ["echo", "3"], "refresh": "1m", "history": { "n": { "value": "." } } } },
              "views": { "main": { "children": [{ "type": "sparkline", "source": "s", "values": "$history.s.n" }] } } }
            """)
        let at = 1_790_528_602.0
        let store = HistoryStore(cache: SnapshotCache(directory: dir.path + "/cache"))
        store.configure(source: "s", specs: ["n": HistorySpec(value: ".")], refresh: 60)
        for (index, value) in [1.0, 2.5, 3].enumerated() { _ = store.append(source: "s", name: "n", value: value, at: Date(timeIntervalSince1970: at - Double(2 - index) * 60)) }
        store.save("s")
        SnapshotCache.flush()
        let folder = dir.path + "/recorded"
        let live = run(["render", "--at", "\(Int(at))", "--record", folder], config)
        XCTAssertEqual(try String(contentsOfFile: folder + "/s.history.json", encoding: .utf8), #"{"n":[1,2.5,3]}"#)
        XCTAssertEqual(run(["render", "--at", "\(Int(at))", "--data", folder], config).stdout, live.stdout)
    }

    func testASecretInAHistoryIsNotRecorded() throws {
        let config = try write("c.json", """
            { "secrets": { "n": { "file": "\(try write("number", "987654321"))" } },
              "sources": { "s": { "type": "command", "argv": ["echo", "3"], "history": { "n": { "value": "." } } } },
              "views": { "main": { "children": [{ "type": "sparkline", "source": "s", "values": "$history.s.n" }] } } }
            """)
        let store = HistoryStore(cache: SnapshotCache(directory: dir.path + "/cache"))
        store.configure(source: "s", specs: ["n": HistorySpec(value: ".")], refresh: 60)
        _ = store.append(source: "s", name: "n", value: 987_654_321, at: Date())
        store.save("s")
        SnapshotCache.flush()
        let folder = dir.path + "/recorded"
        let out = run(["render", "--record", folder], config)
        XCTAssertTrue(out.stderr.contains("vestal: s.history.json left out: a secret could not be taken out of it\n"), out.stderr)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), ["s.json"])
    }

    func testARecordingNeedsAFolderOfItsOwn() throws {
        let config = try nested(["a"])
        let target = dir.appendingPathComponent("target"), link = dir.path + "/link", dangling = dir.path + "/dangling"
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target.path)
        try FileManager.default.createSymbolicLink(atPath: dangling, withDestinationPath: dir.path + "/elsewhere")
        for path in [target.path, link, link + "/", dangling, dangling + "/"] {
            let out = run(["render", "--record", path], config)
            XCTAssertEqual(out.status, 1, path)
            XCTAssertTrue(out.stderr.contains("exists; give a new folder"), out.stderr)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path + "/elsewhere"))
        for arguments in [["render", "--record"], ["render", "--record", "x", "--data", target.path], ["render", "--record", "x", "--cached"],
                          ["explain", "w", "--record", "x"], ["press", "o", "--dry-run", "--record", "x"]] {
            XCTAssertEqual(run(arguments, config).status, 2, "\(arguments)")
        }
    }
}
