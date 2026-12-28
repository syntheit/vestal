import Foundation
@testable import VestalCore
import XCTest

/// check-config on v0.4 configs: expressions, widget types, views, keys,
/// functions, colors and icons.
final class CheckConfigV04Tests: XCTestCase {
    private func find(_ all: [ConfigDiagnostic], _ pointer: String, code: String? = nil) -> ConfigDiagnostic? {
        all.first { $0.pointer == pointer && (code == nil || $0.code == code) }
    }

    // MARK: Examples stay clean

    func testExamplesAndDefaultsHaveNoErrorsOrWarnings() throws {
        for platform in ConfigPlatform.allCases {
            for name in ["full.json", "full-keyvalue.json", "charts.json"] {
                let loaded = ConfigLoader.load(path: Fixture.example(name).path, platform: platform)
                XCTAssertEqual(loaded.warnings, [], "\(name) on \(platform)")
                let output = ConfigCommands.checkConfig([Fixture.example(name).path, "--json", "--strict", "--platform", platform.rawValue])
                XCTAssertEqual(output.status, 0, "\(name): \(output.stdout)")
            }
            XCTAssertEqual(ConfigLoader.load(path: nil, platform: platform).warnings, [])
        }
    }

    func testBuiltinTemplateBodiesCheckClean() {
        let problems = ConfigChecks.builtinTemplateProblems()
        XCTAssertEqual(problems, [], problems.map { "\($0.path): \($0.message)" }.joined(separator: "\n"))
    }

    func testComputedWidgetsInAPopupAreReported() {
        let all = diagnose(#"""
            { "templates": { "box": { "params": { "body": { "type": "widgets" }, "title": { "type": "string" } },
                                      "widget": { "type": "stack", "children": { "param": "body" } } } },
              "widgets": {
                "a": { "type": "text", "text": "a", "action": { "popup": { "type": "stack", "children": { "expr": "[\"clock\"]" } } } },
                "b": { "type": "text", "text": "b", "action": { "popup": { "type": "box", "title": { "expr": ".t" }, "body": { "expr": "[]" } } } } } }
            """#)
        XCTAssertEqual(all.map(\.pointer), ["/widgets/a/action/popup/children", "/widgets/b/action/popup/body"])
        XCTAssertEqual(all.map(\.severity), [.warning, .warning])
    }

    // MARK: Expressions (3g)

    /// The documented example.
    func testUnknownFunctionWithSuggestionAndOffset() throws {
        let all = diagnose(#"{"widgets": {"cpu": {"type": "text", "source": "system", "value": ".cpu.percent | rond"}}}"#)
        let d = try XCTUnwrap(find(all, "/widgets/cpu/value"))
        XCTAssertEqual(d.severity, .error)
        XCTAssertEqual(d.code, "expr-unknown-function")
        XCTAssertEqual(d.suggestions.first, "round")
        XCTAssertEqual(d.json.objectValue?["exprOffset"], .int(15))
        XCTAssertEqual(d.json.objectValue?["suggestion"], .string("round"))
    }

    func testTextHolesReportOffsetsInTheWholeField() throws {
        let all = diagnose(#"{"widgets": {"t": {"type": "text", "text": "CPU {{ .x | rnd }}"}}}"#)
        let d = try XCTUnwrap(find(all, "/widgets/t/text"))
        XCTAssertEqual(d.code, "expr-unknown-function")
        XCTAssertEqual(d.json.objectValue?["exprOffset"], .int(12), "the hole's expression starts at 7, rnd at 5 inside it")
    }

    func testSyntaxErrorsAndUnclosedHoles() {
        let all = diagnose(#"{"widgets": {"a": {"type": "text", "value": ".x |"}, "b": {"type": "text", "text": "x {{ .y"}}}"#)
        XCTAssertEqual(find(all, "/widgets/a/value")?.code, "expr-syntax")
        XCTAssertEqual(find(all, "/widgets/b/text")?.code, "expr-syntax")
    }

    func testVariablesInScope() {
        let all = diagnose(#"""
        {"widgets": {
          "ok": {"type": "stack", "vars": {"a": "1", "b": "$a + 1"}, "children": [
            {"type": "text", "text": "{{ $b }} {{ $sources.system.host }} {{ $tz }} {{ $widget }}"}]},
          "bad": {"type": "text", "text": "{{ $nope }}"},
          "row": {"type": "list", "items": "[1]", "rowId": "$index", "row": {"type": "text", "text": "{{ $item }} {{ $index }}"},
                  "filter": "$item > 0"},
          "sec": {"type": "text", "text": "{{ $secrets.token }}"}
        }}
        """#)
        XCTAssertNil(find(all, "/widgets/ok/vars/b"))
        XCTAssertNil(find(all, "/widgets/ok/children/0/text"))
        XCTAssertEqual(find(all, "/widgets/bad/text")?.code, "expr-unknown-variable")
        XCTAssertNil(find(all, "/widgets/row/row/text"))
        XCTAssertNil(find(all, "/widgets/row/rowId"))
        XCTAssertEqual(find(all, "/widgets/row/filter")?.code, "expr-unknown-variable", "$item only in rows")
        XCTAssertEqual(find(all, "/widgets/sec/text")?.code, "expr-unknown-variable", "$secrets only in sources")
    }

    func testReservedNamesAsVars() {
        let all = diagnose(#"{"widgets": {"w": {"type": "text", "vars": {"data": "1"}, "text": "x"}}}"#)
        XCTAssertEqual(find(all, "/widgets/w/vars/data")?.severity, .error)
    }

    func testLegacyPathSuggestsTheJqForm() throws {
        let all = diagnose(#"{"widgets": {"r": {"type": "text", "value": "rates.BRL"}}}"#)
        let d = try XCTUnwrap(find(all, "/widgets/r/value"))
        XCTAssertEqual(d.suggestions.first, ".rates.BRL")
        // dot path fields stay paths (full.json's picks are checked clean above).
    }

    /// `vestal status` and the log print no second line for the did-you-mean.
    func testRuntimeWarningsCarryTheSuggestion() {
        for (value, warning) in [
            ("rates.EUR", #"unknown function 'rates' in expression at 0; did you mean ".rates.EUR"?"#),
            ("foo-bar.baz", #"unknown function 'foo' in expression at 0; did you mean "."foo-bar".baz"?"#),
            ("rates.2x", #"unexpected number 0.2 in expression at 5; did you mean ".rates."2x""?"#),
            (".cpu | rond", #"unknown function 'rond' in expression at 7; did you mean "round"?"#),
        ] {
            let config = #"{"widgets": {"r": {"type": "text", "value": "\#(value)"}}}"#
            XCTAssertEqual(ConfigLoader.load(data: Data(config.utf8)).runtimeWarnings, ["widgets.r.value: " + warning])
        }
    }

    func testSourceExpressions() {
        let all = diagnose(#"""
        {"secrets": {"t": {"env": "T"}},
         "sources": {
          "a": {"type": "http", "url": "https://x.example/?k={{ $secrets.t }}", "transform": ".items | lenght"},
          "b": {"type": "http", "url": "https://x.example/{{ $nope }}", "history": {"p": {"value": ".x |"}}}
        }}
        """#)
        XCTAssertNil(find(all, "/sources/a/url"))
        XCTAssertEqual(find(all, "/sources/a/transform")?.code, "expr-unknown-function")
        XCTAssertEqual(find(all, "/sources/b/url")?.code, "expr-unknown-variable")
        XCTAssertEqual(find(all, "/sources/b/history/p/value")?.code, "expr-syntax")
    }

    func testUndefinedSecrets() throws {
        let all = diagnose(#"""
        {"secrets": {"token": {"env": "T"}},
         "templates": {"api": {"params": {"q": {"type": "text"}},
                               "source": {"type": "http", "url": "https://x.example/{{ $q }}/{{ $secrets.tokne }}"}}},
         "sources": {
          "a": {"type": "http", "url": "https://x.example/{{ $secrets.toekn | @uri }}", "headers": {"X": "{{ $secrets.token }}"}},
          "b": {"type": "http", "url": "https://x.example", "method": "POST", "body": {"auth": ["{{ $secrets.gihtub }}"]}},
          "c": {"type": "command", "argv": ["x"], "env": {"T": "{{ \"a\" + $secrets.github }}"}}},
         "widgets": {"w": {"type": "text", "text": "x", "source": {"type": "file", "path": "{{ $secrets.zzzzzz }}"}}}}
        """#).filter { $0.code == "unknown-secret" }
        XCTAssertEqual(Set(all.map(\.pointer)), ["/sources/a/url", "/sources/b/body/auth/0", "/templates/api/source/url", "/widgets/w/source/path"])
        XCTAssertTrue(all.allSatisfy { $0.severity == .error })
        XCTAssertEqual(find(all, "/sources/a/url")?.message, "no secret named \"toekn\" (define it under \"secrets\")")
        XCTAssertEqual(find(all, "/sources/a/url")?.suggestions, ["token"])
        XCTAssertEqual(find(all, "/sources/b/body/auth/0")?.suggestions, ["github"], "the built-in one too")
    }

    func testUndefinedSecretsOfTemplateInstances() {
        let all = diagnose(#"""
        {"secrets": {"healthchecks": {"env": "T"}},
         "templates": {
          "lab": {"params": {"key": {"type": "text", "default": "{{ $secrets.dflt }}"}, "base": {"type": "string"}},
                  "source": {"type": "http", "url": "{{ $base }}", "headers": {"X": {"param": "key"}}}},
          "house": {"params": {"url": {"type": "string"}},
                    "widget": {"type": "text", "text": "x", "source": {"type": "haStates", "url": {"param": "url"}}}}},
         "sources": {
          "ha": {"type": "haStates", "url": "http://ha.example:8123"},
          "hc": {"type": "healthchecks", "key": "{{ $secrets.helthchecks }}"},
          "ok": {"type": "healthchecks", "key": "{{ $secrets.healthchecks }}"},
          "down": {"type": "aria2", "auth": "token:{{ $secrets.aira2 }}"},
          "mine": {"type": "lab", "base": "https://x.example", "key": "{{ $secrets.mine }}"}},
         "widgets": {
          "inline": {"type": "text", "text": "x", "source": {"type": "healthchecks", "key": "{{ $secrets.inlin }}"}},
          "home": {"type": "homeAssistant", "entities": []},
          "homeToo": {"type": "homeAssistant", "entities": [], "source": "ok"},
          "reviews": {"type": "reviewQueue"}},
         "views": {"main": {"children": ["inline", "home", "homeToo", "reviews"]}}}
        """#).filter { $0.code == "unknown-secret" }
        XCTAssertEqual(all.map(\.pointer).sorted(), [
            "/sources/down/auth", "/sources/ha", "/sources/hc/key", "/sources/mine/key", "/templates/house/widget/source",
            "/templates/lab/params/key/default", "/widgets/home", "/widgets/inline/source/key",
        ], "each once")
        XCTAssertEqual(find(all, "/sources/ha")?.message, "no secret named \"homeAssistant\" (define it under \"secrets\")")
        XCTAssertEqual(find(all, "/sources/hc/key")?.suggestions, ["healthchecks"])
        XCTAssertTrue(diagnose(#"{"secrets": {"homeAssistant": {"env": "T"}}, "sources": {"ha": {"type": "haStates", "url": "http://ha.example"}}}"#).isEmpty)
    }

    func testSourceTemplateParametersAreCheckedAsTheyAreUsed() {
        let templates = #"""
        "templates": {
          "dps": {"params": {"prog": {"type": "string", "default": "docker"}, "format": {"type": "string", "default": "{{json .}}"}},
                  "source": {"type": "command", "argv": ["{{ $prog }}", "ps", "--format", "{{ $format }}"]}},
          "get": {"params": {"host": {"type": "string", "default": "h.example"},
                             "line": {"type": "text", "default": "http://{{ $host }}/x"}},
                  "source": {"type": "http", "url": {"param": "line"}}},
          "outer": {"params": {"at": {"type": "text", "default": "http://{{ $host }}/z"}, "raw": {"type": "string"}},
                    "source": {"type": "get", "line": {"param": "at"}, "host": {"param": "raw"}}}}
        """#
        XCTAssertEqual(diagnose(#"""
        {\#(templates),
         "sources": {
          "a": {"type": "dps"},
          "b": {"type": "dps", "format": "{{ .Names }} {{ $secrets.x }}"},
          "c": {"type": "get"},
          "d": {"type": "get", "line": "ftp://{{ $host }}/y"},
          "e": {"type": "outer", "raw": "{{json .}}"}}}
        """#).map { "\($0.pointer) \($0.message)" }, [])
        XCTAssertEqual(diagnose(#"""
        {\#(templates),
         "sources": {
          "a": {"type": "get", "line": "http://{{ $hots }}/{{ $secrets.nope }}"},
          "b": {"type": "outer", "at": "{{ $secrets.nope }}", "raw": "x"}}}
        """#).map { "\($0.pointer) \($0.code ?? "")" }.sorted(), [
            "/sources/a/line expr-unknown-variable", "/sources/a/line unknown-secret", "/sources/b/at unknown-secret",
        ])
    }

    func testAFlakesHeadersCountOnlyWithBehind() {
        func codes(_ behind: String) -> [String?] {
            diagnose(#"{"sources": {"f": {"type": "flake", "path": "~/x", \#(behind) "headers": {"Authorization": "{{ $secrets.nope }}"}}}}"#).map(\.code)
        }
        XCTAssertEqual(codes(""), [])
        XCTAssertEqual(codes(#""behind": false,"#), [])
        XCTAssertEqual(codes(#""behind": true,"#), ["unknown-secret"])
    }

    func testUnsetVariablesAreNotedOnce() {
        let all = diagnose(#"""
        {"sources": {
          "a": {"type": "http", "url": "https://x.example/{{ $env.VESTAL_TEST_UNSET }}/{{ $env.PATH | @uri }}"},
          "b": {"type": "http", "url": "https://y.example/{{ $env.VESTAL_TEST_UNSET }}"}}}
        """#)
        XCTAssertEqual(all.map(\.code), ["unset-variable"])
        XCTAssertEqual(all.map(\.severity), [.info])
        XCTAssertEqual(all.map(\.pointer), ["/sources/a/url"])
    }

    func testUserTemplateBodies() {
        let all = diagnose(#"""
        {"templates": {"metric": {
          "params": {"label": {"type": "text"}, "v": {"type": "expr"}, "warn": {"type": "number", "default": 70}},
          "widget": {"type": "progress", "label": {"param": "label"}, "value": {"param": "v"},
                     "color": {"expr": "$value | step([[0, \"good\"], [$warn, \"warn\"], [$bad, \"bad\"]])"}}}}}
        """#)
        XCTAssertEqual(find(all, "/templates/metric/widget/color/expr")?.code, "expr-unknown-variable", "$bad isn't a parameter")
        XCTAssertEqual(all.filter { $0.severity == .error }.count, 1, all.map(\.message).joined(separator: "\n"))
    }

    // MARK: Model

    func testUnknownTypesAreErrorsWithSuggestions() throws {
        let all = diagnose(#"{"widgets": {"g": {"type": "guage", "value": ".x"}}}"#)
        let d = try XCTUnwrap(find(all, "/widgets/g/type"))
        XCTAssertEqual(d.severity, .error)
        XCTAssertEqual(d.code, "unknown-type")
        XCTAssertEqual(d.suggestions.first, "gauge")
        XCTAssertEqual(all.filter { $0.pointer == "/widgets/g/type" }.count, 1, "reported once")
    }

    func testUnknownKeysOfPrimitives() throws {
        let all = diagnose(#"{"widgets": {"t": {"type": "text", "txt": "x", "when": "true"}}}"#)
        let d = try XCTUnwrap(find(all, "/widgets/t/txt"))
        XCTAssertEqual(d.severity, .warning)
        XCTAssertEqual(d.suggestions.first, "text")
        XCTAssertNil(find(all, "/widgets/t/when"), "common fields are known")
    }

    func testV03TypesTakeCommonFields() {
        let all = diagnose(#"{"widgets": {"clock": {"type": "clock", "when": "true", "spaceBefore": 4}}}"#)
        XCTAssertEqual(all.filter { $0.severity != .info }, [])
    }

    func testViewsDefaultViewAndKeys() {
        let all = diagnose(#"""
        {"defaultView": "fcus",
         "keys": {"escape": {"hide": true}, "r": {"refresh": "*"}, "ctrl+": {"hide": true}},
         "widgets": {"w": {"type": "text", "text": "x", "action": {"open": "a", "copy": "b"}, "key": "alt+i"}},
         "views": {"main": {"children": ["w", "missing"], "key": "1"}, "focus": {"children": ["w"], "order": ["w"]}}}
        """#)
        XCTAssertEqual(find(all, "/defaultView")?.code, "unknown-view")
        XCTAssertEqual(find(all, "/defaultView")?.suggestions, ["focus"])
        XCTAssertEqual(find(all, "/keys/escape")?.code, "key-conflict")
        XCTAssertEqual(find(all, "/keys/ctrl+")?.code, "invalid-key")
        XCTAssertNil(find(all, "/keys/r"))
        XCTAssertEqual(find(all, "/widgets/w/key")?.code, "key-conflict")
        XCTAssertNotNil(find(all, "/widgets/w/action"), "one action key per object")
        XCTAssertEqual(find(all, "/views/main/children/1")?.code, "unknown-widget")
        XCTAssertEqual(find(all, "/views/focus/order")?.severity, .warning, "both children and order")
        XCTAssertNil(find(all, "/views/main/order"), "the defaults' order under the user's children is ignored")
    }

    func testFunctions() {
        let all = diagnose(#"{"functions": {"num": ".state | tonumber? // null", "round": ".", "Bad": "1", "a": "b", "b": "a"}}"#)
        XCTAssertNil(find(all, "/functions/num"))
        XCTAssertNotNil(find(all, "/functions/round"))
        XCTAssertNotNil(find(all, "/functions/Bad"))
        XCTAssertEqual(find(all, "/functions/a")?.code, "expr-cycle")
        let ok = diagnose(#"{"functions": {"num": ".state | tonumber"}, "widgets": {"t": {"type": "text", "value": ".x | num"}}}"#)
        XCTAssertNil(find(ok, "/widgets/t/value"), "user functions compile in expressions")
    }

    func testColoursAndIcons() {
        let all = diagnose(#"""
        {"theme": {"colors": {"brand": "#e01e5a", "glass": "#abcd"}},
         "widgets": {
          "d": {"type": "text", "text": "x", "color": "#abcd"},
          "a": {"type": "text", "text": "x", "color": "brnad", "icon": "cpuu"},
          "b": {"type": "icon", "name": "cpu", "color": "brand@0.5", "background": {"steps": [[0, "good"], [50, "nope"]]}},
          "c": {"type": "icon", "name": "sf:hourglass"}
        }}
        """#)
        XCTAssertEqual(find(all, "/widgets/a/color")?.code, "unknown-color")
        XCTAssertEqual(find(all, "/widgets/a/color")?.suggestions.first, "brand")
        XCTAssertEqual(find(all, "/widgets/a/icon")?.code, "unknown-icon")
        XCTAssertNil(find(all, "/widgets/b/color"))
        XCTAssertNil(find(all, "/widgets/d/color"))
        XCTAssertNil(find(all, "/theme/colors"))
        XCTAssertEqual(find(all, "/widgets/b/background/steps/1/1")?.code, "unknown-color")
        XCTAssertEqual(find(all, "/widgets/c/name")?.code, "platform-only")
        let mac = diagnose(#"{"widgets": {"c": {"type": "icon", "name": "sf:hourglass"}}}"#, platform: .macos)
        XCTAssertNil(find(mac, "/widgets/c/name"))
    }

    func testSourceTemplatesAreSourceTypes() {
        let all = diagnose(#"{"sources": {"h": {"type": "foyer", "url": "https://x.example", "refresh": "5s"}}}"#)
        XCTAssertEqual(all.filter { $0.severity != .info }, [])
    }

    // MARK: Schema with the config's templates

    func testSchemaConfigAddsUserTemplates() throws {
        let dir = try makeTemporaryDirectory()
        let path = dir.appendingPathComponent("c.json").path
        try Data(#"{"templates": {"metric": {"params": {"label": {"type": "text", "required": true}}, "widget": {"type": "text", "text": {"param": "label"}}}}}"#.utf8)
            .write(to: URL(fileURLWithPath: path))
        let output = ConfigCommands.schema(["--config", path])
        XCTAssertEqual(output.status, 0)
        let schema = try XCTUnwrap(AnyJSON.decode(Data(output.stdout.utf8))?.objectValue)
        let defs = try XCTUnwrap(schema["$defs"]?.objectValue)
        let metric = try XCTUnwrap(defs["widget.metric"]?.objectValue)
        XCTAssertNotNil(metric["properties"]?.objectValue?["label"])
        XCTAssertNotNil(metric["properties"]?.objectValue?["when"], "common fields")
        let refs = defs["widget"]?.objectValue?["oneOf"]?.arrayValue?.compactMap { $0.objectValue?["$ref"]?.stringValue } ?? []
        XCTAssertTrue(refs.contains("#/$defs/widget.metric"))
    }
}
