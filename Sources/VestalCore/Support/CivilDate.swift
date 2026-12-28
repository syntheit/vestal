import Foundation

/// Division rounded down, for days and seconds before 1970.
func floorDiv(_ a: Int, _ b: Int) -> Int {
    let q = a / b
    return (a % b != 0 && (a < 0) != (b < 0)) ? q - 1 : q
}

func floorMod(_ a: Int, _ b: Int) -> Int {
    a - floorDiv(a, b) * b
}

/// Proleptic Gregorian dates as days since 1970-01-01 (Howard Hinnant's
/// civil-from-days algorithms), and written times to and from epoch seconds.
/// By hand, so no locale, time zone data or platform formatter is involved.
enum CivilDate {
    static func days(_ year: Int, _ month: Int, _ day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = floorDiv(y, 400)
        let yearOfEra = y - era * 400
        let dayOfYear = (153 * ((month + 9) % 12) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }

    static func date(_ days: Int) -> (year: Int, month: Int, day: Int) {
        let z = days + 719_468
        let era = floorDiv(z, 146_097)
        let dayOfEra = z - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1_460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let mp = (5 * dayOfYear + 2) / 153
        let day = dayOfYear - (153 * mp + 2) / 5 + 1
        let month = mp < 10 ? mp + 3 : mp - 9
        let year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0)
        return (year, month, day)
    }

    /// 0 is Sunday; 1970-01-01 was a Thursday.
    static func weekday(_ days: Int) -> Int { floorMod(days + 4, 7) }

    static func isLeap(_ year: Int) -> Bool { (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 }

    static func daysInMonth(_ year: Int, _ month: Int) -> Int {
        switch month {
        case 2: return isLeap(year) ? 29 : 28
        case 4, 6, 9, 11: return 30
        default: return 31
        }
    }

    // MARK: Written as in iCalendar, in UTC

    /// `20261008`.
    static func basicDate(_ seconds: Int) -> String {
        let (year, month, day) = date(floorDiv(seconds, 86_400))
        return pad(year, 4) + pad(month, 2) + pad(day, 2)
    }

    /// `153000`.
    static func basicTime(_ seconds: Int) -> String {
        let s = floorMod(seconds, 86_400)
        return pad(s / 3600, 2) + pad(s / 60 % 60, 2) + pad(s % 60, 2)
    }

    private static func pad(_ n: Int, _ width: Int) -> String {
        let digits = String(n)
        return String(repeating: "0", count: max(0, width - digits.count)) + digits
    }

    // MARK: Read

    /// Epoch seconds from a number, ISO 8601 or RFC 822.
    static func time(_ text: String) -> Double? {
        if let number = Double(text.trimmingCharacters(in: .whitespaces)) { return number }
        if let time = iso8601(text) { return Double(time.seconds) + time.fraction }
        return rfc822(text).map(Double.init)
    }

    /// ISO 8601 / RFC 3339: `YYYY-MM-DD`, or that plus `THH:MM[:SS[.fff]]`
    /// (or `t` or a space for the `T`) and a zone; without one, UTC. A zone
    /// name that isn't known reads as `unknownZone`, nil for not a time.
    static func iso8601(_ text: String, unknownZone: Int? = nil) -> (seconds: Int, fraction: Double)? {
        let s = Array(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        var i = 0
        func digits(_ count: Int) -> Int? {
            guard i + count <= s.count else { return nil }
            var v = 0
            for c in s[i..<(i + count)] {
                guard c >= 48, c <= 57 else { return nil }
                v = v * 10 + Int(c - 48)
            }
            i += count
            return v
        }
        func take(_ c: Unicode.Scalar) -> Bool {
            guard i < s.count, s[i] == UInt8(ascii: c) else { return false }
            i += 1
            return true
        }
        guard let year = digits(4), take("-"), let month = digits(2), take("-"), let day = digits(2) else { return nil }
        var hour = 0, minute = 0, second = 0, fraction = 0.0, offset = 0
        if i < s.count {
            guard take("T") || take("t") || take(" "), let h = digits(2), take(":"), let m = digits(2) else { return nil }
            (hour, minute) = (h, m)
            if take(":") {
                guard let whole = digits(2) else { return nil }
                second = whole
                if take(".") || take(",") {
                    var scale = 0.1
                    while let digit = digits(1) {
                        fraction += Double(digit) * scale
                        scale /= 10
                    }
                }
            }
            if i < s.count {
                guard let zone = zoneOffset(s[i...], unknown: unknownZone) else { return nil }
                offset = zone
            }
        }
        return epoch(year, month, day, hour, minute, second, offset: offset).map { ($0, fraction) }
    }

    /// RFC 822 / RFC 2822, as mail, HTTP and RSS write it: `Sat, 07 Sep 2002
    /// 00:00:01 GMT`. The weekday and seconds are optional, and the month may
    /// come first; a two-digit year is 19xx from 50 up, else 20xx; the zone
    /// is as in `iso8601`.
    static func rfc822(_ text: String, unknownZone: Int? = nil) -> Int? {
        var tokens = text.split { $0 == "," || $0.isWhitespace }.filter { !$0.hasPrefix("(") }  // "(UTC)" comments
        if let first = tokens.first, first.first?.isLetter == true, month(first) == nil {
            tokens.removeFirst()  // weekday
        }
        guard tokens.count >= 4, var year = Int(tokens[2]) else { return nil }
        if tokens[2].count <= 2 {
            year += year >= 50 ? 1900 : 2000
        } else if tokens[2].count == 3 {
            year += 1900
        }
        let date: (month: Int?, day: Int?) = Int(tokens[0]) == nil
            ? (month(tokens[0]), Int(tokens[1])) : (month(tokens[1]), Int(tokens[0]))
        let fields = tokens[3].split(separator: ":"), clock = fields.compactMap { Int($0) }
        guard let month = date.month, let day = date.day, clock.count == fields.count, (2...3).contains(clock.count),
              let offset = tokens.count > 4 ? zoneOffset(tokens[4].utf8, unknown: unknownZone) : 0
        else { return nil }
        return epoch(year, month, day, clock[0], clock[1], clock.count == 3 ? clock[2] : 0, offset: offset)
    }

    /// 1-12 for a month name or its first three letters, any case.
    private static func month(_ token: Substring) -> Int? {
        let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        return months.firstIndex(of: token.prefix(3).lowercased()).map { $0 + 1 }
    }

    /// Hours east of UTC for the named zones mail and feeds use.
    private static let namedZones: [String: Int] = [
        "UT": 0, "UTC": 0, "GMT": 0, "Z": 0, "WET": 0,
        "EST": -5, "EDT": -4, "CST": -6, "CDT": -5, "MST": -7, "MDT": -6, "PST": -8, "PDT": -7,
        "AKST": -9, "AKDT": -8, "HST": -10,
        "BST": 1, "CET": 1, "CEST": 2, "WEST": 1, "EET": 2, "EEST": 3, "MSK": 3,
        "JST": 9, "KST": 9, "AEST": 10, "AEDT": 11,
    ]

    /// Seconds east of UTC: `Z`, `+01:00`, `+0100`, `+01`, or a zone name.
    private static func zoneOffset(_ zone: some Sequence<UInt8>, unknown: Int?) -> Int? {
        var s = Array(zone)
        if s.first == UInt8(ascii: "+") || s.first == UInt8(ascii: "-") {
            if s.count == 6, s[3] == UInt8(ascii: ":") { s.remove(at: 3) }
            let digits = s.dropFirst().map { Int($0) - 48 } + (s.count == 3 ? [0, 0] : [])
            guard digits.count == 4, digits.allSatisfy((0...9).contains) else { return nil }
            let hours = digits[0] * 10 + digits[1], minutes = digits[2] * 10 + digits[3]
            guard hours < 24, minutes < 60 else { return nil }
            return (s[0] == UInt8(ascii: "-") ? -1 : 1) * (hours * 3600 + minutes * 60)
        }
        let name = String(decoding: s, as: UTF8.self).uppercased()
        guard !name.isEmpty, name.allSatisfy({ $0.isASCII && $0.isLetter }) else { return nil }
        return namedZones[name].map { $0 * 3600 } ?? unknown
    }

    /// Nil when a field is out of range: "2026-02-30" is not a date.
    private static func epoch(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int,
                              offset: Int) -> Int? {
        guard (0...9999).contains(year), (1...12).contains(month), (1...daysInMonth(year, month)).contains(day),
              (0...23).contains(hour), (0...59).contains(minute), (0...60).contains(second) else { return nil }
        return days(year, month, day) * 86_400 + hour * 3600 + minute * 60 + second - offset
    }
}
