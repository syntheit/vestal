@testable import VestalCore
import XCTest

@MainActor
final class CalendarReminderTests: XCTestCase {
    private let notes = Locked<[String]>([])
    /// 10:00 local time.
    private let clock = FakeClock(Calendar.current.date(bySettingHour: 10, minute: 0, second: 0, of: Date())!)
    private let fetcher = FakeFetcher()
    private lazy var start = clock.now
    private var runtime: AppRuntime!

    /// `title` starts `minutes` after 10:00.
    private func event(_ title: String, _ minutes: Double, allDay: Bool = false) -> CalendarEntry {
        CalendarEntry(title: title, start: start + minutes * 60, end: start + minutes * 60 + 1800, allDay: allDay, calendar: "Work")
    }

    private func reply(_ events: [CalendarEntry]) throws {
        fetcher.reply("calendar", .data(String(decoding: try CalendarEntry.encodeList(events), as: UTF8.self)))
    }

    /// A vestal that has read `events`.
    private func reminder(_ events: [CalendarEntry], file: String, remind: String? = "5m",
                          transform: String? = nil) async throws -> CalendarReminder {
        runtime = AppRuntime(config: config(remind: remind, transform: transform), fetcher: fetcher, cache: nil,
                             now: { [clock] in clock.now })
        let reminder = CalendarReminder(runtime: runtime, file: file, now: { [clock] in clock.now }) { [notes] title, body in
            // Without the time, whose form is the system's.
            notes.append(title.drop { $0 != " " }.dropFirst() + ". " + body)
        }
        try await read(events)
        return reminder
    }

    private func config(remind: String?, transform: String? = nil) -> Config {
        Config(sources: ["calendar": SourceConfig(type: "calendar", transform: transform, remind: remind)])
    }

    private func read(_ events: [CalendarEntry]) async throws {
        try reply(events)
        _ = await runtime.fetchNow("calendar")
    }

    private func file() throws -> String { try makeTemporaryDirectory().path + "/state/reminders.json" }

    private func pass(_ minutes: Double, _ reminder: CalendarReminder) {
        clock.advance(minutes * 60)
        reminder.remind()
    }

    override func setUp() async throws {
        setenv("VESTAL_LOCALE", "en_GB", 1)
        _ = start
    }

    override func tearDown() async throws { unsetenv("VESTAL_LOCALE") }

    func testEachTimedEventOnce() async throws {
        let reminder = try await reminder([event("Standup", 30), event("Offsite", 30, allDay: true), event("Review", 40)], file: file())
        pass(24, reminder)
        XCTAssertEqual(notes.value, [])
        pass(1, reminder)
        XCTAssertEqual(notes.value, ["Standup. Starts in 5m."])
        try await read([event("Standup", 30), event("Review", 40)])
        pass(5, reminder)
        XCTAssertEqual(notes.value.count, 1, "a refresh and the start repeat nothing")
        pass(6, reminder)
        XCTAssertEqual(notes.value.dropFirst(), ["Review. Starts in 4m."])
        pass(60, reminder)
        XCTAssertEqual(notes.value.count, 2)
    }

    func testAMovedEventRemindsAtItsNewTime() async throws {
        let reminder = try await reminder([event("Standup", 30)], file: file())
        pass(25, reminder)
        try await read([event("Standup", 60)])
        XCTAssertEqual(notes.value.count, 1)
        pass(30, reminder)
        XCTAssertEqual(notes.value, ["Standup. Starts in 5m.", "Standup. Starts in 5m."])
        // Moved, or added, when its time has passed: at once, unless it has started.
        try await read([event("Standup", 57), event("Late", 50)])
        XCTAssertEqual(notes.value.dropFirst(2), ["Standup. Starts in 2m."])
    }

    func testARestartRepeatsNothing() async throws {
        let file = try file()
        let events = [event("Standup", 30), event("Secret", 34)]
        pass(26, try await reminder(events, file: file))
        XCTAssertEqual(notes.value, ["Standup. Starts in 4m."])
        let text = try String(contentsOfFile: file, encoding: .utf8)
        XCTAssertFalse(text.contains("Standup"))
        pass(4, try await reminder(events, file: file))
        XCTAssertEqual(notes.value.dropFirst(), ["Secret. Starts in 4m."])
    }

    func testOnlyWhatRemindAndTransformLeave() async throws {
        pass(28, try await reminder([event("Standup", 30)], file: file(), remind: nil))
        XCTAssertEqual(notes.value, [])
        let filtered = try await reminder([event("Standup", 30), event("Lunch", 30)], file: file(),
                                          transform: #"map(select(.title != "Lunch"))"#)
        XCTAssertEqual(notes.value, ["Standup. Starts in 2m."])
        // A reload that turns it off.
        runtime.apply(config(remind: nil))
        try await read([event("Review", 40)])
        pass(10, filtered)
        XCTAssertEqual(notes.value.count, 1)
    }

    /// The time goes first, so no title is taken for an option of `notify-send`.
    func testTheTitleStartsWithTheTime() async throws {
        runtime = AppRuntime(config: config(remind: "1h"), fetcher: fetcher, cache: nil)
        let clock = clock, notes = notes
        let reminder = CalendarReminder(runtime: runtime, file: try file(), now: { clock.now }) { title, _ in notes.append(title) }
        try await read([event("--help", 30)])
        XCTAssertEqual(notes.value, ["10:30 --help"])
        withExtendedLifetime(reminder) {}
    }

    /// Its own timer, with nobody asking.
    func testItWaits() async throws {
        runtime = AppRuntime(config: config(remind: "5m"), fetcher: fetcher, cache: nil)
        let notes = notes, now = Date()
        let reminder = CalendarReminder(runtime: runtime, file: try file()) { notes.append("\($0). \($1)") }
        try await read([CalendarEntry(title: "Standup", start: now + 300.5, end: now + 900, allDay: false, calendar: "Work")])
        XCTAssertEqual(notes.value, [])
        await waitUntil("the reminder") { !notes.value.isEmpty }
        XCTAssertEqual(notes.value.count, 1)
        withExtendedLifetime(reminder) {}
    }

    /// The first reminder is not always that of the first event.
    func testItWaitsForTheFirstReminderOfAllCalendars() async throws {
        runtime = AppRuntime(config: Config(sources: ["near": SourceConfig(type: "calendar", remind: "1m"),
                                                      "far": SourceConfig(type: "calendar", remind: "10m")]),
                             fetcher: fetcher, cache: nil)
        let notes = notes, now = Date()
        let reminder = CalendarReminder(runtime: runtime, file: try file()) { title, _ in notes.append(title) }
        for (source, title, seconds) in [("near", "First", 300), ("far", "Second", 600.5)] {
            try reply([CalendarEntry(title: title, start: now + seconds, end: now + 900, allDay: false, calendar: "Work")])
            _ = await runtime.fetchNow(source)
        }
        XCTAssertEqual(notes.value, [])
        await waitUntil("the reminder") { !notes.value.isEmpty }
        XCTAssertEqual(notes.value.map { $0.hasSuffix("Second") }, [true])
        withExtendedLifetime(reminder) {}
    }
}
