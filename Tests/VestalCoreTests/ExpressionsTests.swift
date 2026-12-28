import Foundation
@testable import VestalCore
import XCTest

// Text templates, the expression environment (limits, user functions),
// load-time text, engine-backed source expressions and `vestal eval`.

final class TextTemplateTests: XCTestCase {
    private func parts(_ text: String) throws -> [TextTemplate.Part] {
        switch TextTemplate.parse(text) {
        case .success(let template): return template.parts
        case .failure(let error): throw error
        }
    }

    func testHolesAndLiterals() throws {
        XCTAssertEqual(try parts("a {{ .x }} b"), [.literal("a "), .hole(".x", offset: 5), .literal(" b")])
        XCTAssertEqual(try parts("{{.x}}{{ .y }}"), [.hole(".x", offset: 2), .hole(".y", offset: 9)])
        XCTAssertEqual(try parts("plain"), [.literal("plain")])
    }

    func testEscapedBraces() throws {
        XCTAssertEqual(try parts("a {{{{ b"), [.literal("a {{ b")])
        XCTAssertEqual(try parts("{{{{ .x }}"), [.literal("{{ .x }}")])
        XCTAssertEqual(TextTemplate.escape("x {{ y"), "x {{{{ y")
    }

    func testBracesAndStringsInsideAHole() throws {
        XCTAssertEqual(try parts("{{ {a: {b: 1}} | .a.b }}!"), [.hole("{a: {b: 1}} | .a.b", offset: 3), .literal("!")])
        XCTAssertEqual(try parts(#"{{ "}}" }}"#), [.hole(#""}}""#, offset: 3)])
        XCTAssertEqual(try parts(#"{{ "\(.a)}}" }}"#), [.hole(#""\(.a)}}""#, offset: 3)])
    }

    func testUnclosedAndEmptyHoles() {
        guard case .failure(let error) = TextTemplate.parse("x {{ .a") else { return XCTFail("parsed") }
        XCTAssertEqual(error.offset, 2)
        XCTAssertEqual(error.code, "expr-syntax")
        guard case .failure(let empty) = TextTemplate.parse("x {{ }}") else { return XCTFail("parsed") }
        XCTAssertEqual(empty.code, "expr-syntax")
    }

    func testStringifyFollowsR2() {
        XCTAssertEqual(TextTemplate.stringify(nil), "")
        XCTAssertEqual(TextTemplate.stringify(.null), "")
        XCTAssertEqual(TextTemplate.stringify(.string("s")), "s")
        XCTAssertEqual(TextTemplate.stringify(.number(1.5)), "1.5")
        XCTAssertEqual(TextTemplate.stringify(.number(2)), "2")
        XCTAssertEqual(TextTemplate.stringify(.bool(true)), "true")
        XCTAssertEqual(TextTemplate.stringify(.array([.number(1)])), "[1]")
    }
}

final class ExprEnvironmentTests: XCTestCase {
    private func run(_ source: String, environment: ExprEnvironment = .standard,
                     input: JQValue = .null) -> Result<JQValue?, ExprError> {
        switch environment.compile(source) {
        case .failure(let error): return .failure(error)
        case .success(let expression):
            return environment.first(expression, input: input, variables: [:], context: JQEvalContext())
        }
    }

    func testLimitsStopRunawayExpressions() {
        let start = Date()
        guard case .failure(let range) = run("[range(1e9)] | length") else { return XCTFail("range(1e9) finished") }
        XCTAssertEqual(range.kind, .limit)
        XCTAssertEqual(range.code, "expr-limit")
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)

        guard case .failure(let recursion) = run("def f: f + 1; f") else { return XCTFail("recursion finished") }
        XCTAssertEqual(recursion.code, "expr-limit")

        guard case .failure(let huge) = run(#""x" * 5000000"#) else { return XCTFail("huge string accepted") }
        XCTAssertEqual(huge.code, "expr-limit")
        XCTAssertEqual(huge.message, "result larger than 4 MiB")

        XCTAssertEqual(try run("[range(1000)] | length").get(), .number(1000))
    }

    func testCompileErrorsAreClassified() {
        guard case .failure(let unknown) = run(".cpu.percent | rond") else { return XCTFail("compiled") }
        XCTAssertEqual(unknown.kind, .compile)
        XCTAssertEqual(unknown.code, "expr-unknown-function")
        XCTAssertEqual(unknown.message, "unknown function 'rond'")
        XCTAssertEqual(unknown.suggestion, "round")
        XCTAssertEqual(unknown.offset, 15)
        guard case .failure(let syntax) = run(".a |") else { return XCTFail("compiled") }
        XCTAssertEqual(syntax.code, "expr-syntax")
        guard case .failure(let runtime) = run(#""n/a" | tonumber"#) else { return XCTFail("ran") }
        XCTAssertEqual(runtime.kind, .runtime)
        XCTAssertEqual(runtime.code, "expr-runtime")
    }

    func testVestalFunctionsAreRegistered() {
        XCTAssertEqual(try run("3.14159 | fmt_fixed(2)").get(), .string("3.14"))
        XCTAssertTrue(ExprEnvironment.standard.functions.names.contains("fmt_uptime/0"))
    }

    func testUserFunctionsInAnyOrder() {
        // "a" sorts first but calls "b": order comes from the calls, not the keys.
        let environment = ExprEnvironment(userFunctions: ["a": "b + 1", "b": "2", "gib": ". / 1073741824"])
        XCTAssertTrue(environment.functionErrors.isEmpty, "\(environment.functionErrors)")
        XCTAssertEqual(try run("a", environment: environment).get(), .number(3))
        XCTAssertEqual(try run(".size | gib", environment: environment, input: ["size": 2147483648]).get(), .number(2))
        XCTAssertEqual(Set(environment.userFunctionNames), ["a", "b", "gib"])
        guard case .failure(let typo) = run(".size | gbi", environment: environment) else { return XCTFail("compiled") }
        XCTAssertEqual(typo.suggestion, "gib")
    }

    func testUserFunctionProblems() {
        let environment = ExprEnvironment(userFunctions: [
            "x": "y", "y": "x",          // a cycle
            "z": "x + 1",                // calls a function with an error
            "Bad-Name": "1",
            "round": "2",                // shadows a builtin
            "fmt_int": "3",              // shadows a vestal function
            "broken": ". |",
            "ok": "1",
        ])
        XCTAssertEqual(environment.functionErrors["x"]?.code, "expr-cycle")
        XCTAssertEqual(environment.functionErrors["y"]?.code, "expr-cycle")
        XCTAssertNotNil(environment.functionErrors["z"])
        XCTAssertEqual(environment.functionErrors["Bad-Name"]?.code, "invalid-value")
        XCTAssertTrue(environment.functionErrors["round"]?.message.contains("shadows") == true)
        XCTAssertTrue(environment.functionErrors["fmt_int"]?.message.contains("shadows") == true)
        XCTAssertEqual(environment.functionErrors["broken"]?.code, "expr-syntax")
        XCTAssertNil(environment.functionErrors["ok"])
        XCTAssertEqual(environment.userFunctionNames, ["ok"])
        // The builtin still means the builtin.
        XCTAssertEqual(try run("2.6 | round", environment: environment).get(), .number(3))
    }
}

final class LoadTimeTextTests: XCTestCase {
    private func evaluate(_ text: String) throws -> String {
        try LoadTimeText.evaluate(text, secrets: ["token": "s3cret"], environment: ["HOME": "/home/me"])
    }

    func testHolesAreJq() throws {
        XCTAssertEqual(try evaluate(#"{{ $env.HOME + "/x" }}"#), "/home/me/x")
        XCTAssertEqual(try evaluate("https://a.example/?k={{ $secrets.token | ascii_upcase }}"), "https://a.example/?k=S3CRET")
        XCTAssertEqual(try evaluate("{{{{ literal"), "{{ literal")
    }

    /// An unset variable is null, as a missing key is in jq. Until 0.5.0 it
    /// was an empty text.
    func testAnUnsetVariableIsNull() throws {
        XCTAssertEqual(try evaluate("[{{ $env.X }}]"), "[]")
        XCTAssertEqual(try evaluate(#"{{ $env.X // "default" }}"#), "default")
        XCTAssertEqual(try evaluate(#"{{ $env.X + "/x" }}"#), "/x")
        XCTAssertEqual(try evaluate("{{ $env.X | @uri }}"), "null")
        XCTAssertEqual(try evaluate(#"{{ "a\($env.X)" }}"#), "anull")
        XCTAssertEqual(try evaluate(#"{{ $env.X == "" }}"#), "false")
        XCTAssertEqual(try evaluate(#"{{ if $env.X then "set" else "unset" end }}"#), "unset")
        XCTAssertThrowsError(try evaluate("{{ $env.X | ascii_downcase }}"))
        XCTAssertEqual(try evaluate(#"{{ ($env.X // "") | ascii_downcase | @uri }}"#), "")
        // Set but empty is still an empty text.
        XCTAssertEqual(try LoadTimeText.evaluate(#"[{{ $env.X // "default" }}]"#, secrets: [:], environment: ["X": ""]), "[]")
    }

    /// The walk over a definition and the names that the validator and the
    /// expansion use for its JSON are the same fields.
    func testEveryLoadTimeFieldIsWalked() throws {
        let fields = ConfigExpansion.loadTimeFields
        var json: [String: AnyJSON] = ["type": .string("http")]
        for field in fields {
            let hole = AnyJSON.string("{{ $secrets.\(field) }}")
            switch field {
            case "url", "path": json[field] = hole
            case "env", "headers": json[field] = .object(["x": hole])
            case "body": json[field] = .object(["a": .array([.object(["b": hole]), .int(1)])])
            default: json[field] = .array([hole])
            }
        }
        let source = try JSONDecoder().decode(SourceConfig.self, from: AnyJSON.object(json).canonicalData())
        XCTAssertEqual(try LoadTimeText.secretNames(in: source), Set(fields))
        let mapped = try source.mapLoadTimeText {
            try LoadTimeText.evaluate($0, secrets: Dictionary(uniqueKeysWithValues: fields.map { ($0, "ok") }), environment: [:])
        }
        XCTAssertFalse(mapped.canonicalJSON.contains("{{"), mapped.canonicalJSON)
    }

    func testOnlySecretsAndEnvAreInScope() {
        for (text, message) in [("{{ $data.x }}", "only $secrets"), ("{{ .x | round }}", "only $secrets"),
                                ("{{ now }}", "no `now`"), ("{{ $secrets | keys }}", "name the secret"),
                                ("{{ $secrets.missing }}", "unknown $secrets.missing")] {
            XCTAssertThrowsError(try evaluate(text), text) { XCTAssertTrue("\($0)".contains(message), "\($0)") }
        }
    }
}

final class SourceExpressionsTests: XCTestCase {
    func testTransformAndNumber() throws {
        let environment = ExprEnvironment(userFunctions: ["double": ". * 2"])
        let data = try JQValue.parse(#"{"a": [1, 2], "x": "12.5", "s": "n/a", "inf": "inf"}"#)
        XCTAssertEqual(try environment.transform(".a | map(double)", data).get(), [2, 4])
        XCTAssertEqual(environment.number(".x", data), 12.5)
        XCTAssertEqual(environment.number(".a[1] | double", data), 4)
        for none in [".s", ".inf", ".a", ".a | rond"] { XCTAssertNil(environment.number(none, data), none) }
    }

    /// A transform that never ends stops at the limit once per change of
    /// its data, not at every render.
    func testRunawayTransformIsEvaluatedOncePerChange() throws {
        let cache = RenderTransformCache()
        let source = SourceConfig(type: "file", transform: "[range(1e9)] | length", path: "/s")
        func render(_ data: String) -> (problem: ExprError?, cpu: Double) {
            let input = RenderSourceInput(name: "s", definition: source, data: Data(data.utf8), meta: nil)
            let start = Self.cpuTime()
            let problem = cache.data(for: [input], names: ["s"]).problems["s"]
            return (problem, Self.cpuTime() - start)
        }
        let first = render("1")
        XCTAssertEqual(first.problem?.code, "expr-limit")
        // Whichever of a transform's own limits comes first.
        XCTAssertTrue(["transform: evaluation took longer than 0.25 seconds",
                       "transform: evaluation took more than 1000000 steps (is there an unbounded range, repeat or recursion?)"]
            .contains(first.problem?.message), "\(first.problem?.message ?? "no error")")
        for _ in 0..<5 {
            let tick = render("1")
            XCTAssertEqual(tick.problem, first.problem)
            XCTAssertLessThan(tick.cpu, first.cpu / 10)
        }
        XCTAssertGreaterThan(render("2").cpu, first.cpu / 10, "new data is transformed")
    }

    private static func cpuTime() -> Double {
        var t = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t)
        return Double(t.tv_sec) + Double(t.tv_nsec) / 1e9
    }
}

final class EvalCommandTests: XCTestCase {
    private var home: URL!

    override func setUpWithError() throws {
        home = try makeTemporaryDirectory()
    }

    private func eval(_ arguments: [String], stdin: String = "") -> ConfigCommands.Output {
        EvalCommand.run(arguments, environment: [:], home: home.path, platform: SourcePlatform(),
                        client: { _ in throw IPCError.notRunning(path: "/nowhere") },
                        cache: SnapshotCache(directory: home.appendingPathComponent("cache").path),
                        stdin: { Data(stdin.utf8) })
    }

    private func input(_ json: String) throws -> String {
        let url = home.appendingPathComponent("input-\(UUID().uuidString).json")
        try Data(json.utf8).write(to: url)
        return url.path
    }

    func testOutputsOnePerLine() throws {
        XCTAssertEqual(eval(["1, \"two\", [3]", "--null-input"]).stdout, "1\n\"two\"\n[3]\n")
        let file = try input(#"{"a": [1, 2], "name": "x"}"#)
        let out = eval([".a[]", "--input", file])
        XCTAssertEqual(out.status, 0)
        XCTAssertEqual(out.stdout, "1\n2\n")
        XCTAssertEqual(eval([".name", "--input", "-"], stdin: #"{"name": "stdin"}"#).stdout, "\"stdin\"\n")
    }

    func testTemplateVarAndJSON() throws {
        let file = try input(#"{"a": [1, 2]}"#)
        XCTAssertEqual(eval(["--template", "{{ .a | length }} items", "--input", file]).stdout, "2 items\n")
        XCTAssertEqual(eval(["$n * 2", "--var", "n=3", "-n"]).stdout, "6\n")
        XCTAssertEqual(eval(["$s", "--var", "s=plain text", "-n"]).stdout, "\"plain text\"\n")
        XCTAssertEqual(eval([".a", "--input", file, "--json"]).stdout, #"{"ok":true,"outputs":[[1,2]]}"# + "\n")
        XCTAssertEqual(eval(["now | fmt_time(\"HH:mm\"; \"UTC\")", "-n", "--at", "2026-09-27T17:03:22Z"]).stdout, "\"17:03\"\n")
    }

    func testCompileErrorWithCaret() {
        let out = eval([".a | rond", "-n"])
        XCTAssertEqual(out.status, 3)
        XCTAssertEqual(out.stderr, """
            vestal: expression error at 1:6: unknown function 'rond'; did you mean 'round'?
              .a | rond
                   ^

            """)
        let json = eval([".a | rond", "-n", "--json"])
        XCTAssertEqual(json.status, 3)
        XCTAssertTrue(json.stdout.contains(#""suggestion":"round""#), json.stdout)
        XCTAssertTrue(json.stdout.contains(#""offset":5"#), json.stdout)
        // In a template, the offset counts from the start of the text.
        let template = eval(["--template", "x {{ .a | rond }}", "-n"])
        XCTAssertEqual(template.status, 3)
        XCTAssertTrue(template.stderr.hasPrefix("vestal: expression error at 1:11:"), template.stderr)
    }

    /// What a failed expression says, the same in eval, check-config and render.
    func testUnknownFunctionHelp() throws {
        for (expression, message, suggestion) in [
            ("3.14 | fmt_fixed", "unknown function 'fmt_fixed' with 0 arguments (it takes 1)", nil),
            (".foo-bar", "unknown function 'bar' (a key with a '-' needs quotes)", #"."foo-bar""#),
            ("rates.EUR | round", "unknown function 'rates'", ".rates"),
            (".cpu | rond", "unknown function 'rond'", "round"),
        ] as [(String, String, String?)] {
            let said = message + (suggestion.map { "; did you mean '\($0)'?" } ?? "")
            let out = eval([expression, "-n"])
            XCTAssertEqual(out.status, 3)
            XCTAssertTrue(out.stderr.split(separator: "\n").first?.hasSuffix(": " + said) == true, out.stderr)

            let config = try JSONSerialization.data(withJSONObject: [
                "widgets": ["w": ["type": "text", "text": "x", "when": expression]], "views": ["main": ["children": ["w"]]],
            ])
            let checked = try XCTUnwrap(diagnose(String(decoding: config, as: UTF8.self)).first { $0.pointer == "/widgets/w/when" })
            XCTAssertEqual(checked.code, "expr-unknown-function")
            XCTAssertTrue(checked.message.hasPrefix(message + " in expression at "), checked.message)
            XCTAssertEqual(checked.suggestions, suggestion.map { [$0] } ?? [])

            let model = RenderConfigModel(loaded: ConfigLoader.load(data: config))
            let rendered = RenderSession(model: model).render(data: RenderData(sources: [:]), now: Date()).diagnostics
            XCTAssertEqual(rendered.map(\.code), ["expr-unknown-function"])
            XCTAssertEqual(rendered.first?.message, said)
        }
    }

    func testRuntimeErrorsAndExitCodes() {
        let runtime = eval([#""n/a" | tonumber"#, "-n"])
        XCTAssertEqual(runtime.status, 3)
        XCTAssertEqual(eval(["1", "--source", "nosuchsource"]).status, 4)
        XCTAssertEqual(eval([]).status, 2)
        XCTAssertEqual(eval([".", "--frobnicate"]).status, 2)
        XCTAssertEqual(eval([".", "-n", "--input", "x.json"]).status, 2)
        XCTAssertEqual(eval([".", "--every", "5s"]).status, 2)
        XCTAssertEqual(eval([".", "--follow", "--every", "0s"]).status, 2)
        XCTAssertEqual(eval([".", "--follow", "--input", "x.json"]).status, 2)
    }

    /// What `eval --follow` writes for each of `answers` (nil: nothing
    /// runs), and its end.
    private func follow(_ arguments: [String], _ answers: [String?]) -> (turns: [ConfigCommands.Output], end: ConfigCommands.Output, asked: [IPCCommand]) {
        var turns: [ConfigCommands.Output] = [], asked: [IPCCommand] = []
        let end = EvalCommand.run(arguments + ["--follow", "--every", "7s"], environment: [:], home: home.path, platform: SourcePlatform(), client: { request in
            asked.append(request.command)
            guard request.command == .eval else { return IPCResponse(ok: false, error: "exited with 1") }
            guard let answer = answers[turns.count] else { throw IPCError.notRunning(path: "/nowhere") }
            let data = json(answer)
            return IPCResponse(ok: true, data: data, missing: data.objectValue?["warnings"] == nil ? nil : ["weather"])
        }, write: { turns.append($0) }, pause: {
            XCTAssertEqual($0, 7)
            return turns.count < answers.count
        })
        return (turns, end, asked)
    }

    func testFollowPrintsEachChange() {
        func value(_ outputs: String) -> String { #"{"ok": true, "outputs": \#(outputs)}"# }
        let failed = #"{"ok": false, "error": {"kind": "runtime", "code": "expr-type", "message": "no number"}}"#
        let waiting = "vestal: no answer from vestal; waiting for it\n"
        let (turns, end, _) = follow([".temp", "--source", "weather"], [
            nil, nil, value("[1]"), value("[1]"), value("[2, 3]"), nil, nil, value("[2, 3]"), nil, failed, failed, value("[2, 3]"), value("[]"), value("[4]"),
        ])
        XCTAssertEqual(turns.map(\.stdout), ["", "", "1\n", "", "2\n3\n", "", "", "", "", "", "", "", "", "4\n"])
        XCTAssertEqual(turns.map(\.stderr), [waiting, "", "", "", "", waiting, "", "", waiting, "vestal: no number\n", "", "", "", ""])
        XCTAssertEqual(end.status, 0)

        XCTAssertEqual(follow(["{{ .temp }}°", "--template", "--source", "weather"], [value(#"["3°"]"#)]).turns.map(\.stdout), ["3°\n"])
        XCTAssertEqual(follow([".temp", "--json"], [value("[1]"), value("[1]")]).turns.map(\.stdout), [#"{"ok":true,"outputs":[1]}"# + "\n", ""])
    }

    func testFollowEndsOnAMistakeOnlyAtTheStart() {
        let mistake = #"{"ok": false, "error": {"kind": "compile", "code": "expr-syntax", "message": "bad"}}"#
        let (turns, end, _) = follow([".a |"], [nil, mistake])
        XCTAssertEqual(turns.count, 1)
        XCTAssertEqual(end, .init(status: 3, stderr: "vestal: expression error: bad\n"))
        XCTAssertEqual(follow([".a |"], [#"{"ok": true, "outputs": [1]}"#, mistake, mistake]).turns.map(\.stderr), ["", "vestal: expression error: bad\n", ""])
        XCTAssertEqual(follow([".", "--source", "nosuchsource"], []).end.status, 4)
    }

    func testFollowFetchesAMissingSourceOnce() {
        let none = #"{"ok": true, "outputs": [null], "warnings": ["weather: no data yet"]}"#, some = #"{"ok": true, "outputs": [1]}"#
        let (turns, _, asked) = follow([".", "--source", "weather"], [none, none, some, none, none])
        XCTAssertEqual(turns.map(\.stdout), ["null\n", "", "1\n", "null\n", ""])
        XCTAssertEqual(asked, [.eval, .fetch, .eval, .eval, .eval, .eval, .fetch, .eval, .eval])
    }
}
