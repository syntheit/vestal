import Foundation
@testable import VestalCore
import XCTest

/// The vestal function library: the examples of the spec, the Format-based
/// functions against Format, and the legacy ones over recorded payloads.
final class VestalFunctionsTests: XCTestCase {
    /// Data for `meta`, `history`, `kv_legacy` and `host_health`.
    final class TestData: ExprData {
        var sources: [String: JQValue] = [:]
        var metas: [String: JQValue] = [:]
        var histories: [String: [HistorySample]] = [:]

        func data(_ source: String) -> JQValue? { sources[source] }
        func meta(_ source: String) -> JQValue? { metas[source] }
        func history(_ source: String, _ name: String) -> [HistorySample] { histories["\(source).\(name)"] ?? [] }
    }

    /// 2026-09-27T14:03:22Z.
    static let now = Date(timeIntervalSince1970: 1_790_517_802)
    static let utc = TimeZone(identifier: "UTC")!

    private var functions: JQFunctions {
        var f = JQFunctions()
        VestalFunctions.register(into: &f)
        return f
    }

    private func context(_ data: ExprData? = nil, zone: TimeZone = utc, locale: String = "en_US") -> JQEvalContext {
        var info: [String: Any] = [VestalFunctions.localeKey: Locale(identifier: locale)]
        if let data { info[VestalFunctions.dataKey] = data }
        return JQEvalContext(now: Self.now, timeZone: zone, userInfo: info)
    }

    /// The first output.
    private func one(_ expression: String, _ input: JQValue = .null, data: ExprData? = nil,
                     zone: TimeZone = utc) throws -> JQValue {
        try JQExpression(expression, functions: functions).first(input, context: context(data, zone: zone)) ?? .null
    }

    private func string(_ expression: String, _ input: JQValue = .null, data: ExprData? = nil) throws -> String? {
        try one(expression, input, data: data).stringValue
    }

    private func json(_ fixture: String) throws -> JQValue {
        try JQValue.parse(Data(try Fixture.data(fixture)))
    }

    // MARK: Formatting

    func testNumberFormats() throws {
        XCTAssertEqual(try string("3.14159 | fmt_fixed(2)"), "3.14")
        XCTAssertEqual(try string("\"12.5\" | fmt_fixed(1)"), "12.5", "numeric strings are numbers")
        XCTAssertEqual(try string("1234.9 | fmt_int"), "1234")
        XCTAssertEqual(try string("-3.7 | fmt_int"), "-3")
        XCTAssertEqual(try string("2.5 | fmt_number"), "2.50")
        XCTAssertEqual(try string("42 | fmt_number"), "42")
        XCTAssertEqual(try string("1234567 | fmt_thousands"), "1,234,567")
        XCTAssertEqual(try string("1234567.891 | fmt_thousands(2)"), "1,234,567.89")
        XCTAssertEqual(try string("-1234.5 | fmt_thousands"), "-1,235")
        XCTAssertEqual(try string("999 | fmt_thousands"), "999")
        XCTAssertEqual(try string("1234 | fmt_compact"), "1.2k")
        XCTAssertEqual(try string("1000 | fmt_compact"), "1k")
        XCTAssertEqual(try string("12345 | fmt_compact"), "12.3k")
        XCTAssertEqual(try string("3400000 | fmt_compact"), "3.4M")
        XCTAssertEqual(try string("2.1e9 | fmt_compact"), "2.1B")
        XCTAssertEqual(try string("1e12 | fmt_compact"), "1T")
        XCTAssertEqual(try string("999 | fmt_compact"), "999")
        XCTAssertEqual(try string("999960 | fmt_compact"), "1M")
        XCTAssertEqual(try string("-1500 | fmt_compact"), "-1.5k")
        XCTAssertEqual(try string("41.6 | fmt_percent"), "42%")
        XCTAssertEqual(try string("41.66 | fmt_percent(1)"), "41.7%")
    }

    func testBytesAndRates() throws {
        XCTAssertEqual(try string("1288490188 | fmt_bytes"), Format.bytes(1_288_490_188))
        XCTAssertEqual(try string("12884901888 | fmt_bytes"), "12G")
        XCTAssertEqual(try string("1209462790553 | fmt_bytes"), "1.1T")
        XCTAssertEqual(try string("536870912 | fmt_bytes"), "512M")
        XCTAssertEqual(try string("4194304 | fmt_bytes"), "4.0M")
        XCTAssertEqual(try string("12288 | fmt_bytes"), "12K")
        XCTAssertEqual(try string("80 | fmt_bytes"), "80B")
        for rate in [0, 80, 1023, 1024, 524_288, 1_048_575, 1_258_291, 50_000_000] {
            XCTAssertEqual(try string("\(rate) | fmt_rate"), Format.rate(Int64(rate)), "rate \(rate)")
        }
        XCTAssertEqual(try string("1258291.7 | fmt_rate"), "1.2M")
    }

    func testDurations() throws {
        XCTAssertEqual(try string("\(3 * 86400 + 4 * 3600 + 5) | fmt_duration"), "3d 4h")
        XCTAssertEqual(try string("\(4 * 3600 + 12 * 60) | fmt_duration"), "4h 12m")
        XCTAssertEqual(try string("2700 | fmt_duration"), "45m")
        XCTAssertEqual(try string("30 | fmt_duration"), "30s")
        XCTAssertEqual(try string("\(3 * 86400 + 4 * 3600) | fmt_duration(1)"), "3d")
        XCTAssertEqual(try string("0 | fmt_duration"), "0s")
        for secs in [0, 59, 3599, 3600, 7260, 86_399, 86_400, 273_600, 1_234_567] {
            XCTAssertEqual(try string("\(secs) | fmt_uptime"), Format.uptime(secs))
            XCTAssertEqual(try string("\(secs) | fmt_uptime_long"), Format.uptimeLong(secs))
        }
        XCTAssertEqual(try string("720.9 | fmt_uptime_long"), "0h 12m", "exact v0.3 rule")
        for mins in [-3, 0, 1, 25, 59, 60, 120, 125] {
            XCTAssertEqual(try string("\(mins) | starts_in"), Format.startsIn(minutes: mins))
        }
        XCTAssertEqual(try string("25.9 | starts_in"), "in 25m")
        XCTAssertEqual(try string("-0.5 | starts_in"), "now")
    }

    func testRelativeTimes() throws {
        let now = Self.now.timeIntervalSince1970
        XCTAssertEqual(try string("\(now - 20) | fmt_relative"), "now")
        XCTAssertEqual(try string("\(now - 300) | fmt_relative"), "5m ago")
        XCTAssertEqual(try string("\(now - 3 * 3600 - 10) | fmt_relative"), "3h ago")
        XCTAssertEqual(try string("\(now - 2 * 86400) | fmt_relative"), "2d ago")
        XCTAssertEqual(try string("\(now + 25 * 60 + 5) | fmt_relative"), "in 25m")
        XCTAssertEqual(try string("\"2026-09-27T13:03:22Z\" | fmt_relative"), "1h ago", "ISO 8601 input")
        let expression = try JQExpression("fmt_relative", functions: functions)
        let ctx = context()
        _ = try expression.first(.number(now), context: ctx)
        XCTAssertTrue(ctx.nowWasCalled, "fmt_relative depends on the clock")
    }

    func testTimes() throws {
        XCTAssertEqual(try string("now | fmt_time(\"HH:mm\")"), "14:03")
        XCTAssertEqual(try string("now | fmt_time(\"HH:mm\"; \"Asia/Tokyo\")"), "23:03")
        XCTAssertEqual(try string("now | fmt_time(\"HH:mm\"; \"America/Argentina/Buenos_Aires\")"), "11:03")
        XCTAssertEqual(try one("now | fmt_time(\"HH:mm\")", zone: TimeZone(identifier: "America/New_York")!).stringValue,
                       "10:03", "the context's zone is the local one")
        XCTAssertThrowsError(try one("now | fmt_time(\"HH:mm\"; \"Nowhere/Else\")"))
        XCTAssertEqual(try string("now | fmt_localized(\"EEEEMMMMdy\")"), "Sunday, September 27, 2026")
        XCTAssertEqual(try string("null | fmt_time(\"HH:mm\")"), nil)
    }

    func testTextHelpers() throws {
        XCTAssertEqual(try string("\"06:15 PM\" | clock24"), "18:15")
        XCTAssertEqual(try string("\"06:15\" | clock24"), "6:15")
        XCTAssertEqual(try string("\"06:44:45\" | clock24"), "6:44")
        XCTAssertEqual(try string("\"exchange\" | capitalize"), "Exchange")
        XCTAssertEqual(try string("\"new york\" | titlecase"), "New York")
        XCTAssertEqual(try string("\"Windowlicker\" | truncate(6)"), "Window…")
        XCTAssertEqual(try string("\"short\" | truncate(6)"), "short")
    }

    func testNullStaysQuietAndNonNumbersFail() throws {
        for f in ["fmt_fixed(2)", "fmt_int", "fmt_number", "fmt_thousands", "fmt_compact", "fmt_percent", "fmt_bytes",
                  "fmt_rate", "fmt_duration", "fmt_uptime", "fmt_uptime_long", "fmt_relative", "starts_in", "clock24",
                  "capitalize", "titlecase", "truncate(3)", "step([[0, 1]])", "fmt_legacy(\"int\")"] {
            XCTAssertEqual(try one("null | \(f)"), .null, f)
        }
        XCTAssertThrowsError(try one("\"n/a\" | fmt_int")) { error in
            XCTAssertEqual((error as? JQError)?.kind, .runtime)
            XCTAssertTrue("\(error)".contains("fmt_int"))
        }
        XCTAssertEqual(try one("try (\"n/a\" | fmt_int) catch \"caught\""), .string("caught"), "catchable")
    }

    // MARK: Colors and thresholds

    func testStep() throws {
        let stops = "[[0,\"good\"],[70,\"warn\"],[90,\"bad\"]]"
        XCTAssertEqual(try string("12.5 | step(\(stops))"), "good")
        XCTAssertEqual(try string("70 | step(\(stops))"), "warn")
        XCTAssertEqual(try string("95 | step(\(stops))"), "bad")
        XCTAssertEqual(try string("-5 | step(\(stops))"), "good", "below every stop: the first")
        XCTAssertEqual(try string("\"80\" | step(\(stops))"), "warn")
        XCTAssertEqual(try one("50 | step([[0, 1], [40, 2]])"), .number(2), "any result type")
        let battery = "step([[0,\"battery-empty\"],[13,\"battery-low\"],[38,\"battery-medium\"],[63,\"battery-high\"],[88,\"battery-full\"]])"
        XCTAssertEqual(try string("81 | \(battery)"), "battery-high")
    }

    func testColours() throws {
        XCTAssertEqual(try string("\"accent\" | alpha(0.15)"), "#7aa1f726")
        XCTAssertEqual(try string("\"#ffffff\" | alpha(0.2)"), "#ffffff33")
        XCTAssertEqual(try string("\"#fff\" | alpha(1)"), "#ffffffff")
        XCTAssertEqual(try string("color_mix(\"#000000\"; \"#ffffff\"; 0.5)"), "#808080ff")
        XCTAssertEqual(try string("color_mix(\"good\"; \"bad\"; 0)"), "#73cf8fff")
        XCTAssertEqual(try string("color_mix(\"good\"; \"bad\"; 2)"), "#f06b6bff", "t is clamped")
        XCTAssertEqual(try string("color_mix(\"accent@0.5\"; \"accent\"; 0)"), "#7aa1f780")
        XCTAssertThrowsError(try one("\"nocolour\" | alpha(0.5)"))
        let custom = JQEvalContext(now: Self.now, timeZone: Self.utc,
                                   userInfo: [VestalFunctions.paletteKey: ["brand": "#e01e5aff"]])
        XCTAssertEqual(try JQExpression("\"brand\" | alpha(0.5)", functions: functions).first(.null, context: custom),
                       .string("#e01e5a80"))
    }

    // MARK: Time and data

    func testToEpoch() throws {
        XCTAssertEqual(try one("\"2026-09-26T18:02:11Z\" | to_epoch"), .number(1_790_445_731))
        XCTAssertEqual(try one("\"2026-09-26T18:02:11.250Z\" | to_epoch"), .number(1_790_445_731.25))
        XCTAssertEqual(try one("\"2026-09-26T15:02:11-03:00\" | to_epoch"), .number(1_790_445_731))
        XCTAssertEqual(try one("\"2026-09-26T20:02:11+0200\" | to_epoch"), .number(1_790_445_731))
        XCTAssertEqual(try one("\"2026-09-26\" | to_epoch"), .number(1_790_380_800))
        XCTAssertEqual(try one("1790000000 | to_epoch"), .number(1_790_000_000))
        XCTAssertEqual(try one("\"yesterday\" | to_epoch"), .null)
        XCTAssertEqual(try one("\"2026-02-30\" | to_epoch"), .null)
        XCTAssertEqual(try one("\"2026-09-22T15:00:00.000Z\" | to_epoch"),
                       try one("\"2026-09-22T15:00:00Z\" | fromdate"))
    }

    func testZonesAndSun() throws {
        XCTAssertEqual(try one("\"Europe/Lisbon\" | tz_valid"), .bool(true))
        XCTAssertEqual(try one("\"Mars/Olympus\" | tz_valid"), .bool(false))
        // Seconds ahead of UTC, with daylight saving: Sydney is +11h in January, +10h in July.
        XCTAssertEqual(try one("1768478400 | tz_offset(\"Australia/Sydney\")"), .number(39600))
        XCTAssertEqual(try one("1784116800 | tz_offset(\"Australia/Sydney\")"), .number(36000))
        XCTAssertEqual(try one("0 | tz_offset(\"Asia/Kolkata\")"), .number(19800))
        XCTAssertEqual(try one("0 | tz_offset(null)"), .number(0), "the local zone (UTC in these tests)")
        XCTAssertThrowsError(try one("0 | tz_offset(\"Mars/Olympus\")"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = Self.utc
        for (sunrise, sunset) in [("6:15", "18:40"), ("15:00", "20:00"), ("5:00", "12:00"), ("bad", "18:00")] {
            let expected = Format.sunContext(sunrise: sunrise, sunset: sunset, now: Self.now, calendar: calendar)
            XCTAssertEqual(try one("sun_context(\"\(sunrise)\"; \"\(sunset)\")"),
                           expected.map(JQValue.string) ?? .null, "\(sunrise)-\(sunset)")
        }
        XCTAssertEqual(try string("sun_context(\"6:15\"; \"18:40\")"), "sets in 4h 37m")
        XCTAssertEqual(try one("sun_context(null; \"18:40\")"), .null)
    }

    func testFindWhereUniqPct() throws {
        let rows: JQValue = try JQValue.parse("""
            [{"casa": "blue", "compra": 1180}, {"casa": "oficial", "compra": 1045.5}, {"casa": "blue", "compra": 1}]
            """)
        XCTAssertEqual(try one("find({casa: \"blue\"}) | .compra", rows), .number(1180))
        XCTAssertEqual(try one("find({casa: \"none\"})", rows), .null)
        XCTAssertEqual(try one("find({compra: 1045.50})", rows), try one(".[1]", rows), "numbers compare numerically")
        XCTAssertEqual(try one("where({casa: \"blue\"}) | length", rows), .number(2))
        XCTAssertEqual(try one("uniq_by(.casa) | map(.compra)", rows), try JQValue.parse("[1180, 1045.5]"))
        XCTAssertEqual(try one("[3, 1, 3, 2, 1] | uniq_by(.)"), try JQValue.parse("[3, 1, 2]"), "keeps the order")
        XCTAssertEqual(try one("pct(1; 4)"), .number(25))
        XCTAssertEqual(try one("pct(1; 0)"), .null)
        XCTAssertEqual(try one("pct(null; 4)"), .null)
    }

    /// A loop recurses, and stops at the stack's end, when one of its
    /// arguments may give several values.
    func testLoopsOverVestalFunctionsRunAsLoops() throws {
        func run(_ expression: String) throws -> JQValue? {
            try JQExpression(expression, functions: functions, limits: JQLimits(maxDuration: nil)).first(.null, context: context())
        }
        XCTAssertEqual(try run(#"0 | until(fmt_int == "20000"; . + 1)"#), .number(20_000))
        XCTAssertEqual(try run("[0 | while(pct(.; 20000) < 100; . + 1)] | length"), .number(20_000))
        XCTAssertEqual(try run("[0] | until((uniq_by(.) | .[0]) == 20000; map(. + 1))"), .array([.number(20_000)]))
    }

    func testMetaAndHistory() throws {
        let data = TestData()
        data.metas["btc"] = try JQValue.parse(#"{"name": "btc", "ok": true, "loaded": true, "error": null, "age": 3}"#)
        data.histories["btc.price"] = [HistorySample(time: 100, value: 1), HistorySample(time: 200, value: 2.5)]
        XCTAssertEqual(try one("meta(\"btc\").ok", data: data), .bool(true))
        XCTAssertEqual(try one("meta(\"nope\")", data: data), .null)
        XCTAssertEqual(try one("history(\"btc\"; \"price\")", data: data), try JQValue.parse("[1, 2.5]"))
        XCTAssertEqual(try one("history_times(\"btc\"; \"price\")", data: data), try JQValue.parse("[100, 200]"))
        XCTAssertEqual(try one("history(\"btc\"; \"volume\")", data: data), .array([]))
        XCTAssertEqual(try one("meta(\"btc\")"), .null, "no data provider")
    }

    // MARK: Legacy helpers

    func testPathGetUsesLegacyPaths() throws {
        let rates = try json("exchange-rates.json")
        XCTAssertEqual(try one("path_get(\"rates.BRL\")", rates), .number(5.4321))
        XCTAssertEqual(try one("path_get(\".rates.JPY\")", rates), .number(147))
        XCTAssertEqual(try one("path_get(\"rates.nope\")", rates), .null)
        let weather = try json("wttr-j1.json")
        let path = ".nearest_area[0].areaName[0].value"
        XCTAssertEqual(try one("path_get(\"\(path)\")", weather), "Lisbon")
        XCTAssertEqual(try one("{\"length\": 3} | path_get(\"length\")"), .number(3), "a field, never a builtin")
    }

    /// One value of every kind.
    private static let mixed = """
        {"int": 147, "whole": 1180.0, "frac": 5.4321, "half": 2.5, "neg": -3, "negfrac": -0.126, "text": "12.7",
         "spaced": " 7 ", "word": "n/a", "empty": "", "yes": true, "no": false, "nothing": null, "big": 1e21,
         "list": [1, "a"], "map": {"k": 1}}
        """

    /// The outputs of `expressions` over `input`, one JSON text each.
    private func texts(_ expressions: [String], _ input: String = "null", data: ExprData? = nil) throws -> [String] {
        let input = try JQValue.parse(input)
        return try expressions.map { try one($0, input, data: data).jsonText() }
    }

    func testPathGetOnEveryKind() throws {
        let paths = ["int", "whole", "frac", "negfrac", "yes", "nothing", "big", "list", "map", "missing",
                     "list[1]", "list[2]", "list[-1]", "map.k", "int.x", "map[0]", "list.k"]
        XCTAssertEqual(try texts(paths.map { "path_get(\"\($0)\")" }, Self.mixed),
                       ["147", "1180", "5.4321", "-0.126", "true", "null", "1e+21", "[1,\"a\"]", "{\"k\":1}", "null",
                        "\"a\"", "null", "null", "1", "null", "null", "null"])
        XCTAssertEqual(try one("path_get(\"\")", JQValue.parse(Self.mixed)), try JQValue.parse(Self.mixed), "the value itself")
    }

    func testKeyValueLegacy() throws {
        let data = TestData()
        data.sources["rates"] = try json("full/rates.json")
        let full = try JQValue.parse(Data(try Data(contentsOf: Fixture.repository("examples/full.json"))))
        guard case .array(let items)? = full.objectValue?["widgets"]?.objectValue?["exchange"]?.objectValue?["items"] else {
            return XCTFail("examples/full.json has no exchange items")
        }
        XCTAssertEqual(try one("$items | map(kv_legacy(.; \"rates\"))", data: data, items: .array(items)), try JQValue.parse(
            #"[{"label": "EUR", "text": "0.85"}, {"label": "GBP", "text": "0.74"}, {"label": "JPY", "text": "147.62"}]"#))
        XCTAssertEqual(try one("{label: \"X\", pick: \"a\"} | kv_legacy(.; \"missing\")", data: data), .null,
                       "no data: skipped")
    }

    func testKeyValueLegacyMatchesAndPicks() throws {
        let data = TestData()
        data.sources["dolares"] = try json("dolarapi-dolares.json")
        data.sources["rates"] = try json("exchange-rates.json")
        func row(_ item: String) throws -> JQValue { try one("kv_legacy(.; \"dolares\")", JQValue.parse(item), data: data) }
        XCTAssertEqual(try row(#"{"label": "Card", "match": {"casa": "tarjeta", "moneda": "USD"}, "picks": {"buy": "compra", "sell": "venta"}}"#),
                       try JQValue.parse(#"{"label": "Card", "text": "1359.15 / 1411.15"}"#))
        XCTAssertEqual(try row(#"{"label": "Blue", "match": {"casa": "blue"}, "picks": {"sell": "venta"}, "format": "int"}"#),
                       try JQValue.parse(#"{"label": "Blue", "text": " / 1200"}"#), "a missing pick is empty")
        XCTAssertEqual(try row(#"{"label": "BRL", "source": "rates", "pick": "rates.BRL", "format": "decimal"}"#),
                       try JQValue.parse(#"{"label": "BRL", "text": "5.43"}"#), "the item's own source")
        XCTAssertEqual(try row(#"{"label": "None", "match": {"casa": "nope"}, "picks": {"buy": "compra"}}"#), .null)
        XCTAssertEqual(try row(#"{"label": "NoPick", "match": {"casa": "blue"}}"#), .null)
    }

    func testKeyValueLegacyFormats() throws {
        let data = TestData()
        data.sources["s"] = try JQValue.parse(#"{"whole": 1180.0, "frac": 5.4321, "int": 147, "text": "12.7", "word": "n/a"}"#)
        for (pick, format, expected) in [
            ("whole", "null", "1180"), ("frac", "null", "5.43"), ("int", "null", "147"), ("text", "null", "12.7"),
            ("text", "\"int\"", "12"), ("text", "\"decimal\"", "12.70"), ("frac", "\"%.2f\"", "5.43"),
            ("frac", "\"integer\"", "5"), ("word", "\"int\"", "n/a"), ("missing", "\"int\"", ""),
        ] {
            XCTAssertEqual(try string("{label: \"x\", pick: \"\(pick)\", format: \(format)} | kv_legacy(.; \"s\") | .text", data: data),
                           expected, "\(pick) \(format)")
        }
    }

    func testKeyValueLegacyOnEveryKind() throws {
        let data = TestData()
        data.sources["s"] = try JQValue.parse(Self.mixed)
        let picks = ["int", "whole", "frac", "half", "neg", "negfrac", "text", "spaced", "word", "empty", "yes", "no", "big", "missing",
                     "nothing", "list", "map"]
        for (format, expected) in [
            ("null", ["147", "1180", "5.43", "2.50", "-3", "-0.13", "12.7", " 7 ", "n/a", "", "1", "0", "1000000000000000000000", "",
                      "", "[1,\"a\"]", "{\"k\":1}"]),
            ("\"int\"", ["147", "1180", "5", "2", "-3", "0", "12", " 7 ", "n/a", "", "1", "0", "1000000000000000000000", "",
                           "", "[1,\"a\"]", "{\"k\":1}"]),
            ("\"decimal\"", ["147.00", "1180.00", "5.43", "2.50", "-3.00", "-0.13", "12.70", " 7 ", "n/a", "", "1.00", "0.00",
                           "1000000000000000000000.00", "", "", "[1,\"a\"]", "{\"k\":1}"]),
        ] {
            XCTAssertEqual(try picks.map { try string("{label: \"x\", pick: \"\($0)\", format: \(format)} | kv_legacy(.; \"s\") | .text", data: data) },
                           expected, format)
        }
    }

    func testKeyValueLegacyTakesTheSharedFormats() throws {
        let data = TestData()
        data.sources["s"] = try JQValue.parse("""
            {"n": 1234.5, "text": "1234.5", "word": "n/a", "yes": true, "nothing": null, "at": "2026-09-27T14:00:00Z"}
            """)
        for (pick, format, expected) in [
            ("n", "fixed:1", "1234.5"), ("n", "fixed:3", "1234.500"), ("n", "thousands", "1,235"), ("n", "thousands:1", "1,234.5"),
            ("n", "number", "1234.50"), ("n", "compact", "1.2k"), ("n", "percent:1", "1234.5%"), ("n", "bytes", "1K"),
            ("text", "thousands", "1,235"), ("at", "time:HH:mm", "14:00"), ("at", "relative", "3m ago"),
            ("word", "thousands", "n/a"), ("yes", "fixed:2", "1"), ("nothing", "fixed:2", ""), ("missing", "fixed:2", ""),
            ("n", "fixed:x", "1234.50"), ("n", "nope", "1234.50"), ("text", "", "1234.5"),
        ] {
            XCTAssertEqual(try string("{label: \"x\", pick: \"\(pick)\", format: \"\(format)\"} | kv_legacy(.; \"s\") | .text", data: data),
                           expected, "\(pick) \(format)")
        }
        XCTAssertEqual(try string("{label: \"x\", picks: {buy: \"n\", sell: \"n\"}, format: \"fixed:0\"} | kv_legacy(.; \"s\") | .text", data: data),
                       "1234 / 1234")
    }

    func testKeyValueLegacyMatch() throws {
        let data = TestData()
        data.sources["rows"] = try JQValue.parse("""
            [{"n": 1, "s": "1", "b": true, "z": null, "v": "one"}, 7,
             {"n": 2.5, "s": "two", "b": false, "l": [1, {"k": 2}], "v": "two"},
             {"n": 3, "s": "3", "o": {"k": 1}, "v": "three"}]
            """)
        for (match, expected) in [
            ("{n: 1}", "one"), ("{n: 1.0}", "one"), ("{n: 2.5}", "two"), ("{n: 2}", nil), ("{s: \"1\"}", "one"), ("{s: 1}", nil),
            ("{b: true}", "one"), ("{b: false}", "two"), ("{b: 1}", "one"), ("{n: true}", "one"),
            ("{z: null}", "one"), ("{o: null}", "one"), ("{o: null, n: 2.5}", "two"),
            ("{l: [1, {k: 2}]}", "two"), ("{l: [1]}", nil), ("{o: {k: 1}}", "three"), ("{o: {k: 1, z: null}}", nil),
            ("{n: 1, s: \"two\"}", nil), ("{}", "one"), ("[]", ""), ("null", ""),
        ] {
            XCTAssertEqual(try one("{label: \"x\", match: \(match), pick: \"v\"} | kv_legacy(.; \"rows\") | .text", data: data),
                           expected.map(JQValue.string) ?? .null, match)
        }
    }

    func testKeyValueLegacyItems() throws {
        let data = TestData()
        data.sources["s"] = try JQValue.parse(Self.mixed)
        for (item, expected) in [
            ("{pick: \"int\"}", nil), ("{label: 1, pick: \"int\"}", nil), ("{label: \"x\"}", nil), ("{label: \"x\", pick: 1}", nil),
            ("{label: \"x\", pick: \"int\", picks: {buy: \"neg\", sell: \"text\"}}", "-3 / 12.7"),
            ("{label: \"x\", picks: {buy: \"neg\"}}", "-3"), ("{label: \"x\", picks: {}}", ""),
            ("{label: \"x\", picks: {buy: 1, sell: \"neg\"}}", nil),
            ("{label: \"x\", pick: \"int\", picks: {buy: 1, sell: \"neg\"}}", "147"),
            ("{label: \"x\", pick: \"int\", source: \"\"}", nil), ("{label: \"x\", pick: \"int\", source: 5}", "147"),
            ("{label: \"x\", pick: \"int\", match: {a: 1}}", "147"), ("{label: \"x\", pick: \"int\", format: 5}", "147"),
        ] {
            XCTAssertEqual(try one("\(item) | kv_legacy(.; \"s\") | .text", data: data), expected.map(JQValue.string) ?? .null, item)
        }
        XCTAssertThrowsError(try one("3 | kv_legacy(.; \"s\")", data: data))
    }

    /// `one` with a `$items` variable.
    private func one(_ expression: String, data: ExprData, items: JQValue) throws -> JQValue {
        try JQExpression(expression, functions: functions, variables: ["items"])
            .first(.null, variables: ["items": items], context: context(data)) ?? .null
    }

    func testWeatherLegacy() throws {
        let fields = [
            "location": ".nearest_area[0].areaName[0].value",
            "region": ".nearest_area[0].region[0].value",
            "condition": ".current_condition[0].weatherDesc[0].value",
            "temp": ".current_condition[0].temp_C",
            "sunrise": ".weather[0].astronomy[0].sunrise",
            "sunset": ".weather[0].astronomy[0].sunset",
        ]
        let fieldsJSON = JQValue.object(JQObject(fields.sorted { $0.key < $1.key }.map { ($0.key, JQValue.string($0.value)) }))
        let result = try JQExpression("weather_legacy($f; \"metric\")", functions: functions, variables: ["f"])
            .first(try json("wttr-j1.json"), variables: ["f": fieldsJSON], context: context()) ?? .null
        XCTAssertEqual(result, ["location": "Lisbon, Lisboa", "condition": "Partly cloudy", "temp": "18°C",
                                "sunrise": "7:16", "sunset": "19:24"])
        XCTAssertEqual(try one("null | weather_legacy({}; \"metric\")"), .null)
        let imperial = try one("weather_legacy({temp: \".t\"}; \"imperial\") | .temp", try JQValue.parse(#"{"t": "+64"}"#))
        XCTAssertEqual(imperial, .string("64°F"))
    }

    func testWeatherLegacyOnEveryKind() throws {
        let paths = ["int", "whole", "frac", "neg", "negfrac", "text", "word", "empty", "yes", "nothing", "big", "list", "map", "missing"]
        XCTAssertEqual(try texts(paths.map { "weather_legacy({temp: \"\($0)\"}; \"metric\") | .temp // \"\"" }, Self.mixed),
                       ["\"147°C\"", "\"1180°C\"", "\"5.4321°C\"", "\"-3°C\"", "\"-0.126°C\"", "\"12.7°C\"", "\"n/a°C\"",
                        "\"\"", "\"\"", "\"\"", "\"1e+21°C\"", "\"\"", "\"\"", "\"\""])
        XCTAssertEqual(try texts(["weather_legacy({temp: 1, sunrise: \"int\"}; null)"], Self.mixed), ["null"])
        // Nothing found: the card is hidden. Sun times alone are something.
        XCTAssertEqual(try texts(["{} | weather_legacy({}; \"metric\")", "[1] | weather_legacy({}; \"metric\")"]), ["null", "null"])
        XCTAssertEqual(try texts(["{a: \"06:15 AM\"} | weather_legacy({sunrise: \"a\"}; \"metric\") | .sunrise"]), ["\"6:15\""])
        XCTAssertEqual(try texts(["\"text\" | weather_legacy({}; \"metric\")", "3 | weather_legacy({}; \"metric\")"]), ["null", "null"])
    }

    func testFoyerHealth() throws {
        let payload = try json("foyer-health.json")
        // Percentages are cut, a pool without a name is dropped, and the
        // network is the busiest interface (wg0), not the most received (eth0)
        // or the sum, which counts bridges twice.
        XCTAssertEqual(try one("foyer_health", payload), try JQValue.parse("""
            {"host": "server1", "uptime": 1234567, "cpu": {"percent": 23}, "memory": {"percent": 61, "pressure": 4},
             "temperature": {"cpu": 54},
             "gpu": {"name": "RTX 3060", "percent": 12, "memUsed": 1073741824, "memTotal": 12884901888, "temperature": 45, "power": 31.5},
             "disks": [{"mount": "tank", "percent": 71, "used": 11408000000000, "total": 16000000000000, "health": "ONLINE", "pool": true},
                       {"mount": "scratch", "percent": 12, "used": 120000000000, "total": 1000000000000, "health": "DEGRADED", "pool": true},
                       {"mount": "/", "percent": 40, "used": 201000000000, "total": 500000000000}],
             "network": {"rx": 9000, "tx": 7000},
             "services": {"docker": {"running": 2}, "jellyfin": {"streams": 2}, "minecraft": {"online": true, "players": 3, "max": 20}}}
            """))
        // A missing number is 0, a missing section null.
        XCTAssertEqual(try one("{} | foyer_health"), try JQValue.parse("""
            {"host": null, "uptime": 0, "cpu": {"percent": 0}, "memory": {"percent": 0, "pressure": 0}, "temperature": {"cpu": 0},
             "gpu": null, "disks": [], "network": {"rx": 0, "tx": 0}, "services": {"docker": null, "jellyfin": null, "minecraft": null}}
            """))
        XCTAssertEqual(try one("[1] | foyer_health"), .null, "not a health object")
    }

    /// The same value for every number of the payload: a percentage is cut to
    /// a whole number, a temperature or count must be one, bytes can't be
    /// negative, and nothing here fits an Int.
    func testFoyerHealthNumbers() throws {
        let max = "9223372036854775807"
        for (value, expected) in [
            // uptime, percent, temperature, bytes, MB in bytes, watts, streams, online, players
            ("2.5", "[2, 2, 0, 0, 0, 2.5, null, false, 0]"),
            ("-3", "[-3, -3, -3, 0, 0, -3, -3, false, -3]"),
            ("-0.9", "[0, 0, 0, 0, 0, -0.9, null, false, 0]"),
            ("\"12\"", "[0, 0, 0, 0, 0, 0, null, false, 0]"),
            ("true", "[1, 1, 1, 1, 1048576, 1, 1, true, 1]"),
            ("null", "[0, 0, 0, 0, 0, 0, null, false, 0]"),
            ("54", "[54, 54, 54, 54, 56623104, 54, 54, false, 54]"),
            ("1e19", "[\(max), \(max), 0, \(max), 9671406556917033000000000, 1e19, null, false, 0]"),
            ("1e300", "[\(max), \(max), 0, 0, 0, 1e300, null, false, 0]"),
        ] {
            let result = try one("""
                . as $v | {cpu: {usage_percent: $v}, system: {uptime_seconds: $v}, temperatures: {cpu: $v},
                  gpu: {memory_used_mb: $v, power_watts: $v}, disk: {mounts: [{mountpoint: "/", used_bytes: $v}]},
                  services: {jellyfin: {active_streams: $v}, minecraft: {online: $v, players: $v}}}
                | foyer_health
                | [.uptime, .cpu.percent, .temperature.cpu, .disks[0].used, .gpu.memUsed, .gpu.power,
                   .services.jellyfin.streams, .services.minecraft.online, .services.minecraft.players]
                """, JQValue.parse(value))
            XCTAssertEqual(result, try JQValue.parse(expected), value)
        }
        XCTAssertEqual(try one("""
            {network: {interfaces: [{rx_bytes_per_sec: 1e19, tx_bytes_per_sec: 1e19}, {rx_bytes_per_sec: 9e18, tx_bytes_per_sec: 9e18}]}}
            | foyer_health | .network | [.rx, .tx]
            """), try JQValue.parse("[\(max), \(max)]"))
        XCTAssertEqual(try one("""
            {hostname: 5, cpu: 1, memory: [], system: "x", gpu: {}, docker: {containers: []}, network: {interfaces: [1]},
             disk: {pools: {}, mounts: [{mountpoint: "/a"}, {usage_percent: 4}]}, services: {jellyfin: {}, minecraft: 3}}
            | foyer_health | [.host, .cpu.percent, .gpu.name, (.disks | map(.mount)), .services]
            """), try JQValue.parse("""
            [null, 0, "GPU", ["/a"], {"docker": {"running": 0}, "jellyfin": null, "minecraft": null}]
            """))
    }

    func testHostHealth() throws {
        let data = TestData()
        data.sources["system"] = try JQValue.parse(#"{"cpu": {"percent": 12}}"#)
        data.sources["host:nas"] = try JQValue.parse(#"{"cpu": {"percent": 8}}"#)
        data.metas["host:nas"] = try JQValue.parse(#"{"ok": true, "loaded": true, "error": null}"#)
        data.sources["host:backup"] = try JQValue.parse(#"{"cpu": {"percent": 50}}"#)
        data.metas["host:backup"] = try JQValue.parse(#"{"ok": false, "loaded": true, "error": "timed out"}"#)
        data.metas["host:edge"] = try JQValue.parse(#"{"ok": false, "loaded": false, "error": null}"#)
        data.sources["health"] = try json("foyer-health.json")
        data.metas["health"] = try JQValue.parse(#"{"ok": true, "loaded": true, "error": null}"#)

        func health(_ host: String) throws -> JQValue {
            try one("\(host) | host_health(.; \"foyer\")", data: data)
        }
        XCTAssertEqual(try health(#"{"name": "atlas", "source": "local"}"#),
                       try JQValue.parse(#"{"data": {"cpu": {"percent": 12}}, "ok": true, "seen": true}"#))
        XCTAssertEqual(try health(#"{"name": "nas", "url": "https://nas.example.com"}"#),
                       try JQValue.parse(#"{"data": {"cpu": {"percent": 8}}, "ok": true, "seen": true}"#))
        XCTAssertEqual(try health(#"{"name": "backup", "url": "https://backup.example.com"}"#),
                       try JQValue.parse(#"{"data": null, "ok": false, "seen": true}"#), "offline: no data")
        XCTAssertEqual(try health(#"{"name": "edge", "url": "https://edge.example.com"}"#),
                       try JQValue.parse(#"{"data": null, "ok": false, "seen": false}"#), "not reported yet")
        XCTAssertEqual(try one(".data.cpu.percent", try health(#"{"name": "nas", "source": "health"}"#)), .number(23),
                       "a source host goes through foyer_health")
    }

    func testFormatLegacy() throws {
        for (value, format, expected) in [
            ("1045.5", "\"int\"", "1045"), ("1045.5", "\"integer\"", "1045"), ("5.4321", "\"decimal\"", "5.43"),
            ("5.4321", "\"%.2f\"", "5.43"), ("42", "null", "42"), ("2.5", "null", "2.50"),
            ("\"n/a\"", "\"int\"", "n/a"), ("\"7.25\"", "\"decimal\"", "7.25"),
        ] {
            XCTAssertEqual(try string("\(value) | fmt_legacy(\(format))"), expected, "\(value) \(format)")
        }
    }

    func testNumbersStayAmericanUnderACommaDecimalLocale() throws {
        // mantle's LC_NUMERIC=es_AR.UTF-8 showed BRL as "5,19" once GTK had
        // run setlocale(LC_ALL, ""). The Nix test build provides the locale
        // (LOCALE_ARCHIVE in nix/checks.nix).
        let previous = setlocale(LC_NUMERIC, nil).map { String(cString: $0) } ?? "C"
        guard setlocale(LC_NUMERIC, "es_AR.UTF-8") != nil else { throw XCTSkip("no es_AR.UTF-8 locale") }
        defer { setlocale(LC_NUMERIC, previous) }
        #if os(Linux)
        XCTAssertEqual(String(format: "%.2f", 5.19), "5,19", "the comma locale is in effect")
        #endif
        XCTAssertEqual(try string("1540 | fmt_legacy(\"int\")"), "1540")
        XCTAssertEqual(try string("5.19 | fmt_legacy(\"decimal\")"), "5.19")
        XCTAssertEqual(try string("5.194 | fmt_fixed(2)"), "5.19")
        XCTAssertEqual(try string("2.5 | fmt_number"), "2.50")
        XCTAssertEqual(try string("1234567.891 | fmt_thousands(2)"), "1,234,567.89")
        XCTAssertEqual(try string("2500000 | fmt_compact"), "2.5M")
        XCTAssertEqual(try string("12.345 | fmt_percent(1)"), "12.3%")
        XCTAssertEqual(try string("5242880 | fmt_bytes"), "5.0M")
        XCTAssertEqual(try string("5.19 | tostring"), "5.19")
        XCTAssertEqual(Format.bytes(1_073_741_824 / 2), "0.5G")
        XCTAssertEqual(Format.rate(5_452_595), "5.2M")
        XCTAssertEqual(Format.printf("%.3f", 0.62), "0.620")
    }

    func testHugeCountsAndNaNTimesDoNotTrap() throws {
        XCTAssertEqual(try one("fmt_fixed(1e300)", .number(1.5)), .string("1.50000000000000000000"))
        XCTAssertEqual(try one("fmt_fixed(-1e300)", .number(1.5)), .string("2"))
        XCTAssertEqual(try one("fmt_percent(1e300)", .number(0.5)), try one("fmt_percent(20)", .number(0.5)))
        XCTAssertEqual(try one("fmt_thousands(1e300)", 1), try one("fmt_thousands(20)", 1))
        XCTAssertEqual(try one("fmt_duration(1e300)", 90), .string("1m 30s"))
        XCTAssertEqual(try one("truncate(1e300)", "abc"), .string("abc"))
        XCTAssertThrowsError(try one("nan | fmt_relative"))
    }

    func testSignaturesCoverTheSpec() {
        let signatures = Set(VestalFunctions.signatures)
        for name in ["fmt_fixed/1", "fmt_int/0", "fmt_number/0", "fmt_thousands/0", "fmt_thousands/1", "fmt_compact/0",
                     "fmt_percent/0", "fmt_percent/1", "fmt_bytes/0", "fmt_rate/0", "fmt_duration/0", "fmt_duration/1",
                     "fmt_uptime/0", "fmt_uptime_long/0", "fmt_relative/0", "starts_in/0", "fmt_time/1", "fmt_time/2",
                     "fmt_localized/1", "fmt_localized/2", "fmt_clock/0", "fmt_clock/1", "fmt_clock/2", "uses_12h/0", "uses_12h/1", "clock24/0", "capitalize/0", "titlecase/0", "truncate/1",
                     "step/1", "color_mix/3", "alpha/1", "to_epoch/0", "tz_valid/0", "tz_offset/1", "meeting_link/0", "sun_context/2", "find/1", "where/1",
                     "uniq_by/1", "pct/2", "meta/1", "history/2", "history_times/2", "path_get/1", "kv_legacy/2",
                     "weather_legacy/2", "foyer_health/0", "host_health/2", "fmt_legacy/1"] {
            XCTAssertTrue(signatures.contains(name), name)
        }
        XCTAssertEqual(VestalFunctions.signatures, VestalFunctions.signatures.sorted())
        for name in VestalFunctions.legacy {
            XCTAssertTrue(signatures.contains { $0.hasPrefix(name + "/") }, name)
        }
    }
}
