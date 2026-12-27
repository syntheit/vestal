import Foundation
@testable import VestalCore
import XCTest

/// A change the platform tells about reaches the sources that read it, and
/// only them.
final class SourceFollowTests: XCTestCase {
    private let media = FakeMedia(), calendar = FakeCalendar(entries: []), clock = FakeClock()

    @MainActor
    private func start(_ config: String) -> AppRuntime {
        let clock = self.clock
        let runtime = AppRuntime(config: ConfigLoader.load(data: Data(config.utf8)).config,
                                 fetcher: LiveFetcher(platform: SourcePlatform(calendar: calendar, media: media), allowNetwork: false),
                                 cache: nil, now: { clock.now })
        runtime.start()
        return runtime
    }

    @MainActor
    func testAPlayerChangeReadsOnlyTheMediaSourcesOnScreen() async {
        let runtime = start("""
            {"sources": {"shown": {"type": "media", "player": "shown"}, "other": {"type": "media", "player": "other"}},
             "widgets": {"a": {"type": "text", "source": "shown", "text": "{{ .title }}"},
                         "b": {"type": "text", "source": "other", "text": "{{ .title }}"}},
             "views": {"main": {"children": ["a", "agenda"]}, "second": {"key": "2", "children": ["b"]}}}
            """)
        defer { runtime.shutdown() }
        XCTAssertEqual(media.followed, [])
        runtime.setVisible(true)
        XCTAssertEqual(media.followed, [["shown"]])
        await waitUntil { runtime.snapshot("shown")?.data != nil }
        media.change()
        await waitUntil { media.reads.count == 2 }
        await settle()
        XCTAssertEqual(media.reads, [["shown"], ["shown"]], "neither the other view's nor the built-in one")
        XCTAssertEqual(calendar.requests.count, 1)

        runtime.setView("second")
        XCTAssertEqual(media.followed, [["other"]])
        runtime.setVisible(false)
        XCTAssertEqual(media.followed, [])
    }

    @MainActor
    func testChangesDuringAReadAreReadOnceMore() async {
        let runtime = start(#"{"widgets": {"a": {"type": "text", "source": "media", "text": "{{ .title }}"}}, "views": {"main": {"children": ["a"]}}}"#)
        defer { runtime.shutdown() }
        media.hold(true)
        runtime.setVisible(true)
        await waitUntil { media.reads.count == 1 }
        for _ in 0..<3 { media.change() }
        await settle()
        XCTAssertEqual(media.reads.count, 1)
        media.hold(false)
        await waitUntil { media.reads.count == 2 }
        await settle()
        XCTAssertEqual(media.reads.count, 2)
    }

    @MainActor
    func testACalendarChangeIsReadWhileHidden() async {
        let runtime = start(#"{"sources": {"files": {"type": "calendar", "ics": "/nonexistent.ics"}}}"#)
        defer { runtime.shutdown() }
        await waitUntil { calendar.requests.count == 1 && runtime.snapshot("files")?.lastError != nil }
        let files = runtime.snapshot("files")?.lastError
        clock.advance(5)
        calendar.change()
        await waitUntil { calendar.requests.count == 2 }
        await waitUntil { runtime.snapshot("calendar")?.fetchedAt == clock.now }
        XCTAssertFalse(runtime.isVisible)
        XCTAssertEqual(runtime.snapshot("files")?.lastError, files)
        XCTAssertEqual(calendar.requests.count, 2)
    }

    @MainActor
    func testAVisibleOnlyCalendarIsReadAtTheNextShow() async {
        let runtime = start(#"{"sources": {"calendar": {"when": "visible"}}}"#)
        defer { runtime.shutdown() }
        runtime.setVisible(true)
        await waitUntil { runtime.snapshot("calendar")?.data != nil }
        runtime.setVisible(false)
        calendar.change()
        await settle()
        XCTAssertEqual(calendar.requests.count, 1)
        runtime.setVisible(true)
        await waitUntil { calendar.requests.count == 2 }
    }

    /// Not one that only reads its own calendars, nor one that nothing reads,
    /// so EventKit is never asked for them.
    @MainActor
    func testOnlyTheSystemCalendarIsFollowed() {
        for (config, followed) in [
            ("{}", true),
            (#"{"sources": {"calendar": {"ics": []}}}"#, true),
            (#"{"sources": {"calendar": {"ics": "/a.ics"}}}"#, false),
            (#"{"sources": {"calendar": {"caldav": "https://dav.example.com"}}}"#, false),
            (#"{"sources": {"calendar": {"thunderbird": true}}}"#, false),
            (#"{"views": {"main": {"children": ["clock"]}}}"#, false),
        ] {
            let runtime = start(config)
            XCTAssertEqual(calendar.isFollowed, followed, config)
            runtime.shutdown()
            XCTAssertFalse(calendar.isFollowed, config)
        }
    }
}

/// Records what it was asked to read and to follow.
private final class FakeMedia: MediaBackend, @unchecked Sendable {
    private let state = Locked((reads: [[String]](), followed: [[String]](), changed: nil as (@Sendable () -> Void)?, held: false))

    var reads: [[String]] { state.value.reads }
    var followed: [[String]] { state.value.followed }
    func change() { state.value.changed?() }
    func hold(_ held: Bool) { state.mutate { $0.held = held } }

    func read(_ wanted: [String]) async -> MediaReading {
        state.mutate { $0.reads.append(wanted) }
        while state.value.held { try? await Task.sleep(nanoseconds: 2_000_000) }
        return MediaReading(player: wanted.first, playing: .off, players: wanted)
    }

    func provider(for player: String) -> MediaProvider { PlayerctlMedia(player: player) { _, _ in throw CommandError.notFound("") } }

    func follow(_ wanted: [[String]], changed: @escaping @Sendable () -> Void) {
        state.mutate { $0.followed = wanted; $0.changed = changed }
    }
}
