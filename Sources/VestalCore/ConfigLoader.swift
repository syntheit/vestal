import Foundation

// MARK: - Config loading
//
// Which file, in order:
//   1. $VESTAL_CONFIG, when set and non-empty (`~/` expands). If that file is
//      missing, the defaults run and a warning says so.
//   2. $XDG_CONFIG_HOME/vestal/config.json, or ~/.config/vestal/config.json
//      when XDG_CONFIG_HOME is unset, empty or relative, if the file exists.
//      A link whose target is missing counts as a file that can't be read.
//   3. No file: the built-in defaults alone.
//
// Layers, merged as JSON before decoding (see `merge`): the built-in defaults
// (DefaultConfig), then the user file without its `platform` key, then the
// user file's `platform.macos` or `platform.linux` block. Loading never
// fails: a file that can't be read or parsed leaves the defaults in effect,
// and `warnings` says why.

public enum ConfigPlatform: String, CaseIterable, Sendable {
    case macos, linux

    public static var current: ConfigPlatform {
        #if os(macOS)
        return .macos
        #else
        return .linux
        #endif
    }
}

public struct ConfigWarning: Equatable, Sendable, CustomStringConvertible {
    public enum Kind: String, Equatable, Sendable {
        case unreadable        // the file is missing or can't be read; defaults used
        case invalidJSON       // not JSON, or the top level isn't an object; defaults used
        case unknownKey        // ignored
        case unknownType       // a source or widget type vestal doesn't know
        case wrongType         // a value of the wrong JSON type; treated as absent
        case missingKey        // a required key is absent
        case invalidValue      // a bad duration, enum value or shortcut key
        case missingReference  // names a widget or source that doesn't exist
    }

    public var kind: Kind
    /// Where, as a JSON path (`widgets.agenda.maxEvents`, `views.main.children[2]`);
    /// empty for the file as a whole.
    public var path: String
    public var message: String
    /// Position in the file, for parse errors and repeated keys.
    public var line: Int?
    public var column: Int?
    /// The place as a pointer into the file, for repeated keys (`path` is empty).
    var pointer: String?
    /// Set when only the other platform's block triggers this warning.
    public var platform: ConfigPlatform?
    /// The diagnostic code `check-config --json` reports;
    /// nil means the kind's usual one (`code`).
    public var specificCode: String?
    /// Did-you-mean candidates, best first (at most 3).
    public var suggestions: [String]
    /// For a wrong type or value: what was expected and what was found.
    public var expected: String?
    public var found: String?
    /// Set for the findings that aren't warnings: template errors
    /// (`error`) and the legacy adapter's notes (`info`). Nil: the kind
    /// decides (`isError`).
    public var severity: ConfigDiagnostic.Severity?
    /// For an expression problem: the UTF-8 offset inside the whole field.
    public var exprOffset: Int?

    public init(kind: Kind, path: String = "", message: String,
                line: Int? = nil, column: Int? = nil, platform: ConfigPlatform? = nil,
                code: String? = nil, severity: ConfigDiagnostic.Severity? = nil, suggestions: [String] = [],
                expected: String? = nil, found: String? = nil) {
        self.kind = kind; self.path = path; self.message = message
        self.line = line; self.column = column; self.platform = platform
        self.specificCode = code; self.severity = severity; self.suggestions = suggestions
        self.expected = expected; self.found = found
    }

    /// 0.5.0 took the first value, so both are named.
    init(_ duplicate: JSONPositions.Duplicate) {
        func short(_ value: AnyJSON) -> String {
            let text = value.canonicalText()
            return text.count > 40 ? text.prefix(39) + "…" : text
        }
        let key = duplicate.pointer.split(separator: "/").last ?? ""
        self.init(kind: .invalidValue,
                  message: "\"\(key)\" is set twice: \(short(duplicate.last)) counts, not the \(short(duplicate.first)) before it",
                  line: duplicate.position.line, column: duplicate.position.column, code: "duplicate-key")
        pointer = duplicate.pointer
    }

    /// The diagnostic code.
    public var code: String {
        if let specificCode { return specificCode }
        switch kind {
        case .unreadable: return "unreadable"
        case .invalidJSON: return "json-syntax"
        case .unknownKey: return "unknown-key"
        case .unknownType: return "unknown-type"
        case .wrongType: return "type-mismatch"
        case .missingKey: return "missing-required"
        case .invalidValue: return "invalid-value"
        case .missingReference: return "unknown-source"
        }
    }

    /// True for the kinds that make vestal ignore the file and run on the
    /// defaults.
    public var isError: Bool { kind == .unreadable || kind == .invalidJSON }

    public var description: String {
        var text = message
        if let line {
            text = "line \(line)" + (column.map { ", column \($0)" } ?? "") + ": " + text
        } else if !path.isEmpty {
            text = "\(path): \(text)"
        }
        if let platform { text = "[\(platform.rawValue)] " + text }
        return text
    }

    /// `description` with the did-you-mean, which `check-config` prints apart.
    var withSuggestions: String {
        description + (DidYouMean.phrase(suggestions).map { "; \($0)" } ?? "")
    }
}

public struct LoadedConfig: Equatable, Sendable {
    /// The file that was read (or failed to read); nil when there is none.
    public var path: String?
    public var config: Config
    /// The merged JSON the config was decoded from (what `print-config` shows).
    public var merged: AnyJSON
    public var warnings: [ConfigWarning]
    /// Info diagnostics (the legacy adapter's `legacy` notes); never warnings.
    public var notes: [ConfigWarning]
    /// `merged` after the legacy adapter and template expansion (what the
    /// render engine reads, and `print-config --expanded` shows).
    public var expanded: ExpandedConfig

    public init(path: String?, config: Config, merged: AnyJSON, warnings: [ConfigWarning],
                notes: [ConfigWarning] = [], expanded: ExpandedConfig? = nil) {
        self.path = path; self.config = config; self.merged = merged; self.warnings = warnings
        self.notes = notes
        self.expanded = expanded ?? ConfigExpansion.expand(merged)
    }

    /// The file couldn't be read or parsed; the defaults are in effect.
    public var hasErrors: Bool { warnings.contains { $0.isError } }

    /// Why, with the file's path.
    var problems: String {
        "\(path ?? "the config"): " + warnings.filter(\.isError).map(\.description).joined(separator: "; ")
    }

    /// The warnings as a running vestal reports them (its log, `status`).
    public var runtimeWarnings: [String] {
        warnings.map { $0.isError ? "\($0); using the built-in defaults" : $0.withSuggestions }
    }
}

public enum ConfigLoader {

    // MARK: Resolution

    /// Where vestal looks when $VESTAL_CONFIG is not set.
    public static func searchPath(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = CommandRunner.homeDirectory()
    ) -> String {
        let xdg = environment["XDG_CONFIG_HOME"] ?? ""
        let base = xdg.hasPrefix("/") ? xdg : "\(home)/.config"
        return "\(base)/vestal/config.json"
    }

    /// The file vestal reads, whether or not it exists yet: what the
    /// resident app watches for changes.
    public static func watchedPath(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = CommandRunner.homeDirectory()
    ) -> String {
        resolvePath(environment: environment, home: home, fileExists: { _ in true })
            ?? searchPath(environment: environment, home: home)
    }

    /// The config file to read, or nil for the defaults alone.
    public static func resolvePath(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = CommandRunner.homeDirectory(),
        fileExists: (String) -> Bool = { ConfigLoader.entryExists($0) }
    ) -> String? {
        if let explicit = environment["VESTAL_CONFIG"], !explicit.isEmpty {
            return CommandRunner.expandTilde(explicit, home: home)
        }
        let candidate = searchPath(environment: environment, home: home)
        return fileExists(candidate) ? candidate : nil
    }

    /// Whether anything is at `path`, even a link whose target is missing.
    public static func entryExists(_ path: String) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: path)) != nil
    }

    /// The paths to watch for the config at `path`: its own and, when it is a
    /// link whose target is missing, the target's, or that of the first
    /// folder missing on the way to it.
    public static func watchedEntries(_ path: String) -> [String] {
        guard var entry = missingTarget(path) else { return [path] }
        while true {
            let folder = (entry as NSString).deletingLastPathComponent
            if folder.isEmpty || FileManager.default.fileExists(atPath: folder) { return [path, entry] }
            entry = folder
        }
    }

    /// Where the link at `path` leads, through any further links, when no
    /// file is there.
    private static func missingTarget(_ path: String) -> String? {
        guard !FileManager.default.fileExists(atPath: path) else { return nil }
        var target = path
        for _ in 0..<40 {  // links may lead in a circle
            guard let next = try? FileManager.default.destinationOfSymbolicLink(atPath: target) else { break }
            let folder = (target as NSString).deletingLastPathComponent as NSString
            target = next.hasPrefix("/") ? next : folder.appendingPathComponent(next)
        }
        return target == path ? nil : target
    }

    // MARK: Loading

    /// The config vestal runs with, from the file `resolvePath` picks.
    public static func load(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = CommandRunner.homeDirectory(),
        platform: ConfigPlatform = .current
    ) -> LoadedConfig {
        load(path: resolvePath(environment: environment, home: home), platform: platform)
    }

    /// The config from a given file; nil means the defaults alone.
    public static func load(path: String?, platform: ConfigPlatform = .current) -> LoadedConfig {
        guard let path else {
            return make(path: nil, merged: DefaultConfig.tree, warnings: [])
        }
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            let problem = if FileManager.default.fileExists(atPath: path) {
                "can't read the file (\(error.localizedDescription))"
            } else if let target = missingTarget(path) {
                "a link to \(target), which is missing"
            } else {
                "no such file"
            }
            return failed(path: path, ConfigWarning(kind: .unreadable, message: problem))
        }
        return load(data: data, path: path, platform: platform)
    }

    /// The config from a file's contents. `otherPlatforms` also checks the
    /// other OS's `platform` block (its warnings are tagged).
    public static func load(data: Data, path: String? = nil, platform: ConfigPlatform = .current,
                            otherPlatforms: Bool = true) -> LoadedConfig {
        load(JSONPositions.read(data), path: path, platform: platform, otherPlatforms: otherPlatforms)
    }

    static func load(_ document: Result<(tree: AnyJSON, positions: JSONPositions), JSONParseError>, path: String?,
                     platform: ConfigPlatform, otherPlatforms: Bool) -> LoadedConfig {
        let user: [String: AnyJSON]
        var warnings: [ConfigWarning]
        switch document {
        case .failure(let error):
            return failed(path: path, ConfigWarning(
                kind: .invalidJSON, message: "invalid JSON: \(error.message)",
                line: error.line, column: error.column))
        case .success((let tree, let positions)):
            guard case .object(let object) = tree else {
                return failed(path: path, ConfigWarning(
                    kind: .invalidJSON, message: "the top level must be an object, not \(tree.kindDescription)"))
            }
            user = object
            warnings = positions.duplicates.map(ConfigWarning.init)
        }

        warnings += ConfigValidator.validatePlatformBlock(user["platform"])
        let merged = layer(defaults: DefaultConfig.tree, user: user, platform: platform)
        warnings += validate(merged, user: user, platform: platform)

        // The other platform's block never reaches this machine's config,
        // but it is the same file: report its problems too, tagged.
        for other in ConfigPlatform.allCases where otherPlatforms && other != platform {
            guard user["platform"]?.objectValue?[other.rawValue]?.objectValue != nil else { continue }
            let seen = Set(warnings.map(\.description))
            let otherMerged = layer(defaults: DefaultConfig.tree, user: user, platform: other)
            for var warning in validate(otherMerged, user: user, platform: other) {
                // One this OS reports too is left out, unless the other
                // block itself sets the value: then it is its own finding,
                // in that block.
                if seen.contains(warning.description) {
                    let segments = ConfigDiagnostics.segments(of: warning.path, in: otherMerged)
                    guard !segments.isEmpty,
                          ConfigDiagnostics.origin(of: segments, user: user, platform: other).layer == .platform(other)
                    else { continue }
                }
                warning.platform = other
                warnings.append(warning)
            }
        }

        return make(path: path, merged: merged, warnings: warnings, user: user, platform: platform,
                    userViews: userViews(of: user, platform: platform))
    }

    /// The views that the user's file and its platform block name; nil for none.
    static func userViews(of user: [String: AnyJSON], platform: ConfigPlatform) -> Set<String>? {
        let names = objects("views", of: user, platform: platform).joined().map(\.key)
        return names.isEmpty ? nil : Set(names)
    }

    /// The widgets that the user's file or its platform block sets to null.
    private static func removedWidgets(of user: [String: AnyJSON], platform: ConfigPlatform) -> Set<String> {
        Set(objects("widgets", of: user, platform: platform).joined().filter { $0.value == .null }.map(\.key))
    }

    /// `key` of the user's file and of its platform block.
    private static func objects(_ key: String, of user: [String: AnyJSON], platform: ConfigPlatform) -> [[String: AnyJSON]] {
        [user, user["platform"]?.objectValue?[platform.rawValue]?.objectValue].compactMap { $0?[key]?.objectValue }
    }

    private static func validate(_ merged: AnyJSON, user: [String: AnyJSON], platform: ConfigPlatform) -> [ConfigWarning] {
        ConfigValidator.validate(merged, platform: platform, removedWidgets: removedWidgets(of: user, platform: platform)).map { asWritten($0, merged, user: user, platform: platform) }
    }

    /// A finding in a view's list, named after the key the list is written
    /// under. A key in an `order` or in the defaults' own list that names no
    /// widget is no error.
    private static func asWritten(_ warning: ConfigWarning, _ merged: AnyJSON, user: [String: AnyJSON],
                                  platform: ConfigPlatform) -> ConfigWarning {
        let segments = ConfigDiagnostics.segments(of: warning.path, in: merged)
        guard segments.count > 2, segments[0] == "views", segments[2] == "children" else { return warning }
        let origin = ConfigDiagnostics.origin(of: segments, user: user, platform: platform)
        let list = "views.\(segments[1])."
        let isOrder = origin.pointer.contains(JSONPositions.pointer(["views", segments[1], "order"]))
        var warning = warning
        if isOrder { warning.path = list + "order" + warning.path.dropFirst((list + "children").count) }
        if isOrder || origin.layer == .defaults, segments.count == 4, warning.code == "unknown-widget" { warning.severity = nil }
        return warning
    }

    private static func failed(path: String?, _ warning: ConfigWarning) -> LoadedConfig {
        make(path: path, merged: DefaultConfig.tree, warnings: [warning])
    }

    /// The loaded config for a merged tree: decoded, and expanded
    /// (templates, legacy adapter), with the expansion's findings.
    static func make(path: String?, merged: AnyJSON, warnings: [ConfigWarning], user: [String: AnyJSON] = [:],
                     platform: ConfigPlatform = .current, userViews: Set<String>? = nil) -> LoadedConfig {
        var expanded = ConfigExpansion.expand(merged)
        expanded.userViews = userViews
        expanded.removedWidgets = removedWidgets(of: user, platform: platform)
        let config = decode(expanded)
        // A top-level widget of a legacy type is checked by the validator, with
        // the original messages and severities; the expansion's errors about the
        // same instance would repeat them, except those about its source.
        let v03 = Set(SchemaRegistry.widgetTypes.flatMap { [$0.name] + $0.aliases })
        // So is one without a type (the validator reports the missing type).
        let legacyWidgets = (merged.objectValue?["widgets"]?.objectValue ?? [:]).compactMap { key, value -> String? in
            guard let type = value.objectValue?["type"]?.stringValue else { return key }
            return v03.contains(type) ? key : nil
        }
        let expansionWarnings = expanded.warnings.filter { warning in
            warning.severity != .error || expanded.sourceWarnings.contains(warning) || !legacyWidgets.contains { key in
                let base = "widgets.\(key)"
                return warning.path == base || warning.path.hasPrefix(base + ".") || warning.path.hasPrefix(base + "[")
            }
        }
        // Info findings (a hotkey on Linux) are notes, never warnings.
        var all = warnings
        for warning in expansionWarnings.map({ asWritten($0, merged, user: user, platform: platform) })
        where !all.contains(where: { $0.platform == nil && $0.path == warning.path && $0.severity == warning.severity
            && warning.message.hasPrefix($0.message) }) {
            all.append(warning)
        }
        return LoadedConfig(path: path, config: config, merged: merged, warnings: all.filter { $0.severity != .info },
                            notes: expanded.notes + all.filter { $0.severity == .info }, expanded: expanded)
    }

    // MARK: Layering

    /// defaults ⊕ (user without `platform`) ⊕ user.platform[platform]. The
    /// result never contains a `platform` key, and a view's list is its
    /// `children`: `order`, the older name, gives it unless a layer of the user
    /// wrote `children`. Then the `order` stays, and the validator says so.
    public static func layer(defaults: AnyJSON, user: [String: AnyJSON], platform: ConfigPlatform) -> AnyJSON {
        var base = user
        let block = base.removeValue(forKey: "platform")
        // As an `order`, the default list gives way to either name, and
        // `children: null` brings it back.
        var merged = mapViews(withBuiltinTemplates(defaults, user: user, platform: platform)) { _, view in view["order"] = view.removeValue(forKey: "children") }
        merged = merge(merged, .object(base))
        if var overlay = block?.objectValue?[platform.rawValue]?.objectValue {
            overlay["platform"] = nil   // blocks don't nest
            merged = merge(merged, .object(overlay))
        }
        return mapViews(merged) { name, view in
            if view["children"] == nil {
                view["children"] = view.removeValue(forKey: "order")
            } else if view["order"] == defaults.objectValue?["views"]?.objectValue?[name]?.objectValue?["children"] {
                view["order"] = nil
            }
        }
    }

    /// `defaults` with the built-in templates they mean, also those whose
    /// names templates of the user take (`NewerNames`).
    private static func withBuiltinTemplates(_ defaults: AnyJSON, user: [String: AnyJSON], platform: ConfigPlatform) -> AnyJSON {
        let own = objects("templates", of: user, platform: platform).joined().filter { $0.value.objectValue?["override"] != .bool(true) }
        let taken = NewerNames.current.templates.intersection(own.map(\.key))
        guard !taken.isEmpty, case .object(var top) = defaults, let widgets = top["widgets"]?.objectValue else { return defaults }
        top["widgets"] = .object(widgets.mapValues { widget in
            guard case .object(var members) = widget, let type = members["type"]?.stringValue, taken.contains(type) else { return widget }
            members["type"] = .string("_" + type)
            return .object(members)
        })
        return .object(top)
    }

    private static func mapViews(_ config: AnyJSON, _ change: (String, inout [String: AnyJSON]) -> Void) -> AnyJSON {
        guard case .object(var top) = config, case .object(var views)? = top["views"] else { return config }
        for (name, value) in views {
            guard case .object(var view) = value else { continue }
            change(name, &view)
            views[name] = .object(view)
        }
        top["views"] = .object(views)
        return .object(top)
    }

    /// Deep merge: objects merge key by key, recursively; arrays and scalars
    /// in `overlay` replace what `base` has; an explicit `null` in `overlay`
    /// deletes the key. Nulls inside objects the overlay adds are dropped
    /// too (lists are taken as they are).
    public static func merge(_ base: AnyJSON, _ overlay: AnyJSON) -> AnyJSON {
        guard case .object(var result) = base, case .object(let changes) = overlay else {
            return overlay.strippingNulls()
        }
        for (key, value) in changes {
            if value == .null {
                result[key] = nil
            } else if let existing = result[key] {
                result[key] = merge(existing, value)
            } else {
                result[key] = value.strippingNulls()
            }
        }
        return .object(result)
    }

    // MARK: Decoding

    /// The config of a merged tree, expanded. Never fails: decoding is
    /// permissive (see Config), and a tree that isn't an object gives an empty
    /// config.
    public static func decode(_ merged: AnyJSON) -> Config {
        decode(ConfigExpansion.expand(merged))
    }

    static func decode(_ expanded: ExpandedConfig) -> Config {
        let read = expanded.top.filter { Config.CodingKeys(rawValue: $0.key) != nil }
        var config = AnyJSON.object(read).decoded(as: Config.self) ?? Config()
        config.expanded = expanded
        for (name, secret) in DefaultSecrets.needed(by: config.sources.values) where config.secrets[name] == nil {
            config.secrets[name] = secret
        }
        return config
    }
}

extension AnyJSON {
    /// Objects without their null members, recursively through objects.
    /// Lists are left alone: a null there is data (a `match` value, say).
    func strippingNulls() -> AnyJSON {
        guard case .object(let members) = self else { return self }
        return .object(members.compactMapValues { $0 == .null ? nil : $0.strippingNulls() })
    }
}
