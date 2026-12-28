import Foundation
@testable import VestalCore
import XCTest

// Views, keys and actions end to end, through
// the resident and its live render engine, with a fake runtime fetcher, fake
// media and audio providers and a fake command runner. The same core runs on
// macOS (the app observes the engine) and Linux (the headless daemon, or the
// GTK UI), so these tests are the "fake UI".

final class ViewsKeysActionsTests: XCTestCase {
    static let config = """
        { "version": 1, "defaultView": "main",
          "sources": {
            "m": { "type": "media", "player": "Spotify", "refresh": "1h" },
            "sys": { "type": "http", "url": "https://sys.example", "refresh": "1h" },
            "t": { "type": "http", "url": "https://t.example", "refresh": "1h" },
            "f": { "type": "http", "url": "https://f.example", "refresh": "1h", "when": "visible" }
          },
          "keys": { "c": { "copy": "hello {{ $view }}" }, "o": { "open": "https://example.com/{{ $view }}" },
                    "g": { "refresh": "*" }, "d": { "open": "-x" },
                    "r": { "run": ["toggle", "{{ $sources.t.on }}"], "confirm": "Sure?" } },
          "widgets": {
            "play": { "type": "text", "source": "m", "text": "{{ .state }}", "key": "x", "action": { "media": "playPause" } },
            "mute": { "type": "text", "source": "sys", "text": "{{ .audio.muted }}", "key": "u", "action": { "audio": "toggleMute" } },
            "flag": { "type": "text", "source": "t", "text": "{{ .on }}", "key": "f",
                      "action": { "run": ["toggle", "{{ .on }}"], "optimistic": ". + {on: (.on | not)}" } },
            "big": { "type": "text", "text": "focus view" },
            "note": { "type": "text", "source": "f", "text": "{{ .v }}" }
          },
          "views": {
            "main": { "key": "1", "children": ["play", "mute", "flag"], "keys": { "v": { "view": "focus" } } },
            "focus": { "key": "2", "title": "Focus", "children": ["big", "note"] }
          } }
        """

    // MARK: Fixture

    @MainActor
    final class Harness {
        let fetcher = FakeFetcher()
        let media = FakeMedia()
        let audio = FakeAudio()
        let surface = Surface()
        let runner: RenderActionRunner
        let runtime: AppRuntime
        let resident: Resident
        var updates: [RenderUpdate] = []
        /// Commands the fake runner started, and a gate that ends them.
        let log = CommandLog()
        var commands: [[String]] { log.commands }
        var commandResult: CommandResult {
            get { log.result }
            set { log.result = newValue }
        }
        var holdCommands: Bool {
            get { log.hold }
            set { log.hold = newValue }
        }
        var released: Bool {
            get { log.released }
            set { log.released = newValue }
        }

        /// A reload reads what `load` returns; by default the same config,
        /// never the user's own file.
        init(config: String = ViewsKeysActionsTests.config, observe: Bool = true, cache: SnapshotCache? = nil,
             load: (() -> LoadedConfig)? = nil) {
            fetcher.reply("media", .data(#"{"state": "playing", "title": "T", "player": "Spotify"}"#))
            fetcher.reply("https://sys.example", .data(#"{"audio": {"muted": false, "volume": 40}}"#))
            fetcher.reply("https://t.example", .data(#"{"on": false}"#))
            fetcher.reply("https://f.example", .data(#"{"v": "from f"}"#))
            let loaded = ConfigLoader.load(data: Data(config.utf8), path: "/test/config.json")
            runtime = AppRuntime(config: loaded.config, fetcher: fetcher, cache: cache)
            runner = RenderActionRunner(media: media, audio: audio)
            resident = Resident(loaded: loaded, runtime: runtime, surface: surface, load: load ?? { loaded },
                                watchedPath: { "/test/config.json" }, actions: runner)
            surface.resident = resident
            let log = self.log
            runner.runCommand = { argv, _, _ in
                await MainActor.run { log.commands.append(argv) }
                while await MainActor.run(body: { log.hold && !log.released }) {
                    try await Task.sleep(nanoseconds: 2_000_000)
                }
                return await MainActor.run { log.result }
            }
            runner.launch = { argv in
                await MainActor.run {
                    log.commands.append(argv)
                    return log.launchResult
                }
            }
            if observe {
                resident.engine.observe { [weak self] update in self?.updates.append(update) }
            }
        }

        var engine: RenderEngine { resident.engine }

        /// What a reload hands on.
        func reload(_ config: String) {
            let loaded = ConfigLoader.load(data: Data(config.utf8), path: "/test/config.json")
            runtime.apply(loaded.config)
            engine.apply(loaded)
        }

        func text(_ id: String) -> String? {
            guard case .text(let t)? = engine.snapshot?.root.node(withId: id)?.content else { return nil }
            return t.text
        }

        var effects: [RenderEffect] {
            updates.compactMap { if case .effect(let e) = $0 { return e } else { return nil } }
        }
    }

    @MainActor
    final class CommandLog {
        var commands: [[String]] = []
        var result = CommandResult(status: 0, stdout: Data(), stderr: Data())
        /// What an opened program did in its first seconds; nil: still open.
        var launchResult: CommandResult?
        var hold = false
        var released = false
    }

    @MainActor
    final class Surface: ResidentSurface {
        var calls: [String] = []
        var resident: Resident?
        func show() { calls.append("show") }
        func hide() { calls.append("hide") }
        func apply(_ loaded: LoadedConfig) {}
        func quit() {}
    }

    final class FakeMedia: MediaBackend, @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [String] = []
        var calls: [String] { lock.lock(); defer { lock.unlock() }; return _calls }
        func record(_ call: String) { lock.lock(); _calls.append(call); lock.unlock() }

        func read(_ wanted: [String]) async -> MediaReading {
            MediaReading(player: wanted.first, playing: .off, players: wanted)
        }

        func provider(for player: String) -> MediaProvider { Provider(player: player, media: self) }

        struct Provider: MediaProvider {
            let player: String
            let media: FakeMedia
            func playPause() { media.record("playPause \(player)") }
            func next() { media.record("next \(player)") }
            func previous() { media.record("previous \(player)") }
        }
    }

    final class FakeAudio: AudioProvider {
        var muted = false
        var calls: [String] = []
        func readVolume() async -> VolumeInfo? { VolumeInfo(level: 40, muted: muted) }
        func toggleMute() { muted.toggle(); calls.append("toggleMute") }
        func volumeUp() { calls.append("up") }
        func volumeDown() { calls.append("down") }
    }

    // MARK: Open targets from data

    func testOpenTargetPolicyForDataDerivedTargets() {
        for ok in ["http://example.com/a", "https://example.com/a?b=1", "mailto:a@example.com"] {
            XCTAssertTrue(OpenTarget.isDataSafe(ok), ok)
        }
        for bad in ["file:///etc/passwd", "/Applications/Foo.app", "smb://host/share", "javascript:alert(1)", "//host/x",
                    " https://example.com", "HTTPS://example.com", "https://example.com/a b", "https://x\n.com",
                    "x-apple.systempreferences:com.apple.preference", "-x", ""] {
            XCTAssertFalse(OpenTarget.isDataSafe(bad), bad)
        }
    }

    @MainActor
    func testDataDerivedOpenOnlyAllowsWebAndMailLinks() async throws {
        let targets = ["file:///etc/passwd", "/Applications/Foo.app", "smb://host/share", "javascript:alert(1)", "//host/x",
                       " https://example.com", "HTTPS://example.com"]
        var keys: [String: Any] = [
            "a": ["open": "{{ \"https://example.com/ok\" }}"],
            "z": ["open": "smb://host/literal"],
        ]
        for (n, t) in targets.enumerated() { keys[String(n)] = ["open": "{{ \"\(t)\" }}"] }
        let json: [String: Any] = ["version": 1, "keys": keys, "widgets": [String: Any]()]
        let config = String(decoding: try JSONSerialization.data(withJSONObject: json), as: UTF8.self)
        let h = Harness(config: config)
        h.resident.start(hidden: false)
        await waitUntil("shown") { h.engine.snapshot != nil }
        h.engine.key("a")
        await waitUntil("http opened") { h.commands.last?.last == "https://example.com/ok" }
        let opened = h.commands.count
        for n in targets.indices {
            h.resident.show()
            await waitUntil("shown \(n)") { h.engine.isVisible && h.engine.snapshot != nil }
            let before = h.effects.count
            h.engine.key(String(n))
            await waitUntil("refused \(n)") {
                h.effects.dropFirst(before).contains { if case .notify(_, let t) = $0 { return t.contains("refused") } else { return false } }
            }
        }
        XCTAssertEqual(h.commands.count, opened, "nothing refused was opened")
        // A literal target is the user's own and stays unrestricted.
        h.resident.show()
        await waitUntil("shown z") { h.engine.isVisible && h.engine.snapshot != nil }
        h.engine.key("z")
        await waitUntil("literal opened") { h.commands.last?.last == "smb://host/literal" }
    }

    // MARK: Views (7a)

    @MainActor
    func testShowExpressionViewOffBeforeFirstRenderKeepsCurrentView() async {
        let config = Self.config.replacingOccurrences(of: #""focus": { "key": "2","#,
                                                  with: #""focus": { "key": "2", "enabled": "false","#)
        let h = Harness(config: config)
        h.resident.start(hidden: true)
        h.engine.show(view: "focus")
        await waitUntil("main view") { h.engine.snapshot?.view == "main" }
        XCTAssertEqual(h.engine.view, "main")
        XCTAssertEqual(h.engine.snapshot?.views.map(\.name), ["main"])
    }

    @MainActor
    func testReloadDoesNotPublishAnOldViewFallback() async {
        let old = #"""
            { "sources": { "f": { "type": "http", "url": "https://f.example", "when": "visible" } },
              "widgets": { "w": { "type": "text", "text": "view" } },
              "views": {
                "a": { "children": ["w"] },
                "b": { "enabled": "$sources.f.v == \"from f\"", "children": ["w"] },
                "c": { "children": ["w"] } },
              "defaultView": "a" }
            """#
        let h = Harness(config: old)
        h.resident.start(hidden: true)
        _ = await h.runtime.fetchNow("f")
        h.engine.show(view: "b")
        await waitUntil("b shown") { h.engine.snapshot?.view == "b" }

        h.fetcher.reply("https://f.example", .data(#"{"v":"gone"}"#))
        _ = await h.runtime.fetchNow("f")
        let fresh = old.replacingOccurrences(of: #""enabled": "$sources.f.v == \"from f\"""#, with: #""enabled": true"#)
            .replacingOccurrences(of: #""c": { "children""#, with: #""c": { "enabled": false, "children""#)
        h.engine.apply(ConfigLoader.load(data: Data(fresh.utf8), path: "/test/config.json"))
        await waitUntil("new views") {
            let names = h.engine.snapshot?.views.map(\.name) ?? []
            return names.contains("b") && !names.contains("c")
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(["a", "b"].contains(h.engine.view))
        XCTAssertEqual(h.engine.snapshot?.view, h.engine.view)
    }

    private static let pages = #"""
        { "sources": { "a": { "type": "http", "url": "https://a.example", "when": "visible" },
                       "b": { "type": "http", "url": "https://b.example", "when": "visible" },
                       "on": { "type": "http", "url": "https://on.example" } },
          "widgets": { "a": { "type": "text", "source": "a", "text": "a" }, "b": { "type": "text", "source": "b", "text": "b" } },
          "views": { "a": { "children": ["a"] }, "b": { "children": ["b"] },
                     "c": { "enabled": "$sources.on != null", "children": ["b"] } },
          "defaultView": "a" }
        """#

    @MainActor
    func testShowingAViewFetchesNothingForTheOneBefore() async {
        for view in ["b", "c"] {
            let h = Harness(config: Self.pages)
            h.resident.start(hidden: true)
            await waitUntil("what `enabled` reads") { h.runtime.snapshot("on")?.data != nil }
            h.resident.show(view: view)
            await waitUntil("view \(view)") { h.engine.snapshot?.view == view }
            await waitUntil("b") { h.fetcher.count("https://b.example") == 1 }
            await settle()
            XCTAssertEqual(h.fetcher.count("https://a.example"), 0)
        }
    }

    /// `show` of a view whose `enabled` is still being evaluated, then a hide
    /// or a reload, in every order.
    @MainActor
    func testShowThenHideOrReloadEndsAsAsked() async {
        let steps: [String: (Harness) -> Void] = [
            "hide": { $0.resident.hide() },
            "reload": { $0.reload(ViewsKeysActionsTests.pages) },
        ]
        for order in [["hide"], ["reload"], ["hide", "reload"], ["reload", "hide"]] {
            for whileHidden in [false, true] {
                let h = Harness(config: Self.pages)
                h.engine.evaluatesWhileHidden = whileHidden
                h.resident.start(hidden: true)
                await waitUntil("what `enabled` reads") { h.runtime.snapshot("on")?.data != nil }
                await settle()
                let gate = DispatchSemaphore(value: 0)
                h.engine.queue.async { gate.wait() }
                h.resident.show(view: "c")
                for step in order { steps[step]?(h) }
                gate.signal()
                let shown = !order.contains("hide")
                if shown { await waitUntil("view c") { h.engine.isVisible && h.engine.snapshot?.view == "c" } }
                await settle()
                let name = "\(order) \(whileHidden)"
                XCTAssertEqual(h.resident.isVisible, shown, name)
                XCTAssertEqual(h.engine.isVisible, shown, name)
                XCTAssertEqual(h.runtime.isVisible, shown, name)
                XCTAssertEqual(h.fetcher.count("https://a.example"), 0, name)
            }
        }
    }

    /// `show` and `press` right after each other: the key is pressed on the
    /// view asked for, and `press` is answered.
    @MainActor
    func testAKeyWhileAShowIsPendingGoesToItsView() async {
        let h = Harness(config: Self.pages.replacingOccurrences(of: #""children": ["b"] } },"#,
                                                                with: #""keys": { "g": { "view": "b" } }, "children": ["b"] } },"#))
        h.resident.start(hidden: true)
        await waitUntil("what `enabled` reads") { h.runtime.snapshot("on")?.data != nil }
        await settle()
        let gate = DispatchSemaphore(value: 0)
        h.engine.queue.async { gate.wait() }
        h.resident.show(view: "c")
        let replies = Locked<[IPCResponse]>([])
        for key in ["q", "g"] {
            var press = IPCRequest(.press)
            press.key = key
            h.resident.handle(press) { replies.append($0) }
        }
        gate.signal()
        await waitUntil("view b") { h.engine.snapshot?.view == "b" }
        XCTAssertEqual(replies.value, [.failure("key q: not bound in view c"), .ok])
    }

    /// Hidden before the first evaluation ended: nobody hears "visible" last.
    @MainActor
    func testAHideDuringTheFirstEvaluationIsTheLastWord() async {
        let h = Harness(config: Self.pages)
        h.engine.evaluatesWhileHidden = true
        h.resident.start(hidden: true)
        await waitUntil("evaluated") { h.engine.snapshot != nil }
        h.resident.show(view: "b")
        h.resident.hide()
        await waitUntil("evaluated on b") { h.engine.snapshot?.view == "b" }
        await settle()
        let visible = h.updates.compactMap { update -> Bool? in
            if case .visibility(let visible, _) = update { return visible } else { return nil }
        }
        XCTAssertEqual(visible, [false])
    }

    @MainActor
    func testShowAndToggleWithViews() async {
        let h = Harness()
        h.resident.start(hidden: true)
        let replies = Locked<[IPCResponse]>([])
        var request = IPCRequest(.show, view: "focus")
        h.resident.handle(request) { replies.append($0) }
        XCTAssertEqual(replies.value.last, .ok)
        await waitUntil("the focus view") { h.engine.snapshot?.view == "focus" }
        XCTAssertEqual(h.text("focus/big"), "focus view")
        XCTAssertEqual(h.engine.snapshot?.views.map(\.name), ["focus", "main"])
        XCTAssertEqual(h.resident.status().view, "focus")
        // The snapshot, then visibility.
        guard case .visibility(true, "focus")? = h.updates.last(where: { if case .visibility = $0 { return true } else { return false } }) else {
            return XCTFail("no visibility message")
        }

        // toggle <view>: hides when shown on it...
        request = IPCRequest(.toggle, view: "focus")
        h.resident.handle(request) { replies.append($0) }
        XCTAssertFalse(h.resident.isVisible)
        XCTAssertNil(h.resident.status().view)
        // ...shows it when hidden...
        h.resident.handle(request) { replies.append($0) }
        XCTAssertTrue(h.resident.isVisible)
        await waitUntil("focus again") { h.engine.snapshot?.view == "focus" && h.engine.isVisible }
        // ...and switches to it when shown on another view.
        h.resident.handle(IPCRequest(.toggle, view: "main")) { replies.append($0) }
        XCTAssertTrue(h.resident.isVisible)
        await waitUntil("main") { h.engine.snapshot?.view == "main" }
        // `show` alone opens defaultView.
        h.engine.key("2")
        await waitUntil("focus by key") { h.engine.snapshot?.view == "focus" }
        h.resident.handle(IPCRequest(.show)) { replies.append($0) }
        await waitUntil("defaultView") { h.engine.snapshot?.view == "main" }
        XCTAssertEqual(h.surface.calls, ["show", "hide", "show", "show", "show"])

        // Unknown views: not found (exit 4 in the CLI), nothing changes.
        h.resident.handle(IPCRequest(.show, view: "nope")) { replies.append($0) }
        XCTAssertEqual(replies.value.last?.ok, false)
        XCTAssertEqual(replies.value.last?.code, IPCResponse.notFound)
        h.resident.handle(IPCRequest(.toggle, view: "focsu")) { replies.append($0) }
        XCTAssertEqual(replies.value.last?.code, IPCResponse.notFound)
        XCTAssertEqual(replies.value.last?.error, "no view named \"focsu\" (the config has: focus, main); did you mean \"focus\"?")
        XCTAssertTrue(h.resident.isVisible)
    }

    /// A visible-only source read only by another view is fetched when that
    /// view is shown, not before (views not shown cost nothing).
    @MainActor
    func testVisibleOnlySourcesFollowTheView() async {
        let h = Harness()
        h.resident.start(hidden: false)
        await waitUntil("main") { h.text("main/play") == "playing" }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(h.fetcher.count("https://f.example"), 0)
        XCTAssertEqual(h.runtime.view, "main")
        h.engine.key("2")
        await waitUntil("f fetched") { h.text("focus/note") == "from f" }
        XCTAssertEqual(h.runtime.view, "focus")
    }

    @MainActor
    func testViewKeysTabAndPress() async {
        let h = Harness()
        h.resident.start(hidden: false)
        await waitUntil("main") { h.engine.snapshot?.view == "main" && h.text("main/play") == "playing" }
        // A view's own keys, then tab cycling in key order.
        h.engine.key("v")
        await waitUntil("v → focus") { h.engine.snapshot?.view == "focus" }
        h.engine.key("tab")
        await waitUntil("tab → main") { h.engine.snapshot?.view == "main" }
        h.engine.key("shift+tab")
        await waitUntil("shift+tab → focus") { h.engine.snapshot?.view == "focus" }
        h.engine.key("1")
        await waitUntil("1 → main") { h.engine.snapshot?.view == "main" }

        // `vestal press` goes to the engine while shown, and fails while hidden.
        let replies = Locked<[IPCResponse]>([])
        var press = IPCRequest(.press)
        press.key = "2"
        h.resident.handle(press) { replies.append($0) }
        await waitUntil("press 2") { h.engine.snapshot?.view == "focus" }
        XCTAssertEqual(replies.value, [.ok])
        press.key = "Q"
        h.resident.handle(press) { replies.append($0) }
        await waitUntil("press q") { replies.value.count == 2 }
        XCTAssertEqual(replies.value.last, .failure("key q: not bound in view focus"))
        h.resident.hide()
        h.resident.handle(press) { replies.append($0) }
        XCTAssertEqual(replies.value.last?.ok, false)
        press.key = nil
        h.resident.handle(press) { replies.append($0) }
        XCTAssertEqual(replies.value.last?.error, "press needs a key")
    }

    @MainActor
    func testEscapeAndTheInfoPopup() async {
        let h = Harness()
        h.resident.start(hidden: false)
        await waitUntil("shown") { h.engine.snapshot != nil }
        await waitUntil("the sources") { h.text("main/flag") == "false" && h.text("main/play") == "playing" && h.text("main/mute") == "false" }
        h.updates = []
        h.engine.key("alt+i")
        await waitUntil("info popup") { h.engine.snapshot?.popup != nil }
        XCTAssertEqual(h.engine.snapshot?.popup?.width, 360)
        let texts = h.engine.snapshot?.popup?.node.allTexts ?? []
        XCTAssertTrue(texts.contains("VESTAL"))
        XCTAssertTrue(texts.contains(BuildInfo.version))
        XCTAssertTrue(texts.contains("/test/config.json"))
        XCTAssertTrue(texts.contains("v1"))
        // alt+i again closes it; so does Escape, which hides only without a popup.
        h.engine.key("alt+i")
        await waitUntil("closed") { h.engine.snapshot?.popup == nil }
        // Only the popup is sent, not the page under it.
        let sent = h.updates.map { update in
            guard case .patch(let patch) = update, patch.ops.count == 1, case .popup(let popup) = patch.ops[0] else { return "more" }
            return popup == nil ? "closed" : "open"
        }
        XCTAssertEqual(sent, ["open", "closed"])
        h.engine.key("alt+i")
        await waitUntil("open again") { h.engine.snapshot?.popup != nil }
        h.engine.key("escape")
        await waitUntil("escape closes") { h.engine.snapshot?.popup == nil }
        XCTAssertTrue(h.resident.isVisible)
        h.engine.key("escape")
        await waitUntil("escape hides") { !h.resident.isVisible }
        XCTAssertEqual(h.surface.calls, ["show", "hide"])
    }

    // MARK: Actions (7b)

    @MainActor
    func testMediaFlipsAtOnceAndAnOlderPollCannotUndoIt() async {
        let h = Harness()
        h.resident.start(hidden: false)
        await waitUntil("playing") { h.text("main/play") == "playing" }
        // A poll that starts before the click and ends after it...
        h.fetcher.reply("media", .hold)
        let before = h.fetcher.count("media")
        let poll = Task { await h.runtime.fetchNow("m") }
        await waitUntil("poll started") { h.fetcher.count("media") > before }
        try? await Task.sleep(nanoseconds: 20_000_000)
        h.engine.key("x")
        await waitUntil("paused at once") { h.text("main/play") == "paused" }
        XCTAssertEqual(h.media.calls, ["playPause Spotify"])
        h.fetcher.release("media")
        _ = await poll.value
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(h.text("main/play"), "paused", "a poll that began before the click can't undo it")
        // A fetch that starts after the click replaces it.
        h.fetcher.reply("media", .data(#"{"state": "playing", "player": "Spotify"}"#))
        _ = await h.runtime.fetchNow("m")
        await waitUntil("the real state") { h.text("main/play") == "playing" }
    }

    @MainActor
    func testTheNextFetchReplacesAFlipAlsoAfterTheClockWentBack() async {
        let h = Harness()
        h.engine.now = { Date().addingTimeInterval(3600) }
        h.resident.start(hidden: false)
        await waitUntil("playing") { h.text("main/play") == "playing" }
        h.engine.key("x")
        await waitUntil("paused at once") { h.text("main/play") == "paused" }
        h.engine.now = Date.init
        _ = await h.runtime.fetchNow("m")
        await waitUntil("the real state") { h.text("main/play") == "playing" }
    }

    @MainActor
    func testAudioMutesAtOnce() async {
        let h = Harness()
        h.resident.start(hidden: false)
        await waitUntil("unmuted") { h.text("main/mute") == "false" }
        h.engine.key("u")
        await waitUntil("muted") { h.text("main/mute") == "true" }
        XCTAssertEqual(h.audio.calls, ["toggleMute"])
        func step(_ json: String, _ command: String) -> String? {
            guard case .success(let value) = AnyJSON.parse(Data(json.utf8)) else { return nil }
            return RenderEngine.optimisticAudio(value, command)?.canonicalText()
        }
        XCTAssertEqual(step(#"{"audio": {"volume": 98, "muted": false}}"#, "volumeUp"), #"{"audio":{"muted":false,"volume":100}}"#)
        XCTAssertEqual(step(#"{"audio": {"volume": 3, "muted": false}}"#, "volumeDown"), #"{"audio":{"muted":false,"volume":0}}"#)
        XCTAssertNil(step(#"{"audio": {"volume": null, "muted": null}}"#, "toggleMute"), "no output device: nothing to flip")
    }

    @MainActor
    func testAFailedRunIsScrubbedBeforeItIsShortened() async throws {
        let token = String(repeating: "0123456789abcdef", count: 25)
        let file = try makeTemporaryDirectory().appendingPathComponent("token")
        try token.write(to: file, atomically: true, encoding: .utf8)
        let h = Harness(config: """
        {"version": 1, "secrets": {"t": {"file": "\(file.path)"}}, "keys": {"x": {"run": ["deploy"]}}}
        """)
        h.resident.start(hidden: false)
        let shown = "deploy exited with status 1: bad credentials: Bearer <secret>"
        for (end, text) in [("", shown), (String(repeating: "x", count: 900), shown + String(repeating: "x", count: 300 - shown.count) + "...")] {
            h.commandResult = CommandResult(status: 1, stdout: Data(), stderr: Data("bad credentials: Bearer \(token)\(end)\n".utf8))
            let before = h.effects.count
            h.engine.key("x")
            await waitUntil("notify") { h.effects.count > before }
            XCTAssertEqual(h.effects.last, .notify(level: "error", text: text))
        }
    }

    @MainActor
    func testAFailedOpenIsReported() async {
        let h = Harness()
        h.resident.start(hidden: false)
        h.log.launchResult = CommandResult(status: 3, stdout: Data(), stderr: Data())
        h.engine.key("o")
        await waitUntil("notify") { !h.effects.isEmpty }
        #if os(macOS)
        let program = "open"
        #else
        let program = "xdg-open"
        #endif
        XCTAssertEqual(h.effects, [.notify(level: "error", text: "\(program) https://example.com/main exited with status 3")])
    }

    @MainActor
    func testRunIsOptimisticUntilTheNextFetchAndReportsFailures() async {
        let h = Harness()
        h.holdCommands = true
        h.commandResult = CommandResult(status: 1, stdout: Data(), stderr: Data("boom\n".utf8))
        h.resident.start(hidden: false)
        await waitUntil("off") { h.text("main/flag") == "false" }
        let fetches = h.fetcher.count("https://t.example")
        h.engine.key("f")
        await waitUntil("optimistic on") { h.text("main/flag") == "true" }
        XCTAssertEqual(h.commands, [["toggle", "false"]], "the argv, evaluated in the widget's scope")
        // While the command runs, a poll doesn't undo the optimistic value.
        _ = await h.runtime.fetchNow("t")
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(h.text("main/flag"), "true")
        // It fails: notify, a diagnostic, then the source is fetched again
        // and the real value replaces the optimistic one.
        h.released = true
        await waitUntil("notify") { !h.effects.isEmpty }
        XCTAssertEqual(h.effects, [.notify(level: "error", text: "toggle exited with status 1: boom")])
        await waitUntil("refetched") { h.fetcher.count("https://t.example") >= fetches + 2 }
        await waitUntil("real value") { h.text("main/flag") == "false" }
        await waitUntil("diagnostic") { h.engine.snapshot?.diagnostics.contains { $0.code == "action-failed" } == true }
    }

    @MainActor
    func testAFailedActionStaysOnTopUntilALaterOneWorks() async throws {
        let todo = try makeTemporaryDirectory().appendingPathComponent("todo.md")
        try Data("- [ ] a\n".utf8).write(to: todo)
        let h = Harness(config: """
            { "version": 1,
              "keys": { "x": { "run": ["bad"] }, "y": [ { "run": ["bad"] }, { "open": "https://a.example", "hide": false } ],
                        "z": { "open": "https://a.example", "hide": false },
                        "t": { "toggleTodo": "\(todo.path)", "line": "1", "match": "a", "hash": "\(TodoChecklist.hash(Data("- [ ] a\n".utf8)))" } },
              "widgets": { "w": { "type": "text", "text": "w" } }, "views": { "main": { "children": ["w"] } } }
            """)
        h.commandResult = CommandResult(status: 1, stdout: Data(), stderr: Data("no disk\n".utf8))
        h.resident.start(hidden: false)
        await waitUntil("shown") { h.text("main/w") == "w" }
        let opening = Locked(true)
        h.runner.launch = { _ in
            while opening.value { try await Task.sleep(nanoseconds: 2_000_000) }
            return nil
        }
        for (keys, later) in [(["z", "x"], "z"), (["y"], "t")] {
            opening.mutate { $0 = true }
            for key in keys { h.engine.key(key) }
            await waitUntil("the reason") { h.text("main/^notice") == "bad exited with status 1: no disk" }
            // The link of an earlier key or of the same one opens after that,
            // and after a key that does nothing.
            h.engine.key("q")
            await settle()
            opening.mutate { $0 = false }
            await settle()
            XCTAssertEqual(h.engine.snapshot?.root.children.map(\.id), ["main/^notice", "main/w"], "\(keys)")
            XCTAssertEqual(h.engine.snapshot?.diagnostics.map(\.code), ["action-failed"])
            h.engine.key(later)
            await waitUntil("a success of \(later)") { h.text("main/^notice") == nil }
            XCTAssertEqual(h.engine.snapshot?.diagnostics, [])
        }
        h.engine.key("x")
        await waitUntil("the reason again") { h.text("main/^notice") != nil }
        h.resident.hide()
        h.resident.show()
        await waitUntil("gone after a hide") { h.engine.isVisible && h.text("main/^notice") == nil }
    }

    @MainActor
    func testALinkThatFailsAfterTheHideIsReportedAtTheNextShow() async {
        // A refused one fails in the same turn as the hide.
        for action in [#"{ "open": "https://a.example" }"#, #"{ "open": "{{ \"file:///x\" }}", "hide": true }"#] {
            let h = Harness(config: """
                { "version": 1, "keys": { "o": \(action) },
                  "widgets": { "w": { "type": "text", "text": "w" } }, "views": { "main": { "children": ["w"] } } }
                """)
            h.log.launchResult = CommandResult(status: 3, stdout: Data(), stderr: Data())
            h.resident.start(hidden: false)
            await waitUntil("shown") { h.text("main/w") == "w" }
            h.engine.key("o")
            await waitUntil("hidden, then failed") { !h.engine.isVisible && !h.effects.isEmpty }
            h.resident.show()
            await waitUntil("the reason") { h.text("main/^notice") != nil }
            // The same reason again, while that one is on screen.
            h.engine.key("o")
            await waitUntil("failed again") { !h.engine.isVisible && h.effects.count == 2 }
            h.updates = []
            h.resident.show()
            await waitUntil("shown again") { h.updates.contains { if case .snapshot = $0 { return true } else { return false } } }
            XCTAssertNotNil(h.text("main/^notice"), action)
            h.resident.hide()
            h.resident.show()
            await waitUntil("seen once") { h.text("main/^notice") == nil }
        }
    }

    /// The effects of the `run` actions so far, held by the caller.
    @MainActor
    private func runs(_ recorder: Recorder) -> [RenderActionEffect] {
        recorder.effects.filter { if case .run = $0 { return true } else { return false } }
    }

    @MainActor
    func testTheDockerRecipeShowsAContainerRestarting() async throws {
        let recipe = try XCTUnwrap(DocsCommand.recipes.first { $0.name == "docker" })
        let h = Harness(config: try XCTUnwrap(RecipeTests.jsonBlocks(recipe.text).first).text)
        h.fetcher.reply("docker ps --all --format json", .data(#"""
            ["{\"ID\":\"a1\",\"Names\":\"db\",\"Image\":\"postgres\",\"State\":\"running\",\"Status\":\"Up 2 days\"}",
             "{\"ID\":\"b2\",\"Names\":\"web\",\"Image\":\"caddy\",\"State\":\"running\",\"Status\":\"Up 3 days\"}"]
            """#))
        h.fetcher.reply("calendar", .data("[]"))
        h.holdCommands = true
        h.resident.start(hidden: false)
        func texts() -> [String] { h.engine.snapshot?.root.node(withId: "main/docker")?.allTexts ?? [] }
        await waitUntil("the containers") { texts().contains("Up 3 days") }
        XCTAssertEqual(texts(), ["CONTAINERS (2 RUNNING)", "db", "postgres", "Up 2 days", "web", "caddy", "Up 3 days"])
        h.engine.invoke(id: "main/docker/1/@b2")
        await waitUntil("the question") { h.engine.snapshot?.popup?.node.allTexts.first == "Restart web?" }
        XCTAssertEqual(h.commands, [])
        h.engine.key("enter")
        await waitUntil("restarting") { texts().contains("Restarting") }
        XCTAssertEqual(h.commands, [["docker", "restart", "web"]])
        XCTAssertEqual(texts(), ["CONTAINERS (1 RUNNING)", "db", "postgres", "Up 2 days", "web", "caddy", "Restarting"])
        XCTAssertEqual(h.engine.snapshot?.diagnostics, [])
        h.released = true
        await waitUntil("the real state") { texts().contains("Up 3 days") }
    }

    @MainActor
    func testAnOptimisticTextOfARawSourceIsUsedAsItIs() async {
        let h = Harness(config: """
            { "version": 1, "sources": { "t": { "type": "http", "url": "https://t.example", "parse": "raw", "refresh": "1h" } },
              "widgets": { "w": { "type": "text", "source": "t", "text": "{{ . }}", "key": "f",
                                  "action": { "run": ["x"], "optimistic": "\\"now \\" + ." } } },
              "views": { "main": { "children": ["w"] } } }
            """)
        h.fetcher.reply("https://t.example", .data("on"))
        h.holdCommands = true
        h.resident.start(hidden: false)
        await waitUntil("on") { h.text("main/w") == "on" }
        h.engine.key("f")
        await waitUntil("now on") { h.text("main/w") == "now on" }
        h.released = true
        await waitUntil("on again") { h.text("main/w") == "on" }
    }

    @MainActor
    func testOverlappingRunsKeepTheOptimisticValueUntilBothEnd() async {
        let h = Harness()
        let recorder = Recorder()
        h.engine.actions = recorder
        h.fetcher.reply("https://t.example", .data(#"{"on": false, "n": 0}"#))
        h.reload(Self.config.replacingOccurrences(of: ". + {on: (.on | not)}", with: ". + {on: (.n + 1), n: (.n + 1)}"))
        h.resident.start(hidden: false)
        await waitUntil("off") { h.text("main/flag") == "false" }
        h.engine.key("f")
        await waitUntil("the first") { h.text("main/flag") == "1" }
        h.engine.key("f")
        await waitUntil("the second, on top") { h.text("main/flag") == "2" }
        let effects = runs(recorder)
        XCTAssertEqual(effects.count, 2)
        h.engine.actionFinished(effects[0], click: 1, error: nil)
        _ = await h.runtime.fetchNow("t")
        await settle()
        XCTAssertEqual(h.text("main/flag"), "2", "the second still runs")
        h.engine.actionFinished(effects[1], click: 2, error: nil)
        await settle()
        XCTAssertEqual(h.text("main/flag"), "2", "until the next fetch")
        _ = await h.runtime.fetchNow("t")
        await waitUntil("the real value") { h.text("main/flag") == "false" }
    }

    @MainActor
    func testAMediaActionGoesThroughTheTransformOnceAlsoDuringARun() async {
        // `title` is gone after the transform: twice would fail.
        let h = Harness(config: """
            { "version": 1,
              "sources": { "m": { "type": "media", "player": "Spotify", "refresh": "1h", "transform": "{state, shown: (.title | ascii_upcase)}" } },
              "widgets": {
                "w": { "type": "text", "source": "m", "text": "{{ .state }} {{ .shown }}", "key": "x", "action": { "media": "playPause" } },
                "like": { "type": "text", "source": "m", "text": "like", "key": "f",
                          "action": { "run": ["like"], "optimistic": ". + {shown: (.shown + \\" LIKED\\")}" } } },
              "views": { "main": { "children": ["w", "like"] } } }
            """)
        let recorder = Recorder()
        h.engine.actions = recorder
        h.resident.start(hidden: false)
        await waitUntil("playing") { h.text("main/w") == "playing T" }
        h.engine.key("x")
        await waitUntil("paused") { h.text("main/w") == "paused T" }
        h.engine.key("f")
        await waitUntil("liked, on top of the flip") { h.text("main/w") == "paused T LIKED" }
        h.engine.key("x")
        await waitUntil("playing, on top of the run") { h.text("main/w") == "playing T LIKED" }
        XCTAssertEqual(h.engine.snapshot?.diagnostics, [])
        _ = await h.runtime.fetchNow("m")
        await settle()
        XCTAssertEqual(h.text("main/w"), "playing T LIKED", "the run has not ended")
        for effect in runs(recorder) { h.engine.actionFinished(effect, click: h.engine.click, error: nil) }
        _ = await h.runtime.fetchNow("m")
        await waitUntil("the real title") { h.text("main/w") == "playing T" }
    }

    @MainActor
    func testCopyOpenAndRefresh() async {
        let h = Harness()
        h.resident.start(hidden: false)
        await waitUntil("shown") { h.engine.snapshot != nil }
        // copy: an effect for the UI, evaluated at trigger time.
        h.engine.key("c")
        await waitUntil("copy") { h.effects.contains(.copy("hello main")) }
        // open: through `open`/`xdg-open`, and it hides the dashboard.
        h.engine.key("o")
        await waitUntil("open") { !h.resident.isVisible }
        #if os(macOS)
        await waitUntil("open started") { h.commands.last == ["open", "https://example.com/main"] }
        XCTAssertEqual(h.commands.last, ["open", "https://example.com/main"])
        #else
        await waitUntil("xdg-open started") { h.commands.last == ["xdg-open", "https://example.com/main"] }
        XCTAssertEqual(h.commands.last, ["xdg-open", "https://example.com/main"])
        #endif
        // A target that looks like an option is opened as a relative path.
        h.resident.show()
        await waitUntil("shown for d") { h.engine.isVisible && h.engine.snapshot != nil }
        h.engine.key("d")
        await waitUntil("open -x") { !h.resident.isVisible }
        #if os(macOS)
        await waitUntil("open started") { h.commands.last == ["open", "./-x"] }
        XCTAssertEqual(h.commands.last, ["open", "./-x"])
        #else
        await waitUntil("xdg-open started") { h.commands.last == ["xdg-open", "./-x"] }
        XCTAssertEqual(h.commands.last, ["xdg-open", "./-x"])
        #endif
        // refresh "*": every source fetched now.
        h.resident.show()
        await waitUntil("shown again") { h.engine.isVisible && h.engine.snapshot != nil }
        let before = h.fetcher.count("https://sys.example")
        h.engine.key("g")
        await waitUntil("refreshed") { h.fetcher.count("https://sys.example") > before }
    }

    @MainActor
    func testCopyWithoutAUIGoesToTheHandler() async {
        let h = Harness(observe: false)
        let recorder = Recorder()
        h.engine.actions = recorder
        h.resident.start(hidden: false)
        try? await Task.sleep(nanoseconds: 50_000_000)
        h.engine.key("c")
        await waitUntil("handler copy") { recorder.effects.contains(.copy("hello main")) }
    }

    @MainActor
    final class Recorder: RenderActionHandler {
        var effects: [RenderActionEffect] = []
        func perform(_ effect: RenderActionEffect, engine: RenderEngine) { effects.append(effect) }
    }

    @MainActor
    func testReloadKeepsTheViewWhenItStillExists() async {
        let h = Harness()
        h.resident.start(hidden: true)
        h.resident.show(view: "focus")
        await waitUntil("focus") { h.engine.snapshot?.view == "focus" }
        let fresh = ConfigLoader.load(data: Data(Self.config.replacingOccurrences(of: "focus view", with: "reloaded").utf8),
                                      path: "/test/config.json")
        h.engine.apply(fresh)
        await waitUntil("reloaded") { h.text("focus/big") == "reloaded" }
    }

    @MainActor
    func testReloadWithAPopupOpenKeepsTheViewAndClosesThePopup() async {
        func load(_ config: String) -> LoadedConfig { ConfigLoader.load(data: Data(config.utf8), path: "/test/config.json") }
        var next = load(Self.config.replacingOccurrences(of: "focus view", with: "reloaded"))
        let h = Harness(load: { next })
        h.resident.start(hidden: true)
        h.resident.show(view: "focus")
        await waitUntil("focus") { h.engine.snapshot?.view == "focus" }
        h.engine.key("alt+i")
        await waitUntil("the popup") { h.engine.snapshot?.popup != nil }
        XCTAssertEqual(h.resident.reload(), .ok)
        await waitUntil("the new config") { h.text("focus/big") == "reloaded" }
        XCTAssertNil(h.engine.snapshot?.popup)
        XCTAssertEqual(h.resident.status().view, "focus")
        XCTAssertTrue(h.resident.isVisible)

        // The view on screen goes: the default one takes its place.
        next = load(Self.config.replacingOccurrences(of: #""focus": { "key": "2","#, with: #""other": { "key": "2","#)
            .replacingOccurrences(of: #"{ "view": "focus" }"#, with: #"{ "view": "other" }"#))
        XCTAssertEqual(h.resident.reload(), .ok)
        await waitUntil("the default view") { h.engine.snapshot?.view == "main" }
        XCTAssertEqual(h.resident.status().view, "main")
        XCTAssertTrue(h.resident.isVisible)
    }

    @MainActor
    func testDamagedCacheFilesAreIgnoredAndReplaced() async throws {
        let cache = SnapshotCache(directory: try makeTemporaryDirectory().path)
        let source = SourceConfig(type: "http", url: "https://f.example")
        cache.save(SourceSnapshot(data: Data(#"{"v": 1}"#.utf8), fetchedAt: Date()), source: source, as: "f")
        SnapshotCache.flush()
        let file = URL(fileURLWithPath: cache.path(for: "f"))
        let whole = try Data(contentsOf: file)
        try whole.prefix(whole.count / 2).write(to: file)
        let history = URL(fileURLWithPath: try XCTUnwrap(HistoryStore(cache: cache).path(for: "f")))
        try FileManager.default.createDirectory(at: history.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"histories": [1, 2, 3]}"#.utf8).write(to: history)

        let h = Harness(config: #"""
            { "sources": { "f": { "type": "http", "url": "https://f.example", "refresh": "1h",
                                  "history": { "v": { "value": ".v", "size": 5 } } } },
              "widgets": { "note": { "type": "text", "source": "f", "text": "{{ .v }}" } },
              "views": { "main": { "children": ["note"] } } }
            """#, cache: cache)
        XCTAssertNil(h.runtime.snapshot("f")?.data)
        XCTAssertEqual(h.runtime.histories.values(source: "f", name: "v"), [])
        h.fetcher.reply("https://f.example", .data(#"{"v": 2}"#))
        h.resident.start(hidden: false)
        await waitUntil("the fetched value") { h.text("main/note") == "2" }

        XCTAssertEqual(cache.load("f")?.snapshot.data, Data(#"{"v": 2}"#.utf8))
        let restarted = HistoryStore(cache: cache)
        restarted.configure(source: "f", specs: ["v": HistorySpec(value: ".v", size: 5)], refresh: 3600)
        XCTAssertEqual(restarted.values(source: "f", name: "v"), [2])
    }

    // MARK: Keys (7c) and the CLI

    func testBindingsFollowThePrecedence() throws {
        let loaded = ConfigLoader.load(data: Data(Self.config.utf8), path: "/test/config.json")
        let model = RenderConfigModel(loaded: loaded)
        let session = RenderSession(model: model)
        // A widget whose source has no data yet is not drawn, so has no key.
        let data = RenderData(sources: ["m": try JQValue.parse(#"{"state": "playing"}"#)], metas: [:], names: model.sourceNames)
        _ = session.render(data: data, now: Date())
        XCTAssertEqual(session.binding(for: "x")?.level, "widget")
        XCTAssertEqual(session.binding(for: "x")?.id, "main/play")
        XCTAssertEqual(session.binding(for: "v")?.level, "view")
        XCTAssertEqual(session.binding(for: "c")?.level, "global")
        XCTAssertEqual(session.binding(for: "2")?.level, "view-key")
        XCTAssertEqual(session.binding(for: "tab")?.level, "tab")
        XCTAssertEqual(session.binding(for: "tab")?.action, .object(["view": .string("focus")]))
        XCTAssertEqual(session.binding(for: "escape")?.level, "reserved")
        XCTAssertEqual(session.binding(for: "alt+i")?.level, "reserved")
        XCTAssertEqual(session.binding(for: "Alt+I")?.level, "reserved")
        XCTAssertNil(session.binding(for: "q"))
    }

    func testPressDryRun() throws {
        let dir = try makeTemporaryDirectory()
        let path = dir.appendingPathComponent("config.json").path
        try Data(Self.config.utf8).write(to: URL(fileURLWithPath: path))
        try Data(#"{"on": true}"#.utf8).write(to: dir.appendingPathComponent("t.json"))
        let noInstance: RenderCommands.Client = { _ in throw IPCError.notRunning(path: "/none") }
        func press(_ args: [String]) -> CLI.Output {
            PressCommand.run(args + ["--dry-run", "--config", path, "--data", dir.path], platform: SourcePlatform(),
                             client: noInstance)
        }
        var out = press(["f"])
        XCTAssertEqual(out.status, 0)
        XCTAssertTrue(out.stdout.contains("binding: widget main/flag"), out.stdout)
        XCTAssertTrue(out.stdout.contains(#"does: run ["toggle","true"], timeout 30s, optimistic update of t, then refresh t"#), out.stdout)
        out = press(["r"])
        XCTAssertTrue(out.stdout.contains(#"does: ask "Sure?", and on enter run toggle true"#), out.stdout)
        out = press(["2"])
        XCTAssertTrue(out.stdout.contains("binding: view-key"), out.stdout)
        XCTAssertTrue(out.stdout.contains("does: show view focus"), out.stdout)
        out = press(["alt+i", "--json"])
        XCTAssertTrue(out.stdout.contains(#""does":["open the info popup"]"#), out.stdout)
        out = press(["q"])
        XCTAssertEqual(out.status, 1)
        out = press(["escape", "--press", "alt+i"])
        XCTAssertTrue(out.stdout.contains("does: close the popup"), out.stdout)
        out = press(["x", "--view", "nope"])
        XCTAssertEqual(out.status, 4)

        // The config vestal loads itself (not a draft): still no command runs.
        let marker = dir.appendingPathComponent("ran").path
        let commandConfig = """
            { "sources": { "c": { "type": "command", "argv": ["touch", "\(marker)"] } },
              "widgets": { "w": { "type": "text", "source": "c", "loading": "show", "text": "x", "key": "k", "action": { "refresh": true } } },
              "views": { "main": { "children": ["w"] } } }
            """
        let own = dir.appendingPathComponent("own.json").path
        try Data(commandConfig.utf8).write(to: URL(fileURLWithPath: own))
        let ownOut = PressCommand.run(["k", "--dry-run", "--fetch"], environment: ["VESTAL_CONFIG": own, "HOME": dir.path],
                                      home: dir.path, platform: SourcePlatform(), client: noInstance)
        XCTAssertTrue(ownOut.stdout.contains("does: refresh c"), ownOut.stdout + ownOut.stderr)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker), "--dry-run ran a command source")

        // Without --dry-run: the instance, or exit 1.
        let sent = PressCommand.run(["h"], platform: SourcePlatform(), client: { request in
            XCTAssertEqual(request.command, .press)
            XCTAssertEqual(request.key, "h")
            return .ok
        })
        XCTAssertEqual(sent.status, 0)
        let down = PressCommand.run(["h"], platform: SourcePlatform(), client: noInstance)
        XCTAssertEqual(down.status, 1)
        XCTAssertEqual(PressCommand.run([], platform: SourcePlatform(), client: noInstance).status, 2)
    }

    func testCLIAndWire() {
        XCTAssertEqual(CLI.parse(["press", "h", "--dry-run"]), .command(.press(["h", "--dry-run"])))
        XCTAssertEqual(CLI.parse(["screenshot", "out.png", "--view", "focus"]), .command(.screenshot(["out.png", "--view", "focus"])))
        var request = IPCRequest(.press)
        request.key = "shift+tab"
        XCTAssertEqual(request.wireLine, #"{"cmd":"press","key":"shift+tab"}"#)
        XCTAssertEqual(try? IPCRequest.parse(request.wireLine).get(), request)
        let status = IPCStatus(pid: 1, version: "v", visible: true, view: "focus")
        XCTAssertTrue(CLI.format(status).contains("view: focus"))
        let decoded = try? JSONDecoder().decode(IPCStatus.self, from: JSONEncoder().encode(status))
        XCTAssertEqual(decoded?.view, "focus")
    }
}

// MARK: - Helpers

extension RenderNode {
    /// Every text in the subtree, in order.
    var allTexts: [String] {
        var texts: [String] = []
        if case .text(let t) = content { texts.append(t.text) }
        for child in children { texts += child.allTexts }
        return texts
    }
}
