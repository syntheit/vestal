import Foundation
@testable import VestalCore
import XCTest

/// What depends on the local day: midnight, and a changed time zone.
final class LocalDayTests: XCTestCase {
    private let zone = ProcessInfo.processInfo.environment["TZ"]

    override func tearDown() {
        if let zone { setenv("TZ", zone, 1) } else { unsetenv("TZ") }
        NSTimeZone.resetSystemTimeZone()
        super.tearDown()
    }

    /// Moves the machine without telling Foundation.
    private func travel(to zone: String) { setenv("TZ", zone, 1) }

    private func start(in zone: String) {
        travel(to: zone)
        NSTimeZone.resetSystemTimeZone()
    }

    private func date(_ iso: String) throws -> Date {
        try XCTUnwrap(ISO8601DateFormatter().date(from: iso))
    }

    @MainActor
    func testACalendarIsReadAgainAtMidnight() async throws {
        // Santiago's day starts at 01:00 when its clocks go forward.
        for (zone, night) in [("Europe/Lisbon", "2026-12-26T23:58:00Z"), ("America/Santiago", "2026-09-06T03:58:00Z")] {
            start(in: zone)
            let clock = FakeClock(try date(night)), fetcher = FakeFetcher()
            let runtime = AppRuntime(config: runtimeConfig(sources: [
                "calendar": SourceConfig(type: "calendar", refresh: "30m"),
                "other": http("https://a.example"),
            ]), fetcher: fetcher, cache: nil, now: { clock.now })
            runtime.startDueJobs()
            await waitUntil { runtime.snapshot(.source("calendar"))?.data != nil }
            clock.advance(119)
            runtime.startDueJobs()
            await settle()
            XCTAssertEqual(fetcher.count("calendar"), 1, zone)
            clock.advance(1)
            runtime.startDueJobs()
            await waitUntil("\(zone): midnight") { fetcher.count("calendar") == 2 }
            await settle()
            clock.advance(1799)
            runtime.startDueJobs()
            await settle()
            XCTAssertEqual(fetcher.count("calendar"), 2, zone)
            XCTAssertEqual(fetcher.count("https://a.example"), 2, "after its refresh only")
            clock.advance(1)
            runtime.startDueJobs()
            await waitUntil("\(zone): 30 minutes later") { fetcher.count("calendar") == 3 }
        }
    }

    /// The timer itself, not a test's call, starts the read.
    @MainActor
    func testTheTimerIsSetForMidnight() async throws {
        start(in: "Europe/Lisbon")
        let offset = try date("2026-12-26T23:59:59Z").timeIntervalSinceNow
        let fetcher = FakeFetcher()
        let runtime = AppRuntime(config: runtimeConfig(sources: ["calendar": SourceConfig(type: "calendar", refresh: "30m")]),
                                 fetcher: fetcher, cache: nil, now: { Date(timeIntervalSinceNow: offset) })
        runtime.start()
        await waitUntil { fetcher.count("calendar") == 2 }
        runtime.shutdown()
    }

    @MainActor
    func testAShowTakesTheNewTimeZone() async throws {
        start(in: "America/Argentina/Buenos_Aires")
        let loaded = ConfigLoader.load(data: Data("""
            { "version": 1,
              "sources": { "calendar": { "type": "calendar", "refresh": "30m" },
                           "feed": { "type": "http", "url": "https://a.example", "transform": "0 | fmt_time(\\"HH:mm\\")" } },
              "widgets": { "time": { "type": "text", "text": "{{ now | fmt_time(\\"HH:mm\\") }} {{ $tz }}" },
                           "feed": { "type": "text", "source": "feed", "text": "feed {{ . }}" } },
              "views": { "main": { "children": ["time", "feed"] } } }
            """.utf8), path: "/c.json")
        let clock = FakeClock(try date("2026-12-26T07:26:00Z")), fetcher = FakeFetcher()
        let runtime = AppRuntime(config: loaded.config, fetcher: fetcher, cache: nil, now: { clock.now })
        let engine = RenderEngine(runtime: runtime, loaded: loaded)
        engine.now = { clock.now }
        func shows(_ text: String) -> Bool {
            guard let snapshot = engine.snapshot, let json = try? JSONEncoder().encode(snapshot) else { return false }
            return String(decoding: json, as: UTF8.self).replacingOccurrences(of: "\\/", with: "/").contains(text)
        }
        runtime.start()
        engine.setVisible(true)
        await waitUntil { shows("04:26 America/Argentina/Buenos_Aires") && shows("feed 21:00") }
        engine.setVisible(false)
        XCTAssertEqual(fetcher.count("calendar"), 1)

        travel(to: "Asia/Tokyo")
        engine.setVisible(true)
        await waitUntil("Tokyo's time") { shows("16:26 Asia/Tokyo") && shows("feed 09:00") }
        await waitUntil("Tokyo's day") { fetcher.count("calendar") == 2 }
        engine.setVisible(false)
        engine.setVisible(true)
        await settle()
        XCTAssertEqual(fetcher.count("calendar"), 2, "the same zone")
        XCTAssertEqual(fetcher.count("https://a.example"), 1)
        engine.setVisible(false)
        runtime.shutdown()
    }

    func testTrafficOfTodayFollowsTheTimeZone() throws {
        start(in: "America/Argentina/Buenos_Aires")
        let tracker = NetworkDay(directory: nil)
        func read(_ bytes: Int64, at time: String) throws -> Int64 {
            tracker.update(["eth0": NetworkCounters(bytesIn: bytes, bytesOut: 0)], now: try date(time)).rx
        }
        _ = try read(0, at: "2026-12-26T14:00:00Z")
        start(in: "Asia/Tokyo")
        XCTAssertEqual(try read(100, at: "2026-12-26T14:58:00Z"), 100)
        XCTAssertEqual(try read(200, at: "2026-12-26T15:01:00Z"), 0, "past midnight in Tokyo")
    }
}
