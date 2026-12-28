import Foundation

// MARK: - Config validation
//
// The warnings `vestal check-config` prints. The validator walks the merged
// JSON tree next to the permissive decoder in Config.swift: whatever the
// decoder ignores, drops or replaces with a default gets a warning here, with
// its JSON path. Warnings never stop the app.

enum ConfigValidator {
    static func validate(_ merged: AnyJSON, platform: ConfigPlatform = .current, removedWidgets: Set<String> = []) -> [ConfigWarning] {
        guard case .object(let top) = merged else {
            return [ConfigWarning(kind: .invalidJSON, message: "the top level must be an object")]
        }
        var walker = Walker(top: top, platform: platform, removedWidgets: removedWidgets)
        walker.run()
        return walker.warnings
    }

    /// The user file's `platform` key, which never reaches the merged tree.
    static func validatePlatformBlock(_ block: AnyJSON?) -> [ConfigWarning] {
        guard let block, block != .null else { return [] }
        guard case .object(let platforms) = block else {
            return [ConfigWarning(kind: .wrongType, path: "platform",
                                  message: "expected an object, found \(block.kindDescription); ignored",
                                  expected: "object", found: block.jsonTypeName)]
        }
        var warnings: [ConfigWarning] = []
        let known = ConfigPlatform.allCases.map(\.rawValue)
        for key in platforms.keys.sorted() {
            let path = "platform.\(key)"
            guard ConfigPlatform(rawValue: key) != nil else {
                warnings.append(ConfigWarning(kind: .unknownKey, path: path,
                                              message: "unknown platform (expected \(alternatives(known)))",
                                              suggestions: DidYouMean.suggestions(for: key, among: known)))
                continue
            }
            let value = platforms[key]!
            if value == .null { continue }
            guard case .object(let overlay) = value else {
                warnings.append(ConfigWarning(kind: .wrongType, path: path,
                                              message: "expected an object, found \(value.kindDescription); ignored",
                                              expected: "object", found: value.jsonTypeName))
                continue
            }
            if overlay["platform"] != nil {
                warnings.append(ConfigWarning(kind: .unknownKey, path: "\(path).platform",
                                              message: "platform blocks don't nest; ignored"))
            }
        }
        return warnings
    }

    /// "a, b or c"
    static func alternatives(_ values: [String]) -> String {
        guard values.count > 1 else { return values.first ?? "" }
        return values.dropLast().joined(separator: ", ") + " or " + values.last!
    }

    /// A URL an http source can fetch (LiveFetcher checks the same).
    static func isHTTPURL(_ string: String) -> Bool {
        guard let url = URL(string: string), let scheme = url.scheme?.lowercased() else { return false }
        guard scheme == "http" || scheme == "https", let host = url.host, !host.isEmpty else { return false }
        // Foundation on Linux accepts an unterminated IPv6 literal.
        return !string.contains("[") || string.contains("]")
    }
}

private struct Walker: ConfigFindings {
    var warnings: [ConfigWarning] = []
    private let top: [String: AnyJSON]
    /// Sources and widgets the decoder keeps (objects with a string `type`),
    /// for the reference checks. Sources map to their canonical type.
    private var sourceTypes: [String: String] = [:]
    var sourceNames: Set<String> { Set(sourceTypes.keys) }
    var platform: ConfigPlatform { v04.platform }
    var palette: RenderPalette { v04.palette }
    /// Explicit host shortcut letters → where they were set. One keyboard
    /// serves every systemHealth widget.
    private var hostKeys: [String: String] = [:]
    /// The engine-widget checks (ConfigValidatorV04.swift).
    private var v04: V04Checker

    /// The top-level keys besides `platform`, which never reaches the merged tree.
    static let topLevelKeys = SchemaRegistry.topLevel.keyNames.filter { $0 != "platform" }

    init(top: [String: AnyJSON], platform: ConfigPlatform, removedWidgets: Set<String>) {
        self.top = top
        v04 = V04Checker(top: top, platform: platform)
        v04.removedWidgets = removedWidgets
        for (name, value) in top["sources"]?.objectValue ?? [:] {
            if let type = value.objectValue?["type"]?.stringValue {
                sourceTypes[name] = SourceConfig.canonicalType(type)
            }
        }
    }

    mutating func run() {
        for (key, value) in top.sorted(by: { $0.key < $1.key }) {
            switch key {
            case "$schema":
                check(value, .string, key)
            case "version":
                if case .int(let version) = value {
                    if version == 1 { continue }
                    add(.invalidValue, key, "unsupported version \(version) (this vestal reads version 1)")
                } else {
                    check(value, .integer(minimum: nil), key)
                }
            case "hotkey": hotkey(value)
            case "gesture": gesture(value)
            case "theme": theme(value)
            case "sources": sources(value)
            case "widgets": widgets(value)
            case "views": views(value)
            case "secrets": secrets(value)
            case "defaultView":
                check(value, .string, key)
                v04.defaultView(value)
            case "pages":
                check(value, .shape("pages"), key)
                v04.pages(value)
            case "keys":
                check(value, .map(.any), key)
                v04.keys(value, path: key)
            case "functions": v04.functions(value)
            case "templates": templates(value)
            default:
                add(.unknownKey, key, "unknown key (known: \(Self.topLevelKeys.joined(separator: ", ")), platform)",
                    suggestions: DidYouMean.suggestions(for: key, among: Self.topLevelKeys + ["platform"]))
            }
        }
        let shown = top["defaultView"]?.stringValue ?? "main"
        if top["views"] == nil || top["views"]?.objectValue.map({ $0[shown]?.objectValue == nil }) == true {
            if shown == "main" { add(.missingKey, "views.main", "missing; the dashboard shows nothing") }
        }
        // Inline sources inside the engine's widgets get the source checks.
        for inline in v04.inlineSources { source(inline.definition, inline.path, params: inline.params) }
        // A legacy widget's source name is looked up by both walkers.
        for warning in v04.warnings where !warnings.contains(warning) { warnings.append(warning) }
        // A default widget that nothing shows may read a source the user deleted.
        for (name, widget) in DefaultConfig.tree.objectValue?["widgets"]?.objectValue ?? [:]
        where top["widgets"]?.objectValue?[name] == widget && !v04.namedWidgets.contains(name) {
            warnings.removeAll { $0.code == "unknown-source" && $0.path == "widgets.\(name).source" }
        }
    }

    /// A hotkey that doesn't parse registers nothing.
    private mutating func hotkey(_ value: AnyJSON) {
        check(value, .string, "hotkey")
        guard let text = value.stringValue else { return }
        do {
            _ = try HotkeySpec(parsing: text)
            // Reported, not silently ignored.
            if v04.platform == .linux {
                warnings.append(ConfigWarning(
                    kind: .invalidValue, path: "hotkey",
                    message: "'\(text)' is not grabbed on Linux: bind `vestal toggle` in the compositor (Hyprland: programs.vestal.hyprland.enable)",
                    code: "unsupported-platform", severity: .info, found: text))
            }
        } catch let error as HotkeyParseError {
            add(.invalidValue, "hotkey", "'\(text)': \(error.detail); no hotkey is registered", code: "invalid-key", found: text)
        } catch {
            add(.invalidValue, "hotkey", "'\(text)': \(error); no hotkey is registered", code: "invalid-key", found: text)
        }
    }

    /// A gesture only macOS reads; Linux accepts it and does nothing.
    private mutating func gesture(_ value: AnyJSON) {
        check(value, .oneOf(["pinch"]), "gesture")
        if v04.platform == .linux, let text = value.stringValue {
            warnings.append(ConfigWarning(
                kind: .invalidValue, path: "gesture",
                message: "'\(text)' is macOS only: bind `vestal toggle` in the compositor",
                code: "unsupported-platform", severity: .info, found: text))
        }
    }

    // MARK: Theme

    private mutating func theme(_ value: AnyJSON) {
        let theme = value.objectValue ?? [:]
        if let palette = theme["palette"]?.stringValue {
            oneOf(palette, "theme.palette", ThemeConfig.palettes + (theme["palettes"]?.objectValue?.keys.sorted() ?? []))
        }
        check(value, .shape("theme"), "theme")
        for name in (theme["palettes"]?.objectValue ?? [:]).keys.sorted() where NewerNames.current.palettes.contains(name) {
            warnings.append(NewerNames.note("palette", name, path: "theme.palettes.\(name)"))
        }
        for problem in RenderPalette(theme: value).problems where problem.hasPrefix("color") {
            add(.invalidValue, "theme.colors", problem, code: "unknown-color")
        }
        themeBackground(theme)
        themeFonts(theme)
        themeDim(theme)
    }

    /// `theme.typeface` and `theme.fonts`. A family that is neither bundled
    /// nor installed draws as its role's default.
    private mutating func themeFonts(_ theme: [String: AnyJSON]) {
        if let font = theme["font"]?.stringValue { v04.fontFamilies(font, path: "theme.font") }
        for role in Typefaces.roles {
            if let family = theme["fonts"]?.objectValue?[role]?.stringValue { v04.fontFamilies(family, path: "theme.fonts.\(role)") }
        }
    }

    /// The parameters each library background reads.
    private static let backgroundKeys: [String: Set<String>] = [
        "mesh": ["colors"], "artmesh": ["colors", "source", "artwork"], "load": ["source", "value"], "weather": ["source", "condition"],
    ]

    /// `theme.background` as an object with `type` and the parameters of that
    /// background.
    private mutating func themeBackground(_ theme: [String: AnyJSON]) {
        guard let members = theme["background"]?.objectValue, let type = members["type"]?.stringValue else { return }
        let path = "theme.background"
        let used = Self.backgroundKeys[type] ?? []
        for key in SchemaRegistry.shape("background").keyNames where key != "type" && members[key] != nil && !used.contains(key) {
            add(.invalidValue, "\(path).\(key)", "has no effect on the \(type) background", code: "ignored")
        }
        if members["colors"]?.arrayValue?.count ?? 0 > 4 { add(.invalidValue, "\(path).colors", "only the first four colors are used", code: "ignored") }
        for key in ["value", "condition", "artwork"] {
            // A weather condition written as is isn't an expression.
            if key == "condition", let text = members[key]?.stringValue,
               Backgrounds.conditions.contains(text.trimmingCharacters(in: .whitespaces)) { continue }
            v04.expr(members[key], path: "\(path).\(key)", scope: V04Checker.baseScope)
        }
    }

    /// On Linux with the compositor's blur (`backdrop: "compositor"`), a
    /// `theme.dim` below Hyprland's default `ignore_alpha` (0.3) leaves the
    /// window's pixels too transparent to blur behind.
    private mutating func themeDim(_ theme: [String: AnyJSON]) {
        guard let number = theme["dim"]?.numberValue, number >= 0 else { return }
        let found = theme["dim"]!.canonicalText()
        let background = theme["background"]?.stringValue ?? "aurora"
        if v04.platform == .linux, number < 0.3, background != "none", theme["backdrop"]?.stringValue == "compositor" {
            add(.invalidValue, "theme.dim",
                "\(found) is below Hyprland's default ignore_alpha (0.3): Hyprland won't blur behind the dashboard "
                + "(only the aurora's ribbons, if any); use at least 0.3, or lower programs.vestal.hyprland.ignoreAlpha",
                found: found)
        }
    }

    // MARK: Sources

    private mutating func sources(_ value: AnyJSON) {
        guard let entries = object(value, "sources") else { return }
        for (name, entry) in entries.sorted(by: { $0.key < $1.key }) {
            if name.hasPrefix("inline:") {
                add(.invalidValue, "sources.\(name)", "names starting with \"inline:\" are for inline sources; rename it")
            }
            source(entry, "sources.\(name)")
        }
    }

    /// One source definition, named or inline; `params` are those of the
    /// template it is written in.
    private mutating func source(_ entry: AnyJSON, _ path: String, params: Set<String> = []) {
        guard let source = object(entry, path, "source ignored"),
              let type = entryType(source, path, what: "source")
        else { return }
        let canonical = SourceConfig.canonicalType(type)
        if SourceConfig.keysByType[canonical] == nil, let template = v04.registry.lookup(type), template.isSource {
            // A source template: the expansion checks its parameters.
            v04.sourceFields(source, path: path, params: params)
            let body = template.source?.objectValue ?? [:]
            // The key without which the expanded source can't run at all.
            if let concrete = body["type"]?.stringValue.map(SourceConfig.canonicalType),
               let key = ["http": "url", "command": "argv", "file": "path"][concrete],
               isAbsent(body[key]), isAbsent(source[key]) {
                add(.missingKey, path, "missing \"\(key)\": the \(concrete) source that template \"\(type)\" makes has none; it never fetches")
            }
            return
        }
        guard let declared = SchemaRegistry.sourceTypes.first(where: { $0.name == canonical }) else {
            let known = SourceConfig.keysByType.keys.sorted()
            add(.unknownType, "\(path).type", "unknown source type \"\(type)\" (expected \(ConfigValidator.alternatives(known)))",
                suggestions: DidYouMean.suggestions(for: type, among: known), found: type)
            return
        }
        var members = source.filter { $0.key != "type" }
        // Decoded in upper case.
        if let method = source["method"]?.stringValue { members["method"] = .string(method.uppercased()) }
        check(members, declared.keys, path, for: "\(canonical) sources", otherwise: "the source never fetches")
        v04.sourceFields(source, path: path, params: params)
        if canonical == "claude" { ignoredClaudeOptions(source, path) }
        for key in declared.keyNames {
            Self.texts(source[key], "\(path).\(key)") { text, path in
                if ["url", "also", "caldav"].contains(key), !LoadTimeText.hasHoles(text), !ConfigValidator.isHTTPURL(text) {
                    add(.invalidValue, path, "not an http(s) URL")
                }
                if ["url", "also", "headers", "body", "argv", "env"].contains(key) { secretLiteral(text, path) }
            }
        }
    }

    /// Every string in `value` with its path.
    private static func texts(_ value: AnyJSON?, _ path: String, _ body: (String, String) -> Void) {
        switch value {
        case .string(let text)?: body(text, path)
        case .array(let items)?: for (i, item) in items.enumerated() { texts(item, "\(path)[\(i)]", body) }
        case .object(let members)?: for key in members.keys.sorted() { texts(members[key], "\(path).\(key)", body) }
        default: break
        }
    }

    /// A literal-looking token in a URL or header: a
    /// run of 20 or more of `[A-Za-z0-9_-]` after `Bearer `, `token=` or
    /// `key=`. Secrets belong in `secrets`, not in the config (the Nix store
    /// is world-readable).
    private mutating func secretLiteral(_ text: String, _ path: String) {
        let lower = text.lowercased()
        for marker in ["bearer ", "token=", "key="] {
            var searchStart = lower.startIndex
            while let range = lower.range(of: marker, range: searchStart..<lower.endIndex) {
                let run = lower[range.upperBound...].prefix { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
                if run.count >= 20 {
                    add(.invalidValue, path, "looks like a literal token (secret-literal); define it under \"secrets\" "
                        + "and write {{ $secrets.<name> }} instead")
                    return
                }
                searchStart = range.upperBound
            }
        }
    }

    // MARK: Secrets

    private mutating func secrets(_ value: AnyJSON) {
        check(value, .map(.shape("secret")), "secrets")
        for (name, entry) in (value.objectValue ?? [:]).sorted(by: { $0.key < $1.key }) {
            guard let secret = entry.objectValue else { continue }
            let given = ["file", "env", "command"].filter { !isAbsent(secret[$0]) }
            if given.isEmpty { add(.missingKey, "secrets.\(name)", "needs \"file\", \"env\" or \"command\"") }
            if given.count > 1 {
                add(.invalidValue, "secrets.\(name)", "give one of \"file\", \"env\" or \"command\"; \"\(given[0])\" is used")
            }
        }
    }

    // MARK: Templates

    /// The definitions as written; `TemplateRegistry` reports those it can't use.
    private mutating func templates(_ value: AnyJSON) {
        for (name, template) in (value.objectValue ?? [:]).sorted(by: { $0.key < $1.key }) where template.objectValue != nil {
            check(template, .shape("template"), "templates.\(name)")
        }
        v04.templates()
    }

    // MARK: Widgets

    private mutating func widgets(_ value: AnyJSON) {
        guard let entries = object(value, "widgets") else { return }
        for (name, entry) in entries.sorted(by: { $0.key < $1.key }) {
            let path = "widgets.\(name)"
            guard let widget = object(entry, path, "widget ignored"),
                  let type = entryType(widget, path, what: "widget")
            else { continue }
            let canonical = OriginalWidgets.canonicalType(type)
            guard let preset = SchemaRegistry.presetWidgetTypes.first(where: { $0.name == canonical }) else {
                // The engine's own types, templates, and unknown types.
                v04.widget(entry, path: path, scope: V04Checker.baseScope)
                continue
            }
            // A legacy type: its keys, the preset's extra parameters and the
            // common fields, which the engine-widget checks look at.
            presetKeys(widget, preset, path)
            let params = TemplateRegistry.standard.lookup(canonical)?.params ?? [:]
            let scope = v04.common(widget.filter { WidgetTypes.commonFields.contains($0.key) && $0.key != "source" && params[$0.key] == nil },
                                   path: path, scope: V04Checker.baseScope.adding(params.keys), inTemplate: false)
            // The expansion reports the preset's extra parameters of a wrong type.
            for (key, value) in widget.sorted(by: { $0.key < $1.key }) {
                guard let param = params[key] else { continue }
                if ComputedValue.isExpression(value) {
                    v04.literal(value, path: "\(path).\(key)", scope: scope)
                } else if let type = SchemaRegistry.parameterTypes["\(canonical).\(key)"], param.accepts(value) {
                    check(value, type, "\(path).\(key)")
                }
            }

            switch canonical {
            case "systemBar":
                systemBar(widget, path)
            case "agendaList":
                widgetSource(widget, path, required: true, calendar: true)
            case "systemHealth":
                if let provider = widget["provider"]?.stringValue,
                   v04.registry.lookup(provider)?.source == nil || v04.registry.lookup(provider)?.params["url"] == nil {
                    let providers = v04.registry.names.filter { v04.registry.lookup($0)?.params["url"] != nil && v04.registry.lookup($0)?.isSource == true }
                    add(.invalidValue, "\(path).provider",
                        "unknown value \"\(provider)\" (expected a source template with a url parameter: \(ConfigValidator.alternatives(providers)))",
                        suggestions: DidYouMean.suggestions(for: provider, among: providers),
                        expected: "one of " + providers.joined(separator: ", "), found: provider)
                }
                hosts(widget["hosts"], "\(path).hosts")
            case "keyValueList":
                widgetSource(widget, path, required: false, calendar: false)
                items(widget["items"], "\(path).items",
                      widgetSource: widget["source"]?.stringValue ?? (widget["source"]?.objectValue == nil ? nil : "inline"))
            case "weatherCard":
                widgetSource(widget, path, required: true, calendar: false)
            case "claudeUsage":
                ignoredClaudeOptions(widget, path)
            default:
                break
            }
        }
    }

    /// A widget's `source`: it must exist. A widget that shows events reads a
    /// calendar source, or a command or http source that returns the same
    /// JSON (on Linux, which has no calendar backend yet); the others read
    /// JSON, never a calendar source.
    private mutating func widgetSource(_ widget: [String: AnyJSON], _ path: String, required: Bool, calendar: Bool) {
        // An inline source: checked like a named one.
        if case .object(let definition)? = widget["source"] {
            v04.inlineSources.append((widget["source"]!, "\(path).source", []))
            guard let written = definition["type"]?.stringValue else { return }
            let type = SourceConfig.canonicalType(v04.registry.lookup(written)?.source?.objectValue?["type"]?.stringValue ?? written)
            if SourceConfig.keysByType[type] != nil {
                checkReads(type, "\(path).source", calendar: calendar, what: "the inline source")
            }
            return
        }
        check(widget["source"], .sourceName, "\(path).source")
        guard let source = widget["source"]?.stringValue else {
            if required && isAbsent(widget["source"]) { add(.missingKey, path, "missing \"source\"") }
            return
        }
        guard let type = sourceTypes[source] else { return }
        checkReads(type, "\(path).source", calendar: calendar, what: "\"\(source)\"")
    }

    /// A widget that shows events reads a calendar source, or a command,
    /// http or file source that returns the same JSON; the others never read
    /// a calendar source.
    private mutating func checkReads(_ type: String, _ path: String, calendar: Bool, what: String) {
        if calendar && !["calendar", "command", "http", "file"].contains(type) {
            add(.invalidValue, path, "\(what) is not a calendar, command, http or file source")
        } else if !calendar && type == "calendar" {
            add(.invalidValue, path, "\(what) is a calendar source; this widget reads JSON")
        }
    }

    private mutating func systemBar(_ widget: [String: AnyJSON], _ path: String) {
        guard widget["show"]?.arrayValue?.contains(.string("privacy")) == true, !LegacyAdapter.privacyShows(widget) else { return }
        add(.missingKey, "\(path).privacy",
            "\"privacy\" is in show, but privacy.command and privacy.stateFile are not both set; the item stays hidden")
    }

    private mutating func hosts(_ value: AnyJSON?, _ path: String) {
        for (i, entry) in (value?.arrayValue ?? []).enumerated() {
            let hostPath = "\(path)[\(i)]"
            guard let host = entry.objectValue else { continue }
            let source = host["source"]?.stringValue, url = host["url"]?.stringValue
            if source != OriginalWidgets.localHost {
                if isAbsent(host["name"]) {
                    add(.missingKey, hostPath, "missing \"name\" (only a local host may omit it); host ignored")
                    continue
                }
                if let source { unknownName(source, "source", among: sourceNames.union([OriginalWidgets.localHost]), "\(hostPath).source") }
            }
            if let url, !ConfigValidator.isHTTPURL(url) { add(.invalidValue, "\(hostPath).url", "not an http(s) URL") }
            if isAbsent(host["url"]) && isAbsent(host["source"]) { add(.missingKey, hostPath, "needs \"url\" or \"source\"") }
            if let key = host["key"]?.stringValue { hostKey(key, "\(hostPath).key") }
        }
    }

    private mutating func hostKey(_ key: String, _ path: String) {
        v04.keyName(key, path: path, allowAuto: true, severity: .warning)
        guard key != "auto" else { return }
        let name = RenderKeyMap.normalize(key)
        if let other = hostKeys[name] {
            add(.invalidValue, path, "\"\(name)\" is already the key of \(other)", code: "key-conflict", found: key)
        } else {
            hostKeys[name] = String(path.dropLast(".key".count))
        }
        let privacyTakesP = (top["widgets"]?.objectValue ?? [:]).values.contains { value in
            guard let bar = value.objectValue, bar["type"]?.stringValue == "systemBar", LegacyAdapter.privacyShows(bar) else { return false }
            return bar["privacyKey"].map { $0.stringValue == "p" } ?? true
        }
        if name == "p", privacyTakesP {
            add(.invalidValue, path, "\"p\" is the system bar's privacy key: it works for whichever of the two is drawn first",
                code: "key-conflict", found: key)
        }
    }

    private mutating func items(_ value: AnyJSON?, _ path: String, widgetSource: String?) {
        for (i, entry) in (value?.arrayValue ?? []).enumerated() {
            let itemPath = "\(path)[\(i)]"
            guard let item = entry.objectValue else { continue }
            if let source = item["source"]?.stringValue {
                unknownName(source, "source", among: sourceNames, "\(itemPath).source")
            } else if widgetSource == nil && isAbsent(item["source"]) {
                add(.missingKey, itemPath, "no \"source\" here or on the widget")
            }
            if isAbsent(item["pick"]) && isAbsent(item["picks"]) {
                add(.missingKey, itemPath, "needs \"pick\" or \"picks\"; item ignored")
            }
        }
    }

    // MARK: Views

    private mutating func views(_ value: AnyJSON) {
        guard let views = object(value, "views") else { return }
        for (name, entry) in views.sorted(by: { $0.key < $1.key }) {
            let path = "views.\(name)"
            guard let view = object(entry, path, "view ignored") else { continue }
            check(entry, .shape("view"), path)
            v04.view(name, view)
        }
    }

    // MARK: Helpers

    /// The legacy token-estimate options of a claude source or claudeUsage
    /// widget: accepted, ignored, and said so once each.
    private mutating func ignoredClaudeOptions(_ object: [String: AnyJSON], _ path: String) {
        for key in ["path", "fiveHourLimit", "weeklyLimit"] where object[key] != nil && object[key] != .null {
            warnings.append(ConfigWarning(
                kind: .invalidValue, path: "\(path).\(key)",
                message: "ignored: Claude usage now comes from Claude's usage endpoint or `claude -p /usage` (vestal docs ai-usage)",
                code: "ignored", severity: .info))
        }
    }

    private func isAbsent(_ value: AnyJSON?) -> Bool {
        value == nil || value == .null
    }

    /// A source's or widget's `type`; nil (warned) when missing or not a string.
    private mutating func entryType(_ entry: [String: AnyJSON], _ path: String, what: String) -> String? {
        guard let value = entry["type"], value != .null else {
            add(.missingKey, path, "missing \"type\"; \(what) ignored")
            return nil
        }
        check(value, .string, "\(path).type", "\(what) ignored")
        return value.stringValue
    }

    /// An object, or nil (warned, unless it is null).
    private mutating func object(_ value: AnyJSON, _ path: String, _ consequence: String = Walker.treatedAsAbsent) -> [String: AnyJSON]? {
        check(value, .map(.any), path, consequence)
        return value.objectValue
    }
}

// MARK: - Checks against the registry

/// What both walkers report alike. Warnings, unless they say otherwise.
protocol ConfigFindings {
    var warnings: [ConfigWarning] { get set }
    var sourceNames: Set<String> { get }
    var platform: ConfigPlatform { get }
    var palette: RenderPalette { get }
}

extension ConfigFindings {
    /// The decoder treats a wrong-typed value as absent, so the key's own
    /// default applies. The merge has already replaced whatever the built-in
    /// layer had there, so that value does not come back.
    static var treatedAsAbsent: String { "treated as absent; the built-in value is not restored" }

    mutating func add(_ kind: ConfigWarning.Kind, _ path: String, _ message: String, code: String? = nil,
                      severity: ConfigDiagnostic.Severity? = nil, suggestions: [String] = [],
                      expected: String? = nil, found: String? = nil) {
        warnings.append(ConfigWarning(kind: kind, path: path, message: message, code: code, severity: severity,
                                      suggestions: suggestions, expected: expected, found: found))
    }

    mutating func unknownKeys(_ object: [String: AnyJSON], _ known: [String], _ path: String, for what: String) {
        for key in object.keys.sorted() where !known.contains(key) {
            add(.unknownKey, "\(path).\(key)", "unknown key for \(what) (known: \(known.sorted().joined(separator: ", ")))",
                suggestions: DidYouMean.suggestions(for: key, among: known))
        }
    }

    /// Reports a source, widget or view that isn't among `names`.
    mutating func unknownName(_ name: String, _ what: String, among names: Set<String>, _ path: String,
                              severity: ConfigDiagnostic.Severity? = nil, _ consequence: String = "") {
        guard !names.contains(name) else { return }
        add(.missingReference, path, "no \(what) named \"\(name)\"" + consequence, code: "unknown-\(what)", severity: severity,
            suggestions: DidYouMean.suggestions(for: name, among: Array(names)))
    }

    /// A string that isn't one of `allowed`.
    mutating func oneOf(_ text: String, _ path: String, _ allowed: [String]) {
        guard !allowed.contains(text) else { return }
        add(.invalidValue, path, "unknown value \"\(text)\" (expected \(ConfigValidator.alternatives(allowed)))"
            + (allowed == SourceConfig.whenValues ? ": it says when to fetch; a condition goes in a widget's \"when\"" : ""),
            suggestions: DidYouMean.suggestions(for: text, among: allowed),
            expected: "one of " + allowed.joined(separator: ", "), found: text)
    }

    /// A color as text.
    mutating func color(_ text: String, _ path: String, severity: ConfigDiagnostic.Severity? = nil) {
        guard palette.resolve(text) == nil else { return }
        add(.invalidValue, path, "unknown color \"\(text)\"", code: "unknown-color", severity: severity,
            suggestions: DidYouMean.suggestions(for: String(text.prefix { $0 != "@" }), among: palette.colors.keys.sorted()), found: text)
    }

    /// An icon name: in the bundled set, or `sf:` under `platform.macos`.
    mutating func icon(_ name: String, _ path: String, severity: ConfigDiagnostic.Severity? = nil) {
        if name.hasPrefix("sf:") {
            guard platform != .macos else { return }
            add(.invalidValue, path, "\"\(name)\" is an SF Symbol: only allowed in platform.macos", code: "platform-only",
                severity: severity, found: name)
        } else if !name.isEmpty && !IconMap.contains(name) {
            add(.invalidValue, path, "unknown icon \"\(name)\"", code: "unknown-icon", severity: severity,
                suggestions: DidYouMean.suggestions(for: name, among: IconMap.names), found: name)
        }
    }

    /// The members of `object` by their `keys`: unknown ones, required ones
    /// that are missing (`otherwise`: what happens then), and wrong values.
    mutating func check(_ object: [String: AnyJSON], _ keys: [SchemaKey], _ path: String, for what: String, otherwise: String) {
        unknownKeys(object, keys.map(\.name), path, for: what)
        for key in keys {
            let value = object[key.name] ?? .null
            if key.required, value == .null { add(.missingKey, path, "missing \"\(key.name)\"; \(otherwise)") }
            check(value, key.type, "\(path).\(key.name)", key.required ? otherwise : Self.treatedAsAbsent, default: key.defaultValue)
            if ["argv", "command"].contains(key.name), value == .array([]) {
                add(.invalidValue, "\(path).\(key.name)", "must not be empty")
            }
        }
    }

    /// The keys of an original preset, and the values of its own that aren't
    /// computed. The parameters it has besides are checked as a template's.
    mutating func presetKeys(_ widget: [String: AnyJSON], _ preset: SchemaEntityType, _ path: String) {
        let known = SchemaRegistry.widgetKeys(preset).map(\.name)
        unknownKeys(widget.filter { $0.key != "type" }, known, path, for: "\(preset.name) widgets")
        let own = SchemaRegistry.widgetTypes.first { $0.name == preset.name }!.keys.filter { key in
            !["source", "title"].contains(key.name) && !(widget[key.name].map { $0 == .null || ComputedValue.isExpression($0) } ?? false)
        }
        check(widget.filter { member in own.contains { $0.name == member.key } }, own, path, for: preset.name, otherwise: "nothing to show")
        if known.contains("title") { check(widget["title"], .string, "\(path).title") }
    }

    /// A value by its type in the registry; null is absent.
    mutating func check(_ value: AnyJSON?, _ type: SchemaType, _ path: String, _ consequence: String = Self.treatedAsAbsent,
                        default fallback: AnyJSON? = nil) {
        guard let value, value != .null else { return }
        var expected = "a string"
        switch (type, value) {
        case (.any, _), (.source, _), (.widget, _), (.layer, _), (.string, .string), (.boolean, .bool),
             (.booleanOrString, .bool), (.booleanOrString, .string), (.rows, .array):
            return
        case (.values(let allowed), _) where allowed.contains(value):
            return
        case (.size, _) where TextStyle.size(value) != nil,
             (.padding, _) where TextStyle.size(value) != nil, (.weight, _) where TextStyle.weight(value) != nil:
            return
        case (.size(let names), .string(let text)):
            return oneOf(text, path, ["a number"] + names)
        case (.weight, .string(let text)):
            return oneOf(text, path, ["100 to 900"] + TextStyle.weights)
        case (.padding, .array(let sides)) where sides.count == 4:
            return check(value, .list(.number), path)
        case (.color, .string(let text)):
            return color(text, path)
        case (.icon, .string(let name)):
            return icon(name, path)
        case (.format, .string(let name)):
            return name.isEmpty || VestalFunctions.format(name) != nil ? () : oneOf(name, path, VestalFunctions.formatNames)
        case (.oneOf(let allowed), .string(let text)):
            return oneOf(text, path, allowed)
        case (.nameOrShape(let names, _), .string(let text)):
            return names.isEmpty ? () : oneOf(text, path, names)
        case (.sourceName, .string(let name)):
            return unknownName(name, "source", among: sourceNames, path)
        case (.duration, .string(let text)):
            guard ConfigDuration.parse(text) == nil else { return }
            return add(.invalidValue, path, "invalid duration \"\(text)\" (a whole number and s, m, h or d, such as \"30s\")"
                + (fallback?.stringValue.map { "; using \($0)" } ?? ""),
                code: "invalid-duration", expected: "a duration such as \"30s\"", found: text)
        case (.integer(let low, let high), .int(let number)):
            return range(Double(number), low.map(Double.init), high.map(Double.init), path, consequence, fallback)
        case (.numeric(let low, let high), _) where (low == nil ? TextStyle.size(value) : value.numberValue) != nil:
            return range(value.numberValue ?? 0, low, high, path, consequence, fallback)
        case (.shape(let name), .object(let members)), (.nameOrShape(_, let name), .object(let members)):
            return check(members, SchemaRegistry.shape(name).keys, path, for: "\(name) objects", otherwise: "ignored")
        case (.list(let element), .array(let items)):
            for (i, item) in items.enumerated() { check(item, element, "\(path)[\(i)]", "ignored, possibly with the whole list") }
            return
        case (.map(let element), .object(let members)):
            for key in members.keys.sorted() { check(members[key], element, "\(path).\(key)", "ignored, possibly with the whole object") }
            return
        case (.oneOrList(let one, let element), _):
            if case .array = value { return check(value, .list(element), path) }
            return check(value, one, path, consequence)
        case (.values(let allowed), _): expected = ConfigValidator.alternatives(allowed.map { $0.canonicalText() })
        case (.size(let names), _): expected = ConfigValidator.alternatives(["a number"] + names)
        case (.padding, _): expected = "a number or [top, right, bottom, left]"
        case (.weight, _): expected = "a font weight"
        case (.color, _): expected = "a color"
        case (.rows, _): expected = "an expression or a list"
        case (.boolean, _): expected = "true or false"
        case (.booleanOrString, _): expected = "true, false or a string"
        case (.integer, _): expected = "a whole number"
        case (.numeric, _): expected = "a number"
        case (.list, _): expected = "a list"
        case (.map, _), (.shape, _): expected = "an object"
        case (.nameOrShape, _): expected = "a string or an object"
        default: break
        }
        // As the JSON Schema calls it.
        let types = ["an object": "object", "a list": "array", "a string": "string",
                     "a whole number": "integer", "a number": "number", "true or false": "boolean"]
        add(.wrongType, path, "expected \(expected), found \(value.kindDescription); \(consequence)",
            expected: types[expected] ?? expected, found: value.jsonTypeName)
    }

    /// With both limits the nearest is used, else the default; neither for a key with another `consequence`.
    private mutating func range(_ number: Double, _ low: Double?, _ high: Double?, _ path: String, _ consequence: String,
                                _ fallback: AnyJSON?) {
        guard let low, number < low || number > high ?? .infinity else { return }
        func text(_ number: Double) -> String { AnyJSON.double(number).canonicalText() }
        let used = (high.map { text(min(max(number, low), $0)) } ?? fallback?.canonicalText()).map { "using \($0)" }
        let effect = consequence == Self.treatedAsAbsent ? used : consequence
        let limits = high.map { "from \(text(low)) to \(text($0))" } ?? "at least \(text(low))"
        add(.invalidValue, path, "must be \(limits)" + (effect.map { "; \($0)" } ?? ""), expected: limits, found: text(number))
    }
}
