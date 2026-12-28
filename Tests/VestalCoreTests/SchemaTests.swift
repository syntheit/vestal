import Foundation
import VestalCore
import XCTest

/// The SchemaRegistry, and `vestal schema` built from it.
final class SchemaTests: XCTestCase {
    // MARK: Registry

    /// The key tables Config and the validator read: v0.3's, plus the v0.4
    /// source keys.
    func testKeyTablesAreUnchanged() {
        let common: Set<String> = ["refresh", "when", "transform", "history", "maxAge", "cache"]
        XCTAssertEqual(SourceConfig.keysByType, [
            "http": common.union(["url", "also", "parse", "method", "headers", "body", "timeout"]),
            "command": common.union(["argv", "timeout", "parse", "env"]),
            "calendar": common.union(["days", "includePast", "remind", "calendars", "ics", "caldav", "thunderbird", "timeout"]),
            "file": common.union(["path", "parse", "watch"]),
            "system": common.union(["disks", "interfaces", "processes"]),
            "media": common.union(["player"]),
            "claude": common.union(["argv", "path", "fiveHourLimit", "weeklyLimit", "backend"]),
            "codex": common.union(["argv"]),
            "astro": common.union(["latitude", "longitude"]),
            "flake": common.union(["path", "behind", "headers", "argv", "timeout"]),
            "timer": common.union(["focus", "shortBreak", "longBreak", "rounds", "task", "autoStart", "notify"]),
        ])
        XCTAssertEqual(SourceConfig.aliases, ["eventkit": "calendar"])
        XCTAssertEqual(OriginalWidgets.keysByType, [
            "clock": ["worldClocks"],
            "systemBar": ["show", "privacy"],
            "media": ["player", "hideWhenOff"],
            "agendaList": ["source", "maxEvents", "title"],
            "systemHealth": ["hosts", "provider", "title"],
            "keyValueList": ["source", "items", "title"],
            "weatherCard": ["source", "fields", "units", "title"],
            "claudeUsage": ["path", "fiveHourLimit", "weeklyLimit"],
        ])
        XCTAssertEqual(OriginalWidgets.aliases, ["spotify": "media"])
        XCTAssertEqual(SchemaRegistry.topLevel.keyNames, ["$schema", "version", "hotkey", "gesture", "theme", "hour12", "sources", "widgets", "views", "secrets",
                                                         "defaultView", "pages", "keys", "templates", "functions", "platform"])
        XCTAssertEqual(SchemaRegistry.shape("history").keyNames, ["value", "size", "every"])
        XCTAssertEqual(SchemaRegistry.shape("secret").keyNames, ["file", "env", "command"])
        XCTAssertEqual(SchemaRegistry.shape("theme").keyNames, ["palette", "background", "dim", "backdrop", "blur", "backgroundFPS", "backgroundResolution", "palettes", "colors", "typeface", "fonts", "font", "scale", "density", "icons"])
        XCTAssertEqual(SchemaRegistry.shape("view").keyNames, ["order", "layout", "children", "title", "key", "enabled", "columns", "gap",
                                                               "align", "padding", "maxWidth", "keys"])
        XCTAssertEqual(SchemaRegistry.shape("worldClock").keyNames, ["label", "tz"])
        XCTAssertEqual(SchemaRegistry.shape("privacy").keyNames, ["command", "stateFile"])
        XCTAssertEqual(SchemaRegistry.shape("host").keyNames, ["name", "url", "source", "key", "interval"])
        XCTAssertEqual(SchemaRegistry.shape("item").keyNames, ["label", "source", "match", "pick", "picks", "format"])
        XCTAssertEqual(SchemaRegistry.shape("picks").keyNames, ["buy", "sell"])
        XCTAssertEqual(SchemaRegistry.shape("weatherFields").keyNames, ["location", "region", "condition", "temp", "sunrise", "sunset"])
    }

    /// Every key the decoder reads (what the synthesized encoders write for
    /// fully populated values) is declared, and nothing else.
    func testRegistryMatchesTheDecoder() throws {
        func keys<T: Encodable>(_ value: T) throws -> Set<String> {
            let data = try JSONEncoder().encode(value)
            return Set(try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any]).keys)
        }
        var source = SourceConfig(
            type: "command", url: "u", argv: ["a"], env: [:], calendars: [], transform: ".", history: [:], maxAge: "1h",
            headers: [:], body: .null, path: "p", disks: [], interfaces: [], player: [], ics: [], thunderbird: "", backend: "auto", caldav: [], processes: 1,
            latitude: 1, longitude: 2, behind: true, also: [],
            includePast: true, remind: "5m", focus: "25m", shortBreak: "5m", longBreak: "15m", rounds: 4, task: "t", autoStart: true, notify: false)
        source.watch = true
        // The v0.3 Claude options are declared (accepted, then ignored) but
        // not decoded.
        let sourceKeys = Set(SchemaRegistry.sourceTypes.flatMap(\.keyNames)).union(["type"])
            .subtracting(["fiveHourLimit", "weeklyLimit"])
        XCTAssertEqual(try keys(source), sourceKeys)
        // The render engine reads the other theme keys from the expanded tree.
        XCTAssertEqual(try keys(ThemeConfig()), ["palette", "background"])
    }

    /// A source of each type decodes with the registry's defaults.
    func testSourceDefaultsMatchTheDecoder() throws {
        // Absent, these decode to nil, and their reader fills in the default.
        let filledLater: Set = ["backend", "argv", "includePast", "watch", "behind", "focus", "shortBreak", "longBreak", "rounds",
                                "autoStart", "notify"]
        for type in SchemaRegistry.sourceTypes {
            let decoded = try JSONDecoder().decode(SourceConfig.self, from: Data(#"{"type": "\#(type.name)"}"#.utf8))
            let encoded = try JSONDecoder().decode(AnyJSON.self, from: JSONEncoder().encode(decoded)).objectValue ?? [:]
            for key in type.keys {
                guard let value = key.defaultValue else { continue }
                XCTAssertEqual(encoded[key.name], filledLater.contains(key.name) ? nil : value, "\(type.name).\(key.name)")
            }
        }
        // What the readers fill in.
        let timer = try XCTUnwrap(SchemaRegistry.sourceTypes.first { $0.name == "timer" }).keys
        var written = Dictionary(uniqueKeysWithValues: timer.compactMap { key in key.defaultValue.map { (key.name, $0) } })
        written["type"] = .string("timer")
        let full = try JSONDecoder().decode(SourceConfig.self, from: Data(AnyJSON.object(written).canonicalText().utf8))
        XCTAssertEqual(TimerSettings(full), TimerSettings(SourceConfig(type: "timer")))
        for key in SchemaRegistry.sourceTypes.flatMap(\.keys) where ["includePast", "watch", "behind"].contains(key.name) {
            XCTAssertEqual(key.defaultValue, .bool(false), "\(key.name): its reader asks for true")
        }
    }

    func testEveryKeyIsDocumented() {
        var all: [(String, SchemaKey)] = []
        for shape in SchemaRegistry.shapes { all += shape.keys.map { ("\(shape.name).\($0.name)", $0) } }
        for type in SchemaRegistry.sourceTypes + SchemaRegistry.widgetTypes {
            all += type.keys.map { ("\(type.name).\($0.name)", $0) }
        }
        for (name, key) in all {
            XCTAssertFalse(key.description.isEmpty, name)
            XCTAssertFalse(key.examples.isEmpty, name)
            XCTAssertNil(key.description.range(of: #"Default [^:]|Default: .*\. [A-Z]"#, options: .regularExpression),
                         "\(name): the docs' table takes what follows \"Default: \"")
            if case .map(.shape(let shape)) = key.type { XCTAssertNotNil(SchemaRegistry.shapes.first { $0.name == shape }, name) }
            if case .shape(let shape) = key.type { XCTAssertNotNil(SchemaRegistry.shapes.first { $0.name == shape }, name) }
            if case .list(.shape(let shape)) = key.type { XCTAssertNotNil(SchemaRegistry.shapes.first { $0.name == shape }, name) }
        }
        // Titles and labels are text.
        XCTAssertEqual(SchemaRegistry.widgetTypes.first { $0.name == "agendaList" }?.keys.first { $0.name == "title" }?.kind, .text)
        XCTAssertEqual(SchemaRegistry.shape("item").key("label")?.kind, .text)
        XCTAssertEqual(SchemaRegistry.shape("theme").key("palette")?.kind, .literal)
        XCTAssertEqual(SchemaRegistry.aliases(SchemaRegistry.widgetTypes)["spotify"], "media")
    }

    // MARK: vestal schema

    /// docs/vestal.schema.json is what `vestal schema` prints. After a
    /// registry change: `vestal schema --out docs/vestal.schema.json`.
    func testCommittedSchemaIsCurrent() throws {
        let committed = try String(contentsOf: Fixture.repository("docs/vestal.schema.json"), encoding: .utf8)
        XCTAssertEqual(committed, ConfigSchema.text, "docs/vestal.schema.json is stale: run `vestal schema --out docs/vestal.schema.json`")
    }

    func testSchemaShape() throws {
        let schema = try XCTUnwrap(ConfigSchema.document.objectValue)
        XCTAssertEqual(schema["$schema"], .string("https://json-schema.org/draft/2020-12/schema"))
        XCTAssertEqual(schema["$id"], .string("urn:vestal:config:1"))
        XCTAssertEqual(schema["additionalProperties"], .bool(false))
        let defs = try XCTUnwrap(schema["$defs"]?.objectValue)
        let widget = try XCTUnwrap(defs["widget"]?.objectValue?["oneOf"]?.arrayValue)
        let refs = widget.compactMap { $0.objectValue?["$ref"]?.stringValue }
        XCTAssertEqual(refs, (SchemaRegistry.allWidgetTypes.map(\.name).sorted() + ["template", "override"]).map { "#/$defs/widget.\($0)" })
        for type in ["stack", "row", "grid", "list", "table", "switch", "text", "icon", "progress", "gauge", "sparkline",
                     "keyValue", "divider", "spacer", "bars", "stackedBar", "heatmap", "timeline", "image", "section", "stat", "badge",
                     "claudeItem", "hostDetail", "aiWindow", "aiUsage"] {
            XCTAssertNotNil(defs["widget.\(type)"], type)
        }
        // Common fields on every type, v0.3 presets included; computed literals take {"expr"}.
        XCTAssertEqual(defs["widget.clock"]?.objectValue?["properties"]?.objectValue?["when"],
                       .object(["$ref": .string("#/$defs/widgetCommon/properties/when")]))
        XCTAssertEqual(defs["widget.text"]?.objectValue?["properties"]?.objectValue?["value"]?.objectValue?["x-vestal-kind"], .string("expr"))
        XCTAssertEqual(defs["widget.text"]?.objectValue?["properties"]?.objectValue?["text"]?.objectValue?["x-vestal-kind"], .string("text"))
        XCTAssertNotNil(defs["computed"])
        XCTAssertNotNil(defs["source.foyer"])
        let media = try XCTUnwrap(defs["widget.media"]?.objectValue)
        XCTAssertEqual(media["required"], .array([.string("type")]))
        XCTAssertEqual(media["properties"]?.objectValue?["type"]?.objectValue?["enum"], .array([.string("media"), .string("spotify")]))
        let sources = try XCTUnwrap(defs["source"]?.objectValue?["oneOf"]?.arrayValue)
        XCTAssertEqual(sources.count, SchemaRegistry.allSourceTypes.count + 1, "every source type and foyer, and the override")
        // A list element replaces the lower layer's list, so it can require its keys.
        XCTAssertEqual(defs["worldClock"]?.objectValue?["required"], .array([.string("label"), .string("tz")]))
        XCTAssertNil(defs["theme"]?.objectValue?["required"])
        // null deletes a lower layer's key, except in a list, where the merge
        // keeps it and the decoder drops the element.
        func type(_ def: String, _ key: String) -> AnyJSON? {
            defs[def]?.objectValue?["properties"]?.objectValue?[key]?.objectValue?["type"]
        }
        XCTAssertEqual(type("theme", "palette"), .array([.string("string"), .string("null")]))
        XCTAssertEqual(type("worldClock", "label"), .string("string"))
        XCTAssertEqual(type("picks", "buy"), .string("string"), "inside an item, inside a list")
        XCTAssertTrue(ConfigSchema.listElementShapes.isSuperset(of: ["worldClock", "host", "item", "picks", "tableColumn", "keyValueItem"]))
        let version = try XCTUnwrap(schema["properties"]?.objectValue?["version"]?.objectValue)
        XCTAssertEqual(version["minimum"], .int(1))
        XCTAssertEqual(version["maximum"], .int(1))

        // Every property is annotated, there or where it refers to.
        func check(_ properties: AnyJSON?, _ place: String) {
            for (name, property) in properties?.objectValue ?? [:] {
                var p = property.objectValue ?? [:]
                if p.count == 1, case .string(let ref)? = p["$ref"] {
                    let path = ref.split(separator: "/").map(String.init)
                    p = defs[path[2]]?.objectValue?["properties"]?.objectValue?[path[4]]?.objectValue ?? [:]
                }
                XCTAssertNotNil(p["description"], "\(place).\(name)")
                XCTAssertNotNil(p["examples"], "\(place).\(name)")
                XCTAssertNotNil(p["x-vestal-kind"], "\(place).\(name)")
            }
        }
        check(schema["properties"], "top")
        for (name, def) in defs { check(def.objectValue?["properties"], name) }
    }

    func testSchemaCommand() throws {
        let printed = ConfigCommands.schema([])
        XCTAssertEqual(printed, ConfigCommands.Output(status: 0, stdout: ConfigSchema.text))
        let dir = try makeTemporaryDirectory()
        let out = dir.appendingPathComponent("s.json").path
        XCTAssertEqual(ConfigCommands.schema(["--out", out]), ConfigCommands.Output(status: 0))
        XCTAssertEqual(try String(contentsOfFile: out, encoding: .utf8), ConfigSchema.text)
        XCTAssertEqual(ConfigCommands.schema(["extra"]).status, 2)
        XCTAssertEqual(ConfigCommands.schema(["--bogus"]).status, 2)
        XCTAssertEqual(ConfigCommands.schema(["--config", dir.appendingPathComponent("missing.json").path]).status, 1)
        XCTAssertEqual(ConfigCommands.schema(["--config", Fixture.example("full.json").path]).stdout, ConfigSchema.text,
                       "a config without templates adds none")
    }
}
