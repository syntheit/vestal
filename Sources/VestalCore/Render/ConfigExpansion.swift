import Foundation

// MARK: - Config expansion
//
// After the layers are merged, and before the render engine reads the
// config: the legacy adapter gives a system bar its `p` key, templates
// are expanded (widget templates in `widgets` and views, source templates in
// `sources` and inline), and inline sources (a `source` given as an object,
// also in a popup) become sources named `inline:<sha8>` after their canonical
// JSON (SourceConfig.inlineName), so identical definitions share one fetch.
// A systemHealth's hosts with a `url` become sources named `host:<name>`.
// Popups are expanded when they open; until then only their sources are looked
// for. The result is what `vestal print-config --expanded`
// prints: widgets hold only the engine's own types, plus the internal keys
// `$params` (data parameters bound as variables), `$template` (the template
// chain) and `$widget` (the `widgets` key). A widget that can't be expanded
// becomes `{"type": "$error", "message": …}`, which draws nothing, so the
// ids of its siblings don't move.

public struct ExpandedConfig: Equatable, Sendable {
    /// The effective config, expanded.
    public var tree: AnyJSON
    public var registry: TemplateRegistry
    /// Template and adapter problems (errors and warnings).
    public var warnings: [ConfigWarning]
    /// Where each source written in a widget was first met, as a path in
    /// `tree`; for one of a popup, that starts with the widget or key that
    /// opens it.
    var inlineSourcePaths: [String: String] = [:]
    /// The source template each inline source was written with, if any.
    var inlineSourceTemplates: [String: String] = [:]
    /// The secrets that `request` actions name.
    var requestSecrets: Set<String> = []
    /// `legacy` info diagnostics: each coupling the adapter applied.
    public var notes: [ConfigWarning]
    /// The view names the user's own layers (the file and its platform block)
    /// define, when there are any; nil otherwise. Without `pages.order`
    /// only these are paged.
    public var userViews: Set<String>?
    /// The widgets the user set to null: a view that still lists one is
    /// drawn without it.
    var removedWidgets: Set<String> = []

    public var top: [String: AnyJSON] { tree.objectValue ?? [:] }

    /// The expanded sources, decoded (inline ones included).
    public var sources: [String: SourceConfig] {
        var result: [String: SourceConfig] = [:]
        for (name, json) in top["sources"]?.objectValue ?? [:] {
            if let source = ConfigExpansion.decodeSource(json), ConfigExpansion.isUsable(source) { result[name] = source }
        }
        return result
    }
}

public enum ConfigExpansion {
    /// Templates may use templates up to this depth.
    public static let maxDepth = 16

    public static func expand(_ merged: AnyJSON) -> ExpandedConfig {
        guard case .object(var top) = merged else {
            return ExpandedConfig(tree: merged, registry: .standard, warnings: [], notes: [])
        }
        var ignored: [String] = []
        for key in Expander.sourceRoots + ["templates"] { top[key] = top[key].map { withoutInternalKeys($0, path: key, &ignored) } }
        let notes = LegacyAdapter.apply(&top)
        let registry = TemplateRegistry(userTemplates: top["templates"], density: ThemeConfig.density(top["theme"]))
        var expander = Expander(registry: registry, raw: top["widgets"]?.objectValue ?? [:])
        expander.warnings = registry.problems
        expander.definedSources = Set((top["sources"]?.objectValue ?? [:]).keys)
        // Inline sources the user wrote are named first, so that a template
        // parameter holds the name.
        expander.nameWrittenSources(&top)

        // Sources: source templates.
        if case .object(var sources) = top["sources"] {
            for name in sources.keys.sorted() {
                guard let definition = sources[name] else { continue }
                sources[name] = expander.source(definition, path: "sources.\(name)", depth: 0).removing("$template").rest
            }
            top["sources"] = .object(sources)
        }
        // Widgets, then views' inline children.
        if top["widgets"]?.objectValue != nil {
            var widgets: [String: AnyJSON] = [:]
            for key in expander.raw.keys.sorted() {
                widgets[key] = expander.named(key)
            }
            top["widgets"] = .object(widgets)
        }
        if case .object(var views) = top["views"] {
            for name in views.keys.sorted() {
                guard case .object(var view) = views[name] else { continue }
                if case .array(let entries) = view["children"] {
                    view["children"] = .array(entries.enumerated().map { index, entry in
                        if case .string = entry { return entry }
                        return expander.widget(entry, path: "views.\(name).children[\(index)]", depth: 0, chain: [])
                    })
                }
                views[name] = .object(view)
            }
            top["views"] = .object(views)
        }
        let warnings = expander.warnings + ignored.sorted().map {
            ConfigWarning(kind: .unknownKey, path: $0, message: "only vestal sets this key; it is ignored")
        }
        for key in Expander.sourceRoots { top[key] = top[key].map { expander.nameSources($0, path: key, parameters: [:]) } }

        // What the popups will read has to be known before they open.
        var drawn = [top["widgets"], top["views"]].compactMap { $0 }
        var seen: [AnyJSON] = []
        var next = expander.popups
        for _ in 0..<maxClicks {
            let popups = next
            next = []
            for (widget, path) in popups where seen.count < maxPopups && !seen.contains(widget) {
                seen.append(widget)
                let popup = popup(widget, path: path, registry: registry, widgets: expander.raw) { _, _ in ComputedValue.unknown }
                drawn.append(popup.widget)
                next += popup.expander.popups
                expander.addFindings(of: popup.expander)
            }
        }
        var sources = top["sources"]?.objectValue ?? [:]
        sources.merge(expander.inlineSources) { named, _ in named }
        registerSparklineHistories(drawn, in: &sources)
        if !sources.isEmpty { top["sources"] = .object(sources) }
        var expanded = ExpandedConfig(tree: .object(top), registry: registry, warnings: warnings + expander.requestProblems,
                                      notes: notes + expander.notes)
        expanded.inlineSourcePaths = expander.sourcePaths
        expanded.inlineSourceTemplates = expander.sourceTemplates
        expanded.requestSecrets = expander.requestSecrets
        return expanded
    }

    /// `value` without the keys that only the expansion sets: with them a
    /// config could pass one of its widgets off as another.
    private static func withoutInternalKeys(_ value: AnyJSON, path: String, _ ignored: inout [String]) -> AnyJSON {
        switch value {
        case .object(var members):
            for (key, member) in members {
                let memberPath = "\(path).\(key)"
                if WidgetTypes.internalKeys.contains(key) || key == ComputedValue.key {
                    members[key] = nil
                    ignored.append(memberPath)
                } else {
                    members[key] = withoutInternalKeys(member, path: memberPath, &ignored)
                }
            }
            return .object(members)
        case .array(let items):
            return .array(items.enumerated().map { withoutInternalKeys($1, path: "\(path)[\($0)]", &ignored) })
        default:
            return value
        }
    }

    /// A source definition decoded; nil when it has no `type`.
    static func decodeSource(_ json: AnyJSON) -> SourceConfig? {
        json.objectValue?["type"]?.stringValue == nil ? nil : json.decoded(as: SourceConfig.self)
    }

    /// Whether a source has its type's required key (`url`, `argv`, `path`).
    /// A preset's inline source whose parameter was left out (the system
    /// bar's privacy file, say) has not.
    static func isUsable(_ source: SourceConfig) -> Bool {
        switch source.type {
        case "http": return source.url != nil
        case "command": return !(source.argv ?? []).isEmpty
        case "file": return source.path != nil
        default: return SourceConfig.keysByType[source.type] != nil
        }
    }

    /// Whether a part of an inline definition is computed when the widget is
    /// drawn or its popup opens. Such a source is never fetched, so that no
    /// fetched value ends up in a URL, a command, a path or a header.
    static func isComputed(source: AnyJSON) -> Bool {
        guard case .object(let members) = source else { return false }
        return ComputedValue.isIn(source) || (loadTimeFields + ["transform"]).contains { key in
            key != "body" && members[key].map(ComputedValue.hasExpression) == true  // a body is data, which may have an `expr`
        }
    }

    // MARK: Popups

    /// Popups may open each other, and a template may make a new one at every
    /// step: each is expanded once, up to these limits.
    static let maxPopups = 500, maxClicks = 8

    /// The widget of a popup, expanded. `compute` gives what a field worked out
    /// at the click holds: an `{"expr"}`, or the text of a template's data
    /// parameter with holes.
    static func popup(_ widget: AnyJSON, path: String = "popup", registry: TemplateRegistry, widgets: [String: AnyJSON],
                      compute: (_ field: String, _ written: AnyJSON) -> AnyJSON) -> (widget: AnyJSON, expander: Expander) {
        var members = widget.objectValue ?? [:]
        let template = members["type"]?.stringValue.flatMap(registry.lookup)
        for (key, value) in members {
            let isText = value.stringValue.map(TextTemplate.hasHoles) == true && template?.params[key]?.isData == true
            if isText || ComputedValue.isExpression(value) { members[key] = compute(key, value) }
        }
        var expander = Expander(registry: registry, raw: widgets)
        let expanded = expander.widget(.object(members), path: path, depth: 0, chain: [])
        return (expander.nameSources(expanded, path: path, inPopup: true, parameters: [:]), expander)
    }

    /// The history name a sparkline's `value` + `history` records under.
    public static func sparklineHistoryName(_ value: String) -> String {
        "w:" + SHA256.hex(value).prefix(8)
    }

    /// A sparkline with `value` and `history` registers that history
    /// on its source (the nearest `source` name above it), so the runtime
    /// samples it.
    static func registerSparklineHistories(_ widgets: [AnyJSON], in sources: inout [String: AnyJSON]) {
        func walk(_ value: AnyJSON, source: String?) {
            switch value {
            case .object(let members):
                var nearest = source
                if case .string(let name)? = members["source"] { nearest = name }
                if members["type"]?.stringValue == "sparkline", case .string(let expression)? = members["value"],
                   case .object(let spec)? = members["history"], let name = nearest,
                   case .object(var definition)? = sources[name] {
                    var histories = definition["history"]?.objectValue ?? [:]
                    var entry: [String: AnyJSON] = ["value": .string(expression)]
                    if let size = spec["size"] { entry["size"] = size }
                    if let every = spec["every"] { entry["every"] = every }
                    histories[sparklineHistoryName(expression)] = .object(entry)
                    definition["history"] = .object(histories)
                    sources[name] = .object(definition)
                }
                for (key, member) in members where key != "source" && key != "popup" { walk(member, source: nearest) }
            case .array(let items):
                for item in items { walk(item, source: source) }
            default:
                break
            }
        }
        for widget in widgets { walk(widget, source: nil) }
    }

    // MARK: Load-time text with template parameters

    /// The data parameters that an expression below `widget` sees, inside
    /// others that give it `outer`. One that a `vars` hides is not there.
    static func parameters(below widget: [String: AnyJSON], in outer: [String: AnyJSON]) -> [String: AnyJSON] {
        var parameters = outer
        if let own = widget["$params"]?.objectValue {
            parameters.merge(own) { _, new in new }
            parameters["params"] = own["params"] ?? .object(own)
        }
        for name in (widget["vars"]?.objectValue ?? [:]).keys { parameters[name] = nil }
        return parameters
    }

    /// The value of a hole that only names a parameter, where the config's own
    /// text settles it.
    static func parameter(_ expression: String, in parameters: [String: AnyJSON]) -> AnyJSON? {
        // Where a `vars` hides `$params`, or a name an expression always has.
        guard expression.range(of: #"^\$(params\.)?[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil,
              let all = parameters["params"] else { return nil }
        let path = expression.dropFirst().split(separator: ".").map(String.init)
        let isReserved = ExprEnvironment.reservedVariables.union(["ENV", "__loc__"]).contains(path[0])
        guard let value = path.count == 2 ? all.objectValue?[path[1]] : isReserved ? nil : parameters[path[0]],
              !ComputedValue.isIn(value), !ComputedValue.isExpression(value) else { return nil }
        return value
    }

    /// Parameter holes run while a config loads, on the main actor during a
    /// reload: a budget far under a frame.
    static let parameterEnvironment = ExprEnvironment(limits: JQLimits(maxSteps: 10_000, maxDuration: 0.005))

    /// The source-definition fields whose strings are load-time text, as in
    /// `SourceConfig.mapLoadTimeText`.
    static let loadTimeFields = ["url", "path", "body", "argv", "ics", "caldav", "also", "env", "headers"]

    /// `source` with every `{{ }}` hole that reads only template
    /// parameters evaluated now, so the definition (and its inline name)
    /// holds the values. Holes that read `$secrets` or `$env` stay for load
    /// time. A field that reads a computed parameter is marked: the source is
    /// never fetched (`isComputed`).
    static func bindParameters(_ source: AnyJSON, _ params: [String: AnyJSON]) -> AnyJSON {
        guard !params.isEmpty, case .object(var members) = source else { return source }
        let computed = Set(params.filter { ComputedValue.isIn($0.value) || ComputedValue.isExpression($0.value) }.keys)
        let params = params.filter { !computed.contains($0.key) }
        var variables: [String: JQValue] = ["params": JQValue(.object(params))]
        for (name, value) in params { variables[name] = JQValue(value) }
        let names = Set(params.keys).union(["params"])
        /// Each parameter that code reads, bound in front of it: `(value) as $name | …`.
        func bindings(_ used: Set<String>) -> String {
            used.intersection(names).sorted().map { name in
                "(\((name == "params" ? .object(params) : params[name] ?? .null).canonicalText())) as $\(name) | "
            }.joined()
        }
        let environment = parameterEnvironment
        var readsComputed = false
        func note(_ expression: JQExpression) {
            for use in expression.references.variables where computed.contains(use.name)
                || use.name == "params" && !computed.isEmpty && use.path.first.map(computed.contains) != false {
                readsComputed = true
            }
        }
        func text(_ text: String) -> String {
            guard TextTemplate.hasHoles(text), case .success(let template) = TextTemplate.parse(text) else { return text }
            var out = ""
            var changed = false
            for part in template.parts {
                switch part {
                case .literal(let literal):
                    out += TextTemplate.escape(literal)
                case .hole(let expression, _):
                    guard case .success(let compiled) = environment.compile(expression) else {
                        out += "{{ \(expression) }}"
                        continue
                    }
                    note(compiled)
                    let used = compiled.references.variableNames
                    if !used.isEmpty, used.isSubset(of: names),
                       case .success(let result) = environment.first(compiled, input: .null, variables: variables,
                                                                       context: JQEvalContext()) {
                        out += TextTemplate.escape(TextTemplate.stringify(result))
                        changed = true
                    } else if !used.isDisjoint(with: names) {
                        // Mixed with $secrets/$env: the parameters are bound
                        // inside the hole, for load time.
                        out += "{{ \(bindings(used))\(expression) }}"
                        changed = true
                    } else {
                        out += "{{ \(expression) }}"
                    }
                }
            }
            return changed ? out : text
        }
        for field in loadTimeFields {
            guard let written = members[field] else { continue }
            readsComputed = false
            let bound = written.mapStrings(text)
            members[field] = readsComputed ? ComputedValue.mark(written) : bound
        }
        // `transform` runs on every fetch, long after expansion.
        if case .string(let transform)? = members["transform"], case .success(let compiled) = environment.compile(transform) {
            readsComputed = false
            note(compiled)
            members["transform"] = readsComputed ? ComputedValue.mark(.string(transform))
                : .string(bindings(compiled.references.variableNames) + transform)
        }
        return .object(members)
    }
}

// MARK: - The expander

struct Expander {
    let registry: TemplateRegistry
    /// `widgets` as merged, before expansion.
    private(set) var raw: [String: AnyJSON]
    var warnings: [ConfigWarning] = []
    /// The names under `sources`.
    var definedSources: Set<String> = []
    /// What each systemHealth reads its remote hosts from.
    private(set) var notes: [ConfigWarning] = []
    /// The `{"expr"}` and `{"of"}` code in the parameters given to templates.
    private(set) var code: Set<String> = []
    /// The widgets of the popups `nameSources` met, as they are written, and
    /// their paths.
    private(set) var popups: [(widget: AnyJSON, path: String)] = []
    /// The path of each inline source and remote host, where it was met first.
    private(set) var sourcePaths: [String: String] = [:]
    private(set) var sourceTemplates: [String: String] = [:]
    /// The `request` actions that can't be sent, and the secrets that the
    /// others name.
    private(set) var requestProblems: [ConfigWarning] = []
    private(set) var requestSecrets: Set<String> = []
    /// The definitions of these sources by name; apart, those found only
    /// in popups and without a `when`.
    private var namedSources: [String: AnyJSON] = [:]
    private var popupSources: [String: AnyJSON] = [:]
    private var done: [String: AnyJSON] = [:]
    private var inProgress: Set<String> = []

    init(registry: TemplateRegistry, raw: [String: AnyJSON]) {
        self.registry = registry
        self.raw = raw
    }

    static let commonSourceKeys: Set<String> = ["refresh", "when", "timeout", "transform", "history", "maxAge", "cache"]

    // MARK: Inline sources

    /// Where a config has widgets and actions.
    static let sourceRoots = ["widgets", "views", "keys"]

    /// Names the inline sources of a config before anything is expanded.
    mutating func nameWrittenSources(_ top: inout [String: AnyJSON]) {
        for key in Self.sourceRoots { top[key] = top[key].map { nameSources($0, path: key, written: true) } }
        raw = top["widgets"]?.objectValue ?? [:]
    }

    /// `value` with a name in place of every inline source in it, those of
    /// popups included. A definition that isn't usable stays where it is,
    /// unless the user has `written` it: then its error is shown. With
    /// `parameters`, those in scope once the templates are expanded, it also
    /// settles where each `request` goes: a popup's when it opens.
    mutating func nameSources(_ value: AnyJSON, path: String, written: Bool = false, inPopup: Bool = false,
                              parameters: [String: AnyJSON]? = nil, isAction: Bool = false) -> AnyJSON {
        switch value {
        case .object(var members):
            guard ComputedValue.value(of: value) == nil else { return value }
            members["$path"] = nil
            let parameters = parameters.map { ConfigExpansion.parameters(below: members, in: $0) }
            if isAction, let parameters, let request = members["request"], request != .null {
                if let settled = request.stringValue.flatMap({ RequestAction.settled($0, parameters: parameters) }) {
                    members["request"] = .string(settled)
                    requestSecrets.formUnion(LoadTimeText.names(of: "secrets", in: RequestAction.written(members)))
                // (The validator checks the `url` of a homeAssistant with a toggle.)
                } else if request != .string(DefaultPresets.homeAssistantAddress) {
                    requestProblems.append(ConfigWarning(kind: .invalidValue, path: "\(path).request", message: RequestAction.needsOrigin,
                                                         code: "request-origin", severity: .error))
                }
            }
            let holdsActions = path == "keys" || path.hasPrefix("views.") && path.hasSuffix(".keys")
            for key in members.keys.sorted() where !(isAction && ["headers", "body"].contains(key)) {
                let member = members[key]!, memberPath = "\(path).\(key)"
                if key == "source", member.objectValue?["type"]?.stringValue != nil {
                    let (definition, template) = source(member, path: memberPath, depth: 0).removing("$template")
                    guard !ConfigExpansion.isComputed(source: definition), let decoded = ConfigExpansion.decodeSource(definition),
                          written || ConfigExpansion.isUsable(decoded) else { continue }
                    members[key] = .string(decoded.inlineName)
                    if sourcePaths[decoded.inlineName] == nil { sourcePaths[decoded.inlineName] = memberPath }
                    if let template = template?.stringValue { sourceTemplates[decoded.inlineName] = template }
                    if inPopup, definition.objectValue?["when"] == nil {
                        popupSources[decoded.inlineName] = definition
                    } else {
                        namedSources[decoded.inlineName] = definition
                    }
                } else {
                    let isPopup = key == "popup" && member.objectValue != nil
                    members[key] = nameSources(member, path: memberPath, written: written, inPopup: inPopup || isPopup,
                                               parameters: isPopup || key == "$params" ? nil : parameters,
                                               isAction: holdsActions || key == "action" || key == "rowAction")
                    if isPopup { popups.append((members[key]!, memberPath)) }
                    if key == "$params" { members[key] = ComputedValue.raw(members[key]!) }
                }
            }
            return .object(members)
        case .array(let items):
            return .array(items.enumerated().map { nameSources($1, path: "\(path)[\($0)]", written: written, inPopup: inPopup,
                                                                 parameters: parameters, isAction: isAction) })
        default:
            return value
        }
    }

    mutating func addFindings(of other: Expander) {
        requestProblems += other.requestProblems
        requestSecrets.formUnion(other.requestSecrets)
        namedSources.merge(other.namedSources) { own, _ in own }
        popupSources.merge(other.popupSources) { own, _ in own }
        sourcePaths.merge(other.sourcePaths) { own, _ in own }
        sourceTemplates.merge(other.sourceTemplates) { own, _ in own }
    }

    /// What `nameSources` named. A source that only popups read is fetched
    /// while the dashboard is shown, unless its `when` says otherwise.
    var inlineSources: [String: AnyJSON] {
        popupSources.mapValues { definition in
            .object((definition.objectValue ?? [:]).merging(["when": .string("visible")]) { own, _ in own })
        }.merging(namedSources) { _, named in named }
    }

    // MARK: Widgets

    /// `widgets.<key>`, expanded (once).
    mutating func named(_ key: String) -> AnyJSON {
        if let cached = done[key] { return cached }
        // (The validator reports an entry that is neither.)
        guard let value = raw[key], value.objectValue != nil || value.stringValue != nil else {
            return errorNode("no widget named \"\(key)\"")
        }
        if inProgress.contains(key) {
            return error("widgets.\(key)", "widget \"\(key)\" refers to itself")
        }
        inProgress.insert(key)
        var result = widget(value, path: "widgets.\(key)", depth: 0, chain: [])
        inProgress.remove(key)
        if case .object(var members) = result, members["type"]?.stringValue != "$error" {
            members["$widget"] = .string(key)
            result = .object(members)
        }
        done[key] = result
        return result
    }

    /// One widget, expanded. `chain` is the templates being expanded around
    /// it, for cycles.
    mutating func widget(_ value: AnyJSON, path: String, depth: Int, chain: [String]) -> AnyJSON {
        switch value {
        case .string(let key):
            guard raw[key] != nil else {
                return errorNode("no widget named \"\(key)\"")
            }
            return named(key)
        case .object(var members):
            let path = members.removeValue(forKey: "$path")?.stringValue ?? path
            guard let written = members["type"]?.stringValue else {
                return errorNode("a widget needs a \"type\"")
            }
            if written == "$error" { return value }
            let type = OriginalWidgets.canonicalType(written)
            if WidgetTypes.all.contains(type) {
                members["type"] = .string(type)
                if let computed = members.removeValue(forKey: "$vars") {
                    members["vars"] = members["vars"].map { merged(computed, $0) } ?? computed
                }
                expandChildren(&members, path: path, depth: depth, chain: chain)
                return .object(members)
            }
            if let template = registry.lookup(type), !template.isSource {
                // (Not when the user put one inside another.)
                if chain.contains(type), registry.usesItself(type) {
                    return error(path, "template \"\(type)\" uses itself: \((chain + [type]).joined(separator: " → "))")
                }
                if depth >= ConfigExpansion.maxDepth {
                    return error(path, "templates nest deeper than \(ConfigExpansion.maxDepth)")
                }
                if written == "spotify", template.builtin, members["player"] == nil { members["player"] = .string("Spotify") }
                let expanded = instance(members, template, path: path)
                return widget(expanded, path: path, depth: depth + 1, chain: chain + [type])
            }
            return errorNode("unknown widget type \"\(written)\"")
        default:
            return error(path, "expected a widget (an object or a widget key), found \(value.kindDescription)", code: "type-mismatch")
        }
    }

    /// A widget given to a template at `path`. What is wrong in it is reported
    /// there, not where the template's body puts it.
    private mutating func given(_ widget: AnyJSON, path: String) -> AnyJSON {
        switch widget {
        case .string: return widget
        case .object(let members):
            return ComputedValue.value(of: widget) != nil ? widget : .object(["$path": .string(path)].merging(members) { $1 })
        default: return self.widget(widget, path: path, depth: 0, chain: [])
        }
    }

    /// The widgets a container holds, and its inline source templates.
    private mutating func expandChildren(_ members: inout [String: AnyJSON], path: String, depth: Int, chain: [String]) {
        if case .array(let children)? = members["children"] {
            members["children"] = .array(children.enumerated().map { index, child in
                widget(child, path: "\(path).children[\(index)]", depth: depth, chain: chain)
            })
        }
        for key in ["row", "default", "center"] {
            if let child = members[key] { members[key] = widget(child, path: "\(path).\(key)", depth: depth, chain: chain) }
        }
        for key in ["empty", "loading"] {
            if case .object? = members[key], ComputedValue.value(of: members[key]) == nil {
                members[key] = widget(members[key]!, path: "\(path).\(key)", depth: depth, chain: chain)
            }
        }
        if case .object(var cases)? = members["cases"] {
            for name in cases.keys.sorted() {
                cases[name] = widget(cases[name]!, path: "\(path).cases.\(name)", depth: depth, chain: chain)
            }
            members["cases"] = .object(cases)
        }
        if case .object? = members["source"] {
            members["source"] = source(members["source"]!, path: "\(path).source", depth: depth)
        }
    }

    /// A template instance: parameters substituted into the body, common
    /// fields applied to its root.
    private mutating func instance(_ members: [String: AnyJSON], _ template: TemplateDefinition, path: String) -> AnyJSON {
        guard let body = template.widget else { return errorNode("template \"\(template.name)\" has no widget") }
        var values: [String: AnyJSON] = [:]
        var common: [String: AnyJSON] = [:]
        var style: [String: AnyJSON] = [:]
        var carried: [String: AnyJSON] = [:]
        for (key, value) in members where key != "type" {
            if WidgetTypes.internalKeys.contains(key) {
                carried[key] = value
            } else if let param = template.params[key] {
                // `null` counts as absent.
                if value == .null { continue }
                let problem = param.problem(value)
                if problem == nil, param.type == "widget" {
                    values[key] = given(value, path: "\(path).\(key)")
                } else if problem == nil, param.type == "widgets", let widgets = value.arrayValue {
                    values[key] = .array(widgets.enumerated().map { given($1, path: "\(path).\(key)[\($0)]") })
                } else if !template.isLenient(key) || problem == nil {
                    values[key] = value
                } else if let problem = template.problem(key, value, path) {
                    warnings.append(problem)
                }
            } else if WidgetTypes.commonFields.contains(key) {
                common[key] = value
            } else if WidgetTypes.styleShorthands.contains(key) {
                style[key] = value
            }
        }
        if values["source"] != nil, let fallback = template.params["source"]?.defaultValue?.objectValue {
            for name in fallback.values.compactMap(Self.parameterReference).sorted() where values[name] != nil {
                warnings.append(ConfigWarning(
                    kind: .invalidValue, path: "\(path).\(name)",
                    message: "\"\(name)\" is ignored: it is for the source a \(template.name) has by default; set it on the one in \"source\""))
            }
        }
        if template.name == "systemHealth" { values["hosts"] = remoteHosts(values, path: path) }
        var resolved: [String: AnyJSON] = [:]
        for name in template.params.keys.sorted() {
            let value = values[name] ?? template.defaultValue(name, values)
            if let problem = template.problem(name, value, path) {
                warnings.append(problem)
                return errorNode(problem.message)
            }
            if value == nil, template.params[name]!.required { return errorNode("\(template.name) needs \"\(name)\"") }
            resolved[name] = value
        }
        var chosen: AnyJSON = body
        if let selector = template.variantParam, let value = resolved[selector],
           let name = ComputedValue.raw(value).stringValue, let variant = template.variants[name] {
            chosen = variant
        }
        // One that reads its own name is computed once: `$name` is the result by then.
        var placed = resolved
        for (name, value) in resolved {
            if let computed = template.expression(for: name, value), TemplateDefinition.reads(name, in: .string(computed)) {
                placed[name] = .object(["expr": .string("$\(name)")])
            }
        }
        guard case .object(var root)? = Self.substitute(chosen, placed) else {
            return errorNode("template \"\(template.name)\" expands to nothing")
        }
        if template.takesTitle, let title = resolved["title"] { root = titled(root, title) }
        var params = carried["$params"]?.objectValue ?? [:], vars = carried["$vars"]?.objectValue ?? [:]
        for (name, value) in resolved where template.params[name]?.isData == true {
            ComputedValue.collectCode(value, into: &code)
            if template.builtin, ExprEnvironment.reservedVariables.contains(name) { continue }  // clockAnalog's `tz`
            if var computed = template.expression(for: name, value) {
                // On one root with the template around it, `$name` in it is that one's.
                if TemplateDefinition.reads(name, in: .string(computed)),
                   let outer = vars[name]?.objectValue?["expr"]?.stringValue
                       ?? params[name].map({ ComputedValue.constant(ComputedValue.raw($0)) }) {
                    computed = "(\(outer)) as $\(name) | \(computed)"
                }
                vars[name] = .object(["expr": .string(computed)])
                params[name] = nil
            } else if !template.onlyPlaces(name, value) {
                params[name] = value  // with its marks, until `nameSources` has passed them by
                vars[name] = nil
            }
        }
        root = bindSourceParameters(root, resolved.filter { template.params[$0.key]?.isData == true })
        for (key, value) in common {
            switch key {
            case "vars", "style":
                root[key] = merged(root[key], value)
            default:
                root[key] = value
            }
        }
        if !style.isEmpty { root["style"] = merged(root["style"], .object(style)) }
        if !params.isEmpty { root["$params"] = .object(params) }
        if !vars.isEmpty { root["$vars"] = .object(vars) }
        root["$template"] = .array((carried["$template"]?.arrayValue ?? []) + [.string(template.name)])
        if let widget = carried["$widget"] { root["$widget"] = widget }
        return .object(root)
    }

    /// `root` in a `section`, which takes its place in the view and its data, so
    /// that the title can read them. A section hides when nothing in it is drawn.
    /// A root that is a preset with a `title` draws it itself.
    private func titled(_ root: [String: AnyJSON], _ title: AnyJSON) -> [String: AnyJSON] {
        if let type = root["type"]?.stringValue, registry.lookup(OriginalWidgets.canonicalType(type))?.params["title"] != nil {
            return root.merging(["title": title]) { $1 }
        }
        if title == .string("") { return root }
        let moved: Set<String> = ["source", "input", "vars", "when", "loading", "spaceBefore"]
        return root.filter { moved.contains($0.key) }.merging([
            "type": .string("section"), "title": title, "children": .array([.object(root.filter { !moved.contains($0.key) })]),
        ]) { $1 }
    }

    /// The `hosts` of a systemHealth, with this machine's name on the local one.
    /// Each with a `url` becomes the source `host:<name>`, unless there is one.
    private mutating func remoteHosts(_ values: [String: AnyJSON], path: String) -> AnyJSON? {
        guard case .array(var hosts)? = values["hosts"] else { return values["hosts"] }
        var made: [String] = []
        for i in hosts.indices {
            guard case .object(var host) = hosts[i] else { continue }
            if host["name"] == nil, host["source"]?.stringValue == OriginalWidgets.localHost {
                host["name"] = .string(LocalHost.shortName)
                hosts[i] = .object(host)
            }
            guard let name = host["name"]?.stringValue, let url = host["url"]?.stringValue, host["source"] == nil else { continue }
            let sourceName = "host:\(name)"
            guard !definedSources.contains(sourceName), namedSources[sourceName] == nil else { continue }
            let interval = host["interval"]?.stringValue.flatMap { ConfigDuration.parse($0) != nil ? $0 : nil }
            namedSources[sourceName] = source(.object([
                "type": .string(values["provider"]?.stringValue ?? OriginalWidgets.healthProvider),
                "url": .string(url),
                "refresh": .string(interval ?? OriginalWidgets.healthInterval),
            ]), path: "sources.\(sourceName)", depth: 0).removing("$template").rest
            sourcePaths[sourceName] = "\(path).hosts[\(i)].url"
            made.append(sourceName)
        }
        if !made.isEmpty {
            let name = path.hasPrefix("widgets.") ? String(path.dropFirst("widgets.".count)) : path
            notes.append(ConfigWarning(
                kind: .invalidValue, path: path,
                message: "systemHealth '\(name)' reads its remote hosts from the sources \(made.joined(separator: ", "))",
                code: "legacy", severity: .info))
        }
        return .array(hosts)
    }

    // MARK: Sources

    /// A source definition with source templates expanded, and the name of
    /// the outermost in `$template`.
    mutating func source(_ value: AnyJSON, path: String, depth: Int) -> AnyJSON {
        guard case .object(let members) = value, let type = members["type"]?.stringValue,
              SourceConfig.keysByType[SourceConfig.canonicalType(type)] == nil,
              let template = registry.lookup(type)
        else { return value }
        guard let body = template.source else {
            warnings.append(ConfigWarning(kind: .invalidValue, path: "\(path).type",
                                          message: "\"\(type)\" is a widget template, not a source template",
                                          severity: .error))
            return value
        }
        if depth >= ConfigExpansion.maxDepth {
            warnings.append(ConfigWarning(kind: .invalidValue, path: path, message: "source templates nest too deep",
                                          code: "template-cycle", severity: .error))
            return value
        }
        var values: [String: AnyJSON] = [:]
        var overrides: [String: AnyJSON] = [:]
        for (key, member) in members where key != "type" && key != "$template" {
            if template.params[key] != nil {
                values[key] = member
            } else if Self.commonSourceKeys.contains(key) {
                overrides[key] = member
            } else {
                warnings.append(ConfigWarning(
                    kind: .unknownKey, path: "\(path).\(key)", message: "unknown key \"\(key)\" for a \(type) source",
                    suggestions: DidYouMean.suggestions(for: key, among: Array(template.params.keys) + Array(Self.commonSourceKeys))))
            }
        }
        var resolved: [String: AnyJSON] = [:]
        for name in template.params.keys.sorted() {
            let param = template.params[name]!
            var v = values[name]
            if v == .null { v = nil }
            if v == nil { v = template.defaultValue(name, values) }
            guard let v else {
                if param.required {
                    warnings.append(ConfigWarning(kind: .missingKey, path: path, message: "\(type) needs \"\(name)\"",
                                                  severity: .error))
                }
                continue
            }
            guard param.accepts(v) else {
                warnings.append(ConfigWarning(kind: .wrongType, path: "\(path).\(name)",
                                              message: "\"\(name)\" must be \(param.typeDescription)", severity: .error,
                                              expected: param.type, found: v.jsonTypeName))
                continue
            }
            resolved[name] = v
        }
        guard case .object(var root)? = Self.substitute(body, resolved) else { return value }
        let data = resolved.filter { template.params[$0.key]?.isData == true }
        root = ConfigExpansion.bindParameters(.object(root), data).objectValue ?? root
        for (key, v) in overrides { root[key] = v }
        // The name the config uses: `inlineSourceTemplates`.
        root["$template"] = members["$template"] ?? .string(type)
        return source(.object(root), path: path, depth: depth + 1)
    }

    /// Inline source objects in a template body get the template's data
    /// parameters in their load-time text.
    private func bindSourceParameters(_ root: [String: AnyJSON], _ params: [String: AnyJSON]) -> [String: AnyJSON] {
        guard !params.isEmpty else { return root }
        func walk(_ value: AnyJSON) -> AnyJSON {
            switch value {
            case .object(var members):
                for (key, member) in members {
                    if key == "source", case .object = member {
                        members[key] = ConfigExpansion.bindParameters(member, params)
                    } else if key != "$params" {
                        members[key] = walk(member)
                    }
                }
                return .object(members)
            case .array(let items):
                return .array(items.map(walk))
            default:
                return value
            }
        }
        return walk(.object(root)).objectValue ?? root
    }

    // MARK: Helpers

    /// Rule 1–3: `{"param": "name"}` (or `"name.key"`) replaced by the value;
    /// null or absent removes the key or element; an array value spliced into
    /// an array.
    static func substitute(_ value: AnyJSON, _ values: [String: AnyJSON]) -> AnyJSON? {
        switch value {
        case .object(let members):
            if let reference = Self.parameterReference(value) {
                return Self.lookup(reference, values)
            }
            var out: [String: AnyJSON] = [:]
            for (key, member) in members {
                if let s = substitute(member, values) { out[key] = s }
            }
            return .object(out)
        case .array(let items):
            var out: [AnyJSON] = []
            for item in items {
                if let reference = Self.parameterReference(item) {
                    guard let v = Self.lookup(reference, values) else { continue }
                    if case .array(let spliced) = v {
                        out.append(contentsOf: spliced)
                    } else if case .array(let spliced)? = ComputedValue.value(of: v) {
                        out.append(contentsOf: spliced.map(ComputedValue.mark))
                    } else {
                        out.append(v)
                    }
                } else if let s = substitute(item, values) {
                    out.append(s)
                }
            }
            return .array(out)
        default:
            return value
        }
    }

    static func parameterReference(_ value: AnyJSON) -> String? {
        guard case .object(let members) = value, members.count == 1, case .string(let name)? = members["param"] else {
            return nil
        }
        return name
    }

    static func lookup(_ reference: String, _ values: [String: AnyJSON]) -> AnyJSON? {
        let parts = reference.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        var current = values[parts[0]]
        for part in parts.dropFirst() where current != ComputedValue.unknown {
            current = current.map(ComputedValue.spread)?.objectValue?[part]
        }
        if current == .null { return nil }
        return current
    }

    private func merged(_ base: AnyJSON?, _ overlay: AnyJSON) -> AnyJSON {
        guard case .object(var b)? = base.map(ComputedValue.spread),
              case .object(let o) = ComputedValue.spread(overlay) else { return overlay }
        for (key, value) in o { b[key] = value }
        return .object(b)
    }

    private mutating func error(_ path: String, _ message: String, code: String = "template-cycle") -> AnyJSON {
        warnings.append(ConfigWarning(kind: .invalidValue, path: path, message: message + "; the widget is not shown",
                                      code: code, severity: .error))
        return errorNode(message)
    }

    /// Drawn as nothing. The validator reports most of them.
    private func errorNode(_ message: String) -> AnyJSON {
        .object(["type": .string("$error"), "message": .string(message)])
    }
}

// MARK: - The legacy adapter

public enum LegacyAdapter {
    /// Gives the first system bar of the default view whose privacy item shows
    /// the `p` key, and returns a `legacy` note about it.
    static func apply(_ top: inout [String: AnyJSON]) -> [ConfigWarning] {
        guard case .object(var widgets)? = top["widgets"] else { return [] }
        let defaultView = top["defaultView"]?.stringValue ?? "main"
        let view = top["views"]?.objectValue?[defaultView]?.objectValue ?? [:]
        for key in view["children"]?.arrayValue?.compactMap(\.stringValue) ?? [] {
            guard case .object(var bar)? = widgets[key], bar["type"]?.stringValue.map(OriginalWidgets.canonicalType) == "systemBar",
                  privacyShows(bar) else { continue }
            guard bar["privacyKey"] == nil else { break }
            bar["privacyKey"] = .string("p")
            widgets[key] = .object(bar)
            top["widgets"] = .object(widgets)
            return [ConfigWarning(
                kind: .invalidValue, path: "widgets.\(key)",
                message: "systemBar '\(key)' gets the privacy key p (first system bar with privacy in view '\(defaultView)')",
                code: "legacy", severity: .info)]
        }
        return []
    }

    /// the original rule: "privacy" in `show` (absent or empty means every item),
    /// with both `privacy.command` and `privacy.stateFile` set.
    static func privacyShows(_ bar: [String: AnyJSON]) -> Bool {
        let show = bar["show"]?.arrayValue?.compactMap(\.stringValue) ?? []
        guard show.isEmpty || show.contains("privacy") else { return false }
        let privacy = bar["privacy"]?.objectValue ?? [:]
        let command = privacy["command"]?.arrayValue ?? []
        let stateFile = privacy["stateFile"]?.stringValue ?? ""
        return !command.isEmpty && !stateFile.isEmpty
    }
}
