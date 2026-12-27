@testable import VestalCore
import XCTest

final class CivilDateTests: XCTestCase {
    func testEveryDayFrom1900To2100MatchesFoundation() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        var next = CivilDate.days(1900, 1, 1)
        for year in 1900...2100 {
            for month in 1...12 {
                for day in 1...CivilDate.daysInMonth(year, month) {
                    let date = Date(timeIntervalSince1970: Double(next) * 86_400)
                    let c = calendar.dateComponents([.year, .month, .day, .weekday], from: date)
                    guard CivilDate.days(year, month, day) == next, CivilDate.date(next) == (year, month, day),
                          c.year == year, c.month == month, c.day == day, c.weekday == CivilDate.weekday(next) + 1
                    else { return XCTFail("\(year)-\(month)-\(day)") }
                    next += 1
                }
            }
        }
        XCTAssertEqual(next, CivilDate.days(2101, 1, 1))
    }

    func testBasicStamps() {
        XCTAssertEqual(CivilDate.basicDate(1_790_445_731) + CivilDate.basicTime(1_790_445_731), "20260926180211")
        XCTAssertEqual(CivilDate.basicDate(-1) + CivilDate.basicTime(-1), "19691231235959")
    }

    func testISO8601() {
        for (text, expected) in [
            ("2026-09-26T18:02:11Z", 1_790_445_731), ("2026-09-26 18:02:11", 1_790_445_731),
            ("\n2026-09-26t15:02:11-0300 ", 1_790_445_731), ("2026-09-26T20:02:11.75+02", 1_790_445_731),
            // Rounding a Double down would give the next second.
            ("2026-09-26T18:02:11.99999999999Z", 1_790_445_731),
            ("2026-09-26T13:02:11EST", 1_790_445_731), ("2026-09-26", 1_790_380_800),
            ("2026-09-26T18:02:11XYZ", nil), ("2026-09-26T18:02:11+24:00", nil), ("2026-09-26T18:02:11+01:0", nil),
            ("2026-02-30", nil), ("2026-13-01", nil), ("2026-09-26T24:00Z", nil), ("2026-09-26T", nil), ("", nil),
        ] as [(String, Int?)] {
            XCTAssertEqual(CivilDate.iso8601(text)?.seconds, expected, text)
        }
        XCTAssertEqual(CivilDate.iso8601("2026-09-26T18:02:11XYZ", unknownZone: 0)?.seconds, 1_790_445_731)
    }

    func testTimesInExpressions() throws {
        var functions = JQFunctions()
        VestalFunctions.register(into: &functions)
        for (text, expected) in [
            ("Sun, 27 Sep 2026 14:03:00 GMT", 1_790_517_780), ("27 Sep 2026 14:03", 1_790_517_780),
            ("Sun, 27 Sep 26 10:03:00 EDT", 1_790_517_780), ("Sep 27, 2026 16:03:00 +0200", 1_790_517_780),
            // A wrong time is worse than none.
            ("Sep 27, 2026 2:03 PM", nil), ("Sun, 27 Sep 2026 14:03:00 XYZ", nil), ("27 Sep 2026 14:xx:03 GMT", nil),
            ("Sun, 31 Sep 2026 14:03:00 GMT", nil), ("1 Jan 9223372036854775807 00:00:00 GMT", nil),
            ("Sep 27, 2026", nil), ("hourly", nil),
        ] as [(String, Double?)] {
            let value = try JQExpression("to_epoch", functions: functions).first(.string(text))
            XCTAssertEqual(value, expected.map(JQValue.number) ?? .null, text)
            XCTAssertEqual(RenderCommands.parseTime(text)?.timeIntervalSince1970, expected, text)
        }
    }
}
