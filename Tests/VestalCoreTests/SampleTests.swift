import XCTest
import VestalCore

/// Every preset ships a sample (Resources/samples, docs/reference/samples.md),
/// and every sample checks and renders clean with no screen.
final class SampleTests: XCTestCase {
    static var directory: String { Fixture.repository("Resources/samples").path }

    static let library = SampleLibrary.load(directory)

    func testEverySampleParses() {
        let loaded = Self.library
        XCTAssertEqual(loaded.problems, [])
        XCTAssertGreaterThan(loaded.samples.count, 20)
        XCTAssertEqual(Set(loaded.samples.map(\.name)).count, loaded.samples.count)
    }

    func testEveryUserFacingPresetHasASample() {
        XCTAssertEqual(SampleLibrary.missing(in: Self.library.samples), [], "every new preset must ship a sample (docs/reference/samples.md)")
    }

    func testHelpersAreBuiltinsAndHaveNoSample() {
        let names = Set(Self.library.samples.compactMap(\.preset))
        for helper in SampleLibrary.helpers {
            XCTAssertFalse(SampleLibrary.userFacingPresets.contains(helper), helper)
            XCTAssertFalse(names.contains(helper), "\(helper) is a helper: cover it through the preset that uses it")
        }
        XCTAssertTrue(SampleLibrary.userFacingPresets.contains("section"))
    }

    func testDefaultAndFullDashboardsAreSamples() throws {
        let samples = Self.library.samples
        let full = try XCTUnwrap(samples.first { $0.name == "dashboard-full" })
        XCTAssertEqual(try String(contentsOfFile: full.configPath, encoding: .utf8),
                       try String(contentsOf: Fixture.repository("examples/full.json"), encoding: .utf8),
                       "dashboard-full is examples/full.json")
        let standard = try XCTUnwrap(samples.first { $0.name == "dashboard-default" })
        XCTAssertEqual(standard.kind, "dashboard")
    }

    /// Each checks without errors, draws something with no diagnostics, and
    /// draws what Fixtures/samples/<name>.txt says.
    func testEverySampleRendersItsGolden() throws {
        for sample in Self.library.samples {
            let checked = ConfigCommands.checkConfig([sample.configPath])
            XCTAssertEqual(checked.status, 0, "\(sample.name): \(checked.stdout)\(checked.stderr)")
            let snapshot = try FixtureRender(sample).render()
            XCTAssertEqual(snapshot.diagnostics, [], sample.name)
            XCTAssertFalse(RenderText.picture(snapshot).allSatisfy(\.isWhitespace), "\(sample.name) renders nothing")
            try assertGolden(RenderText.tree(snapshot), "samples/\(sample.name).txt")
        }
        let goldens = try FileManager.default.contentsOfDirectory(atPath: Fixture.url("samples").path)
        XCTAssertEqual(goldens.sorted(), Self.library.samples.map { $0.name + ".txt" }.sorted(), "one golden per sample")
    }

    /// Each preset with only the parameters it requires, on its sample's data.
    func testEveryPresetRendersWithOnlyItsRequiredParameters() throws {
        let required = TemplateRegistry.standard.builtins.mapValues { Set($0.params.values.filter(\.required).map(\.name) + ["type"]) }
        func bare(_ json: AnyJSON, _ preset: String) -> AnyJSON {
            switch json {
            case .array(let items): return .array(items.map { bare($0, preset) })
            case .object(var members):
                if members["type"]?.stringValue == preset { members = members.filter { required[preset]!.contains($0.key) } }
                return .object(members.mapValues { bare($0, preset) })
            default: return json
            }
        }
        for sample in Self.library.samples {
            guard let preset = sample.preset else { continue }
            let config = try AnyJSON.parse(Data(contentsOf: URL(fileURLWithPath: sample.configPath))).get()
            let loaded = ConfigLoader.load(data: bare(config, preset).canonicalData(), platform: .linux, otherPlatforms: false)
            let snapshot = try FixtureRender(loaded, data: URL(fileURLWithPath: sample.dataPath)).render()
            XCTAssertEqual(snapshot.diagnostics, [], sample.name)
        }
    }

    /// Every key a sample draws, as a key cap or before a headline, is the one that works.
    func testKeysDrawnAreTheKeysBound() throws {
        var drawn: [String: Int] = [:]
        for sample in Self.library.samples {
            for view in RenderConfigModel(loaded: ConfigLoader.load(path: sample.configPath)).viewNames {
                let render = try FixtureRender(sample, view: view)
                render.render().root.walk { node in
                    guard node.action else { return }
                    for child in node.children {
                        guard case .text(let hint) = child.content, !hint.text.isEmpty,
                              child.background == "track" || child.id == node.id + "/0" && child.id.contains("/headlines/") else { continue }
                        XCTAssertEqual(render.session.binding(for: hint.text)?.id, node.id, "\(sample.name) \(view) \(hint.text)")
                        drawn[sample.name, default: 0] += 1
                    }
                }
            }
        }
        for name in ["headlines", "todoFile", "focusTimer", "nextMeeting"] { XCTAssertGreaterThan(drawn[name] ?? 0, 1, name) }
    }

    // MARK: vestal gallery

    func testGalleryWithoutAScreenValidatesAndWritesTheIndex() throws {
        let out = try makeTemporaryDirectory().path
        let result = GalleryCommand.run(["--out", out, "--only", "clock", "dashboard-default", "--samples", Self.directory],
                                        platform: SourcePlatform(), shoot: nil)
        XCTAssertEqual(result.status, 0, result.stderr)
        XCTAssertTrue(result.stderr.contains("not available"), result.stderr)
        let index = try XCTUnwrap(AnyJSON.decode(try Data(contentsOf: URL(fileURLWithPath: out + "/index.json"))))
        let samples = try XCTUnwrap(index.objectValue?["samples"]?.arrayValue)
        XCTAssertEqual(samples.count, 2)
        for sample in samples {
            let object = try XCTUnwrap(sample.objectValue)
            XCTAssertEqual(object["image"], .null)
            XCTAssertEqual(object["diagnostics"], .int(0), object["name"]?.stringValue ?? "")
            XCTAssertEqual(object["configErrors"], .int(0))
        }
        let readme = try String(contentsOfFile: out + "/README.md", encoding: .utf8)
        XCTAssertTrue(readme.contains("## Widgets") && readme.contains("## Dashboards"))
        XCTAssertTrue(readme.contains("`vestal gallery --only clock`"))
    }

    func testGalleryUsesTheShooter() throws {
        let out = try makeTemporaryDirectory().path
        var calls: [[String]] = []
        let result = GalleryCommand.run(["--out", out, "--only", "clock", "badge", "--scale", "1", "--samples", Self.directory],
                                        platform: SourcePlatform(),
                                        shoot: { arguments, environment in
                                            calls.append(arguments)
                                            XCTAssertEqual(environment["TZ"], "UTC")
                                            return (0, #"{"clipped":0,"truncated":1}"#, "")
                                        })
        XCTAssertEqual(result.status, 0, result.stderr)
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(Array(calls[0].prefix(2)), ["screenshot", out + "/badge.png"])
        XCTAssertTrue(calls[0].joined(separator: " ").contains("--size 680x80 --scale 1"), calls[0].joined(separator: " "))
        let index = try XCTUnwrap(AnyJSON.decode(try Data(contentsOf: URL(fileURLWithPath: out + "/index.json"))))
        let first = try XCTUnwrap(index.objectValue?["samples"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(first["image"], .string("badge.png"))
        XCTAssertEqual(first["truncated"], .int(1))
    }

    func testGalleryNoScreenStatusStopsDrawing() throws {
        let out = try makeTemporaryDirectory().path
        var calls = 0
        let result = GalleryCommand.run(["--out", out, "--only", "badge", "clock", "--samples", Self.directory], platform: SourcePlatform(),
                                        shoot: { _, _ in calls += 1; return (5, "", "needs Wayland") }, fixedSize: false)
        XCTAssertEqual(result.status, 0, result.stderr)
        XCTAssertEqual(calls, 1, "after exit 5 the rest are only checked")
        XCTAssertTrue(result.stderr.contains("needs Wayland"), result.stderr)
    }

    func testGalleryUsageAndUnknownSample() throws {
        XCTAssertEqual(GalleryCommand.run(["--scale", "0"], platform: SourcePlatform(), shoot: nil).status, 2)
        XCTAssertEqual(GalleryCommand.run(["--scale", "3"], platform: SourcePlatform(), shoot: nil, fixedSize: false).status, 2)
        XCTAssertEqual(GalleryCommand.run(["--only"], platform: SourcePlatform(), shoot: nil).status, 2)
        let unknown = GalleryCommand.run(["--only", "clok", "--samples", Self.directory, "--out", try makeTemporaryDirectory().path],
                                         platform: SourcePlatform(), shoot: nil)
        XCTAssertEqual(unknown.status, 4)
        XCTAssertTrue(unknown.stderr.contains("did you mean \"clock\""), unknown.stderr)
    }

    func testGalleryIsAKnownCommand() {
        XCTAssertEqual(CLI.parse(["gallery", "--only", "clock"]), .command(.gallery(["--only", "clock"])))
    }

    // MARK: docs

    func testPresetPagesNameTheirSample() {
        let clock = DocsCommand.text(of: "preset/clock") ?? ""
        XCTAssertTrue(clock.contains("vestal gallery --only clock clock-compact"), clock)
        let badge = DocsCommand.text(of: "preset/badge") ?? ""
        XCTAssertTrue(badge.contains("vestal gallery --only badge --out"), badge)
        XCTAssertFalse((DocsCommand.text(of: "preset/claudeItem") ?? "").contains("Its sample"))
        XCTAssertNotNil(DocsCommand.text(of: "samples"))
    }
}
