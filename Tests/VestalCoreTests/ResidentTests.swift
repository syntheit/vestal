import Dispatch
import Foundation
@testable import VestalCore
import XCTest

/// The resident app's decisions (VestalCore's `Resident`) with a fake
/// window, hotkey registrar and file watcher, and once end to end over a real
/// socket.
final class ResidentTests: XCTestCase {
    // MARK: Showing and hiding

    @MainActor
    func testStartShownOrHidden() async {
        let (resident, surface, runtime) = make()
        resident.start(hidden: false)
        XCTAssertEqual(surface.calls, ["show"])
        XCTAssertTrue(resident.isVisible)
        XCTAssertTrue(runtime.isVisible, "tickers and host health run while shown")

        let (hidden, hiddenSurface, hiddenRuntime) = make()
        hidden.start(hidden: true)
        XCTAssertEqual(hiddenSurface.calls, [])
        XCTAssertFalse(hidden.isVisible)
        XCTAssertFalse(hiddenRuntime.isVisible)
    }

    @MainActor
    func testToggleShowAndHide() async {
        let (resident, surface, runtime) = make()
        resident.start(hidden: true)
        let replies = Locked<[IPCResponse]>([])
        resident.handle(IPCRequest(.toggle), reply: { replies.append($0) })
        XCTAssertTrue(resident.isVisible)
        XCTAssertTrue(runtime.isVisible)
        resident.handle(IPCRequest(.toggle), reply: { replies.append($0) })
        XCTAssertFalse(resident.isVisible)
        XCTAssertFalse(runtime.isVisible, "nothing polls while hidden")
        resident.handle(IPCRequest(.show), reply: { replies.append($0) })
        resident.handle(IPCRequest(.hide), reply: { replies.append($0) })
        XCTAssertEqual(surface.calls, ["show", "hide", "show", "hide"])
        XCTAssertEqual(replies.value, [.ok, .ok, .ok, .ok])
    }

    @MainActor
    func testNothingIsFetchedWhileTheDisplaySleeps() async {
        let (resident, surface, runtime) = make()
        resident.start(hidden: true)
        resident.setPaused(false)
        XCTAssertFalse(runtime.isVisible, "a display that wakes doesn't start a hidden dashboard")

        resident.show()
        resident.setPaused(true)
        XCTAssertFalse(runtime.isVisible)
        XCTAssertTrue(resident.isVisible)
        XCTAssertTrue(resident.engine.isVisible, "keys and an open popup stay")
        resident.setPaused(false)
        XCTAssertTrue(runtime.isVisible)
        XCTAssertEqual(surface.calls, ["show"])

        resident.setPaused(true)
        resident.hide()
        resident.setPaused(false)
        XCTAssertFalse(runtime.isVisible, "hidden meanwhile")

        resident.show()
        resident.setPaused(true)
        resident.hide()
        resident.show()
        XCTAssertTrue(runtime.isVisible, "shown again meanwhile")
    }

    @MainActor
    func testScreenshotWithoutARendererIsUnsupported() async {
        let (resident, surface, _) = make()
        defer { withExtendedLifetime(surface) {} }
        resident.start(hidden: true)
        let replies = Locked<[IPCResponse]>([])
        resident.handle(IPCRequest(.screenshot), reply: { replies.append($0) })
        XCTAssertEqual(replies.value.first?.code, IPCResponse.unsupported)
        resident.handle(IPCRequest(.screenshot, view: "nope"), reply: { replies.append($0) })
        XCTAssertEqual(replies.value.last?.code, IPCResponse.notFound)
    }

    @MainActor
    func testQuitRepliesFirst() async {
        let (resident, surface, _) = make()
        resident.start(hidden: true)
        let replies = Locked<[IPCResponse]>([])
        resident.handle(IPCRequest(.quit)) { response in
            replies.append(response)
            // Called on the main thread, inside handle().
            MainActor.assumeIsolated { XCTAssertEqual(surface.calls, [], "the reply goes out before the app ends") }
        }
        XCTAssertEqual(replies.value, [.ok])
        XCTAssertEqual(surface.calls, ["quit"])
    }

    // MARK: Status

    @MainActor
    func testStatus() async throws {
        var config = runtimeConfig(sources: ["weather": http("https://w.example"), "fx": SourceConfig(type: "command", argv: ["fx"])],
                                   hosts: #"[{"name": "box", "url": "https://box.example"}]"#)
        config.hotkey = "cmd+shift+space"
        let loaded = LoadedConfig(path: "/c.json", config: config, merged: .object([:]),
                                  warnings: [ConfigWarning(kind: .unknownKey, path: "zzz", message: "unknown key")])
        let (resident, _, _) = make(loaded, hotkeys: FakeHotkeys())
        resident.start(hidden: false)
        let status = resident.status()
        XCTAssertEqual(status.pid, ProcessInfo.processInfo.processIdentifier)
        XCTAssertEqual(status.version, BuildInfo.build)
        XCTAssertTrue(status.visible)
        XCTAssertEqual(status.configPath, "/c.json")
        XCTAssertEqual(status.hotkey, "cmd+shift+space")
        XCTAssertEqual(status.warnings, ["zzz: unknown key"])
        XCTAssertEqual(status.sources.map(\.name), ["fx", "host:box", "weather"])
        XCTAssertEqual(status.sources.map(\.type), ["command", "foyer", "http"])

        let replies = Locked<[IPCResponse]>([])
        resident.handle(IPCRequest(.status), reply: { replies.append($0) })
        XCTAssertEqual(replies.value.first?.status?.configPath, "/c.json")
    }

    // MARK: Pinch

    @MainActor
    func testATrackpadThatConnectsLaterIsWatched() async {
        let (resident, _, gestures) = makeWithPinch()
        gestures.problem = "no trackpad found"
        resident.start(hidden: true)
        XCTAssertEqual(resident.status().warnings, ["gesture pinch: no trackpad found"])

        gestures.problem = nil
        resident.registerGesture()
        XCTAssertNotNil(gestures.handler)
        XCTAssertEqual(resident.status().warnings, [])

        resident.shutdown()
        resident.registerGesture()
        XCTAssertNil(gestures.handler, "a wake while vestal quits")
    }

    @MainActor
    func testPinchTogetherOpensAndApartCloses() async {
        let (resident, surface, gestures) = makeWithPinch()
        resident.start(hidden: true)
        surface.clear()
        guard let handler = gestures.handler else { return XCTFail("no handler") }

        // Apart while hidden: nothing.
        handler.gestureBegan(.apart)
        handler.gestureChanged(progress: 1)
        handler.gestureEnded(commit: true)
        XCTAssertFalse(resident.isVisible)
        XCTAssertEqual(surface.calls, [])

        // Together, lifted before halfway: shown for the gesture, then hidden.
        handler.gestureBegan(.together)
        XCTAssertTrue(resident.isVisible)
        handler.gestureChanged(progress: 0.3)
        handler.gestureEnded(commit: false)
        XCTAssertFalse(resident.isVisible)
        XCTAssertEqual(surface.calls, ["beginInteractiveShow", "alpha 0.3", "hide"])

        // Together, committed.
        surface.clear()
        handler.gestureBegan(.together)
        handler.gestureChanged(progress: 0.9)
        handler.gestureEnded(commit: true)
        XCTAssertTrue(resident.isVisible)
        XCTAssertEqual(surface.calls, ["beginInteractiveShow", "alpha 0.9", "show"])

        // Together while shown: nothing. Apart: alpha falls, commit hides.
        surface.clear()
        handler.gestureBegan(.together)
        handler.gestureChanged(progress: 1)
        handler.gestureEnded(commit: true)
        XCTAssertEqual(surface.calls, [])
        handler.gestureBegan(.apart)
        handler.gestureChanged(progress: 0.25)
        handler.gestureEnded(commit: false)
        XCTAssertTrue(resident.isVisible)
        XCTAssertEqual(surface.calls, ["alpha 0.75", "show"])
        surface.clear()
        handler.gestureBegan(.apart)
        handler.gestureEnded(commit: true)
        XCTAssertFalse(resident.isVisible)
        XCTAssertEqual(surface.calls, ["hide"])
    }

    // MARK: Hotkey

    @MainActor
    func testHotkeyIsRegisteredAndFollowsReloads() async {
        let hotkeys = FakeHotkeys()
        let loader = Loader(loaded(hotkey: "f3"))
        let (resident, surface, _) = make(loaded(hotkey: "f3"), hotkeys: hotkeys, load: loader)
        resident.start(hidden: true)
        XCTAssertEqual(hotkeys.registered, [HotkeySpec(key: .f3)])

        hotkeys.press()
        XCTAssertTrue(resident.isVisible, "the hotkey toggles")
        hotkeys.press()
        XCTAssertFalse(resident.isVisible)

        loader.next = loaded(hotkey: "f3", extraSource: true)
        XCTAssertEqual(resident.reload(), .ok)
        XCTAssertEqual(hotkeys.registered.count, 1, "same hotkey: not registered again")

        loader.next = loaded(hotkey: "cmd+alt+v")
        XCTAssertEqual(resident.reload(), .ok)
        XCTAssertEqual(hotkeys.registered.last, HotkeySpec(key: .v, modifiers: [.command, .option]))
        XCTAssertEqual(surface.applied.count, 2)

        loader.next = loaded(hotkey: nil)
        resident.reload()
        XCTAssertEqual(hotkeys.registered.last, .some(nil), "null registers nothing")
        XCTAssertNil(resident.status().hotkey)
    }

    @MainActor
    func testARefusedHotkeyIsAWarning() async {
        let hotkeys = FakeHotkeys()
        hotkeys.refusal = "another app has registered it"
        let (resident, _, _) = make(loaded(hotkey: "f3"), hotkeys: hotkeys)
        resident.start(hidden: true)
        XCTAssertNil(resident.status().hotkey)
        XCTAssertEqual(resident.status().warnings, ["hotkey f3: another app has registered it"])
    }

    @MainActor
    func testARefusedHotkeyIsRetriedOnAnUnchangedReload() async {
        let hotkeys = FakeHotkeys()
        hotkeys.refusal = "another app has registered it"
        let loader = Loader(loaded(hotkey: "f3"))
        let (resident, _, _) = make(loaded(hotkey: "f3"), hotkeys: hotkeys, load: loader)
        resident.start(hidden: true)
        XCTAssertNil(resident.status().hotkey, "the first registration was refused")

        // The config hasn't changed, but the other app may have let go by
        // now: the retry must not be skipped as "nothing changed".
        hotkeys.refusal = nil
        loader.next = loaded(hotkey: "f3")
        XCTAssertEqual(resident.reload(), .ok)
        XCTAssertEqual(hotkeys.registered.count, 2, "retried although the config didn't change")
        XCTAssertEqual(resident.status().hotkey, "f3")
        XCTAssertEqual(resident.status().warnings, [])
    }

    // MARK: Reload

    @MainActor
    func testReloadSwitchesToTheNewConfig() async {
        let loader = Loader(loaded())
        let (resident, surface, runtime) = make(loaded(), load: loader)
        resident.start(hidden: true)
        XCTAssertNil(runtime.snapshot("extra"))

        loader.next = loaded(extraSource: true)
        XCTAssertEqual(resident.reload(), .ok)
        XCTAssertNotNil(runtime.snapshot("extra"), "the runtime has the new source")
        XCTAssertEqual(surface.applied, [loaded(extraSource: true)])
        XCTAssertEqual(resident.loaded, loaded(extraSource: true))

        XCTAssertEqual(resident.reload(), .ok)
        XCTAssertEqual(surface.applied.count, 1, "nothing changed: the dashboard stays as it is")
    }

    /// A reload with an equal config: what `vestal reload` and SIGHUP do
    /// after a token was rotated.
    @MainActor
    func testAReloadReadsTheSecretsAgain() async throws {
        let file = try makeTemporaryDirectory().appendingPathComponent("token")
        try "old-token".write(to: file, atomically: true, encoding: .utf8)
        let clock = FakeClock(), fetcher = FakeFetcher()
        fetcher.reply("https://b.example/old-token", .error("refused"))
        var config = runtimeConfig(sources: ["a": http("https://a.example/{{ $secrets.t }}"), "b": http("https://b.example/{{ $secrets.t }}")])
        config.secrets = ["t": SecretConfig(file: file.path)]
        let loaded = LoadedConfig(path: "/c.json", config: config, merged: .object([:]), warnings: [])
        let runtime = AppRuntime(config: config, fetcher: fetcher, cache: nil, now: { clock.now })
        let surface = FakeSurface()
        let resident = Resident(loaded: loaded, runtime: runtime, surface: surface, load: { loaded }, watchedPath: { "/c.json" })
        surface.keep(resident)
        resident.start(hidden: true)
        await waitUntil { runtime.snapshot("a")?.data != nil && runtime.snapshot("b")?.lastError != nil }

        try "new-token".write(to: file, atomically: true, encoding: .utf8)
        clock.advance(1)
        XCTAssertEqual(resident.reload(), .ok)
        await waitUntil { runtime.snapshot("b")?.lastError == nil }
        XCTAssertEqual(fetcher.count("https://b.example/new-token"), 1, "a failed source tries the new token at once")
        XCTAssertEqual(fetcher.calls.filter { $0.contains("//a.") }, ["https://a.example/old-token"], "one that worked waits")
        XCTAssertEqual(runtime.scrub("old-token new-token"), "<secret> <secret>")
        clock.advance(1800)
        runtime.startDueJobs()
        await waitUntil { fetcher.count("https://a.example/new-token") == 1 }
    }

    @MainActor
    func testAFileThatDoesNotParseKeepsTheRunningConfig() async {
        let loader = Loader(loaded())
        let (resident, surface, runtime) = make(loaded(), load: loader)
        resident.start(hidden: true)

        loader.next = ConfigLoader.load(data: Data("{\n  \"hotkey\": x\n}".utf8), path: "/c.json")
        let reply = resident.reload()
        XCTAssertFalse(reply.ok)
        XCTAssertEqual(reply.error?.hasPrefix("/c.json: line 2, column"), true, reply.error ?? "")
        XCTAssertEqual(reply.error?.hasSuffix("; the previous config stays in effect"), true, reply.error ?? "")
        XCTAssertEqual(resident.loaded, loaded(), "the running config stays")
        XCTAssertEqual(surface.applied, [])
        XCTAssertNil(runtime.snapshot("extra"))
        let warning = resident.status().warnings.last ?? ""
        XCTAssertTrue(warning.hasPrefix("reload: /c.json: line 2"), warning)

        loader.next = loaded(extraSource: true)
        XCTAssertEqual(resident.reload(), .ok)
        XCTAssertEqual(resident.status().warnings, [], "fixed: the warning goes")
        XCTAssertNotNil(runtime.snapshot("extra"))
    }

    @MainActor
    func testABrokenFileShowsOnTopOfTheViewUntilItIsFixed() async {
        func load(_ text: String) -> LoadedConfig { ConfigLoader.load(data: Data(text.utf8), path: "/c.json") }
        let broken = load("{\n  \"hotkey\": x\n}")
        for layout in ["stack", "row", "grid"] {
            let good = load("""
                { "version": 1, "widgets": { "a": { "type": "text", "text": "a" }, "b": { "type": "text", "text": "b" } },
                  "views": { "main": { "layout": "\(layout)", "children": ["a", "b"] } } }
                """)
            let loader = Loader(broken)
            let (resident, surface, _) = make(broken, load: loader)
            defer { withExtendedLifetime(surface) {} }
            func root() -> RenderNode? { resident.engine.snapshot?.root }
            func line() -> String { root()?.node(withId: "main/^notice")?.allTexts.first ?? "" }
            // At the start: over the default dashboard.
            resident.start(hidden: false)
            await waitUntil("the line at the start") { line().hasSuffix("; using the built-in defaults") }
            XCTAssertTrue(line().hasPrefix("/c.json: line 2, column"), line())

            loader.next = good
            XCTAssertEqual(resident.reload(), .ok)
            await waitUntil("fixed") { root()?.children.map(\.id) == ["main/a", "main/b"] }
            XCTAssertEqual(resident.engine.snapshot?.diagnostics, [])
            let before = root()

            // While shown: a patch, on the running config.
            var updates: [RenderUpdate] = []
            resident.engine.observe { updates.append($0) }
            loader.next = broken
            XCTAssertFalse(resident.reload().ok)
            await waitUntil("the line") { line().hasSuffix("; the previous config stays in effect") }
            XCTAssertEqual(root()?.id, "main")
            XCTAssertEqual(root()?.children.map(\.id), layout == "stack" ? ["main/^notice", "main/a", "main/b"] : ["main/^notice", "main/^view"])
            XCTAssertEqual(root()?.node(withId: "main/^view")?.children.map(\.id), layout == "stack" ? nil : ["main/a", "main/b"])
            XCTAssertEqual(root()?.duplicateIds, [])
            XCTAssertEqual(resident.engine.snapshot?.diagnostics.map(\.code), ["config-not-loaded"])
            if case .patch? = updates.first {} else { XCTFail("not a patch: \(updates)") }
            let other = await resident.renderSnapshot(view: nil)
            XCTAssertEqual(other?.root, root(), "what a screenshot of a hidden dashboard draws")

            loader.next = good
            XCTAssertEqual(resident.reload(), .ok)
            await waitUntil("fixed again") { root() == before }
            XCTAssertEqual(resident.engine.snapshot?.diagnostics, [])
        }
    }

    @MainActor
    func testChangesAreDebounced() async {
        let watcher = FakeWatcher()
        let loader = Loader(loaded())
        let (resident, surface, _) = make(loaded(), watcher: watcher, load: loader, reloadDelay: 0.5)
        resident.start(hidden: true)
        XCTAssertEqual(watcher.paths, ["/c.json"])
        XCTAssertEqual(loader.calls, 0)

        loader.next = loaded(extraSource: true)
        // A burst: Home Manager replaces the link, an editor writes twice.
        watcher.change()
        try? await Task.sleep(nanoseconds: 30_000_000)
        watcher.change()
        watcher.change()
        XCTAssertEqual(loader.calls, 0, "nothing before the file is quiet")
        await waitUntil { loader.calls == 1 }
        await settle()
        await settle()
        XCTAssertEqual(loader.calls, 1, "one reload for the burst")
        XCTAssertEqual(surface.applied.count, 1)
        XCTAssertEqual(watcher.paths.count, 2, "watched again after the reload (a new file may be there)")
    }

    @MainActor
    func testAnExplicitReloadTakesThePendingOnesPlace() async {
        let watcher = FakeWatcher()
        let loader = Loader(loaded())
        let (resident, _, _) = make(loaded(), watcher: watcher, load: loader, reloadDelay: 0.05)
        resident.start(hidden: true)
        watcher.change()
        resident.reload()
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(loader.calls, 1)
    }

    #if os(Linux)
    // With the real watcher and files.

    /// A resident on `path`, or on the default config path.
    @MainActor
    private func makeWatching(_ path: String? = nil, load: @escaping () -> LoadedConfig) -> (Resident, FakeSurface) {
        let surface = FakeSurface(), loaded = load()
        let resident = Resident(loaded: loaded, runtime: AppRuntime(config: loaded.config, fetcher: FakeFetcher(), cache: nil),
                                surface: surface, watcher: InotifyConfigWatcher(), reloadDelay: 0.05, load: load,
                                watchedPath: { path ?? ConfigLoader.watchedPath() })
        surface.keep(resident)
        return (resident, surface)
    }

    private func write(_ hotkey: String, to path: String) throws {
        try "{\"version\": 1, \"hotkey\": \"\(hotkey)\"}".write(toFile: path, atomically: false, encoding: .utf8)
    }

    @MainActor
    func testASaveDuringAReloadCounts() async throws {
        let path = try makeTemporaryDirectory().path + "/config.json"
        try write("f1", to: path)
        var saveDuringLoad = false
        let (resident, _) = makeWatching(path) {
            let loaded = ConfigLoader.load(path: path)
            if saveDuringLoad {
                saveDuringLoad = false
                try? self.write("f3", to: path)
            }
            return loaded
        }
        resident.start(hidden: true)
        defer { resident.shutdown() }
        saveDuringLoad = true
        try write("f2", to: path)
        await waitUntil { resident.loaded.config.hotkey == "f3" }
    }

    @MainActor
    func testALinkWithoutItsTargetKeepsTheConfigUntilTheTargetIsBack() async throws {
        let dir = try makeTemporaryDirectory().path
        let manager = FileManager.default
        for folder in ["/vestal", "/dotfiles/repo", "/away"] {
            try manager.createDirectory(atPath: dir + folder, withIntermediateDirectories: true)
        }
        try write("f1", to: dir + "/dotfiles/repo/config.json")
        // As Home Manager's out-of-store links: a link to a link.
        try manager.createSymbolicLink(atPath: dir + "/link.json", withDestinationPath: "dotfiles/repo/config.json")
        try manager.createSymbolicLink(atPath: dir + "/vestal/config.json", withDestinationPath: dir + "/link.json")
        let (resident, _) = makeWatching(dir + "/vestal/config.json") {
            ConfigLoader.load(environment: ["XDG_CONFIG_HOME": dir], home: "/nonexistent")
        }
        resident.start(hidden: true)
        defer { resident.shutdown() }
        XCTAssertEqual(resident.loaded.config.hotkey, "f1")

        try manager.moveItem(atPath: dir + "/dotfiles/repo/config.json", toPath: dir + "/away/config.json")
        await waitUntil { resident.status().warnings.contains { $0.contains("repo/config.json, which is missing") } }
        XCTAssertEqual(resident.loaded.config.hotkey, "f1", "the running config stays")

        try write("f2", to: dir + "/away/config.json")
        try manager.moveItem(atPath: dir + "/away/config.json", toPath: dir + "/dotfiles/repo/config.json")
        await waitUntil { resident.loaded.config.hotkey == "f2" }
        XCTAssertFalse(resident.status().warnings.contains { $0.contains("missing") })

        // git also deletes the folders a checkout leaves empty.
        try manager.removeItem(atPath: dir + "/dotfiles")
        await waitUntil { resident.status().warnings.contains { $0.contains("repo/config.json, which is missing") } }
        try manager.createDirectory(atPath: dir + "/dotfiles/repo", withIntermediateDirectories: true)
        try write("f3", to: dir + "/dotfiles/repo/config.json")
        await waitUntil { resident.loaded.config.hotkey == "f3" }
        try write("f4", to: dir + "/dotfiles/repo/config.json")
        await waitUntil { resident.loaded.config.hotkey == "f4" }

        try manager.removeItem(atPath: dir + "/vestal/config.json")
        await waitUntil { resident.loaded.path == nil }
    }

    @MainActor
    func testAFirstConfigIsNoticed() async throws {
        let dir = try makeTemporaryDirectory().path
        let names = ["XDG_CONFIG_HOME", "VESTAL_CONFIG"]
        let saved = names.map { ProcessInfo.processInfo.environment[$0] }
        setenv("XDG_CONFIG_HOME", dir, 1)
        unsetenv("VESTAL_CONFIG")
        defer { for (name, value) in zip(names, saved) { if let value { setenv(name, value, 1) } else { unsetenv(name) } } }
        let (resident, _) = makeWatching { ConfigLoader.load() }
        XCTAssertNil(resident.loaded.path)
        resident.start(hidden: true)
        defer { resident.shutdown() }
        try write("f1", to: dir + "/vestal/config.json")
        await waitUntil { resident.loaded.config.hotkey == "f1" }
    }
    #endif

    // MARK: Shutdown

    @MainActor
    func testShutdownStopsEverything() async {
        let hotkeys = FakeHotkeys()
        let watcher = FakeWatcher()
        let loader = Loader(loaded(hotkey: "f3"))
        let (resident, surface, _) = make(loaded(hotkey: "f3"), hotkeys: hotkeys, watcher: watcher, load: loader)
        resident.start(hidden: false)
        resident.shutdown()
        XCTAssertTrue(watcher.stopped)
        XCTAssertEqual(hotkeys.registered.last, .some(nil), "the hotkey is released")
        resident.handle(IPCRequest(.toggle)) { _ in }
        watcher.change()
        XCTAssertEqual(resident.reload(), .failure("vestal is quitting"))
        await settle()
        XCTAssertEqual(surface.calls, ["show"])
        XCTAssertEqual(loader.calls, 0)
    }

    // MARK: Inbox

    @MainActor
    func testTheInboxHoldsCommandsUntilTheAppIsUp() async {
        let inbox = ResidentInbox()
        let replies = Locked<[IPCResponse]>([])
        inbox.deliver(IPCRequest(.show), reply: { replies.append($0) })
        inbox.deliver(IPCRequest(.status), reply: { replies.append($0) })
        XCTAssertEqual(replies.value, [])
        let (resident, surface, _) = make()
        resident.start(hidden: true)
        inbox.attach(resident)
        XCTAssertEqual(surface.calls, ["show"])
        XCTAssertEqual(replies.value.count, 2)
        XCTAssertEqual(replies.value.last?.status?.visible, true, "in order: shown, then asked")
        inbox.deliver(IPCRequest(.hide), reply: { replies.append($0) })
        XCTAssertEqual(surface.calls, ["show", "hide"])
    }

    // MARK: End to end

    /// The CLI's client, the socket and the resident, as `vestal` wires them
    /// (with the handler on the main queue).
    @MainActor
    func testOverTheSocket() async throws {
        let directory = try makeSocketDirectory()
        let path = directory + "/s.sock"
        let configFile = directory + "/config.json"
        try Data(#"{"sources": {"extra": {"type": "http", "url": "https://x.example"}}}"#.utf8)
            .write(to: URL(fileURLWithPath: configFile))

        let first = ConfigLoader.load(path: configFile)
        let (resident, surface, _) = make(first, load: { ConfigLoader.load(path: configFile) })
        let server = IPCServer(paths: [path], queue: .main) { command, reply in
            MainActor.assumeIsolated { resident.handle(command, reply: reply) }
        }
        defer { server.stop() }
        XCTAssertEqual(CLI.claim(hidden: true, start: { try server.start() }, client: { _ in .ok }), .run)
        resident.start(hidden: true)

        let status = try await send(.status, path)
        XCTAssertEqual(status.status?.configPath, configFile)
        XCTAssertEqual(status.status?.visible, false)
        XCTAssertEqual(status.status?.sources.contains { $0.name == "extra" && $0.type == "http" }, true)

        let toggled = try await send(.toggle, path)
        XCTAssertEqual(toggled, .ok)
        XCTAssertEqual(surface.calls, ["show"])
        XCTAssertTrue(resident.isVisible)

        // A second instance finds this one: bare vestal shows it, daemon
        // (same build) leaves it alone.
        let second = IPCServer(paths: [path], queue: .main) { _, reply in reply(.failure("wrong server")) }
        let daemon = await runOffMain {
            CLI.claim(hidden: true, start: { try second.start() }, client: { try IPCClient.send($0, paths: [path]) })
        }
        let pid = ProcessInfo.processInfo.processIdentifier
        XCTAssertEqual(daemon, .exit(CLI.Output(status: 0, stderr: "vestal: already running (pid \(pid))\n")))

        try Data("{ broken".utf8).write(to: URL(fileURLWithPath: configFile))
        let reload = try await send(.reload, path)
        XCTAssertFalse(reload.ok)
        XCTAssertEqual(resident.loaded, first)

        let hidden = await runOffMain { CLI.send(IPCRequest(.hide), client: { try IPCClient.send($0.command, paths: [path]) }, launch: {}) }
        XCTAssertEqual(hidden, CLI.Output(status: 0))
        XCTAssertFalse(resident.isVisible)

        let quit = try await send(.quit, path)
        XCTAssertEqual(quit, .ok)
        XCTAssertEqual(surface.calls.last, "quit")
    }

    // MARK: Helpers

    @MainActor
    private func make(
        _ loaded: LoadedConfig? = nil,
        hotkeys: FakeHotkeys? = nil,
        watcher: FakeWatcher? = nil,
        load: Loader? = nil,
        reloadDelay: TimeInterval = 0.3
    ) -> (Resident, FakeSurface, AppRuntime) {
        make(loaded ?? self.loaded(), hotkeys: hotkeys, watcher: watcher,
             load: { (load ?? Loader(self.loaded())).load() }, reloadDelay: reloadDelay)
    }

    @MainActor
    private func make(
        _ loaded: LoadedConfig,
        hotkeys: FakeHotkeys? = nil,
        watcher: FakeWatcher? = nil,
        load: @escaping () -> LoadedConfig,
        reloadDelay: TimeInterval = 0.3
    ) -> (Resident, FakeSurface, AppRuntime) {
        let surface = FakeSurface()
        let runtime = AppRuntime(config: loaded.config, fetcher: FakeFetcher(), cache: nil)
        let resident = Resident(loaded: loaded, runtime: runtime, surface: surface, hotkeys: hotkeys,
                                watcher: watcher, reloadDelay: reloadDelay, load: load,
                                watchedPath: { "/c.json" })
        surface.keep(resident)
        return (resident, surface, runtime)
    }

    @MainActor
    private func makeWithPinch() -> (Resident, FakeSurface, FakeGestures) {
        let gestures = FakeGestures()
        let surface = FakeSurface()
        let loaded = loaded(gesture: "pinch")
        let runtime = AppRuntime(config: loaded.config, fetcher: FakeFetcher(), cache: nil)
        let resident = Resident(loaded: loaded, runtime: runtime, surface: surface, gestures: gestures,
                                load: { loaded }, watchedPath: { "/c.json" })
        surface.keep(resident)
        return (resident, surface, gestures)
    }

    private func loaded(hotkey: String? = nil, gesture: String? = nil, extraSource: Bool = false) -> LoadedConfig {
        var config = Config(hotkey: hotkey, gesture: gesture)
        if extraSource { config.sources["extra"] = http("https://extra.example") }
        return LoadedConfig(path: "/c.json", config: config, merged: .object([:]), warnings: [])
    }

    /// Blocking client calls go to another thread; the server's handler
    /// needs the main queue.
    private func send(_ command: IPCCommand, _ path: String) async throws -> IPCResponse {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(with: Result { try IPCClient.send(command, paths: [path]) })
            }
        }
    }

    private func runOffMain<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: body()) }
        }
    }
}

// MARK: - Fakes

@MainActor
private final class FakeSurface: ResidentSurface {
    private(set) var calls: [String] = []
    private(set) var applied: [LoadedConfig] = []
    /// The resident holds its surface weakly; the app delegate owns both.
    private var resident: Resident?

    func keep(_ resident: Resident) { self.resident = resident }
    func clear() { calls = [] }
    func beginInteractiveShow() { calls.append("beginInteractiveShow") }
    func setInteractiveAlpha(_ alpha: Double) { calls.append("alpha \(alpha)") }
    func show() { calls.append("show") }
    func hide() { calls.append("hide") }
    func apply(_ loaded: LoadedConfig) { applied.append(loaded) }
    func quit() { calls.append("quit") }
}

@MainActor
private final class FakeGestures: GestureRegistrar {
    private(set) var handler: GestureHandler?
    var problem: String?

    func register(_ name: String?, handler: GestureHandler?) -> String? {
        self.handler = name == nil ? nil : handler
        return name == nil ? nil : problem
    }
}

@MainActor
private final class FakeHotkeys: HotkeyRegistrar {
    private(set) var registered: [HotkeySpec?] = []
    var refusal: String?
    private var action: (@MainActor () -> Void)?

    func register(_ spec: HotkeySpec?, action: @escaping @MainActor () -> Void) -> String? {
        registered.append(spec)
        self.action = spec == nil ? nil : action
        return spec == nil ? nil : refusal
    }

    func press() { action?() }
}

@MainActor
private final class FakeWatcher: ConfigWatcher {
    private(set) var paths: [String] = []
    private(set) var stopped = false
    private var onChange: (@MainActor () -> Void)?

    func watch(_ path: String, onChange: @escaping @MainActor () -> Void) {
        paths.append(path)
        self.onChange = onChange
    }

    func stop() {
        stopped = true
        onChange = nil
    }

    func change() { onChange?() }
}

/// Hands out `next` and counts the calls.
@MainActor
private final class Loader {
    var next: LoadedConfig
    private(set) var calls = 0

    init(_ first: LoadedConfig) { next = first }

    func load() -> LoadedConfig {
        calls += 1
        return next
    }
}
