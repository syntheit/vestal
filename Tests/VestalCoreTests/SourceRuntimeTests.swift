import Foundation
@testable import VestalCore
import XCTest

// The data layer in the runtime: visible-only scheduling, fetches that
// outlast what is on screen, jitter, fetching on demand, secrets, histories, maxAge and `cache: false`; and the live fetcher's new
// types and parse modes.

/// A config whose main view shows a system bar (so `system` has a reader),
/// with `sources` added over the given ones.
private func configWithBar(_ sources: [String: SourceConfig], secrets: [String: SecretConfig] = [:]) -> Config {
    var config = loadConfig(#"{"widgets": {"bar": {"type": "systemBar", "show": ["uptime"]}}, "views": {"main": {"children": ["bar"]}}}"#,
                            sources: sources)
    config.secrets = secrets
    return config
}

/// Every fetch succeeds with a note.
private struct NoteFetcher: SourceFetcher {
    func fetch(_ source: SourceConfig) async throws -> Data { Data("[]".utf8) }
    func fetchResult(_ source: SourceConfig, name: String) async throws -> FetchResult {
        FetchResult(data: Data("[]".utf8), info: "2 events left out")
    }
}

final class SourceRuntimeTests: XCTestCase {
    // MARK: Visible-only sources

    @MainActor
    func testVisibleOnlySourcesWaitForShowAndAReader() async {
        let clock = FakeClock(), fetcher = FakeFetcher()
        let runtime = AppRuntime(config: configWithBar([
            "system": SourceConfig(type: "system"),
            "media": SourceConfig(type: "media"),
            "file": SourceConfig(type: "file", path: "/x.json"),
        ]), fetcher: fetcher, cache: nil, now: { clock.now })
        runtime.start()
        await waitUntil { fetcher.count("file") == 1 }
        await settle()
        XCTAssertEqual(fetcher.calls, ["file"], "hidden: only the always source")
        XCTAssertEqual(runtime.readers("system"), ["main/bar"])

        runtime.setVisible(true)
        await waitUntil { fetcher.count("system") == 1 }
        await settle()
        XCTAssertEqual(fetcher.count("media"), 0, "no widget reads media")

        // Counted from the end of the run: 3 s after it, not before.
        clock.advance(2.9)
        runtime.startDueJobs()
        await settle()
        XCTAssertEqual(fetcher.count("system"), 1)
        clock.advance(0.2)
        runtime.startDueJobs()
        await waitUntil { fetcher.count("system") == 2 }

        runtime.setVisible(false)
        clock.advance(60)
        runtime.startDueJobs()
        await settle()
        XCTAssertEqual(fetcher.count("system"), 2, "nothing while hidden")
    }

    @MainActor
    func testTheClaudeUsageWidgetFetchesTheDefaultSourceWhileShown() async throws {
        let config = ConfigLoader.load(data: Data("""
            { "version": 1, "widgets": { "usage": { "type": "aiUsage", "show": ["claude"] } },
              "views": { "main": { "children": ["usage"] } } }
            """.utf8)).config
        let refresh = try XCTUnwrap(config.sources["claude"]).refreshSeconds
        let clock = FakeClock(), fetcher = FakeFetcher()
        let runtime = AppRuntime(config: config, fetcher: fetcher, cache: nil, now: { clock.now })
        func fetches() -> Int { fetcher.sources.filter { $0.type == "claude" }.count }
        runtime.start()
        await settle()
        XCTAssertEqual(fetches(), 0)

        runtime.setVisible(true)
        await waitUntil { runtime.snapshot("claude")?.data != nil }
        clock.advance(refresh - 1)
        runtime.startDueJobs()
        await settle()
        XCTAssertEqual(fetches(), 1)
        clock.advance(1)
        runtime.startDueJobs()
        await waitUntil { fetches() == 2 }
    }

    /// A glance: hidden before the usage is there.
    @MainActor
    func testTheClaudeUsageWidgetKeepsAFetchThatEndsAfterHiding() async {
        let config = ConfigLoader.load(data: Data("""
            { "version": 1, "widgets": { "usage": { "type": "aiUsage", "show": ["claude"] } },
              "views": { "main": { "children": ["usage"] } } }
            """.utf8)).config
        let clock = FakeClock(), fetcher = FakeFetcher()
        let runtime = AppRuntime(config: config, fetcher: fetcher, cache: nil, now: { clock.now })
        let key = config.sources["claude"].map(FakeFetcher.key) ?? ""
        fetcher.reply(key, .hold)
        runtime.start()
        runtime.setVisible(true)
        await waitUntil { fetcher.count(key) == 1 }
        clock.advance(2)
        runtime.setVisible(false)
        await settle()
        fetcher.release(key)
        await waitUntil { runtime.snapshot("claude")?.data != nil }
        clock.advance(50)
        runtime.setVisible(true)
        await settle()
        XCTAssertEqual(fetcher.count(key), 1, "less than a minute old")
    }

    /// A slow fetch, four quick flips to a page without it and back, a hide
    /// and a reload: one run, and its result stays.
    @MainActor
    func testAFetchOutlastsFlipsHidingAndAReload() async {
        let clock = FakeClock(), fetcher = FakeFetcher()
        let config = loadConfig("""
            {"sources": {"system": {"type": "system", "refresh": "5m"}},
             "widgets": {"bar": {"type": "systemBar", "show": ["uptime"]}, "clock": {"type": "clock"}},
             "views": {"main": {"children": ["bar"]}, "other": {"children": ["clock"]}}}
            """)
        let runtime = AppRuntime(config: config, fetcher: fetcher, cache: nil, now: { clock.now })
        fetcher.reply("system", .hold)
        runtime.start()
        runtime.setVisible(true)
        await waitUntil { fetcher.count("system") == 1 }
        for _ in 1...4 {
            for view in ["other", "main"] {
                clock.advance(0.2)
                runtime.setView(view)
                await settle()
            }
        }
        runtime.apply(config)
        runtime.setView("other")
        runtime.setVisible(false)
        await settle()
        fetcher.release("system")
        await waitUntil { runtime.snapshot("system")?.data != nil }
        runtime.setView("main")
        runtime.setVisible(true)
        await settle()
        XCTAssertEqual(fetcher.count("system"), 1)
        XCTAssertEqual(fetcher.cancelledKeys, [])
    }

    @MainActor
    func testAFreshCachedResultIsNotFetchedAgainOnTheFirstShow() async throws {
        let cache = SnapshotCache(directory: try makeTemporaryDirectory().path)
        let clock = FakeClock(), fetcher = FakeFetcher(), source = SourceConfig(type: "system", refresh: "1h")
        cache.save(SourceSnapshot(data: Data("{}".utf8), fetchedAt: clock.now - 60), source: source, as: "system")
        let runtime = AppRuntime(config: configWithBar(["system": source]), fetcher: fetcher, cache: cache,
                                 now: { clock.now })
        runtime.start()
        runtime.setVisible(true)
        await settle()
        XCTAssertEqual(fetcher.calls, [])
        clock.advance(3540)
        runtime.startDueJobs()
        await waitUntil { fetcher.count("system") == 1 }
    }

    @MainActor
    func testRetriesAreJittered() async {
        let clock = FakeClock(), fetcher = FakeFetcher()
        fetcher.reply("https://a.example", .error("down"))
        let runtime = AppRuntime(config: runtimeConfig(sources: ["a": http("https://a.example")]),
                                 fetcher: fetcher, cache: nil, now: { clock.now }, jitter: { 1.1 })
        runtime.startDueJobs()
        await waitUntil { runtime.snapshot("a")?.lastError == "down" }
        clock.advance(65)
        runtime.startDueJobs()
        await settle()
        XCTAssertEqual(fetcher.count("https://a.example"), 1, "60 s + 10%")
        clock.advance(1.1)
        runtime.startDueJobs()
        await waitUntil { fetcher.count("https://a.example") == 2 }
    }

    // MARK: On demand

    @MainActor
    func testFetchNowRunsAnySourceAndTimesOut() async {
        let clock = FakeClock(), fetcher = FakeFetcher()
        let runtime = AppRuntime(config: configWithBar(["media": SourceConfig(type: "media")]),
                                 fetcher: fetcher, cache: nil, now: { clock.now })
        guard case .success(let snapshot) = await runtime.fetchNow("media") else { return XCTFail() }
        XCTAssertEqual(snapshot.data, Data(#"{"n": 1}"#.utf8))
        XCTAssertEqual(runtime.snapshot("media")?.data, snapshot.data, "kept as the new snapshot")

        fetcher.reply("media", .hold)
        guard case .failure(let error) = await runtime.fetchNow("media", timeout: 0.05) else { return XCTFail() }
        XCTAssertTrue(error.description.hasPrefix("timed out"), error.description)
        XCTAssertNil(runtime.snapshot("media")?.lastError, "the caller's limit is not the source's error")
        guard case .failure(let missing) = await runtime.fetchNow("nope") else { return XCTFail() }
        XCTAssertEqual(missing.description, "no source named \"nope\"")
    }

    @MainActor
    func testAFailedOnDemandFetchIsTheSourcesErrorAndLeavesItsScheduleAlone() async {
        let clock = FakeClock(), fetcher = FakeFetcher(), key = "https://a.example"
        let runtime = AppRuntime(config: configWithBar(["a": http(key, refresh: "5m")]),
                                 fetcher: fetcher, cache: nil, now: { clock.now })
        runtime.startDueJobs()
        await waitUntil { runtime.snapshot("a")?.data != nil }
        let log = EventLog(runtime)
        fetcher.reply(key, .error("down"))
        clock.advance(10)
        guard case .failure = await runtime.fetchNow("a") else { return XCTFail() }
        XCTAssertEqual(runtime.snapshot("a")?.lastError, "down")
        XCTAssertNotNil(runtime.snapshot("a")?.data)
        XCTAssertEqual(log.count("a"), 1)
        clock.advance(100)
        runtime.startDueJobs()
        await settle()
        XCTAssertEqual(fetcher.count(key), 2, "no early retry")
    }

    /// Two fetches that end in the other order: the one that started later
    /// stays, in memory, in the history and on disk.
    @MainActor
    func testAnOlderFetchThatEndsLastChangesNothing() async throws {
        let cache = SnapshotCache(directory: try makeTemporaryDirectory().path)
        let clock = FakeClock(), fetcher = FakeFetcher(), key = "https://a.example"
        var source = http(key)
        source.history = ["n": HistorySpec(value: ".n // 99", size: 5, every: "1s")]
        let runtime = AppRuntime(config: configWithBar(["a": source]), fetcher: fetcher, cache: cache,
                                 now: { clock.now })
        for n in 1...2 {
            fetcher.reply(key, .data(#"{"n": \#(n)}"#))
            _ = await runtime.fetchNow("a")
            clock.advance(10)
        }
        for fails in [false, true] {
            let before = fetcher.count(key), snapshot = runtime.snapshot("a")
            fetcher.reply(key, .hold)
            let older = Task { await runtime.fetchNow("a") }
            await waitUntil { fetcher.count(key) == before + 1 }
            clock.advance(10)
            // Never joins the one running.
            fetcher.reply(key, fails ? .error("down") : .data(#"{"n": 3}"#))
            _ = await runtime.fetchNow("a")
            XCTAssertEqual(fetcher.count(key), before + 2)
            if fails {
                XCTAssertEqual(runtime.snapshot("a")?.lastError, "down")
                fetcher.reply(key, .hold)
            }
            fetcher.release(key)
            guard case .success(let old) = await older.value else { return XCTFail() }
            XCTAssertEqual(old.data, Data(#"{"released": true}"#.utf8), "its caller still gets it")
            let after = try XCTUnwrap(runtime.snapshot("a"))
            if fails {
                XCTAssertEqual(after.data, old.data, "newer than what there was")
                XCTAssertEqual(after.lastError, "down", "the newer error stays")
            } else {
                XCTAssertNotEqual(after, snapshot)
                XCTAssertEqual(after.data, Data(#"{"n": 3}"#.utf8))
                XCTAssertEqual(runtime.histories.values(source: "a", name: "n"), [1, 2, 3])
                XCTAssertEqual(cache.load("a")?.snapshot, after)
            }
            clock.advance(10)
        }
    }

    // MARK: A clock that steps back

    @MainActor
    func testAClockSteppedBackKeepsFetchingWithoutALoop() async throws {
        let cache = SnapshotCache(directory: try makeTemporaryDirectory().path)
        let clock = FakeClock(), fetcher = FakeFetcher()
        fetcher.reply("claude", .data("{}"))
        var always = http("https://a.example", refresh: "10s")
        always.history = ["n": HistorySpec(value: ".n", size: 50)]
        let config = configWithBar(["a": always, "system": SourceConfig(type: "claude", refresh: "5m")])
        // As if cached before an earlier step.
        cache.save(SourceSnapshot(data: Data("[]".utf8), fetchedAt: clock.now + 7200), source: always, as: "a")
        let runtime = AppRuntime(config: config, fetcher: fetcher, cache: cache, now: { clock.now })
        runtime.start()
        defer { runtime.shutdown() }
        func value(_ n: Int) -> Bool { runtime.snapshot("a")?.data == Data(#"{"n": \#(n)}"#.utf8) }
        func times() -> [Double] { runtime.histories.times(source: "a", name: "n") }

        fetcher.reply("https://a.example", .data(#"{"n": 1}"#))
        await waitUntil("the future cache is replaced") { value(1) }
        XCTAssertEqual(cache.load("a")?.snapshot.fetchedAt, clock.now)
        let first = clock.now.timeIntervalSince1970
        clock.advance(4000)
        fetcher.reply("https://a.example", .data(#"{"n": 2}"#))
        runtime.setVisible(true)
        await waitUntil { value(2) && fetcher.count("claude") == 1 }
        XCTAssertEqual(times(), [first, first + 4000])

        // A step while one runs, and the next run after it.
        clock.advance(10)
        fetcher.reply("https://a.example", .hold)
        runtime.startDueJobs()
        await waitUntil { fetcher.count("https://a.example") == 3 }
        clock.advance(-3600)
        fetcher.release("https://a.example")
        await waitUntil("the run at the new time is on disk") {
            cache.load("a")?.snapshot == SourceSnapshot(data: Data(#"{"released": true}"#.utf8), fetchedAt: clock.now)
        }
        fetcher.reply("https://a.example", .data(#"{"n": 3}"#))
        clock.advance(10)
        runtime.startDueJobs()
        await waitUntil { value(3) }
        await settle()
        XCTAssertEqual(times(), [first, first + 420], "only the samples from after the new time go")
        XCTAssertEqual(fetcher.count("claude"), 2, "one more, not one after another")
        XCTAssertEqual(fetcher.count("https://a.example"), 5)
    }

    // MARK: Secrets, histories, notes

    @MainActor
    func testSecretsAreFilledInAndScrubbedFromErrors() async {
        let fetcher = FakeFetcher()
        fetcher.reply("https://a.example/?t=hunter22", .error("HTTP 401 for https://a.example/?t=hunter22"))
        let config = configWithBar(["a": http("https://a.example/?t={{ $secrets.token }}")],
                                   secrets: ["token": SecretConfig(env: "TOKEN")])
        let runtime = AppRuntime(config: config, fetcher: fetcher, cache: nil,
                                 secrets: { SecretStore($0.secrets, environment: ["TOKEN": "hunter22"]) })
        runtime.startDueJobs()
        await waitUntil { runtime.snapshot("a")?.lastError != nil }
        XCTAssertEqual(runtime.snapshot("a")?.lastError, "HTTP 401 for https://a.example/?t=<secret>")
        XCTAssertEqual(runtime.source("a")?.url, "https://a.example/?t={{ $secrets.token }}",
                       "the definition keeps the name, never the value")
    }

    @MainActor
    func testAReloadRetriesASourceWhoseTokenWasRefusedAlthoughItHasData() async throws {
        let file = try makeTemporaryDirectory().appendingPathComponent("token")
        try "one".write(to: file, atomically: true, encoding: .utf8)
        var source = SourceConfig(type: "flake", headers: ["Authorization": "{{ $secrets.t }}"], path: "x", behind: true)
        source.when = "always"
        let config = configWithBar(["f": source],
                                   secrets: ["t": SecretConfig(file: file.path)])
        let fetcher = RefusingFetcher(accepted: "two")
        let runtime = AppRuntime(config: config, fetcher: fetcher, cache: nil)
        runtime.start()
        await waitUntil { runtime.snapshot("f")?.data != nil }
        try "two".write(to: file, atomically: true, encoding: .utf8)
        runtime.apply(config)
        await waitUntil { fetcher.sent.value == ["one", "two"] }
        await settle()
        runtime.apply(config)
        await settle()
        XCTAssertEqual(fetcher.sent.value, ["one", "two"], "an accepted one waits for its refresh")
        runtime.shutdown()
    }

    @MainActor
    func testAChangedSecretDefinitionFetchesAgain() async throws {
        let cache = SnapshotCache(directory: try makeTemporaryDirectory().path)
        let clock = FakeClock(), fetcher = FakeFetcher()
        func config(_ variable: String) -> Config {
            configWithBar(["a": http("https://a.example/{{ $secrets.t }}")], secrets: ["t": SecretConfig(env: variable)])
        }
        func runtime(_ variable: String) -> AppRuntime {
            AppRuntime(config: config(variable), fetcher: fetcher, cache: cache,
                       secrets: { SecretStore($0.secrets, environment: ["ONE": "one", "TWO": "two", "THREE": "three"]) },
                       now: { clock.now })
        }
        let first = runtime("ONE")
        first.start()
        await waitUntil { first.snapshot("a")?.data != nil }
        first.apply(config("TWO"))
        await waitUntil { fetcher.count("https://a.example/two") == 1 }
        await waitUntil { first.snapshot("a")?.data == Data(#"{"n": 2}"#.utf8) }
        first.shutdown()

        let same = runtime("TWO")
        same.start()
        await settle()
        XCTAssertEqual(fetcher.calls.count, 2, "the same definition: the cached result counts")
        same.shutdown()
        let changed = runtime("THREE")
        XCTAssertNotNil(changed.snapshot("a")?.data, "shown until the new one is there")
        changed.start()
        await waitUntil { fetcher.count("https://a.example/three") == 1 }
        changed.shutdown()
    }

    func testATextBodyAndTheStringsOfAJSONBodyGetTheirSecrets() async throws {
        let store = SecretStore(["token": SecretConfig(env: "TOKEN")], environment: ["TOKEN": "hunter22"])
        var source = http("https://a.example")
        source.body = .string("token={{ $secrets.token }}")
        let text = try await store.resolve(source)
        XCTAssertEqual(text.body, .string("token=hunter22"))
        source.body = .object(["token": .string("{{ $secrets.token }}")])
        let json = try await store.resolve(source)
        XCTAssertEqual(json.body, .object(["token": .string("hunter22")]))
        source.body = .array([.object(["params": .array([.string("token:{{ $secrets.token }}"), .int(1)])])])
        let nested = try await store.resolve(source)
        XCTAssertEqual(nested.body, .array([.object(["params": .array([.string("token:hunter22"), .int(1)])])]))
    }

    @MainActor
    func testHistoriesSampleEachSuccessfulFetch() async throws {
        let cache = SnapshotCache(directory: try makeTemporaryDirectory().path)
        let clock = FakeClock(), fetcher = FakeFetcher()
        fetcher.reply("https://btc.example", .data(#"{"usd": 64000.5, "name": "btc"}"#))
        var source = http("https://btc.example", refresh: "5m")
        source.history = ["price": HistorySpec(value: ".usd", size: 3), "bad": HistorySpec(value: ".name")]
        let runtime = AppRuntime(config: configWithBar(["btc": source]), fetcher: fetcher, cache: cache,
                                 now: { clock.now })
        runtime.startDueJobs()
        await waitUntil { runtime.histories.values(source: "btc", name: "price") == [64000.5] }
        XCTAssertEqual(runtime.histories.values(source: "btc", name: "bad"), [], "a non-number is skipped")
        fetcher.reply("https://btc.example", .data(#"{"usd": 65000}"#))
        clock.advance(300)
        runtime.startDueJobs()
        await waitUntil { runtime.histories.values(source: "btc", name: "price") == [64000.5, 65000] }

        let restarted = AppRuntime(config: configWithBar(["btc": source]), fetcher: fetcher, cache: cache,
                                   now: { clock.now })
        XCTAssertEqual(restarted.histories.values(source: "btc", name: "price"), [64000.5, 65000], "persisted")
    }

    /// `now` tells the evaluations of a transform apart.
    @MainActor
    func testAHistoryAndTheDashboardShareOneTransformPerChange() async throws {
        let clock = FakeClock(), fetcher = FakeFetcher()
        var source = http("https://a.example", refresh: "5m")
        source.transform = "{n, at: now}"
        source.history = ["at": HistorySpec(value: ".at")]
        let runtime = AppRuntime(config: configWithBar(["a": source]), fetcher: fetcher, cache: nil, now: { clock.now })
        func fetch(_ data: String) async -> (sampled: Double?, drawn: Double?) {
            clock.advance(300)
            fetcher.reply("https://a.example", .data(data))
            _ = await runtime.fetchNow("a")
            let inputs = RenderSources.inputs(runtime: runtime, names: ["a"], definitions: [:])
            let drawn = runtime.values.data(for: inputs, names: ["a"]).sources["a"]
            return (runtime.histories.values(source: "a", name: "at").last, drawn?.objectValue?["at"]?.numberValue)
        }
        let first = await fetch(#"{"n": 1}"#), same = await fetch(#"{"n": 1}"#), changed = await fetch(#"{"n": 2}"#)
        XCTAssertNotNil(first.sampled)
        XCTAssertEqual(first.sampled, first.drawn)
        XCTAssertEqual(same.drawn, first.drawn)
        XCTAssertEqual(changed.sampled, changed.drawn)
        XCTAssertNotEqual(changed.drawn, first.drawn)
    }

    /// A fast source's file is written twice a minute, and has every sample
    /// after a hide, a reload and a quit.
    @MainActor
    func testAFastSourcesHistoriesAreWrittenEvery30SecondsAndOnHideReloadAndQuit() async throws {
        let cache = SnapshotCache(directory: try makeTemporaryDirectory().path)
        let clock = FakeClock(), fetcher = FakeFetcher()
        var source = http("https://a.example", refresh: "1s")
        source.history = ["n": HistorySpec(value: ".n")]
        let config = configWithBar(["a": source])
        let runtime = AppRuntime(config: config, fetcher: fetcher, cache: cache, now: { clock.now })
        func sample() async {
            _ = await runtime.fetchNow("a")
            clock.advance(1)
        }
        func saved() -> Int {
            let disk = HistoryStore(cache: cache)
            disk.configure(source: "a", specs: source.history ?? [:], refresh: 1)
            return disk.values(source: "a", name: "n").count
        }
        var seen: [Int] = []
        for _ in 0..<60 {
            await sample()
            if seen.last != saved() { seen.append(saved()) }
        }
        XCTAssertEqual(seen, [1, 31])
        XCTAssertEqual(runtime.histories.values(source: "a", name: "n").count, 60)

        runtime.setVisible(true)
        XCTAssertEqual(saved(), 31)
        runtime.setVisible(false)
        XCTAssertEqual(saved(), 60, "hide")
        await sample()  // 30 s after the last
        await sample()
        XCTAssertEqual(saved(), 61)
        runtime.apply(configWithBar([:]))
        XCTAssertEqual(saved(), 62, "a reload that removes the source")
        runtime.apply(config)
        await sample()
        XCTAssertEqual(saved(), 62)
        runtime.shutdown()
        XCTAssertEqual(saved(), 63, "quit")
    }

    /// A scheduled run overtaken by a later `fetchNow` keeps the newer
    /// sample (an older time would restart the series) and its success.
    @MainActor
    func testAnOvertakenScheduledFetchKeepsTheNewerHistoryAndSuccess() async {
        let clock = FakeClock(), fetcher = FakeFetcher()
        let key = "https://btc.example"
        var source = http(key, refresh: "5m")
        source.history = ["one": HistorySpec(value: "1", size: 5)]
        let runtime = AppRuntime(config: configWithBar(["btc": source]), fetcher: fetcher, cache: nil,
                                 now: { clock.now })
        let log = EventLog(runtime)
        for fails in [false, true] {
            let before = fetcher.count(key)
            fetcher.reply(key, .hold)
            clock.advance(600)
            runtime.startDueJobs()
            await waitUntil { fetcher.count(key) == before + 1 }
            clock.advance(10)
            fetcher.reply(key, .data(#"{"usd": 2}"#))
            guard case .success(let fresh) = await runtime.fetchNow("btc") else { return XCTFail() }
            let times = runtime.histories.times(source: "btc", name: "one")
            XCTAssertEqual(times.last, fresh.fetchedAt?.timeIntervalSince1970)
            // The held scheduled run ends now: with data, or with an error.
            let events = log.events.count
            if fails { fetcher.reply(key, .error("boom")) }
            fetcher.release(key)
            await waitUntil { log.events.count > events }
            await settle()
            XCTAssertEqual(runtime.histories.times(source: "btc", name: "one"), times, "the older run records nothing")
            XCTAssertEqual(runtime.snapshot("btc")?.fetchedAt, fresh.fetchedAt)
            XCTAssertNil(runtime.snapshot("btc")?.lastError)
            XCTAssertEqual(runtime.meta("btc")?.ok, true)
        }
    }

    @MainActor
    func testANoteFromTheFetchIsKept() async {
        let runtime = AppRuntime(config: configWithBar(["cal": SourceConfig(type: "calendar")]),
                                 fetcher: NoteFetcher(), cache: nil)
        runtime.startDueJobs()
        await waitUntil { runtime.snapshot("cal")?.info != nil }
        XCTAssertEqual(runtime.snapshot("cal")?.info, "2 events left out")
        let meta = runtime.meta("cal")
        XCTAssertEqual(meta?.ok, true)
        XCTAssertEqual(meta?.loaded, true)
        XCTAssertEqual(meta?.stale, false)
    }

    func testMetaIsStaleAfterTwiceTheRefresh() {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let meta = SourceMeta(name: "a", snapshot: SourceSnapshot(data: Data("1".utf8), fetchedAt: now - 700,
                                                                  lastError: "down"),
                              refresh: 300, now: now)
        XCTAssertEqual(meta.age, 700)
        XCTAssertTrue(meta.stale)
        XCTAssertFalse(meta.ok)
        XCTAssertTrue(meta.loaded)
        XCTAssertEqual(meta.json.objectValue?["fetchedAt"], .int(1_789_999_300))
        XCTAssertEqual(SourceMeta(name: "b", snapshot: nil, refresh: 60, now: now).json, .object([
            "name": .string("b"), "fetchedAt": .null, "age": .null, "ok": .bool(false), "error": .null,
            "stale": .bool(false), "loaded": .bool(false),
        ]))
    }

    // MARK: Cache rules

    @MainActor
    func testMaxAgeKeepsOldCachedDataOut() async throws {
        let cache = SnapshotCache(directory: try makeTemporaryDirectory().path)
        let clock = FakeClock()
        var source = http("https://a.example")
        cache.save(SourceSnapshot(data: Data("[1]".utf8), fetchedAt: clock.now - 3600), source: source, as: "a")
        source.maxAge = "30m"
        let runtime = AppRuntime(config: configWithBar(["a": source]), fetcher: FakeFetcher(), cache: cache,
                                 now: { clock.now })
        XCTAssertNil(runtime.snapshot("a")?.data)
        source.maxAge = "2h"
        let lenient = AppRuntime(config: configWithBar(["a": source]), fetcher: FakeFetcher(), cache: cache,
                                 now: { clock.now })
        XCTAssertEqual(lenient.snapshot("a")?.data, Data("[1]".utf8))
    }

    @MainActor
    func testCacheFalseRemovesTheOldFileAndNeverWrites() async throws {
        let cache = SnapshotCache(directory: try makeTemporaryDirectory().path)
        let fetcher = FakeFetcher()
        var source = http("https://a.example")
        cache.save(SourceSnapshot(data: Data("[1]".utf8), fetchedAt: Date()), source: source, as: "a")
        source.cache = false
        let runtime = AppRuntime(config: configWithBar(["a": source]), fetcher: fetcher, cache: cache)
        XCTAssertNil(cache.load("a"), "an old file goes")
        XCTAssertNil(runtime.snapshot("a")?.data)
        runtime.startDueJobs()
        await waitUntil { runtime.snapshot("a")?.data != nil }
        XCTAssertNil(cache.load("a"))
    }

    @MainActor
    func testReloadingToCacheFalseRemovesTheFileForGood() async throws {
        let cache = SnapshotCache(directory: try makeTemporaryDirectory().path)
        let fetcher = FakeFetcher(), key = "https://a.example"
        var source = http(key)
        let runtime = AppRuntime(config: configWithBar(["a": source]), fetcher: fetcher, cache: cache)
        _ = await runtime.fetchNow("a")
        XCTAssertNotNil(cache.load("a"))
        fetcher.reply(key, .hold)
        let running = Task { await runtime.fetchNow("a") }
        await waitUntil { fetcher.count(key) == 2 }
        source.cache = false
        runtime.apply(configWithBar(["a": source]))
        XCTAssertNil(cache.load("a"))
        XCTAssertNotNil(runtime.snapshot("a")?.data, "still shown")
        fetcher.release(key)
        _ = await running.value
        XCTAssertNil(cache.load("a"), "a fetch from before the reload does not write it again")
    }

    @MainActor
    func testTheV03WidgetsGetTheirSources() async {
        let loaded = ConfigLoader.load(path: Fixture.example("full.json").path)
        let runtime = AppRuntime(config: loaded.config, fetcher: FakeFetcher(), cache: nil)
        let spotify = SourceConfig(type: "media", player: ["Spotify"]).inlineName
        XCTAssertEqual(runtime.source(spotify)?.type, "media")
        XCTAssertEqual(runtime.readers(spotify), ["main/spotify"])
        XCTAssertEqual(runtime.readers("host:nas"), ["main/systems"])
        XCTAssertTrue(runtime.keys.contains("system"))
    }
}

// MARK: - LiveFetcher: new types and parse modes

final class LiveFetcherSourceTests: XCTestCase {
    func testFileSourcesInEveryParseMode() async throws {
        let dir = try makeTemporaryDirectory()
        let file = dir.appendingPathComponent("data.txt")
        try "one\r\ntwo\n\nfour\n".write(to: file, atomically: true, encoding: .utf8)
        let fetcher = LiveFetcher(platform: SourcePlatform(), home: dir.path)
        let lines = try await fetcher.fetch(SourceConfig(type: "file", parse: "lines", path: "~/data.txt"))
        XCTAssertEqual(AnyJSON.decode(lines), .array([.string("one"), .string("two"), .string(""), .string("four")]))
        let raw = try await fetcher.fetch(SourceConfig(type: "file", parse: "raw", path: file.path))
        XCTAssertEqual(String(decoding: raw, as: UTF8.self), "one\r\ntwo\n\nfour\n")
        do {
            _ = try await fetcher.fetch(SourceConfig(type: "file", path: file.path))
            XCTFail("not JSON")
        } catch let error as SourceError {
            XCTAssertEqual(error.description, "not valid JSON")
        }
        let exists = try await fetcher.fetch(SourceConfig(type: "file", parse: "exists", path: file.path))
        guard case .object(let o)? = AnyJSON.decode(exists) else { return XCTFail() }
        XCTAssertEqual(o["exists"], .bool(true))
        if case .int? = o["modified"] {} else { XCTFail("modified is epoch seconds") }
        let missing = try await fetcher.fetch(SourceConfig(type: "file", parse: "exists", path: "/nonexistent/x"))
        XCTAssertEqual(AnyJSON.decode(missing), .object(["exists": .bool(false), "modified": .null]))
        do {
            _ = try await fetcher.fetch(SourceConfig(type: "file", path: "/nonexistent/x"))
            XCTFail("missing")
        } catch let error as SourceError {
            XCTAssertEqual(error.description, "no such file: /nonexistent/x")
        }
    }

    func testAFeedFileParsesToTheFeedShape() async throws {
        let fetcher = LiveFetcher(platform: SourcePlatform())
        let data = try await fetcher.fetch(SourceConfig(type: "file", parse: "feed",
                                                        path: Fixture.url("feed/rss2.xml").path))
        guard case .object(let feed)? = AnyJSON.decode(data) else { return XCTFail() }
        XCTAssertFalse(feed["items"]?.arrayValue?.isEmpty ?? true)
    }

    func testCommandOutputAbove10MiBFails() async {
        let fetcher = LiveFetcher(platform: SourcePlatform())
        do {
            _ = try await fetcher.fetch(SourceConfig(type: "command", parse: "raw",
                                                     argv: ["head", "-c", "11000000", "/dev/zero"], timeout: "20s"))
            XCTFail("too big")
        } catch {
            XCTAssertEqual("\(error)", "head: output larger than 10 MiB")
        }
    }

    /// A file whose size says nothing (a device) is still cut at 10 MiB.
    func testFileReadsStopAt10MiBWhateverTheSizeSays() async {
        do {
            _ = try await LiveFetcher(platform: SourcePlatform()).fetch(SourceConfig(type: "file", parse: "raw", path: "/dev/zero"))
            XCTFail("too big")
        } catch {
            XCTAssertEqual("\(error)", "/dev/zero is larger than 10 MiB")
        }
    }

    func testDraftsDontRunCommandsAndNoNetworkSkipsHTTP() async {
        let fetcher = LiveFetcher(platform: SourcePlatform(), allowCommands: false, allowNetwork: false)
        do {
            _ = try await fetcher.fetch(SourceConfig(type: "command", argv: ["echo", "1"]))
            XCTFail("draft")
        } catch let error as SourceError {
            XCTAssertEqual(error.description, "not loaded (draft: pass --allow-commands)")
        } catch { XCTFail("\(error)") }
        do {
            _ = try await fetcher.fetch(SourceConfig(type: "http", url: "https://x.example"))
            XCTFail("no network")
        } catch let error as SourceError {
            XCTAssertEqual(error.description, "not loaded (--no-network)")
        } catch { XCTFail("\(error)") }
    }

    func testICSFilesAndDirectories() async throws {
        let dir = try makeTemporaryDirectory()
        let calendarDir = dir.appendingPathComponent("Family")
        try FileManager.default.createDirectory(at: calendarDir, withIntermediateDirectories: true)
        try """
        BEGIN:VCALENDAR
        VERSION:2.0
        BEGIN:VEVENT
        UID:a
        DTSTART;TZID=Nowhere:20261015T150000
        DTEND;TZID=Nowhere:20261015T160000
        SUMMARY:Dentist
        LOCATION:Main St
        END:VEVENT
        BEGIN:VEVENT
        UID:b
        DTSTART:20260513T150000Z
        RRULE:FREQ=YEARLY;BYWEEKNO=20
        SUMMARY:Fair
        END:VEVENT
        END:VCALENDAR
        """.write(to: calendarDir.appendingPathComponent("a.ics"), atomically: true, encoding: .utf8)
        let now = utc("2026-10-15T12:00:00Z")
        let fetcher = LiveFetcher(platform: SourcePlatform(), now: { now })
        let source = SourceConfig(type: "calendar", days: 1, ics: [calendarDir.path, Fixture.url("ics/work.ics").path],
                                  includePast: true)
        let result = try await fetcher.fetchResult(source)
        let entries = try CalendarEntry.decodeList(result.data)
        let dentist = try XCTUnwrap(entries.first { $0.title == "Dentist" })
        XCTAssertEqual(dentist.calendar, "Family", "a file in a directory is named after the directory")
        XCTAssertEqual(dentist.location, "Main St")
        let sync = try XCTUnwrap(entries.first { $0.title == "Team sync" })
        XCTAssertEqual(sync.calendar, "Work")
        XCTAssertEqual(sync.start, utc("2026-10-15T13:00:00Z"))
        XCTAssertEqual(entries.map(\.start), entries.map(\.start).sorted())
        XCTAssertEqual(result.info, "1 event left out: Fair: unsupported RRULE part BYWEEKNO; "
            + "unknown time zone \"Nowhere\": read as local time")

        let onlyFamily = try await fetcher.fetch(SourceConfig(type: "calendar", calendars: ["Family"],
                                                              ics: [calendarDir.path, Fixture.url("ics/work.ics").path]))
        XCTAssertEqual(try CalendarEntry.decodeList(onlyFamily).map(\.title), ["Dentist"])
    }

    func testOneBrokenCalendarBecomesANote() async throws {
        let event = "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nDTSTART:20261015T150000Z\r\nSUMMARY:Dentist\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"
        let server = try LocalHTTPServer { request, write in
            let status = ["/ok.ics": "200 OK", "/closed.ics": "403 Forbidden"][request.path] ?? "500 Internal Server Error"
            _ = write("HTTP/1.1 \(status)\r\nContent-Length: \(event.utf8.count)\r\nConnection: close\r\n\r\n\(event)")
        }
        defer { server.stop() }
        let base = "http://127.0.0.1:\(server.port)"
        let now = utc("2026-10-15T14:00:00Z")
        let fetcher = LiveFetcher(platform: SourcePlatform(), now: { now })
        func fetch(_ paths: String...) async throws -> FetchResult {
            try await fetcher.fetchResult(SourceConfig(type: "calendar", days: 2, ics: paths.map { $0.hasPrefix("/no") ? $0 : base + $0 }))
        }
        let one = try await fetch("/broken.ics", "/ok.ics")
        XCTAssertEqual(try CalendarEntry.decodeList(one.data).map(\.title), ["Dentist"])
        XCTAssertEqual(one.info, "1 calendar not read: ics URL \(base)/broken.ics : HTTP 500")
        XCTAssertFalse(one.refused)

        let two = try await fetch("/ok.ics", "/closed.ics", "/nosuch.ics")
        XCTAssertEqual(try CalendarEntry.decodeList(two.data).count, 1)
        XCTAssertEqual(two.info, "2 calendars not read: ics URL \(base)/closed.ics : HTTP 403, check the credentials; "
            + "no such file or directory: /nosuch.ics")
        XCTAssertTrue(two.refused, "so a rotated secret is read again")

        do {
            _ = try await fetch("/broken.ics", "/closed.ics")
            XCTFail("nothing was read")
        } catch let error as SourceError {
            XCTAssertEqual(error.description, "ics URL \(base)/broken.ics : HTTP 500; "
                + "ics URL \(base)/closed.ics : HTTP 403, check the credentials")
            XCTAssertTrue(error.refused)
        }
    }

    func testMediaWithoutABackendIsOffAndSystemNeedsOne() async throws {
        let fetcher = LiveFetcher(platform: SourcePlatform())
        let media = try await fetcher.fetch(SourceConfig(type: "media"))
        XCTAssertEqual(AnyJSON.decode(media)?.objectValue?["state"], .string("off"))
        let system = LiveFetcher(platform: SourcePlatform(system: SystemSampler(stats: FixedStats(), audio: nil, os: "linux")))
        let data = try await system.fetch(SourceConfig(type: "system"))
        XCTAssertEqual(AnyJSON.decode(data)?.objectValue?["os"], .string("linux"))
    }
}
