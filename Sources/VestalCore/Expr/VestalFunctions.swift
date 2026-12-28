import Foundation

// MARK: - Vestal functions
//
// The functions vestal adds to jq, registered through the engine's hook
// (JQFunctions). Most are pure. The ones that read other sources (`meta`,
// `problems`, `history`, `history_times`, `host_health`, `kv_legacy`) find the data
// through `ExprData`, which the caller puts in the evaluation context's
// `userInfo` under `VestalFunctions.dataKey`. Others read the context's time
// zone (`fmt_time`, `sun_context`), clock (`fmt_relative`, `sun_context`),
// locale (`localeKey`), palette (`paletteKey`) and config (`modelKey`).
//
// Conventions: numbers may arrive as JSON numbers or numeric strings, times
// as epoch seconds or ISO 8601 strings. A formatter given `null` returns
// `null`, so a text hole over missing data stays quiet; a value that isn't a
// number where one is needed is a jq runtime error.
//
// The legacy helpers never fail on a value of the wrong type: a health number
// counts as 0, a text as empty.

/// One sample of a source's history.
public struct HistorySample: Equatable, Sendable {
    /// Epoch seconds.
    public var time: Double
    public var value: Double
}

/// What the context-dependent functions read. Implementations are immutable
/// snapshots, safe to read from the thread that evaluates.
public protocol ExprData: AnyObject {
    /// A source's data as widgets see it (after `transform`); nil when the
    /// source has none (never loaded, or unknown).
    func data(_ source: String) -> JQValue?
    /// A source's `$meta` object; nil for a source
    /// the config doesn't have.
    func meta(_ source: String) -> JQValue?
    /// A named history of a source, oldest first; empty when there is none.
    func history(_ source: String, _ name: String) -> [HistorySample]
    /// Every source whose last fetch or `transform` failed. Reads none.
    func failures() -> [SourceFailure]
}

extension ExprData {
    public func failures() -> [SourceFailure] { [] }
}

public struct SourceFailure: Equatable, Sendable {
    public var source: String
    public var error: String
    /// When its data came (epoch seconds); nil without any.
    public var fetchedAt: Double?
}

public enum VestalFunctions {
    /// `JQEvalContext.userInfo` key of the `ExprData` the functions read.
    public static let dataKey = "vestal.data"
    /// `JQEvalContext.userInfo` key of the `Locale` for `fmt_localized`
    /// (default: `Locale.current`).
    public static let localeKey = "vestal.locale"
    /// `JQEvalContext.userInfo` key of the palette (`[String: String]`, name
    /// → `#rrggbbaa`) that `color_mix` and `alpha` resolve color names with
    /// (default: `RenderTheme.tokyoNight`).
    public static let paletteKey = "vestal.palette"
    /// `JQEvalContext.userInfo` key of the `RenderConfigModel`, for the
    /// sources that `problems` may name and its `hour12`.
    static let modelKey = "vestal.model"

    /// Registers every function (legacy helpers included).
    public static func register(into functions: inout JQFunctions) {
        for entry in table {
            for name in NewerNames.current.functions.contains(entry.name) ? [entry.name, "_" + entry.name.uppercased()] : [entry.name] {
                functions.register(name, arity: entry.arity, entry.body)
            }
        }
        functions.registerClosure("uniq_by", arity: 1) { input, args, _ in
            guard case .array(let items) = input else {
                if input == .null { return .null }
                throw JQError.runtime("uniq_by: \(input.typeName) (\(input.jsonText())) is not an array")
            }
            var seen = Set<String>()
            var kept: [JQValue] = []
            for item in items {
                let key = JQValue.array(try args[0].evaluate(item)).jsonText(sortKeys: true)
                if seen.insert(key).inserted { kept.append(item) }
            }
            return .array(kept)
        }
    }

    /// Every registered function as "name/arity", sorted.
    public static var signatures: [String] {
        (table.map { "\($0.name)/\($0.arity)" } + ["uniq_by/1"]).sorted()
    }

    /// The legacy helpers (documented under `vestal docs functions --legacy`).
    public static let legacy: Set<String> = ["kv_legacy", "weather_legacy", "foyer_health", "host_health", "fmt_legacy"]

    // MARK: Table

    typealias Body = @Sendable (_ input: JQValue, _ args: [JQValue], _ context: JQEvalContext) throws -> JQValue

    struct Entry: Sendable {
        var name: String
        var arity: Int
        var body: Body
    }

    private static func f(_ name: String, _ arity: Int, _ body: @escaping Body) -> Entry {
        Entry(name: name, arity: arity, body: body)
    }

    /// A formatter of one number: null in, null out.
    private static func num(_ name: String, _ arity: Int,
                            _ body: @escaping @Sendable (Double, [JQValue], JQEvalContext) throws -> String) -> Entry {
        f(name, arity) { input, args, context in
            guard let d = try number(input, name) else { return .null }
            return .string(try body(d, args, context))
        }
    }

    static let table: [Entry] = [
        // Formatting
        num("fmt_fixed", 1) { d, args, _ in
            Format.printf("%.\(try decimals(args[0], "fmt_fixed"))f", d)
        },
        num("fmt_int", 0) { d, _, _ in String(try whole(d, "fmt_int")) },
        num("fmt_number", 0) { d, _, _ in fmtNumber(d) },
        num("fmt_thousands", 0) { d, _, _ in thousands(d, decimals: 0) },
        num("fmt_thousands", 1) { d, args, _ in thousands(d, decimals: try decimals(args[0], "fmt_thousands")) },
        num("fmt_compact", 0) { d, _, _ in compact(d) },
        num("fmt_percent", 0) { d, _, _ in percent(d, decimals: 0) },
        num("fmt_percent", 1) { d, args, _ in percent(d, decimals: try decimals(args[0], "fmt_percent")) },
        num("fmt_bytes", 0) { d, _, _ in bytes(try whole64(d, "fmt_bytes")) },
        num("fmt_rate", 0) { d, _, _ in Format.rate(try whole64(d, "fmt_rate")) },
        num("fmt_duration", 0) { d, _, _ in duration(d, units: 2) },
        num("fmt_duration", 1) { d, args, _ in duration(d, units: try decimals(args[0], "fmt_duration")) },
        num("fmt_uptime", 0) { d, _, _ in Format.uptime(try whole(d, "fmt_uptime")) },
        num("fmt_uptime_long", 0) { d, _, _ in Format.uptimeLong(try whole(d, "fmt_uptime_long")) },
        num("starts_in", 0) { d, _, _ in Format.startsIn(minutes: try whole(d, "starts_in")) },
        f("fmt_relative", 0) { input, _, context in
            guard let t = try time(input, "fmt_relative") else { return .null }
            guard !t.isNaN else { throw JQError.runtime("fmt_relative: nan is not a time") }
            return .string(relative(t - context.currentTime()))
        },
        f("fmt_time", 1) { input, args, context in
            guard let t = try time(input, "fmt_time") else { return .null }
            return .string(try formatDate(t, pattern: try text(args[0], "fmt_time"), template: false,
                                          zone: context.timeZone, locale: posix))
        },
        f("fmt_time", 2) { input, args, context in
            guard let t = try time(input, "fmt_time") else { return .null }
            return .string(try formatDate(t, pattern: try text(args[0], "fmt_time"), template: false,
                                          zone: try zone(args[1], "fmt_time", context), locale: posix))
        },
        f("fmt_localized", 1) { input, args, context in
            guard let t = try time(input, "fmt_localized") else { return .null }
            return .string(try formatDate(t, pattern: try text(args[0], "fmt_localized"), template: true,
                                          zone: context.timeZone, locale: locale(context)))
        },
        f("fmt_localized", 2) { input, args, context in
            guard let t = try time(input, "fmt_localized") else { return .null }
            return .string(try formatDate(t, pattern: try text(args[0], "fmt_localized"), template: true,
                                          zone: try zone(args[1], "fmt_localized", context), locale: locale(context)))
        },
        f("fmt_clock", 0) { input, _, context in try clock(input, zone: .null, .null, context) },
        f("fmt_clock", 1) { input, args, context in try clock(input, zone: args[0], .null, context) },
        f("fmt_clock", 2) { input, args, context in try clock(input, zone: args[0], args[1], context) },
        f("uses_12h", 0) { _, _, context in .bool(uses12Hour(.string("auto"), context)) },
        f("uses_12h", 1) { _, args, context in .bool(uses12Hour(args[0], context)) },
        f("clock24", 0) { input, _, _ in
            guard let s = try optionalText(input, "clock24") else { return .null }
            return .string(AsyncData.cleanTime(s))
        },
        f("capitalize", 0) { input, _, _ in
            guard let s = try optionalText(input, "capitalize") else { return .null }
            return .string(s.prefix(1).uppercased() + s.dropFirst())
        },
        f("titlecase", 0) { input, _, _ in
            guard let s = try optionalText(input, "titlecase") else { return .null }
            return .string(s.capitalized)
        },
        f("truncate", 1) { input, args, _ in
            guard let s = try optionalText(input, "truncate") else { return .null }
            let n = try decimals(args[0], "truncate")
            return .string(s.count > n ? String(s.prefix(n)) + "…" : s)
        },

        // Colors, icons and thresholds
        f("step", 1) { input, args, _ in
            guard let x = try number(input, "step") else { return .null }
            guard case .array(let stops) = args[0], !stops.isEmpty else {
                throw JQError.runtime("step: stops must be a non-empty array of [threshold, result]")
            }
            var result: JQValue?
            var first: JQValue?
            for stop in stops {
                guard case .array(let pair) = stop, pair.count == 2, let threshold = try number(pair[0], "step") else {
                    throw JQError.runtime("step: each stop must be [threshold, result], not \(stop.jsonText())")
                }
                if first == nil { first = pair[1] }
                if threshold <= x { result = pair[1] }
            }
            return result ?? first ?? .null
        },
        f("color_mix", 3) { _, args, context in
            let palette = palette(context)
            let a = try color(args[0], "color_mix", palette), b = try color(args[1], "color_mix", palette)
            guard let t = try number(args[2], "color_mix") else { throw JQError.runtime("color_mix: t is null") }
            return .string(a.mixed(with: b, t: min(max(t, 0), 1)).hex)
        },
        f("alpha", 1) { input, args, context in
            if input == .null { return .null }
            let c = try color(input, "alpha", palette(context))
            guard let a = try number(args[0], "alpha") else { throw JQError.runtime("alpha: the alpha is null") }
            return .string(c.withAlpha(a).hex)
        },

        // Time and data
        f("to_epoch", 0) { input, _, _ in
            switch input {
            case .number: return input
            case .string(let s):
                return CivilDate.time(s).map(JQValue.number) ?? .null
            default: return .null
            }
        },
        f("tz_valid", 0) { input, _, _ in
            guard case .string(let s) = input else { return .bool(false) }
            return .bool(TimeZone(identifier: s) != nil)
        },
        f("tz_offset", 1) { input, args, context in
            guard let t = try time(input, "tz_offset") else { return .null }
            let zone = try zone(args[0], "tz_offset", context)
            return .number(Double(zone.secondsFromGMT(for: Date(timeIntervalSince1970: t))))
        },
        f("meeting_link", 0) { input, _, _ in
            // A calendar entry (url, location, notes), or text.
            var fields: [String] = []
            switch input {
            case .string(let text): fields = [text]
            case .object(let members):
                for name in ["url", "location", "notes"] {
                    if case .string(let text)? = members[name] { fields.append(text) }
                }
            default: break
            }
            return MeetingLink.link(in: fields).map { .string($0) } ?? .null
        },
        f("sun_context", 2) { _, args, context in
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = context.timeZone
            let now = Date(timeIntervalSince1970: context.currentTime())
            return Format.sunContext(sunrise: args[0].stringValue, sunset: args[1].stringValue,
                                     now: now, calendar: calendar).map(JQValue.string) ?? .null
        },
        f("find", 1) { input, args, _ in
            try matching(input, args[0], "find").first ?? .null
        },
        f("where", 1) { input, args, _ in
            if input == .null { return .null }
            return .array(try matching(input, args[0], "where"))
        },
        f("pct", 2) { _, args, _ in
            guard let part = try number(args[0], "pct"), let whole = try number(args[1], "pct"), whole != 0 else {
                return .null
            }
            return .number(100 * part / whole)
        },
        f("meta", 1) { _, args, context in
            guard let name = args[0].stringValue else { throw JQError.runtime("meta: the name must be a string") }
            return data(context)?.meta(name) ?? .null
        },
        f("problems", 0) { _, _, context in
            guard let all = data(context)?.failures(), !all.isEmpty, let model = context.userInfo[modelKey] as? RenderConfigModel else { return .array([]) }
            let failures = all.compactMap { failure in model.readableSources[failure.source].map { (label: $0, failure: failure) } }
            return .array(failures.sorted { ($0.label, $0.failure.source) < ($1.label, $1.failure.source) }.map { label, failure in
                // The clock counts as read only where an age is shown.
                let age = failure.fetchedAt.map { max(0, context.currentTime() - $0).rounded(.down) }
                return .object(JQObject([
                    ("name", .string(failure.source)), ("label", .string(label)), ("error", .string(failure.error)),
                    ("fetchedAt", failure.fetchedAt.map(JQValue.number) ?? .null), ("age", age.map(JQValue.number) ?? .null),
                ]))
            })
        },
        f("history", 2) { _, args, context in
            let (source, name) = try historyNames(args, "history")
            return .array((data(context)?.history(source, name) ?? []).map { .number($0.value) })
        },
        f("history_times", 2) { _, args, context in
            let (source, name) = try historyNames(args, "history_times")
            return .array((data(context)?.history(source, name) ?? []).map { .number($0.time) })
        },

        // Legacy helpers
        f("path_get", 1) { input, args, _ in
            guard let path = args[0].stringValue else { throw JQError.runtime("path_get: the path must be a string") }
            return JSONPath.resolve(path, in: input) ?? .null
        },
        f("kv_legacy", 2) { _, args, context in
            try kvLegacy(item: args[0], defaultSource: args[1].stringValue ?? "", context)
        },
        f("weather_legacy", 2) { input, args, _ in
            if input == .null { return .null }
            guard case .object(let fields) = args[0] else {
                throw JQError.runtime("weather_legacy: fields must be an object")
            }
            return weatherLegacy(input, fields: fields, units: args[1].stringValue)
        },
        f("foyer_health", 0) { input, _, _ in foyerHealth(input) },
        f("host_health", 2) { _, args, context in hostHealth(args[0], data: data(context)) },
        f("fmt_legacy", 1) { input, args, context in
            if input == .null { return .null }
            return .string(formatLegacy(input, format: args[0].stringValue, context))
        },
    ]

    // MARK: Argument helpers

    /// A number from a JSON number or a numeric string; nil for null.
    static func number(_ value: JQValue, _ name: String) throws -> Double? {
        switch value {
        case .null: return nil
        case .number(let d): return d
        case .string(let s):
            if let d = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) { return d }
            throw JQError.runtime("\(name): \"\(s)\" is not a number")
        default:
            throw JQError.runtime("\(name): \(value.typeName) (\(value.jsonText())) is not a number")
        }
    }

    /// A count or number of decimals: a whole number, at least 0.
    private static func decimals(_ value: JQValue, _ name: String) throws -> Int {
        guard let d = try number(value, name), d.isFinite else { throw JQError.runtime("\(name): the count is null") }
        return Int(clamping: d, to: 0...20)
    }

    private static func whole(_ d: Double, _ name: String) throws -> Int {
        guard d.isFinite, abs(d) < 9.0e18 else { throw JQError.runtime("\(name): \(d) is out of range") }
        return Int(d)
    }

    private static func whole64(_ d: Double, _ name: String) throws -> Int64 {
        Int64(try whole(d, name))
    }

    private static func text(_ value: JQValue, _ name: String) throws -> String {
        guard case .string(let s) = value else {
            throw JQError.runtime("\(name): \(value.typeName) (\(value.jsonText())) is not a string")
        }
        return s
    }

    private static func optionalText(_ value: JQValue, _ name: String) throws -> String? {
        if value == .null { return nil }
        return try text(value, name)
    }

    /// Epoch seconds from a number, a numeric string, ISO 8601 or RFC 822; nil for null.
    static func time(_ value: JQValue, _ name: String) throws -> Double? {
        switch value {
        case .null: return nil
        case .number(let d): return d
        case .string(let s):
            if let t = CivilDate.time(s) { return t }
            throw JQError.runtime("\(name): \"\(s)\" is not a time (epoch seconds, ISO 8601 or RFC 822)")
        default:
            throw JQError.runtime("\(name): \(value.typeName) (\(value.jsonText())) is not a time")
        }
    }

    private static func zone(_ value: JQValue, _ name: String, _ context: JQEvalContext) throws -> TimeZone {
        if value == .null { return context.timeZone }
        let id = try text(value, name)
        guard let tz = TimeZone(identifier: id) else { throw JQError.runtime("\(name): unknown time zone \"\(id)\"") }
        return tz
    }

    private static func locale(_ context: JQEvalContext) -> Locale {
        context.userInfo[localeKey] as? Locale ?? .current
    }

    /// Whether times show AM/PM where the widget says `own`: null and "auto"
    /// leave it to the config's `hour12`. Without one, null is 24-hour.
    private static func uses12Hour(_ own: JQValue, _ context: JQEvalContext) -> Bool {
        let config = (context.userInfo[modelKey] as? RenderConfigModel)?.hour12 ?? .null
        let choice = config != .null && (own == .null || own == .string("auto")) ? config : own
        return choice == .string("auto") ? SystemLocale.uses12Hour(locale(context)) : choice == .bool(true)
    }

    private static func clock(_ input: JQValue, zone id: JQValue, _ own: JQValue, _ context: JQEvalContext) throws -> JQValue {
        guard let t = try time(input, "fmt_clock") else { return .null }
        return .string(try formatDate(t, pattern: uses12Hour(own, context) ? "h:mm a" : "HH:mm", template: false,
                                      zone: try zone(id, "fmt_clock", context), locale: posix))
    }

    private static func palette(_ context: JQEvalContext) -> [String: String] {
        context.userInfo[paletteKey] as? [String: String] ?? RenderTheme.tokyoNight
    }

    private static func color(_ value: JQValue, _ name: String, _ palette: [String: String]) throws -> RGBA {
        guard case .string(let text) = value, let color = RGBA(text.trimmingCharacters(in: .whitespaces), palette: palette) else {
            throw JQError.runtime("\(name): not a color: \(value.jsonText())")
        }
        return color
    }

    private static func data(_ context: JQEvalContext) -> ExprData? {
        context.userInfo[dataKey] as? ExprData
    }

    private static func historyNames(_ args: [JQValue], _ name: String) throws -> (String, String) {
        guard let source = args[0].stringValue, let history = args[1].stringValue else {
            throw JQError.runtime("\(name): the source and history names must be strings")
        }
        return (source, history)
    }

    // MARK: Formatting

    /// The names a `format` takes and the function each stands for, with the
    /// argument it writes after a colon.
    static let formats: KeyValuePairs = [
        "int": "fmt_int", "number": "fmt_number", "fixed:N": "fmt_fixed", "percent": "fmt_percent", "percent:N": "fmt_percent",
        "thousands": "fmt_thousands", "thousands:N": "fmt_thousands", "compact": "fmt_compact", "bytes": "fmt_bytes",
        "rate": "fmt_rate", "duration": "fmt_duration", "duration:N": "fmt_duration", "uptime": "fmt_uptime",
        "relative": "fmt_relative", "startsIn": "starts_in", "time:<pattern>": "fmt_time", "localized:<skeleton>": "fmt_localized",
        "integer": "fmt_legacy", "decimal": "fmt_legacy", "%.2f": "fmt_legacy",
    ]
    static let formatNames = formats.map(\.key)

    /// The function that a `format` name stands for, and its argument.
    static func format(_ name: String) -> (function: String, argument: JQValue?)? {
        func function(_ key: String) -> String? { formats.first { $0.key == key }?.value }
        let parts = name.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return function(name).map { ($0, $0 == "fmt_legacy" ? .string(name) : nil) } }
        if let function = function("\(parts[0]):N") { return Int(parts[1]).map { (function, .number(Double($0))) } }
        return formats.first { $0.key.hasPrefix("\(parts[0]):<") }.map { ($0.value, .string(parts[1])) }
    }

    /// The original default for a number: whole numbers as is, otherwise 2 decimals.
    static func fmtNumber(_ d: Double) -> String {
        Int(exactly: d).map(String.init) ?? Format.printf("%.2f", d)
    }

    static func thousands(_ d: Double, decimals: Int) -> String {
        let value = decimals == 0 ? d.rounded() : d
        let body = Format.printf("%.\(decimals)f", abs(value))
        let parts = body.split(separator: ".", maxSplits: 1)
        let digits = Array(parts[0])
        var grouped = ""
        for (i, ch) in digits.enumerated() {
            if i > 0 && (digits.count - i) % 3 == 0 { grouped.append(",") }
            grouped.append(ch)
        }
        if parts.count > 1 { grouped += "." + parts[1] }
        let negative = value < 0 && body.contains(where: { $0 != "0" && $0 != "." })
        return (negative ? "-" : "") + grouped
    }

    static func compact(_ d: Double) -> String {
        let units: [(Double, String)] = [(1e12, "T"), (1e9, "B"), (1e6, "M"), (1e3, "k")]
        let magnitude = abs(d)
        guard magnitude >= 1000 else { return fmtNumber(d) }
        let sign = d < 0 ? "-" : ""
        for (i, (divisor, suffix)) in units.enumerated() where magnitude >= divisor {
            var text = Format.printf("%.1f", magnitude / divisor)
            // 999,960 rounds to "1000.0k": say "1M" instead.
            if let v = Double(text), v >= 1000, i > 0 {
                let (bigger, biggerSuffix) = units[i - 1]
                text = Format.printf("%.1f", magnitude / bigger)
                if text.hasSuffix(".0") { text.removeLast(2) }
                return sign + text + biggerSuffix
            }
            if text.hasSuffix(".0") { text.removeLast(2) }
            return sign + text + suffix
        }
        return fmtNumber(d)
    }

    static func percent(_ d: Double, decimals: Int) -> String {
        if decimals == 0 { return fmtWhole(d.rounded()) + "%" }
        return Format.printf("%.\(decimals)f", d) + "%"
    }

    static func fmtWhole(_ d: Double) -> String {
        Int(fitting: d).map(String.init) ?? Format.printf("%.0f", d)
    }

    static func bytes(_ b: Int64) -> String {
        if b >= 1_073_741_824 { return Format.bytes(b) }
        if b >= 1_048_576 {
            let mb = Double(b) / 1_048_576
            return Format.printf(mb >= 10 ? "%.0fM" : "%.1fM", mb)
        }
        if b >= 1024 { return "\(b / 1024)K" }
        return "\(b)B"
    }

    static func duration(_ seconds: Double, units: Int) -> String {
        guard seconds.isFinite else { return "0s" }
        let total = Int(min(abs(seconds), 9.0e15))
        let parts: [(Int, String)] = [
            (total / 86400, "d"), ((total % 86400) / 3600, "h"), ((total % 3600) / 60, "m"), (total % 60, "s"),
        ]
        let shown = parts.filter { $0.0 > 0 }.prefix(max(units, 1))
        guard !shown.isEmpty else { return "0s" }
        return shown.map { "\($0.0)\($0.1)" }.joined(separator: " ")
    }

    /// `delta` = time − now, in seconds.
    static func relative(_ delta: Double) -> String {
        let magnitude = abs(delta)
        if magnitude < 60 { return "now" }
        let amount: String
        if magnitude < 3600 {
            amount = "\(Int(magnitude / 60))m"
        } else if magnitude < 86400 {
            amount = "\(Int(magnitude / 3600))h"
        } else {
            amount = "\(Int(min(magnitude, 9.0e15) / 86400))d"
        }
        return delta < 0 ? "\(amount) ago" : "in \(amount)"
    }

    private static let posix = Locale(identifier: "en_US_POSIX")
    private static let formatterLock = NSLock()
    nonisolated(unsafe) private static var formatters: [String: DateFormatter] = [:]

    /// A date as `pattern` (a skeleton when `template`) in `zone`. The
    /// formatters are cached and used under a lock.
    static func formatDate(_ epoch: Double, pattern: String, template: Bool, zone: TimeZone, locale: Locale) throws -> String {
        guard epoch.isFinite else { throw JQError.runtime("fmt_time: \(epoch) is not a time") }
        let key = "\(template ? "T" : "P")\u{1}\(pattern)\u{1}\(zone.identifier)\u{1}\(locale.identifier)"
        formatterLock.lock()
        defer { formatterLock.unlock() }
        let formatter: DateFormatter
        if let cached = formatters[key] {
            formatter = cached
        } else {
            formatter = DateFormatter()
            formatter.locale = locale
            formatter.timeZone = zone
            formatter.dateFormat = template
                ? widenedHours(DateFormatter.dateFormat(fromTemplate: pattern, options: 0, locale: locale) ?? pattern,
                               skeleton: pattern)
                : pattern
            if formatters.count > 256 { formatters.removeAll() }
            formatters[key] = formatter
        }
        return formatter.string(from: Date(timeIntervalSince1970: epoch))
    }

    /// A skeleton that asks for a two-digit hour (`JJ`, `HH`, `hh`, `jj`)
    /// gets one: the locale's pattern can come back as `h:mm:ss`. SwiftUI's
    /// `.hour(.twoDigits(amPM: .omitted))`, which the original clock used, pads.
    static func widenedHours(_ format: String, skeleton: String) -> String {
        let hourLetters: Set<Character> = ["J", "j", "H", "h", "K", "k"]
        guard skeleton.filter({ hourLetters.contains($0) }).count >= 2 else { return format }
        var out = ""
        var inQuote = false
        let chars = Array(format)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "'" { inQuote.toggle() }
            if !inQuote, hourLetters.contains(c), (i + 1 >= chars.count || chars[i + 1] != c), (i == 0 || chars[i - 1] != c) {
                out.append(c)
                out.append(c)
            } else {
                out.append(c)
            }
            i += 1
        }
        return out
    }

    // MARK: Data

    private static func matching(_ input: JQValue, _ pattern: JQValue, _ name: String) throws -> [JQValue] {
        guard case .object(let wanted) = pattern else {
            throw JQError.runtime("\(name): the pattern must be an object, not \(pattern.typeName)")
        }
        switch input {
        case .null: return []
        case .array(let items):
            return items.filter { item in
                guard case .object(let fields) = item else { return false }
                return wanted.allSatisfy { key, value in fields[key].map { $0 == value } ?? (value == .null) }
            }
        default:
            throw JQError.runtime("\(name): \(input.typeName) (\(input.jsonText())) is not an array")
        }
    }

    // MARK: Legacy helpers

    /// A number for the legacy helpers, where a boolean counts as 1 or 0.
    private static func legacyNumber(_ value: JQValue?) -> Double? {
        switch value {
        case .number(let d)?: return d
        case .bool(let b)?: return b ? 1 : 0
        default: return nil
        }
    }

    /// `value` in one of the `keyValueList` formats or the shared ones; as is
    /// when the format is none of them or can't format it.
    static func formatLegacy(_ value: JQValue, format name: String?, _ context: JQEvalContext) -> String {
        let text = value.stringValue
        let number = legacyNumber(value) ?? text.flatMap { Double($0) }
        switch name {
        case "int", "integer":
            if let number { return fmtWhole(number) }
        case "decimal", "%.2f":
            if let number { return Format.printf("%.2f", number) }
        default:
            if let (function, argument) = name.flatMap(format),
               let entry = table.first(where: { $0.name == function && $0.arity == (argument == nil ? 0 : 1) }),
               let formatted = try? entry.body(value, argument.map { [$0] } ?? [], context) {
                return TextTemplate.stringify(formatted)
            }
        }
        guard text == nil, let number else { return TextTemplate.stringify(value) }
        return number == number.rounded() ? fmtWhole(number) : Format.printf("%.2f", number)
    }

    static func kvLegacy(item: JQValue, defaultSource: String, _ context: JQEvalContext) throws -> JQValue {
        guard case .object(let item) = item else { throw JQError.runtime("kv_legacy: the item must be an object") }
        let source = item["source"]?.stringValue ?? defaultSource
        guard let label = item["label"]?.stringValue, !source.isEmpty, var element = data(context)?.data(source) else { return .null }
        if case .object(let match)? = item["match"], case .array(let items) = element {
            guard let found = items.first(where: { item in
                guard case .object(let fields) = item else { return false }
                return match.allSatisfy { key, wanted in
                    if let number = legacyNumber(wanted) { return legacyNumber(fields[key]) == number }
                    return wanted == fields[key] ?? .null
                }
            }) else { return .null }
            element = found
        }
        func text(_ path: JQValue?) -> String {
            guard let path = path?.stringValue, let value = JSONPath.resolve(path, in: element) else { return "" }
            return formatLegacy(value, format: item["format"]?.stringValue, context)
        }
        let result: String
        if case .object(let picks)? = item["picks"], picks.allSatisfy({ $0.value.stringValue != nil }) {
            let buy = text(picks["buy"]), sell = text(picks["sell"])
            result = sell.isEmpty ? buy : "\(buy) / \(sell)"
        } else if case .string? = item["pick"] {
            result = text(item["pick"])
        } else {
            return .null
        }
        return .object(JQObject([("label", .string(label)), ("text", .string(result))]))
    }

    /// The weather card's texts, picked by the paths in `fields`; null when
    /// none of them leads to anything. `units` only picks the temperature's suffix.
    static func weatherLegacy(_ input: JQValue, fields: JQObject, units: String?) -> JQValue {
        guard input.objectValue != nil || input.arrayValue != nil else { return .null }
        func text(_ key: String) -> String {
            guard let path = fields[key]?.stringValue, let value = JSONPath.resolve(path, in: input) else { return "" }
            switch value {
            case .string, .number: return TextTemplate.stringify(value)
            default: return ""
            }
        }
        func sunTime(_ key: String) -> JQValue {
            let time = AsyncData.cleanTime(text(key))
            return time.contains(":") ? .string(time) : .null
        }
        let location = [text("location"), text("region")].filter { !$0.isEmpty }.joined(separator: ", ")
        var temp = text("temp")
        if temp.hasPrefix("+") { temp.removeFirst() }
        if !temp.isEmpty { temp += units == "imperial" ? "°F" : "°C" }
        // wttr.in sends "Cloudy ".
        let condition = text("condition").trimmingCharacters(in: .whitespaces)
        let sunrise = sunTime("sunrise"), sunset = sunTime("sunset")
        if location.isEmpty, condition.isEmpty, temp.isEmpty, sunrise == .null, sunset == .null { return .null }
        return .object(JQObject([
            ("location", .string(location)),
            ("condition", .string(condition)),
            ("temp", .string(temp)),
            ("sunrise", sunrise),
            ("sunset", sunset),
        ]))
    }

    /// A foyer `/api/health` payload in the `system` shape. Percentages and
    /// the uptime are cut to whole numbers; the other counts must be whole.
    static func foyerHealth(_ input: JQValue) -> JQValue {
        guard case .object(let root) = input else { return .null }
        /// A list of objects; nil when it is anything else.
        func objects(_ value: JQValue?) -> [JQObject]? {
            guard case .array(let items)? = value else { return nil }
            let objects = items.compactMap(\.objectValue)
            return objects.count == items.count ? objects : nil
        }
        func cut(_ value: JQValue?) -> JQValue {
            .number(Double(Int(clamping: legacyNumber(value) ?? 0, to: .min ... .max)))
        }
        func whole(_ value: JQValue?) -> Int? { legacyNumber(value).flatMap { Int(exactly: $0) } }
        func int(_ value: JQValue?) -> JQValue { .number(Double(whole(value) ?? 0)) }
        /// Bytes, at most `Int64.max`.
        func bytes(_ value: JQValue?) -> Double {
            Double(Int64(clamping: legacyNumber(value).flatMap { UInt64(exactly: $0) } ?? 0))
        }
        func disk(_ fields: JQObject, name: String) -> [(String, JQValue)]? {
            guard let mount = fields[name]?.stringValue else { return nil }
            return [("mount", .string(mount)), ("percent", cut(fields["usage_percent"])),
                    ("used", .number(bytes(fields["used_bytes"]))), ("total", .number(bytes(fields["total_bytes"])))]
        }

        let system = root["system"]?.objectValue
        let memory = root["memory"]?.objectValue
        let gpu: JQValue = root["gpu"]?.objectValue.map { gpu in
            .object(JQObject([
                ("name", .string(gpu["name"]?.stringValue ?? "GPU")), ("percent", cut(gpu["utilization_percent"])),
                ("memUsed", .number(bytes(gpu["memory_used_mb"]) * 1_048_576)),
                ("memTotal", .number(bytes(gpu["memory_total_mb"]) * 1_048_576)),
                ("temperature", int(gpu["temperature"])), ("power", .number(legacyNumber(gpu["power_watts"]) ?? 0)),
            ]))
        } ?? .null
        let disks = root["disk"]?.objectValue
        let pools = (objects(disks?["pools"]) ?? []).compactMap { pool in
            disk(pool, name: "name").map {
                JQValue.object(JQObject($0 + [("health", .string(pool["health"]?.stringValue ?? "UNKNOWN")), ("pool", .bool(true))]))
            }
        }
        let mounts = (objects(disks?["mounts"]) ?? []).compactMap { mount in
            disk(mount, name: "mountpoint").map { JQValue.object(JQObject($0)) }
        }
        // The busiest interface: a sum counts bridged traffic twice.
        var busiest = (rx: 0.0, tx: 0.0)
        for interface in objects(root["network"]?.objectValue?["interfaces"]) ?? [] {
            let rx = bytes(interface["rx_bytes_per_sec"]), tx = bytes(interface["tx_bytes_per_sec"])
            if rx + tx > busiest.rx + busiest.tx { busiest = (rx, tx) }
        }
        let running = objects(root["docker"]?.objectValue?["containers"])?.filter { $0["state"]?.stringValue == "running" }.count
        let services = root["services"]?.objectValue
        let streams = whole(services?["jellyfin"]?.objectValue?["active_streams"])
        let minecraft: JQValue = services?["minecraft"]?.objectValue.map { server in
            .object(JQObject([("online", .bool(legacyNumber(server["online"]) == 1)), ("players", int(server["players"])),
                              ("max", int(server["max_players"]))]))
        } ?? .null
        return .object(JQObject([
            ("host", (system?["hostname"]?.stringValue ?? root["hostname"]?.stringValue).map(JQValue.string) ?? .null),
            ("uptime", cut(system?["uptime_seconds"])),
            ("cpu", .object(JQObject([("percent", cut(root["cpu"]?.objectValue?["usage_percent"]))]))),
            ("memory", .object(JQObject([("percent", cut(memory?["usage_percent"])), ("pressure", cut(memory?["compressed_percent"]))]))),
            ("temperature", .object(JQObject([("cpu", int(root["temperatures"]?.objectValue?["cpu"]))]))),
            ("gpu", gpu),
            ("disks", .array(pools + mounts)),
            ("network", .object(JQObject([("rx", .number(busiest.rx)), ("tx", .number(busiest.tx))]))),
            ("services", .object(JQObject([
                ("docker", running.map { .object(JQObject([("running", .number(Double($0)))])) } ?? .null),
                ("jellyfin", streams.map { .object(JQObject([("streams", .number(Double($0)))])) } ?? .null),
                ("minecraft", minecraft),
            ]))),
        ]))
    }

    /// A legacy host object → `{data, ok, seen}` (`host_health`).
    static func hostHealth(_ host: JQValue, data: ExprData?) -> JQValue {
        func result(_ value: JQValue, ok: Bool, seen: Bool) -> JQValue {
            .object(JQObject([("data", ok ? value : .null), ("ok", .bool(ok)), ("seen", .bool(seen))]))
        }
        func state(_ source: String) -> (ok: Bool, seen: Bool) {
            guard case .object(let meta)? = data?.meta(source) else { return (false, false) }
            let ok = meta["ok"]?.boolValue ?? false
            let loaded = meta["loaded"]?.boolValue ?? false
            let failed = (meta["error"] ?? .null) != .null
            return (ok, loaded || failed)
        }
        guard case .object(let fields) = host else { return result(.null, ok: false, seen: false) }
        let source = fields["source"]?.stringValue
        if source == OriginalWidgets.localHost {
            return result(data?.data("system") ?? .null, ok: true, seen: true)
        }
        if let source {
            let (ok, seen) = state(source)
            return result(data?.data(source).map(foyerHealth) ?? .null, ok: ok, seen: seen)
        }
        if fields["url"]?.stringValue != nil, let name = fields["name"]?.stringValue {
            let key = "host:\(name)"
            let (ok, seen) = state(key)
            return result(data?.data(key) ?? .null, ok: ok, seen: seen)
        }
        return result(.null, ok: false, seen: false)
    }
}
