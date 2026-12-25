import Foundation
@testable import VestalCore
import XCTest

/// No number from a config, fetched data or an expression ends vestal.
final class NumberTests: XCTestCase {
    private static let bad: [AnyJSON] = [.double(1e30), .double(-1e30), .double(1e19), .int(1_000_000_000), .string("nan")]

    func testConversions() {
        XCTAssertEqual(Int(clamping: 1e30, to: 1...100), 100)
        XCTAssertEqual(Int(clamping: -.infinity, to: 1...100), 1)
        XCTAssertEqual(Int(clamping: 7.9, to: 1...100), 7)
        XCTAssertEqual(Int(clamping: .nan, to: -5...5), 0)
        XCTAssertEqual(Int(clamping: .nan, to: 1...5), 1)
        XCTAssertEqual(Int(clamping: 1e19, to: .min ... .max), .max)
        XCTAssertEqual(Int(clamping: -1e19, to: .min ... .max), .min)
        XCTAssertEqual(Int(fitting: -7.9), -7)
        for number in [Double.nan, .infinity, 1e19, -1e19, 9_223_372_036_854_775_808] { XCTAssertNil(Int(fitting: number)) }
    }

    /// Every sample, and the popups it opens, with each bad value in place of
    /// all numbers: of its data, then of its config.
    func testEverySampleSurvivesBadNumbers() throws {
        let samples = SampleTests.library.samples, root = try makeTemporaryDirectory()
        DispatchQueue.concurrentPerform(iterations: samples.count) { index in
            do {
                try renderWithBadNumbers(samples[index], in: root)
            } catch {
                XCTFail("\(samples[index].name): \(error)")
            }
        }
    }

    private func renderWithBadNumbers(_ sample: Sample, in root: URL) throws {
        let config = try read(URL(fileURLWithPath: sample.configPath)), loaded = ConfigLoader.load(path: sample.configPath)
        let data = URL(fileURLWithPath: sample.dataPath)
        let files = (try? FileManager.default.contentsOfDirectory(at: data, includingPropertiesForKeys: nil)) ?? []
        let sources = try files.filter { $0.pathExtension == "json" }.map { ($0.lastPathComponent, try read($0)) }
        for (index, value) in Self.bad.enumerated() {
            let directory = root.appendingPathComponent("\(sample.name)-\(index)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for file in files where file.pathExtension != "json" {
                try FileManager.default.copyItem(at: file, to: directory.appendingPathComponent(file.lastPathComponent))
            }
            for (name, json) in sources {
                try write(Self.replaced(json, value), directory.appendingPathComponent(name))
            }
            try render(sample, loaded, data: directory)

            var members = try XCTUnwrap(Self.replaced(config, value).objectValue)
            members["version"] = .int(1)
            let changed = directory.appendingPathComponent("config.json")
            try write(.object(members), changed)
            _ = ConfigCommands.checkConfig([changed.path])
            try render(sample, ConfigLoader.load(path: changed.path), data: data)
        }
    }

    private func read(_ file: URL) throws -> AnyJSON {
        try XCTUnwrap(AnyJSON.decode(try Data(contentsOf: file)), file.path)
    }

    /// Not `Data.write`, which waits for the disk: a minute for all of them.
    private func write(_ json: AnyJSON, _ file: URL) throws {
        XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: nil))
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: json.canonicalData())
        try handle.close()
    }

    private func render(_ sample: Sample, _ loaded: LoadedConfig, data: URL) throws {
        let page = try FixtureRender(loaded, data: data, at: try XCTUnwrap(sample.atDate), allowErrors: true)
        let snapshot = page.render()
        _ = RenderText.tree(snapshot)
        _ = RenderText.picture(snapshot)
        XCTAssertNoThrow(try RenderJSON.encoder.encode(snapshot), sample.name)
        for id in page.session.actions.keys.sorted() {
            for effect in page.session.invoke(id, data: page.data, now: page.now) {
                _ = PressCommand.describe(effect, session: page.session, popupBefore: false)
            }
            guard page.session.popup != nil else { continue }
            XCTAssertNoThrow(try RenderJSON.encoder.encode(page.render()), "\(sample.name) \(id)")
            page.session.closePopup()
        }
    }

    /// `json` with `value` for every number.
    private static func replaced(_ json: AnyJSON, _ value: AnyJSON) -> AnyJSON {
        switch json {
        case .int, .double: return value
        case .array(let items): return .array(items.map { replaced($0, value) })
        case .object(let members): return .object(members.mapValues { replaced($0, value) })
        default: return json
        }
    }

    func testLayoutLimits() throws {
        XCTAssertEqual(ViewSpec(name: "v", json: ["layout": .string("grid"), "columns": .int(1_000_000_000)]).columns, 100)
        func node(_ widget: String) throws -> RenderNode {
            let directory = try makeTemporaryDirectory()
            let file = directory.appendingPathComponent("config.json")
            try Data(#"{"version": 1, "widgets": {"w": \#(widget)}, "views": {"main": {"children": ["w"]}}}"#.utf8).write(to: file)
            let snapshot = try FixtureRender(file, data: directory).render()
            return try XCTUnwrap(snapshot.root.children.first, widget)
        }
        let three = #"[{"type": "text", "text": "a", "span": 1e30}, "b", "c"]"#
        guard case .grid(let grid) = try node(#"{"type": "grid", "columns": 1e9, "children": \#(three)}"#).content else { return XCTFail() }
        XCTAssertEqual(grid.columns.count, 100)
        XCTAssertEqual(grid.children.first?.span, 100)
        guard case .text(let text) = try node(#"{"type": "text", "text": "a", "lines": 1e30, "style": {"weight": 1e30, "size": "nan"}}"#).content
        else { return XCTFail() }
        XCTAssertEqual(text.lines, 10_000)
        XCTAssertEqual(text.weight, 1000)
        XCTAssertEqual(text.size, 13)
        for (limit, rows) in [("1e30", 3), ("2", 2), ("-0.5", 3), ("-1", 3), ("-1e30", 3)] {
            let list = #"{"type": "list", "items": [1, 2, 3], "limit": \#(limit), "row": {"type": "text", "text": "a"}}"#
            XCTAssertEqual(try node(list).children.count, rows, limit)
        }
    }

    func testThemeColorsAndFiles() throws {
        XCTAssertEqual(Backgrounds.fps(.double(1e30)), 60)
        XCTAssertEqual(Backgrounds.fps(.double(-1e30)), 1)
        XCTAssertNil(RenderPalette(theme: nil).resolve("accent@nan"))
        XCTAssertNil(RenderPalette(theme: nil).resolve("#ffffff@inf"))
        let directory = try makeTemporaryDirectory()
        let config = directory.appendingPathComponent("config.json")
        try Data(#"{"version": 1, "widgets": {"clock": {"type": "text", "text": "a", "style": {"color": "accent@nan"}}}}"#.utf8).write(to: config)
        XCTAssertTrue(ConfigCommands.checkConfig(["--json", config.path]).stdout.contains("unknown-color"))

        let lock = #"{"locks": {"root": "root", "nodes": {"root": {"inputs": {"n": "n"}}, "n": {"locked": {"type": "github", "lastModified": 1e30}}}}}"#
        let inputs = FlakeInputs.parse(try XCTUnwrap(AnyJSON.decode(Data(lock.utf8))))
        XCTAssertEqual(inputs.map(\.name), ["n"])
        XCTAssertNil(inputs.first?.lastModified)

        XCTAssertNil(FeedParser.FeedDate.rfc822("1 Jan 9223372036854775807 00:00:00 GMT"))
        XCTAssertEqual(AsyncData.cleanTime("9223372036854775807:00 PM"), "9223372036854775807:00 PM")
        XCTAssertNil(Format.sunContext(sunrise: "9223372036854775807:00", sunset: "18:00", now: VestalFunctionsTests.now))
    }

    /// A cache file from a broken clock.
    func testAHugeFetchTime() throws {
        for time in ["1e300", "-1e300"] {
            let directory = try makeTemporaryDirectory()
            let cache = SnapshotCache(directory: directory.path)
            try Data(#"{"data": "e30=", "fetchedAt": \#(time)}"#.utf8).write(to: URL(fileURLWithPath: cache.path(for: "s")))
            let entry = try XCTUnwrap(cache.load("s"))
            let now = VestalFunctionsTests.now
            let meta = SourceMeta(name: "s", snapshot: entry.snapshot, refresh: 60, now: now)
            XCTAssertEqual(meta.json.objectValue?["fetchedAt"], .null)
            _ = CLI.age(now.timeIntervalSince(try XCTUnwrap(entry.snapshot.fetchedAt)))
        }
    }

    // MARK: Expressions

    private static let functions: JQFunctions = {
        var functions = JQFunctions()
        VestalFunctions.register(into: &functions)
        return functions
    }()

    private func run(_ expression: String, _ input: JQValue = .null) throws -> [JQValue] {
        try JQExpression(expression, functions: Self.functions, limits: JQLimits(maxSteps: 2_000))
            .run(input: input, context: JQEvalContext(now: VestalFunctionsTests.now, timeZone: VestalFunctionsTests.utc))
    }

    /// Every function, with each bad value as its input and as all its
    /// arguments, then with ordinary inputs.
    func testEveryFunctionSurvivesBadNumbers() throws {
        let bad = ["nan", "infinite", "-infinite", "1e300", "-1e300", "1e19", "\"nan\"", "\"\(String(repeating: "9", count: 30))\"",
                   "\"\(Int.max):00 PM\"", "[1e15,0,1,0,0,0,0,0]", "[nan]"]
        let inputs = ["1", "\"accent\"", "[1,2]", "{\"a\":1}"]
        guard case .array(let builtins)? = try run("builtins").first else { return XCTFail() }
        let names = Set(builtins.compactMap(\.stringValue)).union(VestalFunctions.signatures)
        XCTAssertGreaterThan(names.count, 200)
        for name in names.sorted() {
            let parts = name.split(separator: "/")
            let arity = try XCTUnwrap(Int(parts[1]))
            for value in bad {
                let call = String(parts[0]) + (arity == 0 ? "" : "(" + Array(repeating: value, count: arity).joined(separator: "; ") + ")")
                for input in arity == 0 ? [value] : [value] + inputs { _ = try? run("\(input) | \(call)") }
            }
        }
    }

    func testExpressions() throws {
        XCTAssertEqual(try run("[1,2] | del(.[nan])"), [.array([.number(1), .number(2)])])
        XCTAssertEqual(try run("[1,2,3] | del(.[nan], .[0])"), [.array([.number(2), .number(3)])])
        XCTAssertEqual(try run("[1,2,3] | del(.[-0.5], .[-1.5])"), [.array([.number(1), .number(2)])])
        XCTAssertEqual(try run("[1,2] | has(0.5, -0.5, 1.9, 2, -1, nan)").map(\.boolValue), [true, true, true, false, false, false])
        XCTAssertEqual(try run("ldexp(1; nan), jn(nan; 1), yn(nan; 1), scalbln(1; nan) | isnan").map(\.boolValue), [true, true, true, true])
        XCTAssertEqual(try run("[2026,8,27,0,0,0,0,0] | strftime(\"%s\")"), [.string("1790467200")])
        XCTAssertThrowsError(try run("\"99999999999999999999\" | strptime(\"%s\")"))
    }

    /// A number that doesn't fit an Int prints in full, never clamped.
    func testLegacyFormats() {
        for format in [nil, "int", "integer"] {
            XCTAssertEqual(AsyncData.formatValue(1e21, format: format), "1000000000000000000000")
            XCTAssertEqual(AsyncData.formatValue(-1e21, format: format), "-1000000000000000000000")
        }
        for format in ["int", "integer", "decimal", "%.2f"] {
            XCTAssertEqual(AsyncData.formatValue("nan", format: format), "nan")
            XCTAssertEqual(AsyncData.formatValue("inf", format: format), "inf")
        }
        XCTAssertEqual(AsyncData.formatValue(1e21, format: "decimal"), "1000000000000000000000.00")
        XCTAssertEqual(AsyncData.formatValue(12.7, format: "int"), "12")
        XCTAssertEqual(AsyncData.formatValue(12.0, format: nil), "12")
    }
}
