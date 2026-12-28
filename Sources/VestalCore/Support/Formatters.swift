import Foundation
#if canImport(Glibc)
import Glibc
#endif

// MARK: - Display formatting
//
// Every string the dashboard derives from a number or a time. Portable so the
// exact output is covered by tests on Linux; the views only lay these out.
//
// Numbers are always written the American way ('.' for decimals; ',' only
// where a format groups thousands), whatever the system's LC_NUMERIC: use
// `Format.printf`, never `String(format:)`, for anything with a number.

public enum Format {
    #if os(Linux)
    /// The C locale for LC_NUMERIC, set per thread around each format.
    nonisolated(unsafe) private static let cNumeric: locale_t? = newlocale(Int32(1) << LC_NUMERIC, "C", nil)
    #endif

    /// "42s", "5m", "3h 12m", "2d 4h".
    public static func age(_ seconds: TimeInterval) -> String {
        let s = seconds.isFinite ? Int(clamping: seconds, to: 0...1_000_000_000_000) : 0
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m" }
        if s < 86400 { return "\(s / 3600)h \(s % 3600 / 60)m" }
        return "\(s / 86400)d \(s % 86400 / 3600)h"
    }

    /// `String(format:)` in the C locale. On Linux, `String(format:)` follows
    /// the process's LC_NUMERIC, which GTK's `setlocale(LC_ALL, "")` sets
    /// from the environment (es_AR writes "5,19", and "0,620" breaks CSS);
    /// macOS formats in the C locale already.
    public static func printf(_ format: String, _ arguments: CVarArg...) -> String {
        #if os(Linux)
        if let c = cNumeric {
            let previous = uselocale(c)
            defer { uselocale(previous) }
            return String(format: format, arguments: arguments)
        }
        #endif
        return String(format: format, arguments: arguments)
    }

    /// A CSS color, `rgba(r, g, b, a)`, from channels in 0...1.
    public static func cssRGBA(red: Double, green: Double, blue: Double, alpha: Double) -> String {
        func byte(_ c: Double) -> Int { Int(clamping: (c * 255).rounded(), to: 0...255) }
        return "rgba(\(byte(red)), \(byte(green)), \(byte(blue)), \(printf("%.3f", min(max(alpha, 0), 1))))"
    }

    public static func rate(_ bytesPerSec: Int64) -> String {
        if bytesPerSec >= 1_048_576 {
            return printf("%.1fM", Double(bytesPerSec) / 1_048_576)
        }
        if bytesPerSec >= 1024 {
            return "\(bytesPerSec / 1024)K"
        }
        return "\(bytesPerSec)B"
    }

    public static func uptime(_ secs: Int) -> String {
        let d = secs / 86400
        let h = (secs % 86400) / 3600
        if d > 0 { return "\(d)d" }
        return "\(h)h"
    }

    public static func bytes(_ bytes: Int64) -> String {
        let gb = Double(bytes) / 1_073_741_824
        if gb >= 1024 { return printf("%.1fT", gb / 1024) }
        if gb >= 10 { return printf("%.0fG", gb) }
        return printf("%.1fG", gb)
    }

    // MARK: System bar

    /// Local uptime in the system bar: "3d 4h", or "4h 12m" under a day.
    public static func uptimeLong(_ secs: Int) -> String {
        let d = secs / 86400, h = (secs % 86400) / 3600, m = (secs % 3600) / 60
        if d > 0 { return "\(d)d \(h)h" }
        return "\(h)h \(m)m"
    }

    /// Battery time left: "2h 5m", or "45m" under an hour.
    public static func batteryRemaining(minutes mins: Int) -> String {
        let h = mins / 60, m = mins % 60
        return h > 0 ? "\(h)h \(m)m" : "\(m)m"
    }

    // MARK: Agenda

    /// Time until the next event starts: "now", "in 25m", "in 2h", "in 2h 5m".
    public static func startsIn(minutes mins: Int) -> String {
        if mins <= 0 { return "now" }
        if mins < 60 { return "in \(mins)m" }
        let h = mins / 60, m = mins % 60
        return m > 0 ? "in \(h)h \(m)m" : "in \(h)h"
    }

    // MARK: Weather

    /// Contextual sun info from 24h "H:mm" times: "rises in Xh Ym",
    /// "sets in Xm", or "Xh Ym daylight" once the sun is down. Nil if either
    /// time is missing or malformed.
    public static func sunContext(
        sunrise: String?, sunset: String?, now: Date, calendar: Calendar = .current
    ) -> String? {
        func minutes(_ time: String?) -> Int? {
            let parts = (time ?? "").split(separator: ":").map { Int($0) }
            guard parts.count == 2, let hour = parts[0], let minute = parts[1],
                  (0...23).contains(hour), (0...59).contains(minute) else { return nil }
            return hour * 60 + minute
        }
        guard let rise = minutes(sunrise), let set = minutes(sunset) else { return nil }
        let nowH = calendar.component(.hour, from: now)
        let nowM = calendar.component(.minute, from: now)
        let current = nowH * 60 + nowM
        if current < rise {
            let d = rise - current
            return d < 60 ? "rises in \(d)m" : "rises in \(d / 60)h \(d % 60)m"
        }
        if current < set {
            let d = set - current
            return d < 60 ? "sets in \(d)m" : "sets in \(d / 60)h \(d % 60)m"
        }
        let daylight = set - rise
        guard daylight > 0 else { return nil }
        return "\(daylight / 60)h \(daylight % 60)m daylight"
    }
}
