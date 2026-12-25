import Foundation
import VestalCore
import XCTest

/// The exact strings the dashboard shows.
final class FormatTests: XCTestCase {
    func testRate() {
        XCTAssertEqual(Format.rate(0), "0B")
        XCTAssertEqual(Format.rate(1023), "1023B")
        XCTAssertEqual(Format.rate(1024), "1K")
        XCTAssertEqual(Format.rate(1_048_575), "1023K")
        XCTAssertEqual(Format.rate(1_048_576), "1.0M")
        XCTAssertEqual(Format.rate(5_452_595), "5.2M")
    }

    func testUptimeShort() {
        XCTAssertEqual(Format.uptime(59), "0h")
        XCTAssertEqual(Format.uptime(7_200), "2h")
        XCTAssertEqual(Format.uptime(3 * 86_400 + 5 * 3_600), "3d")
    }

    func testUptimeLong() {
        XCTAssertEqual(Format.uptimeLong(0), "0h 0m")
        XCTAssertEqual(Format.uptimeLong(4 * 3_600 + 12 * 60 + 59), "4h 12m")
        XCTAssertEqual(Format.uptimeLong(86_399), "23h 59m")
        XCTAssertEqual(Format.uptimeLong(86_400), "1d 0h")
        XCTAssertEqual(Format.uptimeLong(3 * 86_400 + 4 * 3_600 + 30 * 60), "3d 4h")
    }

    func testDiskFree() {
        let gb: Int64 = 1_073_741_824
        XCTAssertEqual(Format.diskFree(DiskUsage(totalBytes: 494 * gb, freeBytes: 245 * gb)), "245/494GB")
        XCTAssertEqual(Format.diskFree(DiskUsage(totalBytes: 1000 * gb, freeBytes: gb / 2 + gb / 4)), "1/1000GB")
        XCTAssertEqual(Format.diskFree(nil), "")
    }

    func testBytesAndMegabytes() {
        let gb: Int64 = 1_073_741_824
        XCTAssertEqual(Format.bytes(gb / 2), "0.5G")
        XCTAssertEqual(Format.bytes(12 * gb), "12G")
        XCTAssertEqual(Format.bytes(2048 * gb), "2.0T")
        XCTAssertEqual(Format.megabytes(512), "512M")
        XCTAssertEqual(Format.megabytes(12_288), "12.0G")
    }

    func testBatteryRemaining() {
        XCTAssertEqual(Format.batteryRemaining(minutes: 45), "45m")
        XCTAssertEqual(Format.batteryRemaining(minutes: 60), "1h 0m")
        XCTAssertEqual(Format.batteryRemaining(minutes: 125), "2h 5m")
    }

    func testStartsIn() {
        XCTAssertEqual(Format.startsIn(minutes: -3), "now")
        XCTAssertEqual(Format.startsIn(minutes: 0), "now")
        XCTAssertEqual(Format.startsIn(minutes: 25), "in 25m")
        XCTAssertEqual(Format.startsIn(minutes: 120), "in 2h")
        XCTAssertEqual(Format.startsIn(minutes: 125), "in 2h 5m")
    }

    func testSunContext() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        func context(_ time: String, _ sunrise: String? = "7:16", _ sunset: String? = "19:24") -> String? {
            Format.sunContext(sunrise: sunrise, sunset: sunset, now: utc("2026-09-22T\(time):00Z"),
                              calendar: calendar)
        }
        XCTAssertEqual(context("06:50"), "rises in 26m")
        XCTAssertEqual(context("05:00"), "rises in 2h 16m")
        XCTAssertEqual(context("18:30"), "sets in 54m")
        XCTAssertEqual(context("12:00"), "sets in 7h 24m")
        XCTAssertEqual(context("21:00"), "12h 8m daylight")
        XCTAssertNil(context("12:00", nil))
        XCTAssertNil(context("12:00", "7:16", "sunset"))
        XCTAssertNil(context("21:00", "19:24", "7:16"), "no daylight")
    }
}

/// Calendar entries: their JSON, and what the agenda shows of them.
final class AgendaTests: XCTestCase {
    func testSnapshotFormat() throws {
        let entry = CalendarEntry(title: "a | b\nc", start: utc("2026-09-22T09:30:00Z"),
                                  end: utc("2026-09-22T10:00:00Z"), allDay: false, calendar: "Work")
        let data = try CalendarEntry.encodeList([entry])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        XCTAssertEqual(json.count, 1)
        XCTAssertEqual(Set(json[0].keys), ["title", "start", "end", "allDay", "calendar", "location", "url", "notes"])
        XCTAssertTrue(json[0]["location"] is NSNull, "location is written as null when absent")
        XCTAssertEqual(json[0]["start"] as? Double, 1_790_069_400, "seconds since 1970")
        XCTAssertEqual(json[0]["end"] as? Double, 1_790_071_200)
        XCTAssertEqual(json[0]["title"] as? String, "a | b\nc")
        XCTAssertEqual(try CalendarEntry.decodeList(data), [entry])
    }

    func testAgendaDropsEndedEventsThenSortsAndCaps() throws {
        let model = RenderConfigModel(expanded: ConfigExpansion.expand(json(#"""
            { "sources": { "calendar": { "type": "file", "path": "/c" } },
              "widgets": { "agenda": { "type": "agendaList", "source": "calendar", "maxEvents": 3 } },
              "views": { "main": { "children": ["agenda"] } } }
            """#)))
        func entry(_ title: String, _ start: String, _ end: String, allDay: Bool = false) -> CalendarEntry {
            CalendarEntry(title: title, start: utc("2026-09-22T\(start):00Z"), end: utc("2026-09-22T\(end):00Z"),
                          allDay: allDay, calendar: "Work")
        }
        let events = try CalendarEntry.encodeList([
            entry("late", "20:00", "20:30"), entry("later", "15:00", "16:00"), entry("ended", "11:00", "12:00"),
            entry("holiday", "00:00", "23:59", allDay: true), entry("ongoing", "11:30", "12:30"),
        ])
        let session = RenderSession(model: model)
        session.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let data = RenderData(sources: ["calendar": try JQValue.parse(events)], names: model.sourceNames)
        var texts: [String] = []
        session.render(data: data, now: utc("2026-09-22T12:00:00Z")).root.walk { node in
            if case .text(let text) = node.content { texts.append(text.text) }
        }
        XCTAssertEqual(texts, ["TODAY", "holiday", "today", "11:30", "ongoing", "now", "15:00", "later"])
    }
}
