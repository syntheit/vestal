import Foundation

// MARK: - check-config / print-config / schema
//
// The config subcommands of the `vestal` executable, as functions of their
// arguments and environment so they are tested directly. main.swift writes
// `stdout` and `stderr` and exits with `status`:
// 0 ok (warnings included), 1 when the file can't be read or parsed (vestal
// would run on the built-in defaults), 2 for bad usage, 3 when the config has
// errors (or, with --strict, warnings). Legacy findings are all warnings, so a
// legacy config never gets 3 without --strict.

public enum ConfigCommands {
    public struct Output: Equatable, Sendable {
        public var status: Int32
        public var stdout: String
        public var stderr: String

        public init(status: Int32, stdout: String = "", stderr: String = "") {
            self.status = status; self.stdout = stdout; self.stderr = stderr
        }
    }

    // MARK: check-config

    static let checkUsage =
        "usage: vestal check-config [path|-] [--json] [--strict] [--platform macos|linux|all] [--commands]"

    /// `vestal check-config [path|-] [--json] [--strict] [--platform macos|linux|all] [--commands]`
    /// where the config comes from, and every finding, with its
    /// pointer and a did-you-mean. Without a path, checks the file vestal
    /// would load; `-` reads stdin.
    public static func checkConfig(
        _ arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = CommandRunner.homeDirectory(),
        stdin: () -> Data = { FileHandle.standardInput.readDataToEndOfFile() }
    ) -> Output {
        let json = arguments.prefix { $0 != "--" }.contains("--json")
        let options: Options
        switch Options.parse(arguments, flags: ["json", "strict", "commands"], valued: ["platform", "config"]) {
        case .success(let parsed): options = parsed
        case .failure(let problem): return usageError(problem.message, usage: checkUsage, json: json)
        }
        guard let path = options.path else {
            return usageError("give one path at most", usage: checkUsage, json: json)
        }
        let platforms: (primary: ConfigPlatform, others: Bool)
        switch options.values["platform"] {
        case nil, "all"?: platforms = (.current, true)
        case let name?:
            guard let platform = ConfigPlatform(rawValue: name) else {
                return usageError("unknown platform '\(name)' (expected macos, linux or all)", usage: checkUsage, json: json)
            }
            platforms = (platform, false)
        }

        let input = Input.read(path, environment: environment, home: home, stdin: stdin,
                               platform: platforms.primary, otherPlatforms: platforms.others)
        if options.flags.contains("commands") {
            return commands(input, platform: platforms.primary, otherPlatforms: platforms.others, json: json,
                            environment: environment)
        }
        guard let label = input.label else {
            let searched = ConfigLoader.searchPath(environment: environment, home: home)
            let note = "no config file (\(searched) does not exist); using the built-in defaults"
            if json { return Output(status: 0, stdout: ConfigDiagnostics.report(file: nil, [], note: note).prettyPrinted() + "\n") }
            return Output(status: 0, stdout: note + "\n")
        }

        let diagnostics = ConfigDiagnostics.make(input.loaded, user: input.user, platform: platforms.primary,
                                                 positions: input.positions)
        let status: Int32
        if input.loaded.hasErrors {
            status = 1
        } else if diagnostics.contains(where: { $0.severity == .error })
                    || (options.flags.contains("strict") && diagnostics.contains(where: { $0.severity == .warning })) {
            status = 3
        } else {
            status = 0
        }
        if json {
            return Output(status: status, stdout: ConfigDiagnostics.report(file: label, diagnostics).prettyPrinted() + "\n")
        }

        // The legacy lines, each followed by a hint line (pointer, did-you-mean).
        if input.loaded.hasErrors {
            return Output(status: status, stdout: input.loaded.warnings.map { "\(label): \($0)\n" }.joined())
        }
        let errors = diagnostics.filter { $0.severity == .error }.count
        let warnings = diagnostics.filter { $0.severity == .warning }.count
        var text: String
        switch (errors, warnings) {
        case (0, 0): text = "\(label): ok\n"
        case (0, _): text = "\(label): \(warnings) warning\(warnings == 1 ? "" : "s")\n"
        default:
            text = "\(label): \(errors) error\(errors == 1 ? "" : "s")"
                + (warnings > 0 ? ", \(warnings) warning\(warnings == 1 ? "" : "s")" : "") + "\n"
        }
        // Errors and warnings in the legacy line format; info (the legacy
        // adapter's notes) after them.
        for diagnostic in diagnostics.filter({ $0.severity != .info }) + diagnostics.filter({ $0.severity == .info }) {
            let prefix = diagnostic.severity == .warning ? "" : "\(diagnostic.severity.rawValue): "
            text += "  \(prefix)\(diagnostic.warning)\n"
            if let hint = diagnostic.hint { text += "    \(hint)\n" }
        }
        return Output(status: status, stdout: text)
    }

    // MARK: check-config --commands

    private static func commands(_ input: Input, platform: ConfigPlatform, otherPlatforms: Bool, json: Bool,
                                 environment: [String: String]) -> Output {
        if input.loaded.hasErrors {
            let lines = input.loaded.warnings.map { "\(input.label ?? "config"): \($0)\n" }.joined()
            return json
                ? Output(status: 1, stderr: errorJSON("unreadable", input.loaded.warnings.map(\.description).joined(separator: "; ")))
                : Output(status: 1, stderr: lines)
        }
        let user = input.user ?? [:]
        let reach = ConfigReach(user: user, platform: platform, environment: environment)
        var entries = reach.entries, incomplete = Set(reach.incomplete)
        if otherPlatforms {
            for other in ConfigPlatform.allCases where other != platform
            && user["platform"]?.objectValue?[other.rawValue]?.objectValue != nil {
                let reach = ConfigReach(user: user, platform: other, environment: environment)
                incomplete.formUnion(reach.incomplete)
                for var entry in reach.entries
                where !entries.contains(where: { $0.subject == entry.subject && $0.trigger == entry.trigger }) {
                    entry.platform = other
                    entries.append(entry)
                }
            }
        }
        let programs = entries.filter(\.isProgram), files = entries.filter(\.isFile), addresses = entries.filter(\.isAddress)
        if json {
            let document = AnyJSON.object([
                "file": input.label.map(AnyJSON.string) ?? .null,
                "commands": .array(programs.map(\.json)),
                "files": .array(files.map(\.json)),
                "addresses": .array(addresses.map(\.json)),
                "incomplete": .array(incomplete.sorted().map(AnyJSON.string)),
            ])
            return Output(status: 0, stdout: document.prettyPrinted() + "\n")
        }
        func section(_ entries: [ConfigReach.Entry], _ verb: String, _ noun: String, _ plural: String) -> String {
            let count = entries.isEmpty ? "no \(plural)" : "\(entries.count) \(entries.count == 1 ? noun : plural)"
            return "\(verb) \(count)\n" + entries.map { "\n" + $0.text }.joined()
        }
        let missing = incomplete.sorted().map {
            ConfigReach.printable("INCOMPLETE: the popups of \($0) open too many others to follow, so what those do is not listed") + "\n\n"
        }.joined()
        return Output(status: 0, stdout: missing + "\(input.label ?? "built-in defaults"): " + [
            section(programs, "runs", "command", "commands"),
            section(files, "reads", "file", "files"),
            section(addresses, "asks or links to", "address", "addresses"),
        ].joined(separator: "\n"))
    }

    // MARK: print-config

    static let printUsage = "usage: vestal print-config [path|-] [--origins | --expanded | --templates]"

    /// `vestal print-config [path|-] [--origins]`: the effective config
    /// (defaults and platform block merged in) as pretty JSON with sorted
    /// keys. Warnings go to stderr so stdout stays valid JSON. `--origins`
    /// prints each leaf as `pointer  value  layer` instead: which layer won.
    public static func printConfig(
        _ arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = CommandRunner.homeDirectory(),
        stdin: () -> Data = { FileHandle.standardInput.readDataToEndOfFile() }
    ) -> Output {
        let options: Options
        switch Options.parse(arguments, flags: ["origins", "expanded", "templates"], valued: ["config"]) {
        case .success(let parsed): options = parsed
        case .failure(let problem): return usageError(problem.message, usage: printUsage, json: false)
        }
        guard let path = options.path else { return usageError("give one path at most", usage: printUsage, json: false) }
        let input = Input.read(path, environment: environment, home: home, stdin: stdin,
                               platform: .current, otherPlatforms: true)
        let loaded = input.loaded
        let label = input.label ?? "config"
        let warnings = loaded.warnings.map { "vestal: \(label): \($0)\n" }.joined()
        if loaded.hasErrors {
            return Output(status: 1, stderr: warnings)
        }
        if options.flags.contains("origins") {
            return Output(status: 0, stdout: origins(loaded.merged, user: input.user ?? [:], platform: .current),
                          stderr: warnings)
        }
        if options.flags.contains("templates") {
            // Built-ins and the user's, each marked.
            let registry = loaded.expanded.registry
            var out: [String: AnyJSON] = [:]
            for name in registry.names {
                guard var entry = registry.lookup(name)?.json.objectValue else { continue }
                entry["builtin"] = .bool(registry.user[name] == nil)
                out[name] = .object(entry)
            }
            return Output(status: 0, stdout: AnyJSON.object(out).prettyPrinted() + "\n", stderr: warnings)
        }
        if options.flags.contains("expanded") {
            return Output(status: 0, stdout: loaded.expanded.tree.prettyPrinted() + "\n", stderr: warnings)
        }
        return Output(status: 0, stdout: loaded.merged.prettyPrinted() + "\n", stderr: warnings)
    }

    /// `print-config --origins`: every leaf of `merged` (a scalar, or an
    /// empty object or list; a list's elements come from one layer) as
    /// `pointer  value  layer`, the pointer into the file of that layer,
    /// aligned, in pointer order.
    public static func origins(_ merged: AnyJSON, user: [String: AnyJSON], platform: ConfigPlatform) -> String {
        var rows: [(pointer: String, value: String, layer: String)] = []
        func visit(_ value: AnyJSON, _ segments: [String]) {
            switch value {
            case .object(let members) where !members.isEmpty:
                for key in members.keys.sorted() { visit(members[key]!, segments + [key]) }
            case .array(let items) where !items.isEmpty:
                for (i, item) in items.enumerated() { visit(item, segments + [String(i)]) }
            default:
                let origin = ConfigDiagnostics.origin(of: segments, user: user, platform: platform)
                rows.append((origin.pointer, value.compactPrinted(), origin.layer.rawValue))
            }
        }
        visit(merged, [])
        let pointerWidth = rows.map(\.pointer.count).max() ?? 0
        let valueWidth = min(40, rows.map(\.value.count).max() ?? 0)
        return rows.map { row in
            padRight(row.pointer, pointerWidth) + "  " + padRight(row.value, valueWidth) + "  " + row.layer + "\n"
        }.joined()
    }

    // MARK: schema

    static let schemaUsage = "usage: vestal schema [--config <path>] [--out <file>]"

    /// `vestal schema [--config <path>] [--out <file>]`: the JSON
    /// Schema of the config file. `--config` adds that config's own
    /// templates as types; a config without templates gets the same schema.
    public static func schema(_ arguments: [String], home: String = CommandRunner.homeDirectory()) -> Output {
        let options: Options
        switch Options.parse(arguments, flags: [], valued: ["config", "out"]) {
        case .success(let parsed): options = parsed
        case .failure(let problem): return usageError(problem.message, usage: schemaUsage, json: false)
        }
        guard options.positional.isEmpty else {
            return usageError("'schema' takes no arguments besides its options", usage: schemaUsage, json: false)
        }
        var templates: TemplateRegistry?
        if let config = options.values["config"] {
            switch SourceCommands.load(config, environment: [:], home: home) {
            case .failure(let error): return Output(status: 1, stderr: "vestal: \(error)\n")
            case .success(let loaded):
                // The config's own templates become types.
                if !loaded.expanded.registry.user.isEmpty { templates = loaded.expanded.registry }
            }
        }
        let text = ConfigSchema.text(templates: templates)
        guard let out = options.values["out"] else { return Output(status: 0, stdout: text) }
        let path = CommandRunner.expandTilde(out, home: home)
        do {
            try Data(text.utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
        } catch {
            return Output(status: 1, stderr: "vestal: can't write \(path): \(error.localizedDescription)\n")
        }
        return Output(status: 0)
    }

    // MARK: Input

    /// The config a command reads: `path` (`-` for stdin), or the file
    /// vestal would load.
    struct Input {
        /// The file's name for messages; nil when there is no file.
        var label: String?
        var loaded: LoadedConfig
        /// The user file's top level, when it parsed.
        var user: [String: AnyJSON]?
        var positions: JSONPositions?

        static func read(_ path: String?, environment: [String: String], home: String, stdin: () -> Data,
                         platform: ConfigPlatform, otherPlatforms: Bool) -> Input {
            let label: String
            let data: Data?
            if path == "-" {
                label = "-"
                data = stdin()
            } else if let path {
                label = CommandRunner.expandTilde(path, home: home)
                data = try? Data(contentsOf: URL(fileURLWithPath: label))
            } else if let resolved = ConfigLoader.resolvePath(environment: environment, home: home) {
                label = resolved
                data = try? Data(contentsOf: URL(fileURLWithPath: label))
            } else {
                return Input(label: nil, loaded: ConfigLoader.load(path: nil, platform: platform))
            }
            guard let data else {
                // Unreadable: the loader says why.
                return Input(label: label, loaded: ConfigLoader.load(path: label, platform: platform))
            }
            let loaded = ConfigLoader.load(data: data, path: label, platform: platform, otherPlatforms: otherPlatforms)
            var user: [String: AnyJSON]?
            if case .success(let tree) = AnyJSON.parse(data) { user = tree.objectValue }
            return Input(label: label, loaded: loaded, user: user, positions: user == nil ? nil : JSONPositions(data))
        }
    }

    // MARK: Options

    /// Parsed arguments: flags (`--json`), options with a value (`--out f`
    /// or `--out=f`) and positional arguments (`-` is one). After `--`,
    /// everything is positional, so `check-config -- --odd-name.json` reads
    /// that file.
    struct Options {
        var positional: [String] = []
        var flags: Set<String> = []
        var values: [String: String] = [:]

        struct Problem: Error {
            var message: String
        }

        /// The single path: positional or `--config`; `.some(nil)` for none,
        /// nil when more than one is given.
        var path: String?? {
            let given = positional + (values["config"].map { [$0] } ?? [])
            return given.count <= 1 ? .some(given.first) : nil
        }

        static func parse(_ arguments: [String], flags: Set<String>, valued: Set<String>) -> Result<Options, Problem> {
            var options = Options()
            var i = 0
            while i < arguments.count {
                let argument = arguments[i]
                i += 1
                if argument == "--" {
                    options.positional += arguments[i...]
                    break
                }
                guard argument.hasPrefix("--") else {
                    options.positional.append(argument)
                    continue
                }
                var name = String(argument.dropFirst(2))
                var value: String?
                if let equals = name.firstIndex(of: "=") {
                    value = String(name[name.index(after: equals)...])
                    name = String(name[..<equals])
                }
                if flags.contains(name) && value == nil {
                    options.flags.insert(name)
                } else if valued.contains(name) {
                    if value == nil {
                        guard i < arguments.count else { return .failure(Problem(message: "--\(name) needs a value")) }
                        value = arguments[i]
                        i += 1
                    }
                    options.values[name] = value
                } else {
                    let known = (flags.union(valued)).map { "--" + $0 }
                    let hint = DidYouMean.phrase(DidYouMean.suggestions(for: "--" + name, among: known)).map { "; \($0)" } ?? ""
                    return .failure(Problem(message: "unknown option '--\(name)'\(hint)"))
                }
            }
            return .success(options)
        }
    }

    /// Exit 2 with the message and usage on stderr, or with `--json`, the
    /// JSON error object.
    static func usageError(_ message: String, usage: String, json: Bool) -> Output {
        if json { return Output(status: 2, stderr: errorJSON("usage", message)) }
        return Output(status: 2, stderr: "vestal: \(message)\n\(usage)\n")
    }

    /// `{"error": {"code": ..., "message": ..., "suggestion": ...}}` and a newline.
    static func errorJSON(_ code: String, _ message: String, suggestion: String? = nil) -> String {
        var error: [String: AnyJSON] = ["code": .string(code), "message": .string(message)]
        if let suggestion { error["suggestion"] = .string(suggestion) }
        return AnyJSON.object(["error": .object(error)]).compactPrinted() + "\n"
    }
}
