import Foundation
@testable import VestalCore
import XCTest

/// Not a check: writes what the text goldens leave out, for
/// scripts/render-snapshots.sh to compare before and after a change. For each
/// page of every sample (the starters are samples), recipe, frozen 0.5.0
/// config and file in examples/, under $VESTAL_SNAPSHOTS:
///
///   <config>/<view>.json         the render model
///   <config>/<view>.clicks.txt   what each click and key does, in the words
///                                of `press --dry-run`, also inside popups
///   <config>/<view>.popups.json  every popup they open
final class RenderSnapshotTests: XCTestCase {
    func testWriteSnapshots() throws {
        guard let out = ProcessInfo.processInfo.environment["VESTAL_SNAPSHOTS"] else {
            throw XCTSkip("scripts/render-snapshots.sh runs this")
        }
        for sample in SampleTests.library.samples {
            try write(out + "/samples/" + sample.name) { try FixtureRender(sample, view: $0) }
        }
        for recipe in DocsCommand.recipes {
            let config = Fixture.repository("examples/showcase/\(recipe.name).json")
            let data = try recipeData(recipe.name)
            try write(out + "/recipes/" + recipe.name) { try FixtureRender(config, data: data, view: $0) }
        }
        for file in try FileManager.default.contentsOfDirectory(atPath: Fixture.repository("examples").path) where file.hasSuffix(".json") {
            let data = Fixture.url(file == "charts.json" ? "charts" : "full")
            try write(out + "/examples/" + file.dropLast(5)) { try FixtureRender(Fixture.example(file), data: data, view: $0) }
        }
        let directory = try makeTemporaryDirectory()
        for (name, json, data) in try CompatibilityTests.configs() {
            let config = directory.appendingPathComponent(name + ".json")
            try json.write(to: config)
            try write(out + "/compat-0.5.0/" + name) { try FixtureRender(config, data: data, view: $0) }
        }
    }

    private func write(_ directory: String, _ make: (_ view: String?) throws -> FixtureRender) throws {
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        for view in try make(nil).session.model.viewNames {
            var page = Page(try make(view))
            guard page.snapshot.view == view else { continue }  // turned off by `enabled`
            page.explore(after: [])
            for (suffix, text) in [("json", try Self.pretty(page.snapshot)),
                                   ("clicks.txt", page.lines.joined(separator: "\n") + "\n"),
                                   ("popups.json", try Self.pretty(page.popups))] {
                // The same text from any checkout.
                let text = text.replacingOccurrences(of: Fixture.repository("").path, with: "<repository>")
                try Data(text.utf8).write(to: URL(fileURLWithPath: "\(directory)/\(view).\(suffix)"))
            }
        }
    }

    private static func pretty<T: Encodable>(_ value: T) throws -> String {
        let encoder = RenderJSON.encoder
        encoder.outputFormatting.insert(.prettyPrinted)
        return String(decoding: try encoder.encode(value), as: UTF8.self) + "\n"
    }

    /// One view, and everything a click or a key on it does.
    private struct Page {
        enum Step: Hashable {
            case click(String), key(String)

            var name: String {
                switch self {
                case .click(let id): return "click \(id)"
                case .key(let key): return "key \(key)"
                }
            }
        }

        struct Popup: Encodable {
            var popup: RenderPopup?
            var diagnostics: [RenderDiagnostic]
        }

        let render: FixtureRender
        let snapshot: RenderSnapshot
        var lines: [String] = []
        var popups: [String: Popup] = [:]

        init(_ render: FixtureRender) {
            self.render = render
            snapshot = render.render()
        }

        /// The page after `steps`, from its start.
        @discardableResult
        private func replay(_ steps: [Step]) -> (effects: [RenderActionEffect], snapshot: RenderSnapshot) {
            let session = render.session
            session.closePopup()
            session.setView(snapshot.view)
            var last = session.render(data: render.data, now: render.now, changed: [])
            var effects: [RenderActionEffect] = []
            for step in steps {
                switch step {
                case .click(let id): effects = session.invoke(id, data: render.data, now: render.now)
                case .key(let key): effects = session.key(key, data: render.data, now: render.now)
                }
                last = session.render(data: render.data, now: render.now, changed: [])
            }
            return (effects, last)
        }

        /// Every click and key possible after `steps`, which opened a popup
        /// (none: on the page itself). A key that clicks a node is one line.
        mutating func explore(after steps: [Step]) {
            replay(steps)
            let session = render.session
            let inPopup = !steps.isEmpty
            let widgetKeys = session.widgetKeys.filter { !inPopup || $0.value.hasPrefix("popup") }
            let nodes = session.actions.keys.filter { !inPopup || $0.hasPrefix("popup") }
            // A popup leaves the page's own keys as they are.
            var others: [String] = []
            if !inPopup {
                others += session.model.keys.keys
                others += session.model.views[session.view]?.keys.keys.map { $0 } ?? []
                others += session.viewInfos.compactMap(\.key)
                others += ["tab", "shift+tab", "left", "right"]
            }
            let keys = Set(others.map(RenderKeyMap.normalize)).subtracting(widgetKeys.keys)
                .filter { session.binding(for: $0) != nil }
            let place = steps.map { $0.name + " > " }.joined()
            for (key, id) in widgetKeys.sorted(by: { $0.key < $1.key }) { lines.append("\(place)key \(key): click \(id)") }
            for step in nodes.sorted().map(Step.click) + keys.sorted().map(Step.key) {
                let (effects, after) = replay(steps + [step])
                let words = effects.map { effect -> String in
                    var text = PressCommand.describe(effect, session: session, popupBefore: inPopup)
                    if case .run(_, _, _, _, let value?, _) = effect { text += " with \(value.canonicalText())" }
                    return text
                }
                lines.append(place + step.name + ": " + (words.isEmpty ? "nothing" : words.joined(separator: "; ")))
                guard after.popup != nil, !steps.contains(step) else { continue }
                popups[place + step.name] = Popup(popup: after.popup, diagnostics: after.diagnostics)
                explore(after: steps + [step])
            }
        }
    }
}
