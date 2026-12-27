import Foundation

// MARK: - vestal eval
//
//   vestal eval <expr> [--source <name> | --input <file|-> | --null-input] [--template]
//                      [--config <path>] [--var <name>=<json>]... [--at <time>]
//                      [--cached|--fetch|--data <dir>] [--json] [--allow-commands] [--no-network]
//
// Evaluates `expr` as a widget would: the vestal functions, the config's
// `functions`, `$sources`, `$history`, `$meta`, `$tz`, `now`. `.` is the
// source's data, or the input file. Prints each output as compact JSON on
// its own line; `--template` reads the argument as a text field and prints
// the string. A source without data is noted on stderr, as its null looks
// like an answer. Exit: 0; 1 for a config that can't be read; 3 for a compile
// or runtime error; 4 for an unknown source; 2 for usage.

public enum EvalCommand {
    public typealias Output = ConfigCommands.Output

    struct Options {
        var expression: String?
        var source: String?
        var input: String?
        var nullInput = false
        var template = false
        var configPath: String?
        var variables: [String: JQValue] = [:]
        var at: Date?
        var mode = RenderCommands.DataMode.auto
        var json = false
        var allowCommands = false
        var noNetwork = false
    }

    static let usage = """
        usage: vestal eval <expr> [--source <name> | --input <file|-> | --null-input] [--template]
                          [--config <path>] [--var <name>=<json>]... [--at <time>] [--cached|--fetch|--data <dir>] [--json]
        """

    static func parse(_ arguments: [String]) -> Result<Options, SourceError> {
        var options = Options()
        var rest = arguments[...]
        func value(_ flag: String) throws -> String {
            guard let v = rest.popFirst() else { throw SourceError("\(flag) needs a value") }
            return v
        }
        do {
            while let argument = rest.popFirst() {
                switch argument {
                case "--source": options.source = try value(argument)
                case "--input": options.input = try value(argument)
                case "--null-input", "-n": options.nullInput = true
                case "--template": options.template = true
                case "--config": options.configPath = try value(argument)
                case "--var":
                    let binding = try value(argument)
                    guard let eq = binding.firstIndex(of: "=") else { throw SourceError("--var takes <name>=<json>") }
                    let name = String(binding[..<eq])
                    let text = String(binding[binding.index(after: eq)...])
                    let parsed = (try? JQValue.parse(text)) ?? .string(text)
                    options.variables[name.hasPrefix("$") ? String(name.dropFirst()) : name] = parsed
                case "--at":
                    let text = try value(argument)
                    guard let date = RenderCommands.parseTime(text) else { throw SourceError("--at: not a time: '\(text)'") }
                    options.at = date
                case "--cached": options.mode = .cached
                case "--fetch": options.mode = .fetch
                case "--data": options.mode = .fixtures(try value(argument))
                case "--json": options.json = true
                case "--allow-commands": options.allowCommands = true
                case "--no-network": options.noNetwork = true
                case "--":
                    if let expression = rest.popFirst() { options.expression = expression }
                default:
                    guard options.expression == nil, !argument.hasPrefix("--") || argument == "-" else {
                        throw SourceError("unknown argument '\(argument)'")
                    }
                    options.expression = argument
                }
            }
        } catch let error as SourceError {
            return .failure(error)
        } catch {
            return .failure(SourceError("\(error)"))
        }
        guard options.expression != nil else { return .failure(SourceError("give an expression")) }
        let inputs = [options.source != nil, options.input != nil, options.nullInput].filter { $0 }.count
        guard inputs <= 1 else { return .failure(SourceError("give one of --source, --input and --null-input")) }
        return .success(options)
    }

    public static func run(
        _ arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = CommandRunner.homeDirectory(),
        platform: SourcePlatform,
        client: SourceCommands.Client,
        cache: SnapshotCache = SnapshotCache(),
        stdin: () -> Data = { FileHandle.standardInput.readDataToEndOfFile() }
    ) -> Output {
        let options: Options
        switch parse(arguments) {
        case .failure(let error):
            return Output(status: 2, stderr: "vestal: \(error.description)\n\(usage)\n")
        case .success(let parsed):
            options = parsed
        }
        let expression = options.expression!
        let loaded: LoadedConfig
        switch SourceCommands.load(options.configPath, environment: environment, home: home) {
        case .failure(let error): return failure(error.description, kind: "config", status: 1, options: options)
        case .success(let config): loaded = config
        }
        let model = RenderConfigModel(loaded: loaded)
        let now = options.at ?? Date()

        // The data: the named source and every source the expression reads.
        if let source = options.source, !model.sourceNames.contains(source) {
            return failure(SourceCommands.unknownSourceMessage(source, among: Array(model.sourceNames)),
                           kind: "not-found", status: 4, options: options)
        }
        if let problem = options.mode.problem { return failure(problem, kind: "data", status: 1, options: options) }
        let names = Self.names(expression, source: options.source, model: model)
        let target = SourceCommands.target(options.configPath, environment: environment, home: home, client: client)
        if target.instance, options.mode == .auto, options.input == nil, options.variables.isEmpty,
           environment["VESTAL_LOCALE", default: ""].isEmpty,
           let result = remote(options, client: client) {
            return present(result, expression: expression, options: options)
        }
        let loader = RenderLoader(model: model, mode: options.mode, platform: platform, cache: cache,
                                  allowCommands: !target.draft || options.allowCommands, allowNetwork: !options.noNetwork,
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

    /// Asks the running instance (its data, its permissions); nil when none
    /// answers or it predates `eval`.
    static func remote(_ options: Options, client: SourceCommands.Client) -> AnyJSON? {
        var request = IPCRequest(.eval, source: options.source)
        request.expression = options.expression
        request.template = options.template ? true : nil
        request.at = options.at?.timeIntervalSince1970
        guard let (response, missing) = SourceCommands.ask(request, timeout: 10, fetching: !options.noNetwork, client: client) else { return nil }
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
                return .string(SourceCommands.unknownSourceMessage(name, among: Array(model.sourceNames)))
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
        if options.json { return Output(status: status, stdout: result.canonicalText() + "\n") }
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
        if options.json {
            return Output(status: status, stdout: AnyJSON.object([
                "ok": .bool(false), "error": .object(["kind": .string(kind), "message": .string(message)]),
            ]).canonicalText() + "\n")
        }
        return Output(status: status, stderr: "vestal: \(message)\n")
    }
}
