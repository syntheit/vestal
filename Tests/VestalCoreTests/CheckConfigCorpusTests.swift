import Foundation
@testable import VestalCore
import XCTest

/// What `check-config --json` finds, on both platforms, in every shipped and
/// frozen config and in about 300 frozen ones with a mistake put in. Records
/// today's findings, good or bad, so that a change to the checks shows all of
/// its effects: `VESTAL_UPDATE_GOLDENS=1` rewrites the file, `git diff` lists
/// them.
final class CheckConfigCorpusTests: XCTestCase {
    func testFindings() throws {
        var lines: [String] = []
        for (name, config) in try Self.shipped() + Self.mutated() {
            lines.append("# " + name)
            let linux = try findings(config, .linux).sorted(), macos = try findings(config, .macos).sorted()
            if linux == macos {
                lines += linux
            } else {
                lines += linux.map { "linux " + $0 } + macos.map { "macos " + $0 }
            }
        }
        try assertGolden(lines.joined(separator: "\n") + "\n", "check-config.golden.txt")
    }

    private func findings(_ config: Data, _ platform: ConfigPlatform) throws -> [String] {
        let output = ConfigCommands.checkConfig(["--json", "--platform", platform.rawValue, "-"], environment: [:], home: "/nowhere",
                                                stdin: { config })
        let found = try XCTUnwrap(json(output.stdout).objectValue?["diagnostics"]?.arrayValue)
        // Which fonts and variables there are depends on the machine.
        let machine: [AnyJSON] = [.string("unknown-font"), .string("unset-variable")]
        return found.filter { !machine.contains($0.objectValue?["code"] ?? .null) }.map { $0.canonicalText() }
    }

    // MARK: The configs

    static func shipped() throws -> [(name: String, json: Data)] {
        let samples = try SampleTests.library.samples.map { ("samples/" + $0.name, try Data(contentsOf: URL(fileURLWithPath: $0.configPath))) }
        let recipes = try DocsCommand.recipes.map { ("recipes/" + $0.name, Data(try XCTUnwrap(RecipeTests.jsonBlocks($0.text).first).text.utf8)) }
        let examples = try ["charts.json", "full-keyvalue.json", "full.json"].map { ("examples/" + $0, try Data(contentsOf: Fixture.example($0))) }
        return samples + recipes + examples + (try CompatibilityTests.configs().map { ("compat-0.5.0/" + $0.name, $0.json) })
    }

    /// Six copies of each frozen config with one mistake each, always the
    /// same ones. In every second one the widgets are written in the views.
    static func mutated() throws -> [(name: String, json: Data)] {
        var random = Random()
        return try CompatibilityTests.configs().flatMap { name, json, _ -> [(name: String, json: Data)] in
            let config = try AnyJSON.parse(json).get()
            return (0..<6).map { index in
                let base = index % 2 == 0 ? config : inlined(config)
                let places = places(in: base)
                let place = places[random.next(places.count)]
                let (what, changed) = mistake(place, &random)
                let title = "\(name)\(index % 2 == 0 ? "" : ", inline"): \(what)"
                return (title, change(base, place.path[...], to: changed).canonicalData())
            }
        }
    }

    private typealias Place = (path: [String], value: AnyJSON)

    private struct Random {
        var state: UInt64 = 1

        mutating func next(_ count: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(count))
        }
    }

    /// `config` with the widgets its views list by name written there.
    private static func inlined(_ config: AnyJSON) -> AnyJSON {
        let widgets = config.objectValue?["widgets"]?.objectValue ?? [:]
        func inline(_ value: AnyJSON, _ path: [String]) -> AnyJSON {
            switch value {
            case .string(let name) where path.count == 4 && path[0] == "views" && ["children", "order"].contains(path[2]):
                return widgets[name] ?? value
            case .object(let members):
                return .object(Dictionary(uniqueKeysWithValues: members.map { ($0, inline($1, path + [$0])) }))
            case .array(let items):
                return .array(items.enumerated().map { inline($1, path + [String($0)]) })
            default:
                return value
            }
        }
        return inline(config, [])
    }

    private static func places(in value: AnyJSON, _ path: [String] = []) -> [Place] {
        let own = path.isEmpty ? [] : [(path, value)]
        switch value {
        case .object(let members):
            return own + members.sorted { $0.key < $1.key }.flatMap { places(in: $0.value, path + [$0.key]) }
        case .array(let items):
            return own + items.enumerated().flatMap { places(in: $1, path + [String($0)]) }
        default:
            return own
        }
    }

    /// Something wrong for `place`; the path that `change` gives it is the same, but for a misspelled key.
    private static func mistake(_ place: Place, _ random: inout Random) -> (String, (key: String, value: AnyJSON)?) {
        let key = place.path.last!, pointer = "/" + place.path.joined(separator: "/")
        let isItem = Int(key) != nil
        switch random.next(4) {
        case 0 where !isItem && key.count > 1:
            let misspelled = String(key.dropLast(2)) + String(key.suffix(1))
            return ("\(pointer) is \"\(misspelled)\"", (misspelled, place.value))
        case 1:
            return ("no \(pointer)", nil)
        case 2 where place.value.stringValue != nil:
            let text = place.value.stringValue! + "x"
            return ("\(pointer) = \(AnyJSON.string(text).canonicalText())", (key, .string(text)))
        default:
            let others: [AnyJSON] = [.null, .string("x"), .int(-1), .bool(true), .array([]), .object([:]), .object(["expr": .string("1 |")])]
                .filter { $0.kindDescription != place.value.kindDescription }
            let value = others[random.next(others.count)]
            return ("\(pointer) = \(value.canonicalText())", (key, value))
        }
    }

    private static func change(_ value: AnyJSON, _ path: ArraySlice<String>, to new: (key: String, value: AnyJSON)?) -> AnyJSON {
        let key = path.first!, rest = path.dropFirst()
        switch value {
        case .object(var members):
            let old = members.removeValue(forKey: key)
            if !rest.isEmpty { members[key] = old.map { change($0, rest, to: new) } } else if let new { members[new.key] = new.value }
            return .object(members)
        case .array(var items):
            let index = Int(key)!
            if !rest.isEmpty { items[index] = change(items[index], rest, to: new) } else if let new { items[index] = new.value } else { items.remove(at: index) }
            return .array(items)
        default:
            return value
        }
    }
}
