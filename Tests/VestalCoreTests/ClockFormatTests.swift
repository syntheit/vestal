import Foundation
@testable import VestalCore
import XCTest

/// Times are 24-hour on every system, whatever its locale: the `clock` and
/// `agendaList` presets format with fixed patterns (`fmt_time`, which uses
/// en_US_POSIX), not the locale's hour cycle. mantle's clock read "01:46:38"
/// at 13:46 under en_US, whose `JJmmss` skeleton is 12-hour without AM/PM.
/// `hour12: true`, on a widget or for the whole config, opts into 12-hour times
/// with AM/PM.
final class ClockFormatTests: XCTestCase {
    /// 2026-09-27T16:46:38Z: 13:46:38 in Buenos Aires, 12:46 in New York.
    static let at = Date(timeIntervalSince1970: 1_790_527_598)

    private func texts(locale: String, hour12: Bool? = nil) throws -> [String] {
        let flag = hour12.map { ", \"hour12\": \($0)" } ?? ""
        let config = """
        { "sources": { "calendar": { "type": "file", "path": "/c" } },
          "widgets": {
            "clock": { "type": "clock", "worldClocks": [ { "label": "NYC", "tz": "America/New_York" } ]\(flag) },
            "agenda": { "type": "agendaList", "source": "calendar"\(flag) } },
          "views": { "main": { "children": ["clock", "agenda"] } } }
        """
        let model = RenderConfigModel(expanded: ConfigExpansion.expand(json(config)))
        let session = RenderSession(model: model)
        session.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Argentina/Buenos_Aires"))
        session.locale = Locale(identifier: locale)
        let start = Self.at.timeIntervalSince1970 + 3600
        let events = try JQValue.parse(#"[{"title": "Standup", "start": \#(start), "end": \#(start + 1800), "allDay": false}]"#)
        let data = RenderData(sources: ["calendar": events], metas: [:], names: model.sourceNames)
        let snapshot = session.render(data: data, now: Self.at)
        XCTAssertEqual(snapshot.diagnostics, [], locale)
        var texts: [String] = []
        snapshot.root.walk { node in
            if case .text(let text) = node.content { texts.append(text.text) }
        }
        return texts
    }

    func testTwentyFourHourInEveryLocale() throws {
        for locale in ["en_US", "es_AR", "en_GB", "de_DE", "ja_JP", "en_US_POSIX"] {
            let shown = try texts(locale: locale)
            XCTAssertTrue(shown.contains("13:46:38"), "\(locale): \(shown)")
            XCTAssertTrue(shown.contains("12:46"), "\(locale): the NYC world clock: \(shown)")
            XCTAssertTrue(shown.contains("14:46"), "\(locale): the agenda: \(shown)")
            XCTAssertFalse(shown.contains { $0.hasPrefix("01:46") || $0.hasPrefix("1:46") }, "\(locale): \(shown)")
        }
    }

    func testTwelveHourIsOptIn() throws {
        for locale in ["en_US", "es_AR"] {
            let shown = try texts(locale: locale, hour12: true)
            XCTAssertTrue(shown.contains("1:46:38 PM"), "\(locale): \(shown)")
            XCTAssertTrue(shown.contains("12:46 PM"), "\(locale): \(shown)")
            XCTAssertTrue(shown.contains("2:46 PM"), "\(locale): \(shown)")
            XCTAssertEqual(try texts(locale: locale, hour12: false).contains("13:46:38"), true, locale)
        }
    }

    /// The date line stays the locale's.
    func testDateFollowsTheLocale() throws {
        XCTAssertTrue(try texts(locale: "en_US").contains("Sunday, September 27, 2026"))
    }

    // MARK: The config's hour12

    /// `config` with a top-level `hour12`, over the data of `sample`.
    private func render(_ sample: Sample, settings: String, view: String? = nil, locale: String = "en_US") throws -> FixtureRender {
        let config = try AnyJSON.parse(Data(contentsOf: URL(fileURLWithPath: sample.configPath))).get()
        let loaded = ConfigLoader.load(data: CompatibilityTests.settingsMerged(config, json(settings)).canonicalData(), platform: .linux, otherPlatforms: false)
        XCTAssertEqual(loaded.warnings, [], sample.name)
        return try FixtureRender(loaded, data: URL(fileURLWithPath: sample.dataPath), view: view, at: XCTUnwrap(sample.atDate), zone: "UTC", locale: locale)
    }

    /// The texts of a render, and the labels of its axes.
    private func strings(_ node: AnyJSON, key: String = "") -> [(key: String, text: String)] {
        switch node {
        case .string(let text): return [(key, text)]
        case .array(let items): return items.flatMap { strings($0, key: key) }
        // A flip clock's hour has two digits, "05" with PM under it: only that zero is left out.
        case .object(let members) where members["type"] == .string("flip"):
            return [("text", String((members["text"]?.stringValue ?? "").drop { $0 == "0" }))]
        case .object(let members): return members.flatMap { strings($1, key: $0) }
        default: return []
        }
    }

    func testTwelveHoursInEverySample() throws {
        var times = 0
        for sample in SampleTests.library.samples {
            // Those with a time or a format of their own.
            let written = try String(contentsOfFile: sample.configPath, encoding: .utf8)
            if written.contains("HH:mm") || written.contains("13:46:38") { continue }
            for view in try render(sample, settings: #"{"hour12": true}"#).session.model.viewNames {
                let snapshot = try render(sample, settings: #"{"hour12": true}"#, view: view, locale: "en_GB").render()
                XCTAssertEqual(snapshot.diagnostics, [], sample.name)
                for (key, text) in strings(try AnyJSON.parse(RenderJSON.encoder.encode(snapshot.root)).get())
                where text != "18:24" {  // what is left on the focus timer
                    if text.range(of: #"\d:\d\d [AP]M"#, options: .regularExpression) != nil { times += 1 }
                    XCTAssertNil(text.range(of: #"(?<![\d:])(0\d|1[3-9]|2[0-3]):[0-5]\d\b(?! [AP]M)"#, options: .regularExpression), "\(sample.name) \(view): \(text)")
                    if key == "label" || key == "labels" || sample.name == "forecast" {
                        XCTAssertNil(text.range(of: #"^(0\d|1[3-9]|2[0-3])$"#, options: .regularExpression), "\(sample.name) \(view): \(text)")
                    }
                }
            }
        }
        XCTAssertGreaterThan(times, 50)
    }

    /// The starters say `"hour12": "auto"` on their clock.
    func testTheConfigsClockOverAStarter() throws {
        let starter = try XCTUnwrap(SampleTests.library.samples.first { $0.name == "starter-developer" })
        func clock(_ settings: String, locale: String) throws -> String? {
            let root = try render(starter, settings: settings, view: "main", locale: locale).render().root
            guard case .text(let text)? = root.node(withId: "main/clock/0")?.content else { return nil }
            return text.text
        }
        XCTAssertEqual(try clock("{}", locale: "en_US"), "5:03:22 PM")
        XCTAssertEqual(try clock(#"{"hour12": "auto"}"#, locale: "en_US"), "5:03:22 PM")
        XCTAssertEqual(try clock(#"{"hour12": false}"#, locale: "en_US"), "17:03:22")
        XCTAssertEqual(try clock(#"{"hour12": true}"#, locale: "en_GB"), "5:03:22 PM")
        XCTAssertEqual(try clock(#"{"hour12": false, "widgets": {"clock": {"hour12": true}}}"#, locale: "en_GB"), "5:03:22 PM")
        XCTAssertEqual(try clock(#"{"hour12": true, "widgets": {"clock": {"hour12": false}}}"#, locale: "en_US"), "17:03:22")
    }

    func testFmtClock() throws {
        func shown(_ expression: String, _ settings: String = "{}", locale: String = "en_US") throws -> AnyJSON? {
            let model = RenderConfigModel(expanded: ConfigExpansion.expand(json(settings)))
            return EvalCommand.evaluate(expression, template: false, input: .null, meta: nil, extra: [:], model: model, data: RenderData(sources: [:]),
                                        now: Self.at, locale: Locale(identifier: locale)).objectValue?["outputs"]?.arrayValue?.first
        }
        let zone = #""America/New_York""#
        for (setting, locale, unset, auto) in [("{}", "en_US", "12:46", "12:46 PM"), ("{}", "de_DE", "12:46", "12:46"),
                                               (#"{"hour12": "auto"}"#, "en_US", "12:46 PM", "12:46 PM"), (#"{"hour12": "auto"}"#, "de_DE", "12:46", "12:46"),
                                               (#"{"hour12": true}"#, "de_DE", "12:46 PM", "12:46 PM"), (#"{"hour12": false}"#, "en_US", "12:46", "12:46"),
                                               (#"{"hour12": "yes"}"#, "en_US", "12:46", "12:46 PM")] {
            XCTAssertEqual(try shown("now | fmt_clock(\(zone))", setting, locale: locale), .string(unset), setting + locale)
            XCTAssertEqual(try shown("now | fmt_clock(\(zone); null)", setting, locale: locale), .string(unset), setting + locale)
            XCTAssertEqual(try shown("now | fmt_clock(\(zone); \"auto\")", setting, locale: locale), .string(auto), setting + locale)
            XCTAssertEqual(try shown("uses_12h", setting, locale: locale), .bool(auto.hasSuffix("M")), setting + locale)
            XCTAssertEqual(try shown("now | fmt_clock(\(zone); true)", setting, locale: locale), .string("12:46 PM"))
            XCTAssertEqual(try shown("now | fmt_clock(\(zone); false)", setting, locale: locale), .string("12:46"))
            XCTAssertEqual(try shown("now | fmt_clock(\(zone); \"false\")", setting, locale: locale), .string("12:46"))
        }
        XCTAssertEqual(try shown("null | fmt_clock"), .null)
        XCTAssertEqual(try shown(#""2026-09-27T18:05:00" | to_epoch | fmt_clock(null) | length"#), .int(5))
    }

    func testCheckConfigReadsIt() {
        func found(_ value: String) -> [String] {
            ConfigLoader.load(data: Data("{\"hour12\": \(value)}".utf8)).warnings.map(\.path)
        }
        for value in ["true", "false", "\"auto\""] { XCTAssertEqual(found(value), [], value) }
        for value in ["\"yes\"", "12"] { XCTAssertEqual(found(value), ["hour12"], value) }
    }
}
