import Foundation
import VestalCore
import XCTest

/// `vestal capabilities` (2f), `vestal screenshot` (the platform-neutral
/// part: options, the model handed to the renderer, the report) and the new
/// commands' parsing.
final class AgentCommandsTests: XCTestCase {
    private static let fixtures = Fixture.repository("Tests/VestalCoreTests/Fixtures/full").path

    func testNewCommandsParse() {
        XCTAssertEqual(CLI.parse(["subscribe", "--while-hidden"]), .command(.subscribe(["--while-hidden"])))
        XCTAssertEqual(CLI.parse(["capabilities", "--json"]), .command(.capabilities(["--json"])))
        XCTAssertEqual(CLI.parse(["screenshot", "/tmp/a.png"]), .command(.screenshot(["/tmp/a.png"])))
    }

    func testSubscribeOptions() throws {
        let options = try SubscribeCommand.parse(["--view", "focus", "--role", "ui", "--minor", "0", "--input"])
        XCTAssertEqual(options.view, "focus")
        XCTAssertEqual(options.role, "ui")
        XCTAssertTrue(options.input)
        let request = SubscribeCommand.request(options)
        XCTAssertEqual(request.command, .subscribe)
        XCTAssertEqual(request.protocols, [1])
        XCTAssertEqual(request.control, true, "a view needs control")
        XCTAssertNil(try? SubscribeCommand.parse(["--role", "admin"]))
        XCTAssertEqual(SubscribeCommand.run(["--bogus"], paths: ["/nonexistent/s.sock"], write: { _ in }).status, 2)
        XCTAssertEqual(SubscribeCommand.run([], paths: ["/nonexistent/s.sock"], write: { _ in }),
                       SubscribeCommand.Output(status: 1, stderr: "vestal: not running\n"))
    }

    func testCapabilitiesListsBackendsProgramsAndSecrets() throws {
        let token = try makeTemporaryDirectory().appendingPathComponent("token").path
        try Data("s3cr3t-in-file".utf8).write(to: URL(fileURLWithPath: token))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: token)
        let environment = ["PATH": "/usr/bin:/bin", "SET_TOKEN": "s3cr3t-in-env"]
        let config = """
            {
              "secrets": { "gh": { "command": ["gh", "auth", "token"] }, "gone": { "file": "~/gone.token" },
                           "open": { "file": "\(token)" }, "set": { "env": "SET_TOKEN" }, "unset": { "env": "UNSET_TOKEN" } },
              "sources": {
                "nas": { "type": "http", "url": "https://nas.example", "headers": { "X": "{{ $secrets.gone }}" } },
                "prs": { "type": "command", "argv": ["gh", "search", "prs"] },
                "cal": { "type": "calendar", "ics": ["~/cal.ics"] },
                "claude": { "type": "claude", "argv": ["no-such-claude-xyz", "-p", "/usage"] }
              },
              "widgets": {
                "t": { "type": "text", "text": "x", "action": { "run": ["definitely-not-a-program-xyz", "a"] } }
              },
              "views": { "main": { "children": ["t"] } }
            }
            """
        let path = NSTemporaryDirectory() + "caps-\(UUID().uuidString.prefix(8)).json"
        try Data(config.utf8).write(to: URL(fileURLWithPath: path))
        defer { try? FileManager.default.removeItem(atPath: path) }
        let host = CapabilitiesCommand.Host(os: "linux", ui: "GTK", screenshot: .init(false, "no Wayland"),
                                            hotkey: .init(false, "bind it"), platform: SourcePlatform())
        let output = CapabilitiesCommand.run(["--json", "--config", path], host: host, environment: environment,
                                             home: "/nonexistent-home", client: { _ in throw IPCError.notRunning(path: "/x") })
        XCTAssertEqual(output.status, 0, output.stderr)
        guard case .success(let report) = AnyJSON.parse(Data(output.stdout.utf8)), let top = report.objectValue else {
            return XCTFail(output.stdout)
        }
        XCTAssertEqual(top["os"], .string("linux"))
        XCTAssertEqual(top["instance"], .bool(false))
        let sources = try XCTUnwrap(top["sources"]?.objectValue)
        XCTAssertEqual(Set(sources.keys), ["system", "media", "calendar", "audio", "claude", "codex"])
        XCTAssertEqual(sources["calendar"]?.objectValue?["backend"], .string("ics"))
        XCTAssertEqual(sources["calendar"]?.objectValue?["ok"], .bool(false))
        XCTAssertEqual(sources["calendar"]?.objectValue?["detail"], .string("ics ~/cal.ics: no such file"))
        XCTAssertEqual(sources["claude"]?.objectValue?["ok"], .bool(false))
        XCTAssertEqual(sources["claude"]?.objectValue?["backend"], .string("claude -p /usage"))
        XCTAssertEqual(top["screenshot"]?.objectValue?["supported"], .bool(false))
        let programs = try XCTUnwrap(top["programs"]?.arrayValue).compactMap(\.objectValue)
        let byName = Dictionary(uniqueKeysWithValues: programs.map { ($0["program"]?.stringValue ?? "", $0) })
        XCTAssertEqual(Set(byName["gh"]?["usedBy"]?.arrayValue?.compactMap(\.stringValue) ?? []), ["secret \"gh\"", "source \"prs\""])
        XCTAssertEqual(byName["definitely-not-a-program-xyz"]?["found"], .bool(false))
        XCTAssertEqual(byName["definitely-not-a-program-xyz"]?["usedBy"], .array([.string("an action of widget \"t\"")]))
        let secrets = try XCTUnwrap(top["secrets"]?.objectValue).mapValues { $0.objectValue ?? [:] }
        XCTAssertEqual(secrets.filter { $0.value["ok"] == .bool(true) }.keys.filter { $0 != "gh" }.sorted(), ["open", "set"])
        XCTAssertEqual(secrets["gone"], ["kind": .string("file"), "ok": .bool(false), "detail": .string("~/gone.token: no such file"),
                                         "usedBy": .array([.string("source \"nas\"")])])
        XCTAssertEqual(secrets["open"]?["detail"], .string("\(token) (mode 644: other users may be able to read it)"))
        XCTAssertEqual(secrets["unset"]?["detail"], .string("$UNSET_TOKEN is not set here"))
        XCTAssertFalse(output.stdout.contains("s3cr3t"), "never a value")
        XCTAssertTrue(top["missing"]?.arrayValue?.contains(.string("definitely-not-a-program-xyz")) == true)

        let text = CapabilitiesCommand.run(["--config", path], host: host, environment: environment,
                                           home: "/nonexistent-home", client: { _ in throw IPCError.notRunning(path: "/x") })
        XCTAssertTrue(text.stdout.contains("\nsources:\n  system "), text.stdout)
        XCTAssertTrue(text.stdout.contains("definitely-not-a-program-xyz  MISSING on PATH"), text.stdout)
        XCTAssertTrue(text.stdout.contains("\n  gone  no  file ~/gone.token: no such file  (source \"nas\")\n"), text.stdout)
        XCTAssertEqual(CapabilitiesCommand.run(["--nope"], host: host, client: { _ in throw IPCError.notRunning(path: "/x") }).status, 2)
    }

    func testCapabilitiesTellAnOutputWithoutAVolumeFromNoOutput() throws {
        for (reading, ok) in [(VolumeInfo(level: 42, muted: false), true), (VolumeInfo(level: nil, muted: false), true), (nil, false)] {
            let platform = SourcePlatform(system: SystemSampler(stats: FixedStats(), audio: FixedAudio(reading), os: "macos"))
            let host = CapabilitiesCommand.Host(os: "macos", ui: "SwiftUI", screenshot: .init(true, ""), hotkey: .init(true, ""), platform: platform)
            let output = CapabilitiesCommand.run(["--json"], host: host, environment: ["PATH": "/usr/bin:/bin"],
                                                 home: "/nonexistent-home", client: { _ in throw IPCError.notRunning(path: "/x") })
            let audio = try JSONDecoder().decode(AnyJSON.self, from: Data(output.stdout.utf8)).objectValue?["sources"]?.objectValue?["audio"]
            XCTAssertEqual(audio?.objectValue?["ok"], .bool(ok), output.stdout)
        }
    }

    func testScreenshotOptions() throws {
        let options = try ScreenshotCommand.parse(["out.png", "--view", "main", "--size", "800x600", "--scale", "1",
                                                   "--background", "transparent", "--background-time", "3.5", "--frames", "f.json", "--data", "/d",
                                                   "--at", "0", "--press", "h", "--json"])
        XCTAssertEqual(options.png, FileManager.default.currentDirectoryPath + "/out.png")
        XCTAssertEqual(options.frames, FileManager.default.currentDirectoryPath + "/f.json")
        XCTAssertEqual(options.render.view, "main")
        XCTAssertEqual(options.render.mode, .fixtures("/d"))
        XCTAssertEqual(options.render.press, ["h"])
        XCTAssertEqual(options.size?.0, 800)
        XCTAssertTrue(options.transparent)
        XCTAssertEqual(options.backgroundTime, 3.5)
        for bad in ["soon", "-1", "nan", "inf"] {
            XCTAssertNil(try? ScreenshotCommand.parse(["a.png", "--background-time", bad]), bad)
        }
        XCTAssertNil(try? ScreenshotCommand.parse([]))
        XCTAssertNil(try? ScreenshotCommand.parse(["-"]), "- needs --frames")
        XCTAssertNil(try? ScreenshotCommand.parse(["a.png", "--size", "big"]))
        XCTAssertNil(try? ScreenshotCommand.parse(["a.png", "--format", "json"]))
    }

    func testScreenshotOnLinuxRefusesSizeOptions() {
        let output = ScreenshotCommand.run(["a.png", "--size", "800x600"], platform: SourcePlatform(),
                                           client: { _ in throw IPCError.notRunning(path: "/x") },
                                           renderer: drawsNothing, fixedSize: false)
        XCTAssertEqual(output.status, 2)
        XCTAssertTrue(output.stderr.contains("macOS-only"), output.stderr)
    }

    func testScreenshotWithoutARendererExitsFive() {
        let output = ScreenshotCommand.run(["a.png"], platform: SourcePlatform(), client: { _ in throw IPCError.notRunning(path: "/x") },
                                           renderer: nil)
        XCTAssertEqual(output.status, 5)
        XCTAssertTrue(output.stderr.contains("no renderer"), output.stderr)
    }

    func testAFailedScreenshotSaysWhyWithTheRenderersStatus() throws {
        let config = try makeTemporaryDirectory().appendingPathComponent("config.json")
        try Data(#"{"sources": {"gone": {"type": "file", "path": "/missing.json"}}, "widgets": {"w": {"type": "text", "source": "gone", "text": "x"}}, "views": {"main": {"children": ["w"]}}}"#.utf8).write(to: config)
        let output = ScreenshotCommand.run(["a.png", "--config", config.path], platform: SourcePlatform(),
                                           client: { _ in throw IPCError.notRunning(path: "/x") },
                                           renderer: { _, _ in throw ScreenshotCommand.Failure("needs a Wayland session", status: 5) })
        XCTAssertEqual(output.status, 5)
        XCTAssertTrue(output.stderr.hasSuffix("vestal: screenshot: needs a Wayland session\n"), output.stderr)
        XCTAssertTrue(output.stderr.contains("gone"), "the source without data too: " + output.stderr)
    }

    func testFramesThatCannotBeWrittenNameTheirPath() throws {
        let directory = try makeTemporaryDirectory()
        let config = directory.appendingPathComponent("config.json"), frames = directory.path + "/missing/f.json"
        try Data(#"{"views": {"main": {"children": []}}}"#.utf8).write(to: config)
        let output = ScreenshotCommand.run(["-", "--frames", frames, "--config", config.path], platform: SourcePlatform(),
                                           client: { _ in throw IPCError.notRunning(path: "/x") }, renderer: drawsNothing)
        XCTAssertEqual(output.status, 1)
        XCTAssertTrue(output.stderr.contains("vestal: screenshot: could not write \(frames): "), output.stderr)
    }

    func testATooLargePictureIsAUsageError() {
        for (arguments, tooLarge) in [(["--size", "8193x10"], true), (["--size", "8192x10"], false), (["--size", "8192x10", "--scale", "3"], true)] {
            // The config is missing, which it says once it reads anything.
            let output = ScreenshotCommand.run(["a.png", "--json", "--config", "/missing.json"] + arguments, platform: SourcePlatform(),
                                               client: { _ in throw IPCError.notRunning(path: "/x") }, renderer: drawsNothing)
            XCTAssertEqual(output.stderr.contains("at most 16384 pixels"), tooLarge, output.stderr)
            XCTAssertEqual(output.stderr.contains("missing.json"), !tooLarge, output.stderr)
            if tooLarge {
                XCTAssertEqual(output.status, 2)
                XCTAssertNotNil(try? AnyJSON.parse(Data(output.stderr.utf8)).get().objectValue?["error"], output.stderr)
            }
        }
    }

    func testStrictScreenshotExitsThreeOnAnyProblem() throws {
        let config = try makeTemporaryDirectory().appendingPathComponent("config.json")
        for (text, status) in [("{{ 1 }}", Int32(0)), ("{{ error(1) }}", 3), ("{{ nothing( }}", 3)] {
            try Data(#"{"widgets": {"w": {"type": "text", "text": "\#(text)"}}, "views": {"main": {"children": ["w"]}}}"#.utf8).write(to: config)
            for strict in [false, true] {
                let output = ScreenshotCommand.run(["-", "--frames", config.path + ".frames", "--config", config.path] + (strict ? ["--strict"] : []),
                                                   platform: SourcePlatform(), client: { _ in throw IPCError.notRunning(path: "/x") },
                                                   renderer: drawsNothing, fixedSize: false)
                XCTAssertEqual(output.status, strict ? status : 0, text + output.stderr)
            }
        }
    }

    func testScreenshotHandsTheRenderedModelToTheRenderer() throws {
        let directory = try makeTemporaryDirectory().path
        var drawn: (model: RenderSnapshot, options: ScreenshotCommand.Options)?
        let frames = [RenderedFrame(id: "main", x: 0, y: 0, width: 100, height: 60, clipped: true, truncated: false)]
        let output = ScreenshotCommand.run(
            [directory + "/a.png", "--config", Fixture.repository("examples/full.json").path, "--data", Self.fixtures,
             "--at", "2026-09-27T14:03:22Z", "--size", "100x50", "--scale", "2", "--background-time", "3.5",
             "--frames", directory + "/f.json", "--json"],
            environment: ["TZ": "UTC"], platform: SourcePlatform(),
            client: { _ in throw IPCError.notRunning(path: "/x") },
            renderer: {
                drawn = ($0, $1)
                return ScreenshotCommand.Drawing(width: 100, height: 50, scale: 2, frames: frames)
            })
        XCTAssertEqual(output.status, 0, output.stderr)
        XCTAssertEqual(drawn?.model.root.id, "main")
        XCTAssertEqual(drawn?.options.png, directory + "/a.png")
        XCTAssertEqual(drawn?.options.size?.0, 100)
        XCTAssertEqual(drawn?.options.scale, 2)
        XCTAssertEqual(drawn?.options.render.at, Date(timeIntervalSince1970: 1_790_517_802))
        XCTAssertEqual(drawn?.options.backgroundTime, 3.5)
        XCTAssertEqual(try RenderFile.load([RenderedFrame].self, directory + "/f.json"), frames)
        guard case .success(let report) = AnyJSON.parse(Data(output.stdout.utf8)), let top = report.objectValue else {
            return XCTFail(output.stdout)
        }
        XCTAssertEqual(top["path"], .string(directory + "/a.png"))
        XCTAssertEqual(top["width"], .int(100))
        XCTAssertEqual(top["scale"], .int(2))
        XCTAssertEqual(top["clipped"], .int(1))
        XCTAssertEqual(top["truncated"], .int(0))
        XCTAssertTrue(output.stderr.contains("1 clipped"), output.stderr)
    }
}
