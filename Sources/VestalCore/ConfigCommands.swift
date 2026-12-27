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

    /// One argv the config can make vestal run.
    public struct CommandEntry: Equatable, Sendable {
        public var pointer: String
        public var layer: ConfigLayer
        /// What runs it.
        public var trigger: String
        /// Environment keys it adds.
        public var environment: [String]
        public var argv: [String]
        /// Where argv[0] is on this machine; nil when it isn't found.
        public var resolved: String?
        /// Set when only the other platform's block defines it.
        public var platform: ConfigPlatform?

        public var json: AnyJSON {
            var object: [String: AnyJSON] = [
                "pointer": .string(pointer),
                "layer": .string(layer.rawValue),
                "trigger": .string(trigger),
                "env": .array(environment.map(AnyJSON.string)),
                "argv": .array(argv.map(AnyJSON.string)),
                "program": .string(argv.first ?? ""),
                "found": .bool(resolved != nil),
            ]
            if let resolved { object["path"] = .string(resolved) }
            if let platform { object["platform"] = .string(platform.rawValue) }
            return .object(object)
        }
    }

    /// The widgets and views of an expanded config that read the source `name`, as the path of each
    /// (`["widgets", "containers"]`) and a label for messages.
    static func widgetsReading(_ name: String, in top: [String: AnyJSON]) -> [(segments: [String], label: String)] {
        func reads(_ value: AnyJSON) -> Bool {
            switch value {
            case .object(let object): return object["source"]?.stringValue == name || object.values.contains(where: reads)
            case .array(let items): return items.contains(where: reads)
            default: return false
            }
        }
        var found: [(segments: [String], label: String)] = []
        for (key, noun) in [("widgets", "widget"), ("views", "view")] {
            for (entry, value) in (top[key]?.objectValue ?? [:]).sorted(by: { $0.key < $1.key }) where reads(value) {
                found.append(([key, entry], "\(noun) \"\(entry)\""))
            }
        }
        return found
    }

    /// Every argv the merged config can run on `platform`, as written (text
    /// holes are never evaluated), in pointer order.
    public static func commandEntries(user: [String: AnyJSON], platform: ConfigPlatform,
                                      environment: [String: String]) -> [CommandEntry] {
        let merged = ConfigLoader.layer(defaults: DefaultConfig.tree, user: user, platform: platform)
        let top = merged.objectValue ?? [:]
        var entries: [CommandEntry] = []
        func add(_ segments: [String], _ trigger: String, _ argv: [String], env: [String] = []) {
            let origin = ConfigDiagnostics.origin(of: segments, user: user, platform: platform)
            entries.append(CommandEntry(
                pointer: origin.pointer, layer: origin.layer, trigger: trigger, environment: env, argv: argv,
                resolved: argv.first.flatMap { CommandRunner.resolveExecutable($0, environment: environment) }))
        }
        func strings(_ value: AnyJSON?) -> [String]? {
            value?.arrayValue.flatMap { items in
                let strings = items.compactMap(\.stringValue)
                return strings.count == items.count ? strings : nil
            }
        }

        for (name, value) in (top["sources"]?.objectValue ?? [:]).sorted(by: { $0.key < $1.key }) {
            guard let source = value.objectValue, source["type"]?.stringValue.map(SourceConfig.canonicalType) == "command",
                  let argv = strings(source["argv"]), !argv.isEmpty else { continue }
            let refresh = source["refresh"]?.stringValue ?? SourceConfig.defaultRefresh
            let env = (source["env"]?.objectValue ?? [:]).keys.sorted()
            add(["sources", name, "argv"], "source \"\(name)\", every \(refresh), shown or hidden", argv, env: env)
        }
        let expanded = ConfigExpansion.expand(merged)
        let expandedSources = expanded.top["sources"]?.objectValue ?? [:]
        var hosts: Set<String> = []
        for (name, value) in (top["widgets"]?.objectValue ?? [:]).sorted(by: { $0.key < $1.key }) {
            guard let widget = value.objectValue, let type = widget["type"]?.stringValue else { continue }
            switch OriginalWidgets.canonicalType(type) {
            case "systemBar":
                if let argv = strings(widget["privacy"]?.objectValue?["command"]), !argv.isEmpty {
                    add(["widgets", name, "privacy", "command"],
                        "widget \"\(name)\": the p key or a click on the privacy item", argv)
                }
            case "systemHealth":
                for (i, host) in (widget["hosts"]?.arrayValue ?? []).enumerated() {
                    // What its provider's template runs: the source
                    // `host:<name>`, made by the first widget with the name.
                    guard let host = host.objectValue, host["source"] == nil, host["url"]?.stringValue != nil,
                          let hostName = host["name"]?.stringValue, top["sources"]?.objectValue?["host:\(hostName)"] == nil,
                          let source = expandedSources["host:\(hostName)"]?.objectValue, source["type"] == .string("command"),
                          let argv = strings(source["argv"]), !argv.isEmpty, hosts.insert(hostName).inserted else { continue }
                    let refresh = source["refresh"]?.stringValue ?? SourceConfig.defaultRefresh
                    let shown = source["when"]?.stringValue == "visible" ? " while the dashboard is shown" : ", shown or hidden"
                    let env = (source["env"]?.objectValue ?? [:]).keys.sorted()
                    add(["widgets", name, "hosts", String(i), "url"],
                        "widget \"\(name)\", host \"\(hostName)\": every \(refresh)\(shown)", argv, env: env)
                }
            default:
                break
            }
        }
        // Named sources whose type is a source template (`foyer`, the
        // user's own) run what their expanded body says.
        for (name, value) in expandedSources.sorted(by: { $0.key < $1.key }) {
            guard let source = value.objectValue, source["type"]?.stringValue.map(SourceConfig.canonicalType) == "command",
                  let argv = strings(source["argv"]), !argv.isEmpty,
                  let raw = top["sources"]?.objectValue?[name]?.objectValue, let template = raw["type"]?.stringValue,
                  SourceConfig.canonicalType(template) != "command" else { continue }
            let refresh = source["refresh"]?.stringValue ?? SourceConfig.defaultRefresh
            let shown = source["when"]?.stringValue == "visible" ? "while the dashboard is shown" : "shown or hidden"
            let env = (source["env"]?.objectValue ?? [:]).keys.sorted()
            add(["sources", name, "type"], "source \"\(name)\" (template \"\(template)\"), every \(refresh), \(shown)", argv, env: env)
        }
        // `flake` sources run `nix`, whether named or written inline.
        func flakeArgv(_ source: [String: AnyJSON]) -> [String]? {
            guard source["type"]?.stringValue.map(SourceConfig.canonicalType) == "flake",
                  let path = source["path"]?.stringValue, !path.isEmpty else { return nil }
            return (strings(source["argv"]) ?? FlakeInputs.defaultArgv) + [path]
        }
        for (name, value) in (top["sources"]?.objectValue ?? [:]).sorted(by: { $0.key < $1.key }) {
            guard let source = value.objectValue, let argv = flakeArgv(source) else { continue }
            let refresh = source["refresh"]?.stringValue ?? SourceConfig.defaultRefresh(for: "flake")
            add(["sources", name, "path"], "source \"\(name)\", every \(refresh) while the dashboard is shown", argv)
        }
        // Sources the presets define inline (a widget of the preset's type
        // runs them): the expansion names them `inline:…`.
        var presetSources: Set<String> = []
        func visitPresets(_ value: AnyJSON, _ segments: [String], preset: String?, owner: String) {
            switch value {
            case .object(let object):
                var preset = preset
                if let chain = object["$template"]?.arrayValue, let name = chain.last?.stringValue { preset = name }
                if let preset, let name = object["source"]?.stringValue, name.hasPrefix("inline:"),
                   !presetSources.contains(name), let source = expandedSources[name]?.objectValue {
                    let type = source["type"]?.stringValue.map(SourceConfig.canonicalType)
                    let argv = type == "command" ? strings(source["argv"]) : flakeArgv(source)
                    // (A user's own inline source inside a preset's children is listed already.)
                    if let argv, !argv.isEmpty, !entries.contains(where: { $0.argv == argv }) {
                        presetSources.insert(name)
                        let refresh = source["refresh"]?.stringValue ?? SourceConfig.defaultRefresh(for: type ?? "command")
                        let when = source["when"]?.stringValue ?? SourceConfig.defaultWhen(for: type ?? "command")
                        let shown = when == "visible" ? "while the dashboard is shown" : "shown or hidden"
                        let env = (source["env"]?.objectValue ?? [:]).keys.sorted()
                        add(segments + ["type"], "\(owner) (preset \"\(preset)\"), every \(refresh), \(shown)", argv, env: env)
                    }
                }
                for (key, child) in object where !key.hasPrefix("$") { visitPresets(child, segments, preset: preset, owner: owner) }
            case .array(let items):
                for child in items { visitPresets(child, segments, preset: preset, owner: owner) }
            default:
                break
            }
        }
        func addPresetSources() {
            let expandedTop = expanded.top
            for (key, value) in (expandedTop["widgets"]?.objectValue ?? [:]).sorted(by: { $0.key < $1.key }) {
                visitPresets(value, ["widgets", key], preset: nil, owner: "widget \"\(key)\"")
            }
            for (name, view) in (expandedTop["views"]?.objectValue ?? [:]).sorted(by: { $0.key < $1.key }) {
                for (index, child) in (view.objectValue?["children"]?.arrayValue ?? []).enumerated() where child.objectValue != nil {
                    visitPresets(child, ["views", name, "children", String(index)], preset: nil, owner: "view \"\(name)\"")
                }
            }
        }
        // Command secrets, `run` actions and inline command sources
        // anywhere in widgets, views, keys and templates.
        for (name, value) in (top["secrets"]?.objectValue ?? [:]).sorted(by: { $0.key < $1.key }) {
            if let argv = strings(value.objectValue?["command"]), !argv.isEmpty {
                add(["secrets", name, "command"], "secret \"\(name)\", when a source first needs it after a load, and after an HTTP 401 or 403", argv)
            }
        }
        // The built-in default of a secret some source reads and the config
        // does not define (`gh auth token` for `github`).
        for (name, secret) in DefaultSecrets.needed(by: expanded.sources.values).sorted(by: { $0.key < $1.key })
        where top["secrets"]?.objectValue?[name] == nil {
            if let argv = secret.command {
                add(["secrets", name, "command"], "secret \"\(name)\" (built-in default), when a source first needs it after a load, and after an HTTP 401 or 403", argv)
            }
        }
        func owner(_ segments: [String]) -> String {
            guard segments.count >= 2 else { return "the config" }
            switch segments[0] {
            case "widgets": return "widget \"\(segments[1])\""
            case "views": return "view \"\(segments[1])\""
            case "keys": return "key \"\(segments[1])\""
            case "templates": return "template \"\(segments[1])\""
            default: return segments[0]
            }
        }
        func visit(_ value: AnyJSON, _ segments: [String]) {
            switch value {
            case .object(let object):
                if let argv = strings(object["run"]), !argv.isEmpty {
                    let env = (object["env"]?.objectValue ?? [:]).keys.sorted()
                    add(segments + ["run"], "an action of \(owner(segments)) (a click or its key)", argv, env: env)
                }
                if let source = object["source"]?.objectValue,
                   source["type"]?.stringValue.map(SourceConfig.canonicalType) == "command",
                   let argv = strings(source["argv"]), !argv.isEmpty {
                    let refresh = source["refresh"]?.stringValue ?? SourceConfig.defaultRefresh
                    let env = (source["env"]?.objectValue ?? [:]).keys.sorted()
                    add(segments + ["source", "argv"], "an inline source of \(owner(segments)), every \(refresh)", argv, env: env)
                }
                // A source object holds no actions: don't descend into it.
                for (key, child) in object.sorted(by: { $0.key < $1.key }) where key != "source" || child.objectValue == nil {
                    visit(child, segments + [key])
                }
            case .array(let items):
                for (i, child) in items.enumerated() { visit(child, segments + [String(i)]) }
            default:
                break
            }
        }
        for key in ["widgets", "views", "keys", "templates"] {
            if let value = top[key] { visit(value, [key]) }
        }
        addPresetSources()
        // The inline sources left: what popups and source templates run.
        let readers = TreeReaders(model: RenderConfigModel(expanded: expanded))
        for (name, source) in expanded.sources.sorted(by: { $0.key < $1.key }) where name.hasPrefix("inline:") {
            guard let argv = source.type == "command" ? source.argv : flakeArgv(expandedSources[name]?.objectValue ?? [:]),
                  !entries.contains(where: { $0.argv == argv }) else { continue }
            // `<view>/<widget>`, `keys/<key>` or `views/<view>/keys/<key>`.
            var segments = (readers.readers(of: name).first ?? "").split(separator: "/", maxSplits: 3).map(String.init)
            if let widget = segments.last, segments.count == 2, segments[0] != "keys" {
                segments = top["widgets"]?.objectValue?[widget] != nil ? ["widgets", widget] : ["views", segments[0], "children", widget]
            }
            let shown = source.isVisibleOnly ? "while the dashboard is shown" : "shown or hidden"
            add(segments, "an inline source of \(owner(segments)), every \(source.refresh), \(shown)", argv, env: (source.env ?? [:]).keys.sorted())
        }
        return entries.enumerated().sorted {
            ($0.element.pointer, $0.offset) < ($1.element.pointer, $1.offset)
        }.map(\.element)
    }

    private static func commands(_ input: Input, platform: ConfigPlatform, otherPlatforms: Bool, json: Bool,
                                 environment: [String: String]) -> Output {
        if input.loaded.hasErrors {
            let lines = input.loaded.warnings.map { "\(input.label ?? "config"): \($0)\n" }.joined()
            return json
                ? Output(status: 1, stderr: errorJSON("unreadable", input.loaded.warnings.map(\.description).joined(separator: "; ")))
                : Output(status: 1, stderr: lines)
        }
        let user = input.user ?? [:]
        var entries = commandEntries(user: user, platform: platform, environment: environment)
        if otherPlatforms {
            for other in ConfigPlatform.allCases where other != platform
            && user["platform"]?.objectValue?[other.rawValue]?.objectValue != nil {
                for var entry in commandEntries(user: user, platform: other, environment: environment)
                where !entries.contains(where: { $0.argv == entry.argv && $0.trigger == entry.trigger }) {
                    entry.platform = other
                    entries.append(entry)
                }
            }
        }
        if json {
            let document = AnyJSON.object([
                "file": input.label.map(AnyJSON.string) ?? .null,
                "commands": .array(entries.map(\.json)),
            ])
            return Output(status: 0, stdout: document.prettyPrinted() + "\n")
        }
        let file = input.label ?? "built-in defaults"
        guard !entries.isEmpty else { return Output(status: 0, stdout: "\(file): runs no commands\n") }
        var text = "\(file): \(entries.count) command\(entries.count == 1 ? "" : "s")\n"
        for entry in entries {
            var place = entry.pointer
            if entry.layer == .defaults { place += " (built-in defaults)" }
            if let platform = entry.platform { place = "[\(platform.rawValue)] " + place }
            text += "\n\(place)\n"
            text += "  trigger: \(entry.trigger)\n"
            if !entry.environment.isEmpty { text += "  env: \(entry.environment.joined(separator: ", "))\n" }
            let program = entry.argv.first ?? ""
            text += "  program: \(program) (" + (entry.resolved.map { "found: \($0)" } ?? "not found on PATH") + ")\n"
            text += "  argv: \(AnyJSON.array(entry.argv.map(AnyJSON.string)).compactPrinted())\n"
        }
        return Output(status: 0, stdout: text)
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
