import Foundation
@testable import VestalCore
import XCTest

/// What `vestal` does with its arguments (VestalCore's `CLI`), with a
/// scripted client in place of the socket.
final class CLITests: XCTestCase {
    // MARK: Parsing

    func testParse() {
        XCTAssertEqual(CLI.parse([]), .command(.start(hidden: false)))
        XCTAssertEqual(CLI.parse(["daemon"]), .command(.start(hidden: true)))
        for command in IPCCommand.allCases where ![.sources, .fetch, .render, .eval, .subscribe, .press, .screenshot].contains(command) {
            XCTAssertEqual(CLI.parse([command.rawValue]), .command(.send(IPCRequest(command))))
        }
        XCTAssertEqual(CLI.parse(["sources", "--json"]), .command(.sources(["--json"])))
        XCTAssertEqual(CLI.parse(["fetch", "system", "--shape"]), .command(.fetch(["system", "--shape"])))
        XCTAssertEqual(CLI.parse(["version"]), .command(.version))
        XCTAssertEqual(CLI.parse(["--version"]), .command(.version))
        XCTAssertEqual(CLI.parse(["-h"]), .command(.help()))
        XCTAssertEqual(CLI.parse(["check-config", "a.json"]), .command(.checkConfig(["a.json"])))
        XCTAssertEqual(CLI.parse(["print-config"]), .command(.printConfig([])))
        XCTAssertEqual(CLI.parse(["schema", "--out", "s.json"]), .command(.schema(["--out", "s.json"])))
        XCTAssertEqual(CLI.parse(["docs", "cli"]), .command(.docs(["cli"])))
        XCTAssertEqual(CLI.parse(["show", "focus"]), .command(.send(IPCRequest(.show, view: "focus"))))
        XCTAssertEqual(CLI.parse(["toggle", "main"]), .command(.send(IPCRequest(.toggle, view: "main"))))
        XCTAssertEqual(CLI.parse(["login-item", "on"]), .command(.loginItem(.on)))
        XCTAssertEqual(CLI.parse(["login-item", "off"]), .command(.loginItem(.off)))
        XCTAssertEqual(CLI.parse(["login-item", "status"]), .command(.loginItem(.status)))
        for bad in [["login-item"], ["login-item", "maybe"], ["login-item", "on", "off"]] {
            guard case .failure = CLI.parse(bad) else { return XCTFail("\(bad) should be a usage error") }
        }
        // LaunchServices may add a process serial number.
        XCTAssertEqual(CLI.parse(["-psn_0_12345"]), .command(.start(hidden: false)))
        XCTAssertEqual(CLI.parse(["--headless"]), .command(.start(hidden: false, headless: true)))
        XCTAssertEqual(CLI.parse(["daemon", "--headless"]), .command(.start(hidden: true, headless: true)))
        XCTAssertEqual(CLI.parse(["daemon", "--draft"]), .command(.start(hidden: true, headless: true, draft: true)))
        XCTAssertEqual(CLI.parse(["screenshot", "a.png", "--json"]), .command(.screenshot(["a.png", "--json"])))
    }

    func testUsageErrors() {
        func check(_ arguments: [String], _ message: String, file: StaticString = #filePath, line: UInt = #line) {
            guard case .failure(let output) = CLI.parse(arguments) else { return XCTFail("\(arguments)", file: file, line: line) }
            XCTAssertEqual(output, CLI.Output(status: 2, stderr: "vestal: \(message)\n"), file: file, line: line)
        }
        check(["bogus"], "unknown command 'bogus'\n`vestal help` lists the commands.")
        check(["vresion"], "unknown command 'vresion'; did you mean \"version\"?\n`vestal help` lists the commands.")
        check(["help", "rendr"], "unknown command 'rendr'; did you mean \"render\"?\n`vestal help` lists the commands.")
        check(["toggle", "a", "b"], "unexpected argument 'b'\nusage: vestal toggle [view]")
        check(["show", "--view"], "unknown option '--view'\nusage: vestal show [view]")
        check(["hide", "main"], "unexpected argument 'main'\nusage: vestal hide")
        check(["daemon", "-x"], "unknown option '-x'\nusage: vestal daemon [--headless] [--draft]")
        check(["--headless", "daemon"], "unexpected argument 'daemon'\nusage: vestal [--headless]")
        check(["status", "--yaml"], "unknown option '--yaml'\nusage: vestal status [--json]")
    }

    func testHelpListsEveryCommand() {
        for name in CLI.commands.keys {
            XCTAssertTrue(CLI.usage.contains("\n  \(name) "), "help lacks \(name)")
        }
    }

    // MARK: Commands for the running instance

    func testCommandsReachTheInstance() {
        for command in IPCCommand.allCases where command != .status {
            let client = ScriptedClient([.ok])
            let output = CLI.send(IPCRequest(command), client: client.send, launch: { XCTFail("no launch") })
            XCTAssertEqual(output, CLI.Output(status: 0), command.rawValue)
            XCTAssertEqual(client.sent, [command])
        }
    }

    func testAFailedCommandExitsOne() {
        let output = CLI.send(IPCRequest(.reload), client: ScriptedClient([.failure("bad JSON")]).send, launch: {})
        XCTAssertEqual(output, CLI.Output(status: 1, stderr: "vestal: bad JSON\n"))
    }

    func testShowAndToggleStartAnInstanceWhenNoneRuns() {
        for command in [IPCCommand.show, .toggle] {
            // It starts hidden and takes a moment; `toggle` must not hide it again.
            let client = ScriptedClient([.notRunning, .notRunning, .ok])
            var launched = 0
            let output = CLI.send(IPCRequest(command), client: client.send, launch: { launched += 1 }, pause: { _ in })
            XCTAssertEqual(output, CLI.Output(status: 0))
            XCTAssertEqual(launched, 1)
            XCTAssertEqual(client.sent, [command, .show, .show])
        }
        var time: TimeInterval = 0
        let silent = CLI.send(IPCRequest(.show), client: { _ in throw IPCError.notRunning(path: "/s") }, launch: {},
                              uptime: { time }, pause: { time += $0 })
        XCTAssertEqual(silent, CLI.Output(status: 1, stderr: "vestal: started, but nothing answers after 10s\n"))
        let failed = CLI.send(IPCRequest(.show), client: ScriptedClient([.notRunning]).send, launch: { throw Failure("no bundle") })
        XCTAssertEqual(failed, CLI.Output(status: 1, stderr: "vestal: not running, and it could not be started: no bundle\n"))
    }

    /// Its daemon takes the socket, finds no display and exits, or is slow to
    /// come up: asked again. When it never answers, `launch` starts another.
    func testAStartingInstanceIsAskedUntilItAnswers() {
        let late = ScriptedClient.Reply.reply(IPCResponse(ok: false, error: "timed out", code: IPCResponse.timedOut))
        let client = ScriptedClient([.notRunning, .error(IPCError.closed), late, .error(IPCError.timedOut(seconds: 5)), .ok])
        let answered = CLI.send(IPCRequest(.toggle), client: client.send, startService: { true },
                                launch: { XCTFail("the service answers") }, pause: { _ in })
        XCTAssertEqual(answered, CLI.Output(status: 0))
        XCTAssertEqual(client.sent, [.toggle, .show, .show, .show, .show])

        var time: TimeInterval = 0
        var launchedAt: TimeInterval?
        var sent: [IPCRequest] = []
        let output = CLI.send(IPCRequest(.toggle, view: "focus"),
                              client: { sent.append($0); if launchedAt == nil { throw IPCError.closed }; return .ok },
                              checkView: { _ in nil }, startService: { true }, launch: { launchedAt = time },
                              uptime: { time }, pause: { time += $0 })
        XCTAssertEqual(output, CLI.Output(status: 0))
        XCTAssertEqual(launchedAt ?? 0, 3, accuracy: 0.1)
        XCTAssertEqual(sent.last, IPCRequest(.show, view: "focus"))
    }

    /// The instance knows its own views, whatever this process's config says.
    func testTheInstanceChecksTheView() {
        for command in [IPCCommand.show, .toggle] {
            var sent: [IPCRequest] = []
            let output = CLI.send(IPCRequest(command, view: "focus"), client: { sent.append($0); return .ok },
                                  checkView: { _ in XCTFail("no config is loaded here"); return nil },
                                  launch: { XCTFail("no launch") })
            XCTAssertEqual(output, CLI.Output(status: 0))
            XCTAssertEqual(sent, [IPCRequest(command, view: "focus")])
        }
    }

    func testStartingKeepsTheView() {
        var sent: [IPCRequest] = []
        var launched = 0
        let output = CLI.send(IPCRequest(.toggle, view: "focus"),
                              client: { sent.append($0); if launched == 0 { throw IPCError.notRunning(path: "/s") }; return .ok },
                              checkView: { XCTAssertEqual($0, "focus"); return nil },
                              launch: { launched += 1 })
        XCTAssertEqual(output, CLI.Output(status: 0))
        XCTAssertEqual(launched, 1)
        XCTAssertEqual(sent, [IPCRequest(.toggle, view: "focus"), IPCRequest(.show, view: "focus")])

        let unknown = CLI.Output(status: 4, stderr: "vestal: no\n")
        XCTAssertEqual(CLI.send(IPCRequest(.show, view: "focsu"), client: { _ in throw IPCError.notRunning(path: "/s") },
                                checkView: { _ in unknown }, launch: { XCTFail("nothing starts for a wrong name") }), unknown)
    }

    func testAnUnknownViewExitsFour() throws {
        let dir = try makeTemporaryDirectory()
        let path = dir.appendingPathComponent("c.json").path
        FileManager.default.createFile(atPath: path, contents: Data(#"{"views": {"focus": {"order": []}, "off": {"enabled": false, "order": []}}}"#.utf8))
        let environment = ["VESTAL_CONFIG": path]
        XCTAssertNil(CLI.checkView("main", environment: environment, home: dir.path))
        XCTAssertNil(CLI.checkView("focus", environment: environment, home: dir.path))
        XCTAssertEqual(CLI.checkView("focsu", environment: environment, home: dir.path),
                       CLI.Output(status: 4, stderr: "vestal: no view named \"focsu\" (the config has: focus, main); did you mean \"focus\"?\n"))
        XCTAssertEqual(CLI.checkView("off", environment: environment, home: dir.path)?.status, 4, "a disabled view is none")
    }

    /// A file being edited says nothing about the views of the instance that
    /// runs on the last good one: that one checks the name.
    func testABrokenConfigLeavesTheViewToTheInstance() throws {
        let dir = try makeTemporaryDirectory()
        let path = dir.appendingPathComponent("c.json").path
        try Data(#"{"views": {"focus": {"#.utf8).write(to: URL(fileURLWithPath: path))
        for path in [path, dir.path + "/missing.json"] {
            XCTAssertNil(CLI.checkView("focus", environment: ["VESTAL_CONFIG": path], home: dir.path))
        }
        XCTAssertEqual(CLI.send(IPCRequest(.show, view: "focsu"),
                                client: { _ in IPCResponse(ok: false, error: "no view named \"focsu\"", code: IPCResponse.notFound) },
                                launch: { XCTFail("no launch") }),
                       CLI.Output(status: 4, stderr: "vestal: no view named \"focsu\"\n"))
    }

    #if os(Linux)
    func testTheServiceIsStartedWhenThereIsOne() throws {
        let dir = try makeTemporaryDirectory().path
        // Fails for the command named in `fails`, as systemctl does.
        try #"""
        #!/bin/sh
        echo "$*" >> "\#(dir)/calls"
        case "$*" in *"$(cat "\#(dir)/fails")"*) exit 5 ;; esac
        """#.write(toFile: dir + "/systemctl", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir + "/systemctl")
        func start(failing: String, _ more: [String: String] = [:]) throws -> (started: Bool, calls: [String]) {
            try failing.write(toFile: dir + "/fails", atomically: true, encoding: .utf8)
            try "".write(toFile: dir + "/calls", atomically: true, encoding: .utf8)
            let path = dir + ":" + (ProcessInfo.processInfo.environment["PATH"] ?? "")
            let started = CLI.startService(environment: ["PATH": path].merging(more) { $1 })
            let calls = try String(contentsOfFile: dir + "/calls", encoding: .utf8)
            return (started, calls.split(separator: "\n").map(String.init))
        }
        let reset = "--user reset-failed vestal.service", begin = "--user start vestal.service"
        let active = "--user is-active --quiet vestal.service"
        // `reset-failed` fails for a unit that isn't loaded; that says nothing.
        let ran = try start(failing: "reset-failed")
        XCTAssertTrue(ran.started)
        XCTAssertEqual(ran.calls, [reset, begin, active])
        let none = try start(failing: " start ")
        XCTAssertFalse(none.started)
        XCTAssertEqual(none.calls, [reset, begin])
        XCTAssertFalse(try start(failing: "is-active").started, "a condition of the unit isn't met")
        let other = try start(failing: "nothing", ["VESTAL_CONFIG": "/c.json"])
        XCTAssertFalse(other.started, "the service would load another config")
        XCTAssertEqual(other.calls, [])
    }
    #endif

    func testTheOthersNeverStartOne() {
        for command in [IPCCommand.hide, .reload, .status, .quit] {
            let output = CLI.send(IPCRequest(command), client: ScriptedClient([.notRunning]).send,
                                  launch: { XCTFail("\(command) must not start vestal") })
            XCTAssertEqual(output, CLI.Output(status: 1, stderr: "vestal: not running\n"), command.rawValue)
        }
    }

    func testOtherErrorsExitOne() {
        let output = CLI.send(IPCRequest(.toggle), client: ScriptedClient([.error(IPCError.timedOut(seconds: 5))]).send,
                              launch: { XCTFail("a hung instance is still an instance") })
        XCTAssertEqual(output, CLI.Output(status: 1, stderr: "vestal: no reply within 5s\n"))
    }

    func testStatusIsPrinted() {
        let now = Date(timeIntervalSince1970: 1_758_000_000)
        let status = IPCStatus(pid: 42, version: "0.5.0 (abc1234)", visible: false,
                               configPath: "/home/u/.config/vestal/config.json", hotkey: "f3",
                               warnings: ["zzz: unknown key"],
                               sources: [IPCSourceStatus(name: "weather", type: "http",
                                                         fetchedAt: now.addingTimeInterval(-750)),
                                         IPCSourceStatus(name: "host:box", type: "health",
                                                         fetchedAt: now.addingTimeInterval(-3), lastError: "offline"),
                                         IPCSourceStatus(name: "fx", type: "command")])
        let output = CLI.send(IPCRequest(.status), client: ScriptedClient([.reply(.status(status))]).send, launch: {}, now: now)
        XCTAssertEqual(output.status, 0)
        XCTAssertEqual(output.stdout, """
            running: pid 42, hidden
            build: 0.5.0 (abc1234)
            config: /home/u/.config/vestal/config.json
            hotkey: f3
            warnings: 1
              zzz: unknown key
            sources:
              weather   http     fetched 12m ago
              host:box  health   fetched 3s ago, failed: offline
              fx        command  not fetched yet

            """)
        let bare = CLI.format(IPCStatus(pid: 7, version: "", visible: true), now: now)
        XCTAssertEqual(bare, """
            running: pid 7, shown
            build: unknown
            config: none (built-in defaults)
            hotkey: none
            warnings: none
            sources: none

            """)
    }

    func testAges() {
        XCTAssertEqual(Format.age(0), "0s")
        XCTAssertEqual(Format.age(-5), "0s")
        XCTAssertEqual(Format.age(59.9), "59s")
        XCTAssertEqual(Format.age(60), "1m")
        XCTAssertEqual(Format.age(3599), "59m")
        XCTAssertEqual(Format.age(3600 + 12 * 60), "1h 12m")
        XCTAssertEqual(Format.age(2 * 86400 + 4 * 3600 + 59), "2d 4h")
        XCTAssertEqual(Format.age(.infinity), "0s")
    }

    // MARK: Starting

    func testTheFirstInstanceRuns() {
        let startup = CLI.claim(hidden: true, start: {}, client: ScriptedClient([]).send)
        XCTAssertEqual(startup, .run)
    }

    func testBareVestalShowsTheRunningOne() {
        let client = ScriptedClient([.ok])
        let startup = CLI.claim(hidden: false, start: { throw IPCError.alreadyRunning(path: "/s") }, client: client.send)
        XCTAssertEqual(startup, .exit(CLI.Output(status: 0)))
        XCTAssertEqual(client.sent, [.show])
    }

    func testDaemonLeavesTheSameBuildAlone() {
        let client = ScriptedClient([.reply(.status(IPCStatus(pid: 9, version: "0.5.0 (abc)", visible: false)))])
        let startup = CLI.claim(hidden: true, build: "0.5.0 (abc)",
                                start: { throw IPCError.alreadyRunning(path: "/s") }, client: client.send)
        XCTAssertEqual(startup, .exit(CLI.Output(status: 0, stderr: "vestal: already running (pid 9)\n")))
        XCTAssertEqual(client.sent, [.status])
    }

    func testDaemonReplacesAnotherBuild() {
        let client = ScriptedClient([.reply(.status(IPCStatus(pid: 9, version: "0.5.0 (old)", visible: true))), .ok])
        var attempts = 0
        var waited: TimeInterval = 0
        let startup = CLI.claim(
            hidden: true, build: "0.5.0 (new)",
            start: {
                attempts += 1
                // Taken until the old instance has let go, a few tries later.
                if attempts < 4 { throw IPCError.alreadyRunning(path: "/s") }
            },
            client: client.send, pause: { waited += $0 })
        XCTAssertEqual(startup, .run)
        XCTAssertEqual(client.sent, [.status, .quit])
        XCTAssertEqual(attempts, 4)
        XCTAssertGreaterThan(waited, 0)
    }

    func testDaemonReplacesAnInstanceWhoseStatusItCannotRead() {
        for status in [ScriptedClient.Reply.ok, .error(IPCError.badResponse("{\"ok\":1}"))] {
            let client = ScriptedClient([status, .ok])
            var attempts = 0
            let startup = CLI.claim(hidden: true, start: {
                attempts += 1
                if attempts < 2 { throw IPCError.alreadyRunning(path: "/s") }
            }, client: client.send, pause: { _ in })
            XCTAssertEqual(startup, .run)
            XCTAssertEqual(client.sent, [.status, .quit])
        }
    }

    func testDaemonGivesUpWhenTheOldOneStays() {
        let client = ScriptedClient([.reply(.status(IPCStatus(pid: 9, version: "old", visible: true))), .ok])
        var waited: TimeInterval = 0
        let startup = CLI.claim(hidden: true, build: "new", start: { throw IPCError.alreadyRunning(path: "/s") },
                                client: client.send, takeOverTimeout: 1, pause: { waited += $0 })
        guard case .exit(let output) = startup else { return XCTFail("\(startup)") }
        XCTAssertEqual(output.status, 1)
        XCTAssertTrue(output.stderr.hasSuffix("vestal: the running instance (pid 9, old) did not quit\n"), output.stderr)
        XCTAssertEqual(waited, 1, accuracy: 0.06)
    }

    func testAnInstanceThatQuitMeanwhileFreesTheSocket() {
        var attempts = 0
        let startup = CLI.claim(hidden: true,
                                start: {
                                    attempts += 1
                                    if attempts == 1 { throw IPCError.alreadyRunning(path: "/s") }
                                },
                                client: ScriptedClient([.notRunning]).send)
        XCTAssertEqual(startup, .run)
        XCTAssertEqual(attempts, 2)
    }

    func testAStartingInstanceIsWaitedForAboutASecond() {
        // Holds the lock, not listening yet: show gets no answer for a while.
        let client = ScriptedClient([.notRunning, .notRunning, .ok])
        var waited: TimeInterval = 0
        let startup = CLI.claim(hidden: false, start: { throw IPCError.alreadyRunning(path: "/s") },
                                client: client.send, pause: { waited += $0 })
        XCTAssertEqual(startup, .exit(CLI.Output(status: 0)))
        XCTAssertEqual(client.sent, [.show, .show, .show])
        XCTAssertEqual(waited, 0.1, accuracy: 0.001)

        let silent = ScriptedClient(Array(repeating: .notRunning, count: 20))
        waited = 0
        let gaveUp = CLI.claim(hidden: false, start: { throw IPCError.alreadyRunning(path: "/s") },
                               client: silent.send, pause: { waited += $0 })
        XCTAssertEqual(gaveUp, .exit(CLI.Output(
            status: 1, stderr: "vestal: another instance holds the socket but does not answer\n")))
        XCTAssertEqual(waited, 0.95, accuracy: 0.001)
    }

    func testOtherStartErrorsExitOne() {
        let startup = CLI.claim(hidden: false,
                                start: { throw IPCError.pathTooLong(path: "/x", limit: 103) },
                                client: ScriptedClient([]).send)
        guard case .exit(let output) = startup else { return XCTFail("\(startup)") }
        XCTAssertEqual(output.status, 1)
        XCTAssertTrue(output.stderr.hasPrefix("vestal: socket path is"), output.stderr)
    }

    func testAnInstanceThatDoesNotAnswerIsAnError() {
        let startup = CLI.claim(hidden: true, start: { throw IPCError.alreadyRunning(path: "/s") },
                                client: ScriptedClient([.error(IPCError.timedOut(seconds: 5))]).send)
        XCTAssertEqual(startup, .exit(CLI.Output(
            status: 1, stderr: "vestal: another instance is running but did not answer: no reply within 5s\n")))
    }
}

/// Answers each `send` with the next scripted reply.
private final class ScriptedClient {
    enum Reply {
        case reply(IPCResponse)
        case notRunning
        case error(Error)

        static let ok = Reply.reply(.ok)
        static func failure(_ message: String) -> Reply { .reply(.failure(message)) }
    }

    private var replies: [Reply]
    private(set) var sent: [IPCCommand] = []

    init(_ replies: [Reply]) { self.replies = replies }

    func send(_ request: IPCRequest) throws -> IPCResponse { try send(request.command) }

    func send(_ command: IPCCommand) throws -> IPCResponse {
        sent.append(command)
        guard !replies.isEmpty else {
            XCTFail("unexpected \(command)")
            throw IPCError.notRunning(path: "/s")
        }
        switch replies.removeFirst() {
        case .reply(let response): return response
        case .notRunning: throw IPCError.notRunning(path: "/s")
        case .error(let error): throw error
        }
    }
}

private struct Failure: Error, CustomStringConvertible {
    var description: String
    init(_ description: String) { self.description = description }
}

/// `vestal screenshot` on Linux through the running dashboard
/// (`ScreenshotCommand.drawWithInstance`): the request it sends, and when it
/// hands back to the caller's other renderer.
final class ScreenshotInstanceTests: XCTestCase {
    private let model = RenderSnapshot(root: RenderNode(id: "main", .spacer(.init())))
    private let frames = [RenderedFrame(id: "main", x: 0, y: 0, width: 1, height: 1, clipped: false, truncated: true)]
    /// A PNG's signature and header chunk, 200x100.
    private let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13] + Array("IHDR".utf8) + [0, 0, 0, 200, 0, 0, 0, 100])

    func testTheDashboardDraws() throws {
        let path = try makeTemporaryDirectory().path + "/a.png"
        func mode(_ path: String) throws -> Int? {
            (try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)?.intValue
        }
        var sent: IPCRequest?
        let options = try ScreenshotCommand.parse([path, "--at", "1790517802.5", "--background-time", "3"])
        let drawing = try ScreenshotCommand.drawWithInstance(model, options, client: { [model, frames, png] request in
            sent = request
            XCTAssertEqual(try RenderFile.loadModel(request.model!), model)
            XCTAssertEqual(try mode((request.model! as NSString).deletingLastPathComponent), 0o700, "the model is private")
            try png.write(to: URL(fileURLWithPath: request.path!))
            chmod(request.path!, 0o600)
            try RenderFile.writeFrames(frames, to: request.frames!)
            return .ok
        }, renderFile: { XCTFail("\($0)") })
        let mask = umask(0)
        umask(mask)
        XCTAssertEqual(try mode(path), Int(0o666 & ~mask), "the caller's umask, not the dashboard's")
        XCTAssertEqual(sent?.command, .screenshot)
        XCTAssertEqual(sent?.path, path)
        XCTAssertEqual(sent?.at, 1_790_517_802.5)
        XCTAssertEqual(sent?.backgroundTime, 3)
        XCTAssertEqual(try IPCRequest.parse(sent!.wireLine).get(), sent, "round trip on the wire")
        XCTAssertEqual(drawing.width, 200)
        XCTAssertEqual(drawing.height, 100)
        XCTAssertEqual(drawing.frames, frames)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sent!.model!), "the model file is deleted")
    }

    func testFallsBackWhenNoDashboardDraws() throws {
        let options = try ScreenshotCommand.parse(["/tmp/a.png", "--at", "1790517802.5"])
        /// The arguments `render-file` got; nil when it was not asked.
        func fallback(_ reply: @escaping () throws -> IPCResponse) throws -> [String]? {
            var given: [String]?
            _ = try ScreenshotCommand.drawWithInstance(model, options, client: { _ in try reply() }, renderFile: { [frames] in
                given = $0
                try RenderFile.writeFrames(frames, to: $0[2])
            })
            return given
        }
        let arguments = try XCTUnwrap(try fallback { throw IPCError.notRunning(path: "/tmp/vestal.sock") }, "none runs")
        XCTAssertEqual(Array(arguments.suffix(6)), ["--background-time", "14.0", "--screenshot", "/tmp/a.png", "--at", "1790517802.5"])
        XCTAssertNotNil(try fallback { IPCResponse(ok: false, error: "no renderer", code: IPCResponse.unsupported) }, "headless")
        XCTAssertThrowsError(try fallback { .failure("could not write /tmp/a.png") }) {
            XCTAssertEqual($0.localizedDescription, "could not write /tmp/a.png")
        }
    }
}
