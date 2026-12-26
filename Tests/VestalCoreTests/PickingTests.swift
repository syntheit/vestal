import Foundation
import VestalCore
import XCTest

/// Weather fields picked out of a recorded payload, the way the dashboard does
/// it.
final class PickingTests: XCTestCase {
    /// The example setup (examples/full.json), which these payloads feed.
    private func fullConfig() throws -> Config {
        let loaded = ConfigLoader.load(path: Fixture.example("full.json").path)
        XCTAssertEqual(loaded.warnings, [])
        return loaded.config
    }

    func testAWidgetReadsItsItemsSources() throws {
        XCTAssertEqual(try fullConfig().widgets["exchange"]?.sourceNames, ["rates"])
    }

    /// The built-in defaults and examples/full.json use the same fields.
    private var bundledWeatherFields: [String: String] {
        DefaultConfig.config.widgets["weather"]?.fields ?? [:]
    }

    func testExampleWeatherFieldsMatchTheDefaults() throws {
        XCTAssertEqual(try fullConfig().widgets["weather"]?.fields, bundledWeatherFields)
    }

    /// What `weather_legacy` picks, by field.
    private func weather(_ payload: JQValue, _ fields: [String: String], units: String = "metric") throws -> JQObject {
        var functions = JQFunctions()
        VestalFunctions.register(into: &functions)
        let fields = JQValue(.object(fields.mapValues(AnyJSON.string)))
        let result = try JQExpression("weather_legacy($f; $u)", functions: functions, variables: ["f", "u"])
            .first(payload, variables: ["f": fields, "u": .string(units)])
        return try XCTUnwrap(result?.objectValue)
    }

    private func recorded() throws -> JQValue { try JQValue.parse(Fixture.data("wttr-j1.json")) }

    func testBundledWeatherFieldsAgainstRecordedPayload() throws {
        XCTAssertEqual(.object(try weather(recorded(), bundledWeatherFields)), [
            "location": "Lisbon, Lisboa", "condition": "Partly cloudy", "temp": "18°C", "sunrise": "7:16", "sunset": "19:24",
        ] as JQValue)
    }

    func testLocationFallsBackToWhicheverPartExists() throws {
        var fields = bundledWeatherFields
        fields["region"] = ".nope"
        XCTAssertEqual(try weather(recorded(), fields)["location"], "Lisbon")
        fields["region"] = ".nearest_area[0].region[0].value"
        fields["location"] = nil
        XCTAssertEqual(try weather(recorded(), fields)["location"], "Lisboa")
    }

    func testTemperaturePlusSignIsDropped() throws {
        XCTAssertEqual(try weather(["t": "+5"], ["temp": ".t"])["temp"], "5°C")
    }

    func testUnitsPickTheSuffixOnly() throws {
        var fields = bundledWeatherFields
        XCTAssertEqual(try weather(recorded(), fields, units: "kelvin")["temp"], "18°C", "unknown units read as metric")
        fields["temp"] = ".current_condition[0].temp_F"
        XCTAssertEqual(try weather(recorded(), fields, units: "imperial")["temp"], "64°F")
        XCTAssertEqual(try fullConfig().widgets["weather"]?.units, "metric")
    }

    func testSunTimes() throws {
        for (raw, expected) in [("07:16 AM", "7:16"), ("07:24 PM", "19:24"), ("12:05 AM", "0:05"), ("12:30 PM", "12:30"),
                                ("06:44:45", "6:44"), ("No sunrise", .null), ("", .null)] as [(String, JQValue)] {
            XCTAssertEqual(try weather(["s": .string(raw)], ["sunrise": ".s"])["sunrise"], expected, raw)
        }
    }
}
