import Foundation

// MARK: - vestal eval
//
// Evaluates `expr` as a widget would: the vestal functions, the config's
// `functions`, `$sources`, `$history`, `$meta`, `$tz`, `now`. `.` is the
// source's data, or the input file. Prints each output as compact JSON on
// its own line; `--template` reads the argument as a text field and prints
// the string. A source without data is noted on stderr, as its null looks
// like an answer. Exit: 0; 1 for a config that can't be read; 3 for a compile
// or runtime error; 4 for an unknown source; 2 for usage. `--follow` asks the
// running instance again and again, and prints the outputs when they change.

public enum EvalCommand {
    public typealias Output = ConfigCommands.Output

    struct Options {
        var expression: String
        var source: String?
        var input: String?
        var template: Bool
        var variables: [String: JQValue]
        /// The seconds between two answers with `--follow`.
        var every: TimeInterval?
        /// `--config`, the data options, `--at` and `--json`.
        var render: RenderCommands.Options
    }

    static let syntax = CommandSyntax(
        usage: """
            usage: vestal eval <expr> [--source <name> | --input <file|-> | --null-input | -n] [--template]
                              [--config <path>] [--var <name>=<json>]... [--at <time>] [--cached|--fetch|--data <dir>]
                              [--allow-commands] [--no-network] [--json] [--follow [--every <duration>]]
            """,
        operands: 1, flags: ["null-input", "template", "cached", "fetch", "json", "allow-commands", "no-network", "follow"],
        values: ["source", "input", "config", "var", "at", "data", "every"], short: ["-n": "null-input"], dashedOperands: true)

    static func parse(_ arguments: [String]) throws(CLIError) -> Options {
        let given = try syntax.read(arguments)
        guard let expression = given.operands.first else { throw CLIError("give an expression") }
        guard ["source", "input", "null-input"].filter(given.has).count <= 1 else {
            throw CLIError("give one of --source, --input and --null-input")
        }
        var variables: [String: JQValue] = [:]
        for binding in given.all("var") {
            guard let equals = binding.firstIndex(of: "=") else { throw CLIError("--var takes <name>=<json>") }
            let name = binding[..<equals], text = String(binding[binding.index(after: equals)...])
            variables[String(name.hasPrefix("$") ? name.dropFirst() : name)] = (try? JQValue.parse(text)) ?? .string(text)
        }
        var every = try given.value("every", "a duration such as 5s", ConfigDuration.seconds)
        if given.has("follow") {
            if let other = ["input", "var", "config", "at", "cached", "fetch", "data"].first(where: given.has) {
                throw CLIError("--follow asks the running vestal, so it can't go with --\(other)")
            }
            every = every ?? 5
        } else if every != nil {
            throw CLIError("--every goes with --follow")
        }
        return Options(expression: expression, source: given["source"], input: given["input"], template: given.has("template"),
                       variables: variables, every: every, render: try RenderCommands.Options(given))
    }

    public static func run(
        _ arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = CommandRunner.homeDirectory(),
        platform: SourcePlatform,
        client: SourceCommands.Client,
        cache: SnapshotCache = SnapshotCache(),
        stdin: () -> Data = { FileHandle.standardInput.readDataToEndOfFile() },
        write: (Output) -> Void = CLI.write,
        pause: (TimeInterval) -> Bool = { Thread.sleep(forTimeInterval: $0); return true }
    ) -> Output {
        let options: Options
        do { options = try parse(arguments) } catch { return syntax.failure(error, arguments) }
        let expression = options.expression
        let loaded: LoadedConfig
        switch SourceCommands.load(options.render.configPath, environment: environment, home: home) {
        case .failure(let error): return failure(error.description, kind: "config", status: 1, options: options)
        case .success(let config): loaded = config
        }
        let model = RenderConfigModel(loaded: loaded)
        let now = options.render.at ?? Date()

        // The data: the named source and every source the expression reads.
        if let source = options.source, !model.sourceNames.contains(source) {
            return failure(SourceCommands.unknownSource(source, among: Array(model.sourceNames)).description,
                           kind: "not-found", status: 4, options: options)
        }
        if let problem = options.render.mode.problem { return failure(problem, kind: "data", status: 1, options: options) }
        let names = Self.names(expression, source: options.source, model: model)
        if let every = options.every {
            let hidden = names.filter { loaded.config.sources[$0]?.when == "visible" }.sorted().joined(separator: ", ")
            let note = hidden.isEmpty ? "" : "vestal: fetched only while the dashboard is shown: \(hidden). To follow it at all times, "
                + "add a copy to `sources` with \"when\": \"always\" and name that (`vestal docs cli`)\n"
            return follow(options, every: every, note: note, client: client, write: write, pause: pause)
        }
        let target = SourceCommands.target(options.render.configPath, environment: environment, home: home, client: client)
        if target.instance, options.render.mode == .auto, options.input == nil, options.variables.isEmpty,
           environment["VESTAL_LOCALE", default: ""].isEmpty,
           let result = remote(options, fetching: !options.render.noNetwork, client: client) {
            return present(result, expression: expression, options: options)
        }
        let loader = RenderLoader(model: model, mode: options.render.mode, platform: platform, cache: cache,
                                  allowCommands: !target.draft || options.render.allowCommands, allowNetwork: !options.render.noNetwork,
                                  now: now, secrets: loaded.config.secrets, environment: environment, home: home)

        var input: JQValue = .null
        if let path = options.input {
            let bytes = path == "-" ? stdin() : FileManager.default.contents(atPath: CommandRunner.expandTilde(path, home: home))
            guard let bytes else { return Output(status: 1, stderr: "vestal: can't read \(path)\n") }
            guard let value = try? JQValue.parse(bytes) else { return Output(status: 1, stderr: "vestal: \(path) is not JSON\n") }
            input = value
        }
        let (result, read) = loader.settle { data in
            data.resetReads()
            let result = evaluate(expression, template: options.template,
                                  input: options.source.map { data.data($0) ?? .null } ?? input,
                                  meta: options.source.flatMap { data.meta($0) }, extra: options.variables, model: model, data: data,
                                  now: now, locale: SystemLocale.time(environment: environment))
            let read = names.union(data.reads)
            return ((result, read), read)
        }
        return present(noting(read, in: loader.data, model: model, reasons: loader.missing, result),
                       expression: expression, options: options)
    }

    /// Writes the outputs, and what is wrong, each time they differ from the
    /// last ones, until `pause` returns false (or Ctrl-C). It waits for an
    /// instance that isn't running. A mistake in the expression, or an unknown
    /// source, ends it only before the first outputs: later the config may be
    /// in the middle of an edit.
    private static func follow(_ options: Options, every: TimeInterval, note: String, client: SourceCommands.Client,
                               write: (Output) -> Void, pause: (TimeInterval) -> Bool) -> Output {
        // systemd starts services with SIGPIPE ignored: a reader that is gone would crash the write.
        signal(SIGPIPE, SIG_DFL)
        var note = note, last = Output(status: 0)
        // A source without data is fetched once, not at every turn.
        var complete = true
        repeat {
            var next = Output(status: 1, stderr: "vestal: no answer from vestal; waiting for it\n")
            if let result = remote(options, fetching: complete && !options.render.noNetwork, client: client) {
                next = present(result, expression: options.expression, options: options)
                let kind = result.objectValue?["error"]?.objectValue?["kind"]?.stringValue
                if last.stdout.isEmpty, kind == "compile" || kind == "not-found" { return next }
                complete = result.objectValue?["warnings"] == nil
            }
            if next.stdout.isEmpty { next.stdout = last.stdout }
            write(Output(status: 0, stdout: next.stdout == last.stdout ? "" : next.stdout,
                         stderr: note + (next.stderr == last.stderr ? "" : next.stderr)))
            (note, last) = ("", next)
        } while pause(every)
        return Output(status: 0)
    }

    /// Asks the running instance (its data, its permissions), which may fetch
    /// what it lacks; nil when none answers.
    static func remote(_ options: Options, fetching: Bool, client: SourceCommands.Client) -> AnyJSON? {
        var request = IPCRequest(.eval, source: options.source)
        request.expression = options.expression
        request.template = options.template ? true : nil
        request.at = options.render.at?.timeIntervalSince1970
        guard let (response, missing) = SourceCommands.ask(request, timeout: 10, fetching: fetching, client: client) else { return nil }
        if response.ok, let data = response.data {
            guard case .object(var object) = data, let warnings = object["warnings"]?.arrayValue else { return data }
            // The instance doesn't know why the fetches made for it failed.
            let reasons = Dictionary(uniqueKeysWithValues: missing.map { ("\($0.key): no data yet", "\($0.key): \($0.value)") })
            object["warnings"] = .array(warnings.map { $0.stringValue.flatMap { reasons[$0] }.map(AnyJSON.string) ?? $0 })
            return .object(object)
        }
        if response.code == IPCResponse.notFound {
            return .object(["ok": .bool(false), "error": .object([
                "kind": .string("not-found"), "message": .string(response.error ?? "not found")])])
        }
        return nil
    }

    /// The outputs as `{"ok": true, "outputs": [...]}`, or `{"ok": false,
    /// "error": {"kind", "code", "message", "offset", "suggestion"}}`, with
    /// `warnings` when a source it reads has no data.
    /// With `template`, the text's one output is the string.
    public static func evaluate(_ expression: String, template: Bool, source: String?, model: RenderConfigModel,
                                data: RenderData, now: Date) -> AnyJSON {
        let result = evaluate(expression, template: template, input: source.flatMap { data.data($0) } ?? .null,
                              meta: source.flatMap { data.meta($0) }, extra: [:], model: model, data: data, now: now,
                              locale: SystemLocale.time())
        return noting(names(expression, source: source, model: model).union(data.reads), in: data, model: model, result)
    }

    /// `source` and the sources `expression` names: all of them when it
    /// computes a name for `$sources`.
    static func names(_ expression: String, source: String?, model: RenderConfigModel) -> Set<String> {
        TreeReaders.reads(["value": .string(expression)], model: model).union(source.map { [$0] } ?? [])
    }

    /// `result` with a `warnings` line for each of `names` that has no data:
    /// `zpool: not loaded (draft: pass --allow-commands)`.
    private static func noting(_ names: Set<String>, in data: RenderData, model: RenderConfigModel, reasons: [String: String] = [:],
                               _ result: AnyJSON) -> AnyJSON {
        let missing = names.filter { data.sources[$0] == nil }.sorted()
        guard !missing.isEmpty, case .object(var object) = result else { return result }
        object["warnings"] = .array(missing.map { name in
            guard model.sourceNames.contains(name) else {
                return .string(SourceCommands.unknownSource(name, among: Array(model.sourceNames)).description)
            }
            let error = data.metas[name]?.anyJSON.objectValue?["error"]?.stringValue
            return .string("\(name): \(data.problems[name]?.message ?? reasons[name] ?? error ?? "no data yet")")
        })
        return .object(object)
    }

    static func evaluate(_ expression: String, template: Bool, input: JQValue, meta: JQValue?, extra: [String: JQValue],
                         model: RenderConfigModel, data: RenderData, now: Date, locale: Locale) -> AnyJSON {
        var variables: [String: JQValue] = [
            "sources": data.sourcesValue, "history": data.historyValue, "tz": .string(TimeZone.current.identifier),
            "os": .string(RenderPass.currentOS), "view": .string(model.defaultView), "widget": .string(""),
            "params": .object(JQObject()), "data": input, "meta": meta ?? .null,
        ]
        variables.merge(extra) { _, new in new }
        func context() -> JQEvalContext {
            JQEvalContext(now: now, userInfo: [
                VestalFunctions.dataKey: data, VestalFunctions.localeKey: locale,
                VestalFunctions.paletteKey: model.palette.colors, VestalFunctions.modelKey: model,
            ])
        }
        func failure(_ error: ExprError) -> AnyJSON {
            var object: [String: AnyJSON] = ["kind": .string(error.kind.rawValue), "code": .string(error.code),
                                             "message": .string(error.message)]
            if let offset = error.offset { object["offset"] = .int(offset) }
            if let suggestion = error.suggestion { object["suggestion"] = .string(suggestion) }
            return .object(["ok": .bool(false), "error": .object(object)])
        }
        func run(_ text: String) -> Result<[JQValue], ExprError> {
            switch model.environment.compile(text) {
            case .failure(let error): return .failure(error)
            case .success(let compiled): return model.environment.run(compiled, input: input, variables: variables, context: context())
            }
        }
        if template {
            switch TextTemplate.parse(expression) {
            case .failure(let error):
                return failure(error)
            case .success(let parsed):
                var out = ""
                for part in parsed.parts {
                    switch part {
                    case .literal(let text): out += text
                    case .hole(let hole, let offset):
                        switch run(hole) {
                        case .failure(let error): return failure(error.kind == .compile ? error.shifted(by: offset) : error)
                        case .success(let outputs): out += TextTemplate.stringify(outputs.first)
                        }
                    }
                }
                return .object(["ok": .bool(true), "outputs": .array([.string(out)])])
            }
        }
        switch run(expression) {
        case .failure(let error): return failure(error)
        case .success(let outputs): return .object(["ok": .bool(true), "outputs": .array(outputs.map(\.anyJSON))])
        }
    }

    /// Prints an `evaluate` result, its `warnings` on stderr.
    static func present(_ result: AnyJSON, expression: String, options: Options) -> Output {
        let object = result.objectValue ?? [:]
        let error = object["ok"] == .bool(true) ? nil : object["error"]?.objectValue ?? [:]
        let kind = error?["kind"]?.stringValue
        let status: Int32 = error == nil ? 0 : kind == "not-found" ? 4 : 3
        if options.render.json { return Output(status: status, stdout: result.canonicalText() + "\n") }
        let notes = (object["warnings"]?.arrayValue ?? []).compactMap(\.stringValue).map { "vestal: \($0)\n" }.joined()
        guard let error else {
            let outputs = object["outputs"]?.arrayValue ?? []
            if options.template, case .string(let text)? = outputs.first { return Output(status: 0, stdout: text + "\n", stderr: notes) }
            return Output(status: 0, stdout: outputs.map { JQValue($0).jsonText() + "\n" }.joined(), stderr: notes)
        }
        let message = error["message"]?.stringValue ?? "error"
        guard kind == "compile" else { return Output(status: status, stderr: notes + "vestal: \(message)\n") }
        var offset: Int?
        if case .int(let n)? = error["offset"] { offset = n }
        return Output(status: status, stderr: compileError(message, offset: offset, suggestion: error["suggestion"]?.stringValue,
                                                           source: expression))
    }

    // MARK: Errors

    /// `vestal: expression error at 1:16: unknown function 'rond'; did you
    /// mean 'round'?` with the expression and a caret.
    static func compileError(_ text: String, offset: Int?, suggestion: String?, source: String) -> String {
        let message = text + (suggestion.map { "; did you mean '\($0)'?" } ?? "")
        guard let offset else { return "vestal: expression error: \(message)\n" }
        let bytes = Array(source.utf8)
        let prefix = bytes.prefix(min(offset, bytes.count))
        let line = prefix.filter { $0 == UInt8(ascii: "\n") }.count + 1
        let lineStart = prefix.lastIndex(of: UInt8(ascii: "\n")).map { $0 + 1 } ?? 0
        let column = String(decoding: prefix[lineStart...], as: UTF8.self).count + 1
        let lineText = source.split(separator: "\n", omittingEmptySubsequences: false)[line - 1]
        return "vestal: expression error at \(line):\(column): \(message)\n"
            + "  \(lineText)\n  " + String(repeating: " ", count: column - 1) + "^\n"
    }

    static func failure(_ message: String, kind: String, status: Int32, options: Options) -> Output {
        if options.render.json {
            return Output(status: status, stdout: AnyJSON.object([
                "ok": .bool(false), "error": .object(["kind": .string(kind), "message": .string(message)]),
            ]).canonicalText() + "\n")
        }
        return Output(status: status, stderr: "vestal: \(message)\n")
    }
}
