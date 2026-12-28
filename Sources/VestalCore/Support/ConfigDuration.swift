import Foundation

public enum ConfigDuration {
    /// A century, which fits every timer and date.
    static let maxSeconds = 36_525 * 86_400

    /// Parse "30s" / "5m" / "1h" / "4h" / "2d": a whole number above zero and
    /// a unit. Nil for anything else, including a number of seconds too large
    /// for an Int; callers fall back to their default. At most
    /// `maxSeconds`.
    public static func parse(_ s: String) -> Duration? {
        let trimmed = s.trimmingCharacters(in: .whitespaces)
        guard let unit = trimmed.last else { return nil }
        let valueStr = String(trimmed.dropLast())
        guard let value = Int(valueStr), value > 0 else { return nil }
        let unitSeconds: Int
        switch unit {
        case "s": unitSeconds = 1
        case "m": unitSeconds = 60
        case "h": unitSeconds = 3600
        case "d": unitSeconds = 86400
        default:  return nil
        }
        let (seconds, overflow) = value.multipliedReportingOverflow(by: unitSeconds)
        return overflow ? nil : .seconds(min(seconds, maxSeconds))
    }

    /// `parse`, in seconds.
    public static func seconds(_ s: String) -> TimeInterval? {
        parse(s).map { TimeInterval($0.components.seconds) }
    }
}
