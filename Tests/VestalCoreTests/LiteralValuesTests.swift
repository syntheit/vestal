import Foundation
@testable import VestalCore
import XCTest

/// check-config and the renderer agree on which literal values a field takes.
final class LiteralValuesTests: XCTestCase {
    private func load(_ widget: AnyJSON) -> LoadedConfig {
        ConfigLoader.load(data: Data(AnyJSON.object(["sources": .object(["s": .object(["type": .string("file"), "path": .string("/s")])]),
                                                     "widgets": .object(["w": widget])]).canonicalText().utf8), platform: .linux)
    }

    private func load(_ widget: String) -> LoadedConfig { load(AnyJSON.decode(Data(widget.utf8))!) }

    /// The widget drawn over `data`: its texts, and the problems.
    private func render(_ loaded: LoadedConfig, _ data: JQValue = .number(1_790_528_000)) -> (texts: [String], diagnostics: [RenderDiagnostic]) {
        let model = RenderConfigModel(loaded: loaded)
        let pass = RenderPass(model: model, data: RenderData(sources: ["s": data]), now: FixtureRender.at, view: "main",
                              timeZone: TimeZone(identifier: "UTC")!, locale: Locale(identifier: "en_US"))
        let child = pass.renderRootChild(.string("w"), index: 0)
        func texts(_ node: RenderNode) -> [String] {
            if case .text(let text) = node.content { return [text.text] }
            return node.children.flatMap(texts)
        }
        return (child.node.map(texts) ?? [], child.diagnostics)
    }

    // MARK: Format names

    /// Each name of the table, with the argument it needs.
    private let formats = VestalFunctions.formatNames.map {
        $0.replacingOccurrences(of: ":N", with: ":1").replacingOccurrences(of: "<pattern>", with: "HH:mm")
            .replacingOccurrences(of: "<skeleton>", with: "MMMd")
    }

    private func formatted(_ format: String) -> [String: String] {
        let format = AnyJSON.string(format).canonicalText()
        return [
            "text": #"{"type": "text", "source": "s", "value": ".", "format": \#(format)}"#,
            "stat": #"{"type": "stat", "source": "s", "value": ".", "format": \#(format)}"#,
            "table": #"{"type": "table", "source": "s", "items": "[.]", "header": false, "columns": [{"value": ".", "format": \#(format)}]}"#,
            "keyValueList": #"{"type": "keyValueList", "source": "s", "items": [{"label": "L", "pick": ".", "format": \#(format)}]}"#,
        ]
    }

    func testEveryFormatNameWorksEverywhere() throws {
        for format in formats {
            var shown: [String: String] = [:]
            for (widget, json) in formatted(format) {
                let loaded = load(json)
                XCTAssertEqual(loaded.warnings, [], json)
                let (texts, diagnostics) = render(loaded)
                XCTAssertEqual(diagnostics, [], json)
                shown[widget] = texts.last
            }
            XCTAssertEqual(shown.count, 4, "\(format): \(shown)")
            XCTAssertEqual(Set(shown.values).count, 1, "\(format): \(shown)")
        }
        XCTAssertEqual(render(load(formatted("%.2f")["text"]!)).texts, ["1790528000.00"])
        XCTAssertEqual(render(load(formatted("time:HH:mm")["table"]!)).texts, ["16:53"])
    }

    func testFormatNamesAreDocumented() throws {
        let prose = try XCTUnwrap(EmbeddedDocs.topics["functions"])
        for name in VestalFunctions.formatNames { XCTAssertTrue(prose.contains("`\(name)`"), name) }
    }
}
