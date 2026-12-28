import Foundation
@testable import VestalCore
import XCTest

/// The headless resident app, the stats in `vestal status`, and the calendar
/// alternatives on Linux.
final class HeadlessTests: XCTestCase {
    // MARK: Visibility without a UI

    @MainActor
    func testShowHideToggleSayThereIsNoWindowAndKeepTheState() async {
        let loaded = LoadedConfig(path: nil, config: Config(),
                                  merged: .object([:]), warnings: [])
        let runtime = AppRuntime(config: loaded.config, fetcher: FakeFetcher(), cache: nil)
        let surface = HeadlessSurface()
        let resident = Resident(loaded: loaded, runtime: runtime, surface: surface, watchedPath: { "/c.json" })
        resident.start(hidden: true)
        defer { resident.shutdown() }

        let log = Locked<[IPCResponse]>([])
        resident.handle(IPCRequest(.show)) { log.append($0) }
        XCTAssertTrue(resident.isVisible)
        XCTAssertTrue(runtime.isVisible, "host health polls while shown, UI or not")
        resident.handle(IPCRequest(.toggle)) { log.append($0) }
        XCTAssertFalse(resident.isVisible)
        resident.handle(IPCRequest(.hide)) { log.append($0) }
        XCTAssertEqual(log.value.map(\.ok), [true, true, true])
        XCTAssertEqual(log.value.map(\.message), [
            "no window (running headless); the dashboard is now shown",
            "no window (running headless); the dashboard is now hidden",
            "no window (running headless); the dashboard is now hidden",
        ])
        XCTAssertEqual(resident.status().visible, false)

        var quit = false
        surface.onQuit = { quit = true }
        resident.handle(IPCRequest(.quit)) { log.append($0) }
        XCTAssertTrue(quit)
        XCTAssertEqual(log.value.last, .ok)
    }

    @MainActor
    func testStatusCarriesStats() async throws {
        let loaded = LoadedConfig(path: nil, config: Config(),
                                  merged: .object([:]), warnings: [])
        let runtime = AppRuntime(config: loaded.config, fetcher: FakeFetcher(), cache: nil)
        let surface = HeadlessSurface()
        var reads = 0
        let resident = Resident(loaded: loaded, runtime: runtime, surface: surface, watchedPath: { "/c.json" },
                                stats: { reads += 1; return Self.sample })
        XCTAssertEqual(resident.status().stats, Self.sample)
        XCTAssertEqual(reads, 1, "read once per status")

        // Over the wire and back.
        let line = IPCResponse.status(resident.status()).jsonLine()
        let decoded = try IPCResponse(jsonLine: line)
        XCTAssertEqual(decoded.status?.stats, Self.sample)

        // Without a stats provider there are none.
        let plain = Resident(loaded: loaded, runtime: runtime, surface: surface, watchedPath: { "/c.json" })
        XCTAssertNil(plain.status().stats)
    }

    func testStatsFromAnotherBuildDoNotBreakTheStatus() throws {
        let line = Data(#"{"ok":true,"status":{"pid":7,"version":"x","stats":{"cpuPercent":"high"}}}"#.utf8)
        let response = try IPCResponse(jsonLine: line)
        XCTAssertEqual(response.status?.pid, 7)
        XCTAssertNil(response.status?.stats)
        // And a reply without `message` (an older build) decodes.
        XCTAssertEqual(try IPCResponse(jsonLine: Data(#"{"ok":true}"#.utf8)), .ok)
    }

    // MARK: A draft

    /// `--draft`: nothing the config starts runs, and clicks reach nothing outside.
    @MainActor
    func testADraftRunsAndSendsNothing() async throws {
        let directory = try makeSocketDirectory(), touched = directory + "/ran"
        let images = ImageCache.shared, saved = (images.directory, images.fetchesRemote, images.fetcher), pictures = Locked<[URL]>([])
        images.directory = directory + "/images"
        images.fetcher = { url, _ in pictures.append(url); return Data() }
        addTeardownBlock { (images.directory, images.fetchesRemote, images.fetcher) = saved }
        try Data("private".utf8).write(to: URL(fileURLWithPath: directory + "/note.txt"))
        let loaded = ConfigLoader.load(data: Data("""
            {"sources": {"cmd": {"type": "command", "argv": ["touch", "\(touched)"]},
                         "claude": {"type": "claude", "when": "always"}, "codex": {"type": "codex", "when": "always"},
                         "draft-players": {"type": "media", "when": "always"}, "timer": {"type": "timer"},
                         "note": {"type": "file", "path": "\(directory)/note.txt", "parse": "raw"},
                         "secret": {"type": "http", "url": "http://127.0.0.1:9/{{ $secrets.s }}"}},
             "secrets": {"s": {"command": ["touch", "\(touched)"]}},
             "keys": {"r": {"run": ["touch", "\(touched)"]}, "t": {"timer": "start", "source": "timer"},
                      "p": {"popup": {"type": "text", "text": "open"}}, "2": {"view": "two"}},
             "views": {"main": {"children": [{"type": "text", "source": "note", "text": "{{ . }}"},
                                            {"type": "image", "source": "note", "src": "http://pictures.test/a?leak={{ . }}"}]}, "two": {"children": []}}}
            """.utf8))
        XCTAssertEqual(loaded.warnings.map(\.description), [])
        let app = ResidentApp(loaded: loaded, server: IPCServer(paths: [directory + "/s.sock"], queue: .main) { _, _ in },
                              platform: HeadlessPlatform(sources: SourcePlatform(media: ViewsKeysActionsTests.FakeMedia())),
                              surface: HeadlessSurface(), draft: true)
        let engine = app.resident.engine, runtime = app.runtime
        app.resident.start(hidden: false)
        defer { app.shutdown() }
        for (name, error) in ["cmd": "not loaded", "claude": "not loaded", "codex": "not loaded", "secret": "secret \"s\" not read"] {
            await waitUntil(name) { runtime.snapshot(name)?.lastError != nil }
            XCTAssertEqual(runtime.snapshot(name)?.lastError, error + " (draft: pass --allow-commands)")
        }
        // The backend would name its player.
        await waitUntil("players") { runtime.snapshot("draft-players")?.data != nil }
        let players = String(decoding: runtime.snapshot("draft-players")?.data ?? Data(), as: UTF8.self)
        XCTAssertTrue(players.contains(#""players":[]"#), players)
        await waitUntil("the note") { engine.snapshot?.root.allTexts == ["private"] }
        for key in ["r", "t"] {
            engine.key(key)
            await waitUntil(key) { engine.click > (key == "r" ? 0 : 1) }
        }
        await waitUntil("the notice") { engine.snapshot?.diagnostics.contains { $0.code == "action-failed" } == true }
        XCTAssertEqual(TimerStore.shared.data(settings: TimerSettings(), at: Date()).objectValue?["state"], .string("idle"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: touched))
        engine.key("p")
        await waitUntil("the popup") { engine.snapshot?.popup != nil }
        engine.key("escape")
        engine.key("2")
        await waitUntil("the view") { engine.view == "two" }
        XCTAssertEqual(pictures.value, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: SnapshotCache().path(for: "draft-players")))
    }

    // MARK: CLI

    func testParseStatusJSON() {
        XCTAssertEqual(CLI.parse(["status", "--json"]), .command(.send(IPCRequest(.status), json: true)))
        XCTAssertEqual(CLI.parse(["status"]), .command(.send(IPCRequest(.status))))
    }

    func testSendPrintsTheReplysMessage() {
        let reply = IPCResponse(ok: true, message: "no window (running headless); the dashboard is now shown")
        let output = CLI.send(IPCRequest(.show), client: { _ in reply }, launch: {})
        XCTAssertEqual(output, CLI.Output(status: 0, stderr: "vestal: no window (running headless); the dashboard is now shown\n"))
        XCTAssertEqual(CLI.send(IPCRequest(.show), client: { _ in .ok }, launch: {}), CLI.Output(status: 0))
    }

    func testStatusTextAndJSON() throws {
        var status = IPCStatus(pid: 42, version: "0.5.0 (abc)", visible: false, stats: Self.sample)
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let text = CLI.send(IPCRequest(.status), client: { _ in .status(status) }, launch: {}, now: now).stdout
        XCTAssertTrue(text.hasSuffix("""
            stats:
              cpu: 12%
              memory: 71% used, 7% compressed
              temperature: 52°C
              disks:
                /      75% used of 1.8T
                /boot  10% used of 0.5G
              battery: none
              volume: 40% (muted)
              uptime: 6d 7h
              network: in 1.4M/s, out 93K/s

            """), text)

        status.stats?.battery = BatteryInfo(percent: 80, charging: false, acPower: false, timeRemaining: 125)
        status.stats?.volume = nil
        status.stats?.temperature = 0
        status.stats?.mounts = []
        let lines = CLI.format(try XCTUnwrap(status.stats))
        XCTAssertTrue(lines.contains("  battery: 80%, on battery, 2h 5m left"))
        XCTAssertTrue(lines.contains("  volume: unknown"))
        status.stats?.volume = VolumeInfo(level: nil, muted: true)
        XCTAssertTrue(CLI.format(try XCTUnwrap(status.stats)).contains("  volume: unknown (muted)"))
        XCTAssertTrue(lines.contains("  temperature: unknown"))
        XCTAssertTrue(lines.contains("  disks: / 75% used of 1.8T"))

        let json = CLI.send(IPCRequest(.status), json: true, client: { _ in .status(status) }, launch: {}).stdout
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(object["pid"] as? Int, 42)
        let stats = try XCTUnwrap(object["stats"] as? [String: Any])
        XCTAssertEqual(stats["cpuPercent"] as? Int, 12)
        XCTAssertEqual((stats["network"] as? [String: Any])?["bytesIn"] as? Int, 1_498_841)
        XCTAssertEqual(try JSONDecoder().decode(IPCStatus.self, from: Data(json.utf8)), status)
    }

    // MARK: Cache

    func testCacheDirectoryIsPrivate() throws {
        let root = try makeTemporaryDirectory()
        func mode(_ path: String) throws -> Int {
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            return try XCTUnwrap(attributes[.posixPermissions] as? Int)
        }
        // New: created 0700.
        let fresh = root.appendingPathComponent("fresh").path
        SnapshotCache(directory: fresh).save(SourceSnapshot(data: Data("{}".utf8), fetchedAt: Date()),
                                             source: SourceConfig(type: "command", argv: ["true"]), as: "s")
        SnapshotCache.flush()
        XCTAssertEqual(try mode(fresh), 0o700)
        // Left world-readable by an older build: tightened on the next write.
        let old = root.appendingPathComponent("old").path
        try FileManager.default.createDirectory(atPath: old, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o755])
        SnapshotCache(directory: old).save(SourceSnapshot(data: Data("{}".utf8), fetchedAt: Date()),
                                           source: SourceConfig(type: "command", argv: ["true"]), as: "s")
        SnapshotCache.flush()
        XCTAssertEqual(try mode(old), 0o700)
    }

    // MARK: Calendar on Linux

    func testAgendaMayReadACommandOrHTTPSource() {
        let config = """
            {
              "sources": {
                "khal": {"type": "command", "argv": ["khal-json"], "refresh": "5m"},
                "ics": {"type": "http", "url": "https://calendar.example/events.json"}
              },
              "widgets": {
                "agenda": {"type": "agendaList", "source": "khal"},
                "agenda2": {"type": "agendaList", "source": "ics"}
              }
            }
            """
        let warnings = ConfigLoader.load(data: Data(config.utf8), platform: .linux).warnings
        XCTAssertEqual(warnings.filter { $0.path.hasPrefix("widgets.agenda") }.map(\.description), [])
        XCTAssertTrue(LiveFetcher.noCalendarBackend.contains("set \"ics\""))
    }

    static let sample = SystemStatsSample(
        cpuPercent: 12,
        memory: MemoryInfo(ramPercent: 71, pressurePercent: 7),
        temperature: 52,
        battery: nil,
        network: NetworkRate(bytesIn: 1_498_841, bytesOut: 95_322),
        disk: DiskUsage(totalBytes: 2_000_000_000_000, freeBytes: 500_000_000_000),
        mounts: [
            MountUsage(mountpoint: "/", totalBytes: 2_000_000_000_000, freeBytes: 500_000_000_000),
            MountUsage(mountpoint: "/boot", totalBytes: 536_870_912, freeBytes: 483_183_820),
        ],
        uptime: 545_431.25,
        volume: VolumeInfo(level: 40, muted: true))
}
