import Foundation
@testable import VestalCore
import XCTest

/// Configs written for 0.5.0 keep their meaning: Fixtures/compat-0.5.0 holds
/// configs and data as they were in commit 70cc196, and what vestal makes of
/// them, first written by the binary of that commit. See its README.md.
final class CompatibilityTests: XCTestCase {
    private static let fixtures = Fixture.url("compat-0.5.0")

    /// Every frozen config, and each starter with configs/settings.json over
    /// it, as Home Manager writes `starter` and `settings`.
    static func configs() throws -> [(name: String, json: Data, data: URL)] {
        let files = try FileManager.default.contentsOfDirectory(at: fixtures.appendingPathComponent("configs"), includingPropertiesForKeys: nil)
        let settings = try AnyJSON.parse(Fixture.data("compat-0.5.0/configs/settings.json")).get()
        return try files.sorted { $0.path < $1.path }.flatMap { file -> [(name: String, json: Data, data: URL)] in
            let name = file.deletingPathExtension().lastPathComponent
            let own = fixtures.appendingPathComponent("data/\(name)")
            let data = FileManager.default.fileExists(atPath: own.path) ? own : fixtures.appendingPathComponent("data/shared")
            let config = (name: name, json: try Data(contentsOf: file), data: data)
            guard name.hasPrefix("starter-") else { return [config] }
            let merged = settingsMerged(try AnyJSON.parse(config.json).get(), settings)
            return [config, (name: name + "+settings", json: merged.canonicalData(), data: data)]
        }
    }

    /// `mergeSettings` of nix/hm-module.nix: unlike a layer, it keeps nulls.
    private static func settingsMerged(_ base: AnyJSON, _ over: AnyJSON) -> AnyJSON {
        guard case .object(let old) = base, case .object(let new) = over else { return over }
        return .object(old.merging(new, uniquingKeysWith: settingsMerged))
    }

    func testFrozenConfigsKeepTheirMeaning() throws {
        let directory = try makeTemporaryDirectory()
        for (name, json, data) in try Self.configs() {
            let config = directory.appendingPathComponent(name + ".json")
            try json.write(to: config)
            let vestal: Vestal
            if let binary = ProcessInfo.processInfo.environment["VESTAL_COMPAT_BINARY"] {
                vestal = .binary(binary, config: config, data: data)
            } else {
                vestal = try .thisCode(config: config, data: data)
            }
            try assertGolden(try report(vestal), "compat-0.5.0/expected/\(name).txt")
        }
    }

    /// The weather cards of the starters and the defaults, which took the
    /// paths of their `fields` from each file in 0.5.0, under what users write
    /// over them.
    func testWeatherFieldsOverStartersAndDefaults() throws {
        let configs = Self.fixtures.appendingPathComponent("configs")
        let card = #""mine": { "type": "weatherCard", "source": "weather", "fields": { "temp": ".current_condition[0].temp_F" } }"#
        let changes: [(widgets: String, texts: [String])] = [
            (#""weather": { "units": "imperial", "fields": { "temp": ".current_condition[0].temp_F" } }"#, ["64°F", "7:16", "19:24"]),
            (#""weather": { "fields": { "sunrise": null, "sunset": null } }"#, ["18°C"]),
            (card, ["18°C", "7:16", "19:24", "64°C"]),
        ]
        for starter in ["agentops", "default", "focus", "markets", "media", nil] {
            let old = configs.appendingPathComponent(starter.map { "starter-\($0).json" } ?? "config-md-builtin-defaults.json")
            let new = starter.map { Fixture.repository("Resources/starters/\($0)/config.json") }
            for change in changes {
                let settings = json(#"{ "widgets": { \#(change.widgets) }, "views": { "main": { "children": ["weather", "mine"] } } }"#)
                func cards(_ base: AnyJSON) throws -> [RenderNode] {
                    let loaded = ConfigLoader.load(data: Self.settingsMerged(base, settings).canonicalData(), platform: .linux, otherPlatforms: false)
                    let root = try FixtureRender(loaded, data: Self.fixtures.appendingPathComponent("data/shared"), view: "main", allowErrors: true).render().root
                    return ["main/weather", "main/mine"].compactMap(root.node(withId:))
                }
                let now = try cards(new.map { try AnyJSON.parse(Data(contentsOf: $0)).get() } ?? json(#"{ "version": 1 }"#))
                XCTAssertEqual(now, try cards(AnyJSON.parse(Data(contentsOf: old)).get()), "\(starter ?? "defaults") \(change.widgets)")
                var texts: [String] = []
                for card in now {
                    card.walk { if case .text(let text) = $0.content, text.text.first?.isNumber == true { texts.append(text.text) } }
                }
                XCTAssertEqual(texts, change.texts, "\(starter ?? "defaults") \(change.widgets)")
            }
        }
    }

    /// What vestal prints for one config.
    private struct Vestal {
        var check: (_ platform: String) throws -> AnyJSON
        /// `vestal sources` and `vestal print-config --expanded`.
        var sources: () throws -> AnyJSON
        var expanded: () throws -> AnyJSON
        var render: (_ view: String?) throws -> AnyJSON

        static func thisCode(config: URL, data: URL) throws -> Vestal {
            let loaded = ConfigLoader.load(path: config.path, platform: .linux)
            func json(_ text: String) throws -> AnyJSON { try AnyJSON.parse(Data(text.utf8)).get() }
            return Vestal(
                check: { try json(ConfigCommands.checkConfig([config.path, "--json", "--platform", $0]).stdout) },
                sources: { try json(SourceListing.jsonText(SourceListing.cached(config: loaded.config, cache: SnapshotCache(directory: "/nonexistent")))) },
                expanded: { loaded.expanded.tree },
                render: { try json(RenderCommands.jsonText(FixtureRender(loaded, data: data, view: $0, zone: "UTC", locale: "en_US@hours=h23").render())) })
        }

        static func binary(_ path: String, config: URL, data: URL) -> Vestal {
            func run(_ arguments: [String]) throws -> AnyJSON {
                let process = Process(), output = Pipe()
                process.executableURL = Fixture.repository("scripts/sandbox.sh")
                process.arguments = ["env", "TZ=UTC", "VESTAL_LOCALE=en_US@hours=h23", path] + arguments
                process.standardOutput = output
                try process.run()
                let text = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                return try AnyJSON.parse(text).get()
            }
            return Vestal(
                check: { try run(["check-config", config.path, "--json", "--platform", $0]) },
                sources: { try run(["sources", "--config", config.path, "--json"]) },
                expanded: { try run(["print-config", config.path, "--expanded"]) },
                render: { try run(["render", "--config", config.path, "--data", data.path, "--json",
                                   "--at", String(FixtureRender.at.timeIntervalSince1970)] + ($0.map { ["--view", $0] } ?? [])) })
        }
    }

    /// One line per finding, source and node.
    private func report(_ vestal: Vestal) throws -> String {
        var lines: [String] = []
        func line(_ indent: Int, _ object: [String: AnyJSON]) {
            lines.append(String(repeating: "  ", count: indent) + AnyJSON.object(object).canonicalText())
        }
        for platform in ["linux", "macos"] {
            var check = try XCTUnwrap(vestal.check(platform).objectValue)
            check["file"] = nil
            let findings = check.removeValue(forKey: "diagnostics")?.arrayValue ?? []
            lines.append("check-config --platform \(platform)")
            line(1, check)
            for finding in findings { line(1, try XCTUnwrap(finding.objectValue)) }
        }

        lines.append("sources")
        let definitions = try vestal.expanded().objectValue?["sources"]?.objectValue ?? [:]
        for source in try XCTUnwrap(vestal.sources().arrayValue) {
            var source = try XCTUnwrap(source.objectValue)
            source["definition"] = definitions[source["name"]?.stringValue ?? ""]
            line(1, source)
        }

        func node(_ value: AnyJSON, _ indent: Int, nameColumn: Bool = false) throws {
            var object = try XCTUnwrap(value.objectValue)
            let children = object.removeValue(forKey: "children")?.arrayValue ?? []
            let id = object["id"]?.stringValue ?? ""
            // As wide as the longest host, which may be this machine.
            if nameColumn, object["minWidth"] != nil { object["minWidth"] = .string("<w>") }
            line(indent, object)
            let rows = children.contains { $0.objectValue?["id"]?.stringValue == "\(id)/@\(LocalHost.shortName)" }
            for child in children {
                try node(child, indent + 1, nameColumn: rows || nameColumn)
            }
        }
        var views: [String?] = [nil]
        while let view = views.popLast() {
            var snapshot = try XCTUnwrap(vestal.render(view).objectValue)
            let root = try XCTUnwrap(snapshot.removeValue(forKey: "root"))
            if view == nil {
                views = (snapshot["views"]?.arrayValue ?? []).compactMap { $0.objectValue?["name"]?.stringValue }
                    .filter { $0 != snapshot["view"]?.stringValue }.sorted(by: >)
            }
            lines.append("render --view \(snapshot["view"]?.stringValue ?? "")")
            line(1, snapshot)
            try node(root, 1)
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
