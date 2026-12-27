import Foundation
@testable import VestalCore
import XCTest

/// Templates, functions and palettes of a config named like a built-in one.
final class NewerNamesTests: XCTestCase {
    private let config = """
        { "templates": { "forecast": { "widget": { "type": "text", "text": "mine" } } },
          "functions": { "titlecase": "\\"mine: \\" + ." },
          "theme": { "palette": "tokyo-night", "palettes": { "tokyo-night": { "colors": { "accent": "#010203" } } } },
          "widgets": { "a": { "type": "forecast" }, "b": { "type": "text", "text": "{{ \\"x\\" | titlecase }}" } },
          "views": { "main": { "children": ["a", "b"] } } }
        """

    private func load() -> LoadedConfig { ConfigLoader.load(data: Data(config.utf8), platform: .linux) }

    private func texts(_ loaded: LoadedConfig, _ sources: [String: JQValue] = [:]) -> [String] {
        let model = RenderConfigModel(loaded: loaded)
        let snapshot = RenderSession(model: model).render(data: RenderData(sources: sources, names: model.sourceNames), now: Date())
        XCTAssertEqual(snapshot.diagnostics, [])
        var texts: [String] = []
        snapshot.root.walk { if case .text(let text) = $0.content { texts.append(text.text) } }
        return texts
    }

    /// Three built-in names stand in for ones that came after 0.5.0.
    func testAConfigsOwnWinOverNewerBuiltIns() {
        let before = NewerNames.current
        defer { NewerNames.current = before }
        NewerNames.current.templates.insert("forecast")
        NewerNames.current.functions.insert("titlecase")
        NewerNames.current.palettes.insert("tokyo-night")
        let loaded = load()
        XCTAssertEqual(loaded.warnings, [])
        XCTAssertEqual(loaded.notes.map(\.path).sorted(), ["functions.titlecase", "templates.forecast", "theme.palettes.tokyo-night"])
        XCTAssertEqual(Set(loaded.notes.map(\.code)), ["builtin-name"])
        XCTAssertEqual(texts(loaded), ["mine", "mine: x"])
        let palette = RenderPalette(theme: loaded.expanded.top["theme"])
        XCTAssertEqual(palette.problems, [])
        XCTAssertEqual(palette.colors["accent"], "#010203ff")
        XCTAssertEqual(palette.colors["good"], RenderPalette(theme: nil).colors["good"], "it extends the built-in one of its name")
    }

    /// `aiUsage` is made of vestal's `aiService`, whatever the config calls so.
    func testAPresetKeepsItsParts() {
        let loaded = ConfigLoader.load(data: Data("""
            { "templates": { "aiService": { "widget": { "type": "text", "text": "mine" } } },
              "widgets": { "a": { "type": "aiUsage", "show": ["claude"] }, "b": { "type": "aiService" } },
              "views": { "main": { "children": ["a", "b"] } } }
            """.utf8))
        XCTAssertEqual(loaded.warnings, [])
        XCTAssertEqual(texts(loaded, ["claude": ["weekly": ["percent": 14]]]), ["Claude", "wk", "14%", "mine"])
    }

    func testThoseOfShippedNamesAreStillErrors() {
        let loaded = ConfigLoader.load(data: Data("""
            { "templates": { "headlines": { "widget": { "type": "text", "text": "mine" } } }, "functions": { "titlecase": "1" } }
            """.utf8))
        XCTAssertEqual(loaded.warnings.map(\.path), ["functions.titlecase", "templates.headlines"])
        XCTAssertEqual(loaded.warnings.map(\.severity), [.error, .error])
        XCTAssertEqual(loaded.warnings.last?.code, "template-name")
        XCTAssertEqual(loaded.expanded.registry.lookup("headlines")?.builtin, true)
        XCTAssertEqual(RenderPalette(theme: load().expanded.top["theme"]).colors["accent"], RenderPalette(theme: nil).colors["accent"])
    }

    func testOnlyTheNewerTemplatesHaveASecondName() {
        let loaded = ConfigLoader.load(data: Data(#"{ "widgets": { "a": { "type": "_badge", "text": "hi" } } }"#.utf8))
        XCTAssertEqual(loaded.warnings.map(\.path), ["widgets.a.type"])
        XCTAssertNil(loaded.expanded.registry.lookup("_badge"))
        XCTAssertEqual(loaded.expanded.registry.lookup("_problems")?.builtin, true)
    }
}
