import Foundation
@testable import VestalCore
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The scheduler, with a fake clock and a fake fetcher. A runtime that isn't
/// started only runs what `startDueJobs()` starts, so these tests drive it by
/// hand unless they test what `start()` and `setVisible` do.
final class RuntimeTests: XCTestCase {
    /// For tests where time doesn't move.
    private let fixedNow = { FakeClock().now }

    // MARK: Intervals

    @MainActor
    func testSourcesRunEveryRefreshWhileHidden() async {
        let clock = FakeClock(), fetcher = FakeFetcher()
        let runtime = AppRuntime(config: runtimeConfig(sources: ["a": http("https://a.example", refresh: "5m")]),
                                 fetcher: fetcher, cache: nil, now: { clock.now })
        XCTAssertFalse(runtime.isVisible)
        XCTAssertEqual(runtime.snapshot(.source("a")), SourceSnapshot())

        let started = clock.now
        runtime.startDueJobs()
        await waitUntil { runtime.snapshot(.source("a"))?.data != nil }
        XCTAssertEqual(runtime.snapshot(.source("a")),
                       SourceSnapshot(data: Data("{\"n\": 1}".utf8), fetchedAt: started))

        clock.advance(299)
        runtime.startDueJobs()
        await settle()
        XCTAssertEqual(fetcher.count("https://a.example"), 1, "not due before 5m")

        clock.advance(1)
        runtime.startDueJobs()
        await waitUntil { fetcher.count("https://a.example") == 2 }
    }

    @MainActor
    func testAJobNeverRunsTwiceAtOnce() async {
        let clock = FakeClock(), fetcher = FakeFetcher()
        fetcher.reply("https://a.example", .hold)
        let runtime = AppRuntime(config: runtimeConfig(sources: ["a": http("https://a.example", refresh: "1m")]),
                                 fetcher: fetcher, cache: nil, now: { clock.now })
        runtime.startDueJobs()
        await waitUntil { fetcher.count("https://a.example") == 1 }
        clock.advance(600)
        runtime.startDueJobs()
        await settle()
        XCTAssertEqual(fetcher.count("https://a.example"), 1)
        fetcher.release("https://a.example")
        await waitUntil { runtime.snapshot(.source("a"))?.data != nil }
    }

    /// Host health waits its interval after a run ends, so a slow one never
    /// runs back to back; an `always` source counts from the start, so its
    /// cadence doesn't drift.
    @MainActor
    func testHostsCountFromTheEndOfTheirLastRun() async {
        let clock = FakeClock(), fetcher = FakeFetcher()
        let host = "foyer-api --host https://box.example /api/health"
        let source = "https://a.example"
        fetcher.reply(host, .hold)
        fetcher.reply(source, .hold)
        let config = runtimeConfig(sources: ["a": http(source, refresh: "5s")],
                                   hosts: [HostConfig(name: "box", url: "https://box.example", interval: "5s")])
        let runtime = AppRuntime(config: config, fetcher: fetcher, cache: nil, now: { clock.now })
        runtime.setVisible(true)
        runtime.startDueJobs()                       // t = 0: both start
        await waitUntil { fetcher.count(host) == 1 && fetcher.count(source) == 1 }
        clock.advance(4)                             // t = 4: both end
        fetcher.reply(host, .data("{}"))
        fetcher.reply(source, .data("{}"))
        fetcher.release(host)
        fetcher.release(source)
        await waitUntil { runtime.snapshot(.host("box"))?.data != nil && runtime.snapshot(.source("a"))?.data != nil }

        clock.advance(1)                             // t = 5
        runtime.startDueJobs()
        await waitUntil { fetcher.count(source) == 2 }
        await settle()
        XCTAssertEqual(fetcher.count(host), 1, "5s after the start, 1s after the end")

        clock.advance(3.9)                           // t = 8.9
        runtime.startDueJobs()
        await settle()
        XCTAssertEqual(fetcher.count(host), 1)

        clock.advance(0.1)                           // t = 9: 5s after the end
        runtime.startDueJobs()
        await waitUntil { fetcher.count(host) == 2 }
    }

    @MainActor
    func testTheTimerRunsJobsOnItsOwn() async {
        // Real time: a started runtime needs nobody to call startDueJobs.
        let fetcher = FakeFetcher()
        let runtime = AppRuntime(config: runtimeConfig(sources: ["a": http("https://a.example", refresh: "1s")]),
                                 fetcher: fetcher, cache: nil)
        runtime.start()
        await waitUntil(timeout: 15) { fetcher.count("https://a.example") >= 3 }
    }

    // MARK: Errors

    @MainActor
    func testAnErrorKeepsTheDataAndRetriesWithinAMinute() async {
        let clock = FakeClock(), fetcher = FakeFetcher()
        let key = "https://a.example"
        let runtime = AppRuntime(config: runtimeConfig(sources: ["a": http(key, refresh: "30m")]),
                                 fetcher: fetcher, cache: nil, now: { clock.now }, jitter: { 1 })
        let events = EventLog(runtime)
        let firstFetch = clock.now
        runtime.startDueJobs()
        await waitUntil { runtime.snapshot(.source("a"))?.data != nil }
        let good = runtime.snapshot(.source("a"))?.data

        fetcher.reply(key, .error("HTTP 503"))
        clock.advance(1800)
        runtime.startDueJobs()
        await waitUntil { runtime.snapshot(.source("a"))?.lastError != nil }
        XCTAssertEqual(runtime.snapshot(.source("a")),
                       SourceSnapshot(data: good, fetchedAt: firstFetch, lastError: "HTTP 503"))
        XCTAssertEqual(events.count(.source("a")), 2)

        clock.advance(59)
        runtime.startDueJobs()
        await settle()
        XCTAssertEqual(fetcher.count(key), 2, "no retry before 60s")

        fetcher.reply(key, .data("{\"ok\": true}"))
        clock.advance(1)
        runtime.startDueJobs()
        await waitUntil { runtime.snapshot(.source("a"))?.lastError == nil }
        XCTAssertEqual(runtime.snapshot(.source("a"))?.data, Data("{\"ok\": true}".utf8))
        XCTAssertEqual(runtime.snapshot(.source("a"))?.fetchedAt, clock.now)
    }

    @MainActor
    func testAShortIntervalRetriesOnItsInterval() async {
        let clock = FakeClock(), fetcher = FakeFetcher()
        fetcher.reply("https://a.example", .error("down"))
        let runtime = AppRuntime(config: runtimeConfig(sources: ["a": http("https://a.example", refresh: "10s")]),
                                 fetcher: fetcher, cache: nil, now: { clock.now }, jitter: { 1 })
        runtime.startDueJobs()
        await waitUntil { runtime.snapshot(.source("a"))?.lastError == "down" }
        clock.advance(10)
        runtime.startDueJobs()
        await waitUntil { fetcher.count("https://a.example") == 2 }
    }

    /// Fails, then waits `seconds` for the next run: not a second less.
    @MainActor
    private func expectRetry(_ runtime: AppRuntime, _ fetcher: FakeFetcher, _ clock: FakeClock, _ key: String,
                             after seconds: TimeInterval, line: UInt = #line) async {
        await settle()
        let runs = fetcher.count(key)
        clock.advance(seconds - 1)
        runtime.startDueJobs()
        await settle()
        XCTAssertEqual(fetcher.count(key), runs, "earlier than after \(seconds) s", line: line)
        clock.advance(1)
        runtime.startDueJobs()
        await waitUntil { fetcher.count(key) == runs + 1 }
        await settle()
    }

    @MainActor
    func testRetriesBackOffUntilASuccess() async {
        let clock = FakeClock(), fetcher = FakeFetcher(), key = "https://a.example"
        fetcher.reply(key, .error("down"))
        let runtime = AppRuntime(config: runtimeConfig(sources: ["a": http(key, refresh: "20m")]),
                                 fetcher: fetcher, cache: nil, now: { clock.now }, jitter: { 1 })
        runtime.startDueJobs()
        for wait in [60, 120, 240, 480, 900, 900] as [TimeInterval] {
            await expectRetry(runtime, fetcher, clock, key, after: wait)
        }
        fetcher.reply(key, .data("{}"))
        await expectRetry(runtime, fetcher, clock, key, after: 900)
        XCTAssertNil(runtime.snapshot(.source("a"))?.lastError)
        fetcher.reply(key, .error("down"))
        await expectRetry(runtime, fetcher, clock, key, after: 1200)
        await expectRetry(runtime, fetcher, clock, key, after: 60)
    }

    @MainActor
    func testAShowRetriesAtOnceUnlessTheServerSaidToWait() async throws {
        let clock = FakeClock(), fetcher = FakeFetcher(), down = "https://down.example", busy = "https://busy.example"
        let answer = try XCTUnwrap(HTTPURLResponse(url: URL(string: busy)!, statusCode: 429, httpVersion: nil,
                                                   headerFields: ["Retry-After": "120"]))
        fetcher.reply(down, .error("down"))
        fetcher.reply(busy, .failure(SourceError("HTTP 429", response: answer)))
        let runtime = AppRuntime(config: runtimeConfig(sources: ["a": http(down, refresh: "5m"), "b": http(busy, refresh: "1m")]),
                                 fetcher: fetcher, cache: nil, now: { clock.now }, jitter: { 1 })
        runtime.start()
        await waitUntil { runtime.snapshot(.source("a"))?.lastError != nil && runtime.snapshot(.source("b"))?.lastError != nil }
        clock.advance(10)
        runtime.setVisible(true)
        await waitUntil { fetcher.count(down) == 2 }
        await settle()
        XCTAssertEqual(fetcher.count(down), 2, "once per show")
        XCTAssertEqual(fetcher.count(busy), 1)
        await expectRetry(runtime, fetcher, clock, busy, after: 110)
    }

    @MainActor
    func testAReloadRetriesAtOnceUnlessTheServerSaidToWait() async throws {
        let clock = FakeClock(), fetcher = FakeFetcher(), down = "https://down.example", busy = "https://busy.example"
        let answer = try XCTUnwrap(HTTPURLResponse(url: URL(string: busy)!, statusCode: 429, httpVersion: nil,
                                                   headerFields: ["Retry-After": "120"]))
        fetcher.reply(down, .error("down"))
        fetcher.reply(busy, .failure(SourceError("HTTP 429", response: answer)))
        let config = runtimeConfig(sources: ["a": http(down), "b": http(busy, refresh: "1m"), "c": http("https://ok.example")])
        let runtime = AppRuntime(config: config, fetcher: fetcher, cache: nil, now: { clock.now }, jitter: { 1 })
        runtime.start()
        await waitUntil { ["a", "b"].allSatisfy { runtime.snapshot(.source($0))?.lastError != nil } && runtime.snapshot(.source("c"))?.data != nil }
        await settle()
        clock.advance(10)
        runtime.apply(config)
        await waitUntil { fetcher.count(down) == 2 }
        await settle()
        XCTAssertEqual(fetcher.count(down), 2, "once per reload")
        XCTAssertEqual(fetcher.count(busy), 1)
        XCTAssertEqual(fetcher.count("https://ok.example"), 1, "it had not failed")
        await expectRetry(runtime, fetcher, clock, busy, after: 110)
    }

    func testRetryAfterIsSecondsOrADate() async throws {
        func seconds(_ header: String, status: Int = 429) throws -> TimeInterval? {
            let response = try XCTUnwrap(HTTPURLResponse(url: URL(string: "https://a.example")!, statusCode: status,
                                                         httpVersion: nil, headerFields: ["Retry-After": header]))
            return SourceError("", response: response).retryAfter
        }
        XCTAssertEqual(try seconds(" 120 "), 120)
        XCTAssertEqual(try seconds("120", status: 503), 120)
        XCTAssertNil(try seconds("120", status: 500))
        XCTAssertEqual(try seconds("999999999"), 86_400)
        XCTAssertEqual(try seconds("-5"), 0)
        XCTAssertNil(try seconds("nan"))
        XCTAssertNil(try seconds("soon"))
        XCTAssertEqual(try seconds("Sat, 01 Jan 2000 00:00:00 GMT"), 0)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        XCTAssertEqual(try XCTUnwrap(seconds(formatter.string(from: Date() + 300))), 300, accuracy: 5)

        let server = try LocalHTTPServer { _, write in
            _ = write("HTTP/1.1 503 Busy\r\nRetry-After: 120\r\nContent-Length: 0\r\n\r\n")
        }
        defer { server.stop() }
        do {
            _ = try await LiveFetcher().fetch(http("http://127.0.0.1:\(server.port)/"))
            XCTFail("a 503 is a failure")
        } catch { XCTAssertEqual((error as? SourceError)?.retryAfter, 120) }
    }

    // MARK: Visibility

    @MainActor
    func testVisibleOnlyJobsWaitForTheDashboardAndRefreshWhenShown() async {
        let clock = FakeClock(), fetcher = FakeFetcher()
        let host = "foyer-api --host https://box.example /api/health"
        let config = runtimeConfig(sources: ["a": http("https://a.example")],
                                   hosts: [HostConfig(name: "box", url: "https://box.example", interval: "5s")])
        let runtime = AppRuntime(config: config, fetcher: fetcher, cache: nil, now: { clock.now })
        runtime.start()
        await waitUntil { fetcher.count("https://a.example") == 1 }
        await settle()
        XCTAssertEqual(fetcher.count(host), 0, "host health waits while hidden")

        runtime.setVisible(true)
        await waitUntil { runtime.snapshot(.host("box"))?.data != nil }

        // Hidden: nothing visible-only runs, however stale it gets.
        runtime.setVisible(false)
        clock.advance(10)
        runtime.startDueJobs()
        await settle()
        XCTAssertEqual(fetcher.count(host), 1)

        // Shown again: everything older than its interval runs at once.
        // Hiding cancels a fetch that has not landed, so wait for its data.
        runtime.setVisible(true)
        await waitUntil { runtime.snapshot(.host("box"))?.fetchedAt == clock.now }
        XCTAssertEqual(fetcher.count(host), 2)

        // Hidden and shown within the interval: nothing to refresh.
        runtime.setVisible(false)
        clock.advance(2)
        runtime.setVisible(true)
        await settle()
        XCTAssertEqual(fetcher.count(host), 2)
        XCTAssertEqual(fetcher.count("https://a.example"), 1, "the source keeps its own 30m schedule")
    }

    // MARK: Hosts

    @MainActor
    func testFoyerHostsRunThroughTheCommandMachinery() async throws {
        let fetcher = FakeFetcher()
        let config = Config(
            sources: ["health": SourceConfig(type: "command", argv: ["health-json"])],
            widgets: [
                "systems": WidgetConfig(type: "systemHealth", hosts: [
                    HostConfig(name: "here", source: "local"),
                    HostConfig(name: "box", url: "https://box.example", interval: "7s"),
                    HostConfig(name: "nas", url: "https://nas.example", source: "health"),
                ]),
                "hidden": WidgetConfig(type: "systemHealth", hosts: [HostConfig(name: "off", url: "https://off.example")]),
            ],
            views: ["main": ViewConfig(order: ["systems"])])
        let runtime = AppRuntime(config: config, fetcher: fetcher, cache: nil, now: fixedNow)
        XCTAssertNotNil(runtime.snapshot(.host("box")))
        XCTAssertNil(runtime.snapshot(.host("here")), "a local host is the platform's stats")
        XCTAssertNil(runtime.snapshot(.host("nas")), "a host with a source reads that source")
        XCTAssertNil(runtime.snapshot(.host("off")), "not in the main view")

        runtime.setVisible(true)
        runtime.startDueJobs()
        await waitUntil { runtime.snapshot(.host("box"))?.data != nil }
        let request = try XCTUnwrap(fetcher.sources.first { $0.type == "command" && $0.argv?.first == "foyer-api" })
        XCTAssertEqual(request.argv, ["foyer-api", "--host", "https://box.example", "/api/health"])
        XCTAssertEqual(request.timeout, "10s")
        XCTAssertEqual(request.parse, "json")
        XCTAssertEqual(request.refresh, "7s")
    }

    @MainActor
    func testAHostNameListedTwiceKeepsItsFirstEntry() async {
        // The dashboard shows the first entry of a name (DashboardLayout.hosts),
        // so a later url host of that name must not poll anything.
        let config = Config(
            widgets: [
                "a": WidgetConfig(type: "systemHealth", hosts: [HostConfig(name: "here", source: "local"),
                                                                 HostConfig(name: "box", url: "https://box.example")]),
                "b": WidgetConfig(type: "systemHealth", hosts: [HostConfig(name: "here", url: "https://here.example"),
                                                                 HostConfig(name: "box", url: "https://other.example")]),
            ],
            views: ["main": ViewConfig(order: ["a", "b"])])
        let runtime = AppRuntime(config: config, fetcher: FakeFetcher(), cache: nil, now: fixedNow)
        XCTAssertNil(runtime.snapshot(.host("here")), "the first 'here' is the local host")
        runtime.setVisible(true)
        runtime.startDueJobs()
        XCTAssertNotNil(runtime.snapshot(.host("box")))
    }

    @MainActor
    func testAnUnknownProviderIsAnErrorThatNeverRuns() async {
        let fetcher = FakeFetcher()
        let runtime = AppRuntime(
            config: runtimeConfig(hosts: [HostConfig(name: "box", url: "https://box.example")], provider: "netdata"),
            fetcher: fetcher, cache: nil, now: fixedNow)
        runtime.setVisible(true)
        runtime.startDueJobs()
        await settle()
        XCTAssertEqual(runtime.snapshot(.host("box"))?.lastError, "unknown health provider \"netdata\"")
        XCTAssertEqual(fetcher.calls, [])
    }

    // MARK: Unsupported sources

    @MainActor
    func testUnknownAndUnsupportedSourcesGetAnErrorAndNeverRun() async {
        let clock = FakeClock()
        let runtime = AppRuntime(config: runtimeConfig(sources: [
            "ftp": SourceConfig(type: "ftp", url: "ftp://x.example"),
            "cal": SourceConfig(type: "eventkit"),
            "nourl": SourceConfig(type: "http"),
            "noargv": SourceConfig(type: "command", argv: []),
        ]), fetcher: LiveFetcher(calendar: nil), cache: nil, now: { clock.now })
        let expected = [
            "ftp": "unknown source type \"ftp\"",
            "nourl": "needs an http(s) \"url\"",
            "noargv": "needs a non-empty \"argv\"",
        ]
        for (name, error) in expected {
            XCTAssertEqual(runtime.snapshot(.source(name)), SourceSnapshot(lastError: error), name)
        }
        runtime.start()
        runtime.setVisible(true)
        clock.advance(3600)
        runtime.startDueJobs()
        await settle()
        for (name, error) in expected {
            XCTAssertEqual(runtime.snapshot(.source(name)), SourceSnapshot(lastError: error), name)
        }
        // A calendar without `ics` and without a backend (Linux) is not an
        // error: it yields an empty list, with a note.
        await waitUntil { runtime.snapshot(.source("cal"))?.data != nil }
        XCTAssertEqual(runtime.snapshot(.source("cal"))?.data, Data("[]".utf8))
        XCTAssertEqual(runtime.snapshot(.source("cal"))?.info, LiveFetcher.noCalendarBackend)
        XCTAssertNil(runtime.snapshot(.source("cal"))?.lastError)
    }

    // MARK: Disk cache

    @MainActor
    func testTheCacheServesAtOnceAndRefreshesOnlyWhenStale() async throws {
        let cache = SnapshotCache(directory: try makeTemporaryDirectory().path)
        let clock = FakeClock(), fetcher = FakeFetcher()
        let fresh = http("https://fresh.example", refresh: "5m")
        let stale = http("https://stale.example", refresh: "5m")
        cache.save(SourceSnapshot(data: Data("[1]".utf8), fetchedAt: clock.now - 60), source: fresh, as: "fresh")
        cache.save(SourceSnapshot(data: Data("[2]".utf8), fetchedAt: clock.now - 600), source: stale, as: "stale")

        let runtime = AppRuntime(config: runtimeConfig(sources: ["fresh": fresh, "stale": stale]),
                                 fetcher: fetcher, cache: cache, now: { clock.now })
        XCTAssertEqual(runtime.snapshot(.source("fresh")),
                       SourceSnapshot(data: Data("[1]".utf8), fetchedAt: clock.now - 60))
        XCTAssertEqual(runtime.snapshot(.source("stale"))?.data, Data("[2]".utf8))

        runtime.startDueJobs()
        await waitUntil { runtime.snapshot(.source("stale"))?.data == Data("{\"n\": 1}".utf8) }
        await settle()
        XCTAssertEqual(fetcher.calls, ["https://stale.example"], "a fresh cache waits for its interval")

        // Saved with the source it came from, for the next start.
        let saved = try XCTUnwrap(cache.load("stale"))
        XCTAssertEqual(saved.snapshot, SourceSnapshot(data: Data("{\"n\": 1}".utf8), fetchedAt: clock.now))
        XCTAssertEqual(saved.source, SnapshotCache.fingerprint(stale))

        clock.advance(240)
        runtime.startDueJobs()
        await waitUntil { fetcher.count("https://fresh.example") == 1 }
    }

    @MainActor
    func testACacheFromAnotherDefinitionShowsButRefetchesAtOnce() async throws {
        let cache = SnapshotCache(directory: try makeTemporaryDirectory().path)
        let clock = FakeClock(), fetcher = FakeFetcher()
        cache.save(SourceSnapshot(data: Data("[\"old\"]".utf8), fetchedAt: clock.now - 10),
                   source: http("https://old.example"), as: "a")
        let runtime = AppRuntime(config: runtimeConfig(sources: ["a": http("https://new.example")]),
                                 fetcher: fetcher, cache: cache, now: { clock.now })
        XCTAssertEqual(runtime.snapshot(.source("a"))?.data, Data("[\"old\"]".utf8))
        runtime.startDueJobs()
        await waitUntil { fetcher.count("https://new.example") == 1 }
    }

    @MainActor
    func testALegacyCacheFileStillServes() async throws {
        let directory = try makeTemporaryDirectory()
        let clock = FakeClock()
        // What the runtime wrote before sources: `lastFetch`, JSONEncoder's
        // default dates (seconds since 2001), base64 data, no source.
        let legacy = #"{"data": "WzNd", "lastFetch": \#(clock.now.timeIntervalSinceReferenceDate - 60)}"#
        try Data(legacy.utf8).write(to: directory.appendingPathComponent("a.json"))
        let cache = SnapshotCache(directory: directory.path)
        XCTAssertEqual(cache.load("a"), SnapshotCache.Entry(
            snapshot: SourceSnapshot(data: Data("[3]".utf8), fetchedAt: clock.now - 60), source: nil))

        let fetcher = FakeFetcher()
        let runtime = AppRuntime(config: runtimeConfig(sources: ["a": http("https://a.example", refresh: "5m")]),
                                 fetcher: fetcher, cache: cache, now: { clock.now })
        XCTAssertEqual(runtime.snapshot(.source("a"))?.data, Data("[3]".utf8))
        runtime.startDueJobs()
        await settle()
        XCTAssertEqual(fetcher.calls, [], "schedules from the legacy fetch time")
    }

    /// Host health is cached like a source, but a start only shows it when
    /// it is less than 30 minutes old, and it refreshes as soon as the
    /// dashboard shows.
    @MainActor
    func testHostHealthIsCachedForHalfAnHour() async throws {
        let cache = SnapshotCache(directory: try makeTemporaryDirectory().path)
        let clock = FakeClock(), fetcher = FakeFetcher()
        let host = "foyer-api --host https://box.example /api/health"
        let config = runtimeConfig(hosts: [HostConfig(name: "box", url: "https://box.example")])
        let runtime = AppRuntime(config: config, fetcher: fetcher, cache: cache, now: { clock.now })
        runtime.setVisible(true)
        runtime.startDueJobs()
        await waitUntil { runtime.snapshot(.host("box"))?.data != nil }
        let saved = try XCTUnwrap(cache.load("host:box"))
        XCTAssertEqual(saved.snapshot, SourceSnapshot(data: Data("{\"n\": 1}".utf8), fetchedAt: clock.now))

        clock.advance(29 * 60)
        let next = AppRuntime(config: config, fetcher: fetcher, cache: cache, now: { clock.now })
        XCTAssertEqual(next.snapshot(.host("box"))?.data, Data("{\"n\": 1}".utf8))
        next.setVisible(true)
        next.startDueJobs()
        await waitUntil { fetcher.count(host) == 2 }

        clock.advance(31 * 60)
        let later = AppRuntime(config: config, fetcher: fetcher, cache: cache, now: { clock.now })
        XCTAssertEqual(later.snapshot(.host("box")), SourceSnapshot(), "too old to show")
    }

    func testCacheDirectoryPerPlatform() {
        #if os(macOS)
        XCTAssertEqual(SnapshotCache.platformDirectory(environment: [:], home: "/Users/u"), "/Users/u/Library/Caches/Vestal")
        #else
        XCTAssertEqual(SnapshotCache.platformDirectory(environment: ["XDG_CACHE_HOME": "/c"], home: "/h"), "/c/vestal")
        XCTAssertEqual(SnapshotCache.platformDirectory(environment: ["XDG_CACHE_HOME": "rel"], home: "/h"), "/h/.cache/vestal")
        XCTAssertEqual(SnapshotCache.platformDirectory(environment: [:], home: "/h"), "/h/.cache/vestal")
        #endif
        XCTAssertEqual(SnapshotCache(directory: "/d").path(for: "a/b"), "/d/a_b.json")
    }

    // MARK: Reload

    @MainActor
    func testApplyKeepsUnchangedSourcesAndRefetchesChangedOnes() async {
        let clock = FakeClock(), fetcher = FakeFetcher()
        fetcher.reply("https://c.example", .hold)
        let before = runtimeConfig(
            sources: ["a": http("https://a.example"), "b": http("https://b.example"), "c": http("https://c.example")],
            hosts: [HostConfig(name: "box", url: "https://box.example")])
        let runtime = AppRuntime(config: before, fetcher: fetcher, cache: nil, now: { clock.now })
        let events = EventLog(runtime)
        runtime.setVisible(true)
        runtime.startDueJobs()
        await waitUntil {
            runtime.snapshot(.source("a"))?.data != nil && runtime.snapshot(.source("b"))?.data != nil
                && runtime.snapshot(.host("box"))?.data != nil && fetcher.count("https://c.example") == 1
        }
        let a = runtime.snapshot(.source("a")), b = runtime.snapshot(.source("b"))

        clock.advance(1)
        runtime.apply(runtimeConfig(
            sources: ["a": http("https://a.example"), "b": http("https://b2.example"), "d": http("https://d.example")],
            hosts: [HostConfig(name: "box", url: "https://box.example")]))
        XCTAssertEqual(runtime.snapshot(.source("a")), a, "unchanged")
        XCTAssertEqual(runtime.snapshot(.source("b")), b, "changed: the old data shows until the new fetch lands")
        XCTAssertNil(runtime.snapshot(.source("c")), "removed")
        XCTAssertEqual(runtime.snapshot(.source("d")), SourceSnapshot())
        XCTAssertEqual(Set(events.events.suffix(3)), [.snapshot(.source("b")), .snapshot(.source("c")), .snapshot(.source("d"))])

        await waitUntil { fetcher.cancelledKeys == ["https://c.example"] }
        runtime.startDueJobs()
        await waitUntil {
            runtime.snapshot(.source("b"))?.fetchedAt == clock.now && runtime.snapshot(.source("d"))?.data != nil
        }
        await settle()
        XCTAssertEqual(fetcher.count("https://a.example"), 1)
        XCTAssertEqual(fetcher.count("https://b2.example"), 1)
        XCTAssertEqual(fetcher.count("foyer-api --host https://box.example /api/health"), 1, "the host is unchanged")
        XCTAssertNil(runtime.snapshot(.source("c")), "a canceled fetch never lands")

        runtime.apply(runtimeConfig(sources: ["a": http("https://a.example")]))
        XCTAssertNil(runtime.snapshot(.host("box")))
    }

    @MainActor
    func testACancelledFetchNeverLandsOnTheJobThatReplacedIt() async {
        let clock = FakeClock(), fetcher = FakeFetcher()
        fetcher.reply("https://x.example", .hold)
        fetcher.reply("https://y.example", .hold)
        let runtime = AppRuntime(config: runtimeConfig(sources: ["a": http("https://x.example")]),
                                 fetcher: fetcher, cache: nil, now: { clock.now })
        runtime.startDueJobs()
        await waitUntil { fetcher.count("https://x.example") == 1 }

        // A reload changes the source while it fetches, and the new
        // definition starts at once, before the old run has wound down.
        runtime.apply(runtimeConfig(sources: ["a": http("https://y.example")]))
        runtime.startDueJobs()
        await waitUntil { fetcher.cancelledKeys == ["https://x.example"] && fetcher.count("https://y.example") == 1 }
        await settle()
        XCTAssertEqual(runtime.snapshot(.source("a")), SourceSnapshot(), "the canceled run is not the new job's result")

        clock.advance(3600)
        runtime.startDueJobs()
        await settle()
        XCTAssertEqual(fetcher.count("https://y.example"), 1, "the new run still counts as running, however overdue")
        fetcher.release("https://y.example")
        await waitUntil { runtime.snapshot(.source("a"))?.data == Data("{\"released\": true}".utf8) }
    }

    @MainActor
    func testASourceReplacedBeforeItsRunBeganFetchesItsReplacementOnce() async {
        let fetcher = FakeFetcher()
        fetcher.reply("https://x.example", .data("\"old\""))
        fetcher.reply("https://y.example", .data("\"new\""))
        let runtime = AppRuntime(config: runtimeConfig(sources: ["a": http("https://x.example")]),
                                 fetcher: fetcher, cache: nil, now: fixedNow)
        runtime.startDueJobs()   // the old run is launched, not yet begun
        runtime.apply(runtimeConfig(sources: ["a": http("https://y.example")]))
        runtime.startDueJobs()
        await waitUntil { runtime.snapshot(.source("a"))?.data != nil }
        await settle()
        XCTAssertEqual(runtime.snapshot(.source("a"))?.data, Data("\"new\"".utf8))
        XCTAssertEqual(fetcher.count("https://y.example"), 1)
    }

    // MARK: Observers and lifetime

    @MainActor
    func testShutdownCancelsRunningJobsAndStartsNothingMore() async {
        let clock = FakeClock(), fetcher = FakeFetcher()
        fetcher.reply("https://a.example", .hold)
        let runtime = AppRuntime(
            config: runtimeConfig(sources: ["a": http("https://a.example"), "b": http("https://b.example")],
                                  hosts: [HostConfig(name: "box", url: "https://box.example")]),
            fetcher: fetcher, cache: nil, now: { clock.now })
        runtime.start()
        await waitUntil { fetcher.count("https://a.example") == 1 && fetcher.count("https://b.example") == 1 }

        runtime.shutdown()
        await waitUntil { fetcher.cancelledKeys == ["https://a.example"] }
        await settle()
        XCTAssertEqual(runtime.snapshot(.source("a")), SourceSnapshot(), "the canceled fetch never lands")

        // Nothing starts again, whatever is due or asked.
        clock.advance(3600)
        runtime.setVisible(true)
        runtime.start()
        runtime.startDueJobs()
        runtime.apply(runtimeConfig(sources: ["c": http("https://c.example")]))
        await settle()
        XCTAssertEqual(Set(fetcher.calls), ["https://a.example", "https://b.example"])
        XCTAssertEqual(fetcher.calls.count, 2)
    }

    @MainActor
    func testObserversHearEveryChangeUntilRemoved() async {
        let fetcher = FakeFetcher()
        let clock = FakeClock()
        let runtime = AppRuntime(config: runtimeConfig(sources: ["a": http("https://a.example", refresh: "1m")]),
                                 fetcher: fetcher, cache: nil, now: { clock.now })
        var heard: [RuntimeEvent] = []
        let observation = runtime.observe { heard.append($0) }
        runtime.startDueJobs()
        await waitUntil { heard == [.snapshot(.source("a"))] }
        runtime.removeObserver(observation)
        clock.advance(60)
        runtime.startDueJobs()
        await waitUntil { fetcher.count("https://a.example") == 2 }
        await settle()
        XCTAssertEqual(heard.count, 1)
    }

    @MainActor
    func testReleasingTheRuntimeCancelsItsFetches() async {
        let fetcher = FakeFetcher()
        fetcher.reply("https://a.example", .hold)
        var runtime: AppRuntime? = AppRuntime(
            config: runtimeConfig(sources: ["a": http("https://a.example")]),
            fetcher: fetcher, cache: nil, now: fixedNow)
        runtime?.start()
        await waitUntil { fetcher.count("https://a.example") == 1 }
        runtime = nil
        await waitUntil { fetcher.cancelledKeys == ["https://a.example"] }
    }

    @MainActor
    func testShutdownKillsRunningCommandsAtOnce() async {
        let before = Set(CommandRunner.runningProcessIDs)
        let slow = SourceConfig(type: "command", argv: ["sleep", "30"], timeout: "60s")
        let runtime = AppRuntime(config: runtimeConfig(sources: ["slow": slow]), fetcher: LiveFetcher(), cache: nil)
        runtime.start()
        await waitUntil { !Set(CommandRunner.runningProcessIDs).subtracting(before).isEmpty }
        let child = Set(CommandRunner.runningProcessIDs).subtracting(before)
        let started = Date()
        runtime.shutdown()
        // Gone well before the SIGKILL that follows a canceled run's SIGTERM
        // (on Linux the child may block SIGTERM; see CommandRunner).
        await waitUntil { Set(CommandRunner.runningProcessIDs).isDisjoint(with: child) }
        // The bound only has to prove the kill is not waiting out the child's
        // `sleep 30`; it stays loose so a loaded CI machine doesn't flake.
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    @MainActor
    func testKeysAreSourcesThenHostsByName() {
        let runtime = AppRuntime(
            config: runtimeConfig(sources: ["b": http("https://b.example"), "a": http("https://a.example")],
                                  hosts: [HostConfig(name: "box", url: "https://box.example")]),
            fetcher: FakeFetcher(), cache: nil, now: fixedNow)
        XCTAssertEqual(runtime.keys, [.source("a"), .source("b"), .host("box")])
    }
}
