import Foundation
@testable import VestalCore
import XCTest

// Renders of config files from fixture data, and the golden files they are
// compared with.

/// A session on a config file and its fixture data, with the time zone, the
/// locale and the time fixed.
struct FixtureRender {
    /// 2026-09-27T17:03:22Z
    static let at = Date(timeIntervalSince1970: 1_790_528_602)

    let session: RenderSession
    let data: RenderData
    let now: Date

    init(_ loaded: LoadedConfig, data directory: URL, view: String? = nil, at now: Date = Self.at,
         zone: String = "America/Argentina/Buenos_Aires", locale: String = "en_US",
         file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertFalse(loaded.hasErrors, "\(loaded.warnings)", file: file, line: line)
        let model = RenderConfigModel(loaded: loaded)
        session = RenderSession(model: model, view: view)
        session.timeZone = try XCTUnwrap(TimeZone(identifier: zone))
        session.locale = Locale(identifier: locale)
        // Fixture data never reads the cache.
        data = RenderSources.load(
            model: model, view: session.view, mode: .fixtures(directory.path), platform: SourcePlatform(),
            cache: SnapshotCache(directory: "/nonexistent"), allowCommands: false, allowNetwork: false, timeout: 1, now: now)
        self.now = now
    }

    init(_ config: URL, data: URL, view: String? = nil, at now: Date = Self.at) throws {
        try self.init(ConfigLoader.load(path: config.path), data: data, view: view, at: now)
    }

    /// A sample as `vestal gallery` draws it: in UTC with a 24-hour clock.
    init(_ sample: Sample, view: String? = nil) throws {
        try self.init(ConfigLoader.load(path: sample.configPath), data: URL(fileURLWithPath: sample.dataPath), view: view,
                      at: try XCTUnwrap(sample.atDate), zone: "UTC", locale: "en_US@hours=h23")
    }

    func render() -> RenderSnapshot { session.render(data: data, now: now) }
}

extension XCTestCase {
    /// Fixtures/full with the files of a recipe's Fixtures/showcase/<recipe>
    /// over it, in a new directory.
    func recipeData(_ recipe: String?) throws -> URL {
        let directory = try makeTemporaryDirectory()
        for source in [Fixture.url("full")] + (recipe.map { [Fixture.url("showcase/\($0)")] } ?? [])
        where FileManager.default.fileExists(atPath: source.path) {
            for name in try FileManager.default.contentsOfDirectory(atPath: source.path) {
                let target = directory.appendingPathComponent(name)
                try? FileManager.default.removeItem(at: target)
                try FileManager.default.copyItem(at: source.appendingPathComponent(name), to: target)
            }
        }
        return directory
    }
}

/// Compares `text` with the file `Fixtures/<name>` and lists the lines that
/// differ. VESTAL_UPDATE_GOLDENS=1 writes the file instead (on Linux: the
/// dates are its ICU's, and masked when comparing).
func assertGolden(_ text: String, _ name: String, file: StaticString = #filePath, line: UInt = #line) throws {
    let text = hostMasked(text)
    let golden = Fixture.url(name)
    if ProcessInfo.processInfo.environment["VESTAL_UPDATE_GOLDENS"] == "1" {
        try Data(text.utf8).write(to: golden)
        return
    }
    let expected = clockMasked(hostMasked(String(decoding: try Data(contentsOf: golden), as: UTF8.self))).components(separatedBy: "\n")
    let changes = clockMasked(text).components(separatedBy: "\n").difference(from: expected)
    guard !changes.isEmpty else { return }
    let lines = changes.map { change -> (at: Int, text: String) in
        switch change {
        case .remove(let offset, let old, _): return (offset, "\(offset + 1) - \(old)")
        case .insert(let offset, let new, _): return (offset, "\(offset + 1) + \(new)")
        }
    }
    XCTFail("the render differs from Fixtures/\(name) (- expected, + now; VESTAL_UPDATE_GOLDENS=1 rewrites it):\n"
            + lines.sorted { $0.at < $1.at }.map(\.text).joined(separator: "\n"), file: file, line: line)
}

/// The default `systems` widget names its local host after this machine:
/// goldens say `<host>`, and `<w>` for the name column's width, which
/// follows the longest name.
private func hostMasked(_ text: String) -> String {
    let host = LocalHost.shortName
    let out = text.replacingOccurrences(of: "@\(host)]", with: "@<host>]")
        .replacingOccurrences(of: "@\(host)/", with: "@<host>/")
        .replacingOccurrences(of: "\"\(host)\"", with: "\"<host>\"")
    guard let width = try? NSRegularExpression(pattern: #"(text "<host>" [^\[\n]*)minWidth=[0-9.]+"#) else { return out }
    return width.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1minWidth=<w>")
}

/// The clock's texts come from ICU and differ between Foundation builds.
private func clockMasked(_ text: String) -> String {
    let out = text.replacingOccurrences(of: "Sunday, September 27, 2026", with: "<date>")
    guard let clock = try? NSRegularExpression(pattern: #""(0?2:03:22|14:03:22)""#) else { return out }
    return clock.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "\"<time>\"")
}
