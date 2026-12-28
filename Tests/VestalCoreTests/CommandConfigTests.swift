import Foundation
@testable import VestalCore
import XCTest

// Which config a command answers from: one it can't read is an error, never
// the defaults, and a running instance answers only for the file it loaded.

final class CommandConfigTests: XCTestCase {
    private var dir: URL!
    private let notRunning: SourceCommands.Client = { _ in throw IPCError.notRunning(path: "/nowhere") }

    override func setUpWithError() throws {
        dir = try makeTemporaryDirectory()
    }

    private func write(_ name: String, _ text: String) throws -> String {
        let url = dir.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url.path
    }

    /// Runs `vestal <arguments>`.
    private func run(_ arguments: [String], environment: [String: String] = [:],
                     client: SourceCommands.Client? = nil) -> ConfigCommands.Output {
        let rest = Array(arguments.dropFirst())
        let platform = SourcePlatform(), home = dir.path, client = client ?? notRunning
        let cache = SnapshotCache(directory: dir.path + "/cache")
        switch arguments[0] {
        case "sources":
            return SourceCommands.sources(rest, environment: environment, home: home, client: client, cache: cache)
        case "fetch":
            return SourceCommands.fetch(rest, environment: environment, home: home, platform: platform, client: client, cache: cache)
        case "eval":
            return EvalCommand.run(rest, environment: environment, home: home, platform: platform, client: client, cache: cache)
        case "render":
            return RenderCommands.render(rest, environment: environment, home: home, platform: platform, client: client, cache: cache)
        case "explain":
            return RenderCommands.explain(rest, environment: environment, home: home, platform: platform, client: client, cache: cache)
        case "press":
            return PressCommand.run(rest, environment: environment, home: home, platform: platform, client: client)
        case "screenshot":
            return ScreenshotCommand.run(rest, environment: environment, home: home, platform: platform, client: client,
                                         renderer: { _ in 0 })
        case "capabilities":
            let host = CapabilitiesCommand.Host(os: "linux", ui: nil, screenshot: .init(false, ""),
                                                hotkey: .init(false, ""), platform: platform)
            return CapabilitiesCommand.run(rest, host: host, environment: environment, home: home, client: client)
        case "schema": return ConfigCommands.schema(rest, home: home)
        case "print-config": return ConfigCommands.printConfig(rest, environment: environment, home: home)
        case "check-config": return ConfigCommands.checkConfig(rest, environment: environment, home: home)
        default: fatalError(arguments[0])
        }
    }

    private let commands = [
        ["sources"], ["fetch", "who"], ["eval", "1+1"], ["eval", ".", "--source", "who"], ["render"], ["explain", "clock"],
        ["press", "k", "--dry-run"], ["screenshot", "x.png"], ["capabilities"], ["schema"], ["print-config"],
    ]

    func testAConfigThatCannotBeReadIsAnError() throws {
        let missing = dir.path + "/missing.json"
        let broken = try write("broken.json", "{\"version\": 1,\n \"widgets\": {")
        let list = try write("list.json", "[]")
        for command in commands {
            for (path, problem) in [(missing, "no such file"), (broken, "line 2, column "),
                                    (list, "the top level must be an object, not ")] {
                var ways = [run(command + ["--config", path])]
                if command != ["schema"] { ways.append(run(command, environment: ["VESTAL_CONFIG": path])) }
                for out in ways {
                    XCTAssertEqual(out.status, 1, "\(command) \(path)")
                    XCTAssertEqual(out.stdout, "", "\(command) \(path)")
                    XCTAssertTrue(out.stderr.hasPrefix("vestal: \(path): \(problem)"), "\(command): \(out.stderr)")
                    XCTAssertFalse(out.stderr.contains("built-in defaults"), "\(command): \(out.stderr)")
                    XCTAssertEqual(out.stderr.split(separator: "\n").count, 1, "\(command): \(out.stderr)")
                }
            }
        }
        XCTAssertEqual(run(["check-config", missing]), .init(status: 1, stdout: "\(missing): no such file\n"))
        XCTAssertEqual(run(["eval", "1", "--json", "--config", missing]).stdout,
                       #"{"error":{"kind":"config","message":"\#(missing): no such file"},"ok":false}"# + "\n")
        XCTAssertTrue(run(["fetch", "who", "--json", "--config", missing]).stderr.hasPrefix(#"{"error":"#))
    }

    func testAnUnknownViewIsNotFound() throws {
        let config = try write("c.json", #"{"views": {"focus": {"children": ["clock"]}}}"#)
        for command in [["render"], ["explain", "clock"], ["press", "k", "--dry-run"], ["screenshot", "x.png"]] {
            for environment in [[:], ["VESTAL_CONFIG": config]] {
                let out = run(command + ["--view", "focsu"] + (environment.isEmpty ? ["--config", config] : []),
                              environment: environment)
                XCTAssertEqual(out, .init(status: 4, stderr: "vestal: no view named \"focsu\"; did you mean \"focus\"? (the config has: focus, main)\n"),
                               "\(command)")
            }
        }
    }

    // MARK: A running instance

    /// A config whose `who` source, widget `w` and function `me` say `name`.
    private func config(_ name: String) throws -> String {
        let data = try write("\(name).txt", "\"\(name)\"")
        return try write("\(name).json", """
            {"functions": {"me": "\\"\(name)\\""},
             "sources": {"who": {"type": "file", "path": "\(data)", "cache": false},
                         "run": {"type": "command", "argv": ["echo", "\\"\(name)\\""], "cache": false}},
             "widgets": {"w": {"type": "text", "source": "who", "text": "{{ . }}", "action": {"copy": "{{ . }}"}, "key": "k"}},
             "views": {"main": {"children": ["w"]}}}
            """)
    }

    /// An instance that loaded `path` and answers "instance" to everything.
    private func instance(on path: String, asked: Locked<[IPCCommand]>) throws -> SourceCommands.Client {
        let model = RenderConfigModel(loaded: ConfigLoader.load(data: Data("""
            {"widgets": {"w": {"type": "text", "text": "instance"}}, "views": {"main": {"children": ["w"]}}}
            """.utf8)))
        let snapshot = RenderSession(model: model).render(data: RenderData(sources: [:]), now: Date())
        let rendered = AnyJSON.decode(try RenderJSON.encoder.encode(snapshot))
        return { request in
            asked.append(request.command)
            switch request.command {
            case .status: return .status(IPCStatus(pid: 1, version: "", visible: false, configPath: path))
            case .sources: return IPCResponse(ok: true, sources: [])
            case .render: return IPCResponse(ok: true, data: rendered)
            case .eval: return IPCResponse(ok: true, data: .object(["ok": .bool(true), "outputs": .array([.string("instance")])]))
            default: return IPCResponse(ok: true, data: .string("instance"))
            }
        }
    }

    func testTheInstanceAnswersOnlyForItsOwnFile() throws {
        let a = try config("a"), b = try config("b")
        // Found without a flag or the variable.
        try FileManager.default.createDirectory(atPath: dir.path + "/.config/vestal", withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: a, toPath: dir.path + "/.config/vestal/config.json")
        let asked = Locked<[IPCCommand]>([])
        let client = try instance(on: a, asked: asked)
        let asking: [([String], IPCCommand)] = [
            (["fetch", "who"], .fetch), (["eval", ".", "--source", "who"], .eval), (["eval", "me", "-n"], .eval),
            (["render", "--format", "text"], .render), (["sources"], .sources), (["screenshot", "x.png"], .render),
        ]
        for (command, request) in asking {
            for (flags, environment, answers) in [
                ([], [:], true), ([], ["VESTAL_CONFIG": a], true), (["--config", a], ["VESTAL_CONFIG": b], true),
                ([], ["VESTAL_CONFIG": ""], true),
                ([], ["VESTAL_CONFIG": b], false), (["--config", b], [:], false), (["--config", b], ["VESTAL_CONFIG": a], false),
            ] as [([String], [String: String], Bool)] {
                asked.mutate { $0 = [] }
                let out = run(command + flags, environment: environment, client: client)
                let label = "\(command) \(flags) \(environment)"
                XCTAssertEqual(asked.value.contains(request), answers, label)
                guard command[0] != "screenshot" else { continue }
                XCTAssertEqual(out.status, 0, "\(label): \(out.stderr)")
                if command[0] == "sources" {
                    XCTAssertEqual(out.stdout.contains("who"), !answers, label)
                } else {
                    XCTAssertEqual(out.stdout.contains("instance"), answers, "\(label): \(out.stdout)")
                    XCTAssertEqual(out.stdout.contains("b"), !answers, "\(label): \(out.stdout)")
                }
            }
        }
        // These never ask it.
        for command in [["explain", "w"], ["press", "k", "--dry-run"]] {
            asked.mutate { $0 = [] }
            let out = run(command, environment: ["VESTAL_CONFIG": a], client: client)
            XCTAssertTrue(out.stdout.contains("\"a\""), out.stdout + out.stderr)
            XCTAssertEqual(asked.value, [.status])
        }
    }

    func testAFileNamedByTheVariableIsNotADraft() throws {
        let a = try config("a"), b = try config("b")
        for client in [notRunning, try instance(on: a, asked: Locked([]))] {
            let own = run(["fetch", "run"], environment: ["VESTAL_CONFIG": b], client: client)
            XCTAssertEqual(own, .init(status: 0, stdout: "\"b\"\n"))
            XCTAssertEqual(run(["eval", ".", "--source", "run"], environment: ["VESTAL_CONFIG": b], client: client).stdout, "\"b\"\n")
            let draft = run(["fetch", "run", "--config", b], client: client)
            XCTAssertEqual(draft, .init(status: 1, stderr: "vestal: run: not loaded (draft: pass --allow-commands)\n"))
        }
    }

    func testVestalLocale() throws {
        let config = try write("c.json", #"{"widgets": {"d": {"type": "text", "text": "{{ now | fmt_localized(\"EEEE\") }}", "vars": {"day": "now | fmt_localized(\"EEEE\")"}}}, "views": {"main": {"children": ["d"]}}}"#)
        let asked = Locked<[IPCCommand]>([])
        let client = try instance(on: config, asked: asked)
        for command in [["render"], ["explain", "d"], ["eval", "now | fmt_localized(\"EEEE\")", "-n"]] {
            let out = run(command + ["--at", "2026-09-27T12:00:00Z"],
                          environment: ["VESTAL_CONFIG": config, "VESTAL_LOCALE": "fr_FR"], client: client)
            XCTAssertTrue(out.stdout.contains("dimanche"), "\(command): \(out.stdout)")
            XCTAssertFalse(out.stdout.contains("Sunday"), "\(command): \(out.stdout)")
        }
    }

    // MARK: explain and eval

    func testExplainPressesKeysAndRefusesOptionsOfRender() throws {
        let config = try write("c.json", """
            {"widgets": {"b": {"type": "text", "text": "bee"}},
             "keys": {"2": {"view": "other"}}, "views": {"main": {"children": []}, "other": {"children": ["b"]}}}
            """)
        XCTAssertTrue(run(["explain", "--press", "2", "b", "--config", config]).stdout.hasPrefix("id            other/b\n"))
        for option in [["--strict"], ["--format", "json"], ["--nope"]] {
            let out = run(["explain", "b"] + option)
            XCTAssertEqual(out.status, 2)
            XCTAssertTrue(out.stderr.hasPrefix("vestal: unknown option '\(option[0])'\nusage: vestal explain "), out.stderr)
        }
        for command in [["explain", "b"], ["press", "2", "--dry-run"]] {
            XCTAssertTrue(run(command + [config]).stderr.hasPrefix("vestal: unexpected argument '\(config)'\n"), "\(command)")
        }
    }

    func testEvalNotesTheSourcesWithoutData() throws {
        let config = try write("c.json", """
            {"sources": {"zpool": {"type": "command", "argv": ["zpool", "list"]},
                         "gone": {"type": "file", "path": "\(dir.path)/gone.json"},
                         "bad": {"type": "file", "path": "\(try write("n.json", "1"))", "transform": ".a.b"},
                         "here": {"type": "file", "path": "\(try write("h.json", "[1]"))"}}}
            """)
        let note = "zpool: not loaded (draft: pass --allow-commands)"
        func eval(_ arguments: String...) -> ConfigCommands.Output { run(["eval"] + arguments + ["--config", config]) }
        XCTAssertEqual(eval(".", "--source", "zpool"), .init(status: 0, stdout: "null\n", stderr: "vestal: \(note)\n"))
        XCTAssertEqual(eval("$sources.zpool, $sources.here", "-n"),
                       .init(status: 0, stdout: "null\n[1]\n", stderr: "vestal: \(note)\n"))
        XCTAssertEqual(eval("{{ $sources.zpool }}", "--template", "-n").stderr, "vestal: \(note)\n")
        XCTAssertEqual(eval("$meta.error", "--source", "zpool").stdout, "\"not loaded (draft: pass --allow-commands)\"\n")
        XCTAssertEqual(eval(".", "--source", "zpool", "--json").stdout,
                       #"{"ok":true,"outputs":[null],"warnings":["\#(note)"]}"# + "\n")
        XCTAssertEqual(eval(".", "--source", "here"), .init(status: 0, stdout: "[1]\n"))
        XCTAssertEqual(eval(".", "--source", "gone", "--cached").stderr, "vestal: gone: no data yet\n")
        XCTAssertTrue(eval(".", "--source", "bad").stderr.hasPrefix("vestal: bad: transform: "))
        XCTAssertEqual(eval("$sources.zpol, meta(\"her\")", "-n").stderr, """
            vestal: no source named "her"; did you mean "here"?
            vestal: no source named "zpol"; did you mean "zpool"?

            """)
        let failed = eval("tonumber", "--source", "zpool")
        XCTAssertEqual(failed.status, 3)
        XCTAssertTrue(failed.stderr.hasPrefix("vestal: \(note)\nvestal: "), failed.stderr)
    }

    @MainActor
    func testTheInstanceNotesThemToo() async throws {
        let loaded = ConfigLoader.load(data: Data(#"{"sources": {"notes": {"type": "file", "path": "/n.json"}}}"#.utf8))
        let surface = HeadlessSurface()
        let resident = Resident(loaded: loaded, runtime: AppRuntime(config: loaded.config, fetcher: FakeFetcher(), cache: nil),
                                surface: surface)
        let replies = Locked<[IPCResponse]>([])
        var request = IPCRequest(.eval, source: "notes")
        request.expression = "."
        resident.handle(request) { replies.append($0) }
        await waitUntil { replies.value.count == 1 }
        XCTAssertEqual(replies.value.first?.data?.objectValue?["warnings"], .array([.string("notes: no data yet")]))
    }

    /// The usage widget people have keeps its source and its bars.
    func testTheClaudeUsageWidget() throws {
        let config = try write("c.json", #"{"widgets": {"usage": {"type": "aiUsage", "show": ["claude"]}}, "views": {"main": {"children": ["usage"]}}}"#)
        let data = dir.appendingPathComponent("data")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        try Data(#"{"session": {"percent": 40, "resetsAt": 1790530000}, "weekly": {"percent": 70, "resetsAt": 1790900000}, "source": "api"}"#.utf8)
            .write(to: data.appendingPathComponent("claude.json"))
        let flags = ["--config", config, "--data", data.path, "--at", "2026-09-27T17:03:22Z"]
        let explained = run(["explain", "usage"] + flags)
        XCTAssertTrue(explained.stdout.contains(#""sources":["claude"]"#), explained.stdout)
        XCTAssertTrue(run(["render"] + flags).stdout.contains("40%"))
        XCTAssertEqual(run(["eval", ".session.percent", "--source", "claude"] + flags), .init(status: 0, stdout: "40\n"))
    }
}
