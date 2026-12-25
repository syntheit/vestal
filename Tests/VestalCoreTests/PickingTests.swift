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

    func testBundledWeatherFieldsAgainstRecordedPayload() throws {
        let weather = AsyncData.parseWeather(try Fixture.data("wttr-j1.json"), fields: bundledWeatherFields)
        XCTAssertEqual(weather, AsyncData.WeatherInfo(
            location: "Lisbon, Lisboa", condition: "Partly cloudy", temp: "18°C",
            sunrise: "7:16", sunset: "19:24"))
    }

    func testLocationFallsBackToWhicheverPartExists() throws {
        let data = try Fixture.data("wttr-j1.json")
        var fields = bundledWeatherFields
        fields["region"] = ".nope"
        XCTAssertEqual(AsyncData.parseWeather(data, fields: fields)?.location, "Lisbon")
        fields["region"] = ".nearest_area[0].region[0].value"
        fields["location"] = nil
        XCTAssertEqual(AsyncData.parseWeather(data, fields: fields)?.location, "Lisboa")
    }

    func testTemperaturePlusSignIsDropped() {
        let data = Data(#"{"t": "+5"}"#.utf8)
        XCTAssertEqual(AsyncData.parseWeather(data, fields: ["temp": ".t"])?.temp, "5°C")
    }

    func testUnitsPickTheSuffixOnly() throws {
        let data = try Fixture.data("wttr-j1.json")
        var fields = bundledWeatherFields
        XCTAssertEqual(AsyncData.parseWeather(data, fields: fields, units: "metric")?.temp, "18°C")
        fields["temp"] = ".current_condition[0].temp_F"
        XCTAssertEqual(AsyncData.parseWeather(data, fields: fields, units: "imperial")?.temp, "64°F")
        XCTAssertEqual(AsyncData.temperatureSuffix(units: "metric"), "°C")
        XCTAssertEqual(AsyncData.temperatureSuffix(units: "imperial"), "°F")
        XCTAssertEqual(AsyncData.temperatureSuffix(units: "kelvin"), "°C", "unknown units read as metric")
        XCTAssertEqual(try fullConfig().widgets["weather"]?.units, "metric")
    }

    func testSunTimes() {
        func sun(_ raw: String) -> String? {
            let data = try! JSONSerialization.data(withJSONObject: ["s": raw])
            return AsyncData.parseWeather(data, fields: ["sunrise": ".s"])?.sunrise
        }
        XCTAssertEqual(sun("07:16 AM"), "7:16")
        XCTAssertEqual(sun("07:24 PM"), "19:24")
        XCTAssertEqual(sun("12:05 AM"), "0:05")
        XCTAssertEqual(sun("12:30 PM"), "12:30")
        XCTAssertEqual(sun("06:44:45"), "6:44")
        XCTAssertNil(sun("No sunrise"))
        XCTAssertNil(sun(""))
    }

    func testNoFieldsGivesEmptyCard() {
        XCTAssertEqual(AsyncData.parseWeather(Data("{}".utf8), fields: [:]),
                       AsyncData.WeatherInfo(location: "", condition: "", temp: ""))
    }

    func testInvalidWeatherPayload() {
        XCTAssertNil(AsyncData.parseWeather(Data("<html>".utf8), fields: bundledWeatherFields))
    }
}
