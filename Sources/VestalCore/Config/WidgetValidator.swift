import Foundation

// MARK: - Validation of the widget model
//
// check-config's findings for widgets of every type and their fields, template
// instances, views with `children`, `defaultView`, key bindings, user
// `functions` and `templates`, colors and icons, and every expression: each
// expr field is compiled, and each text field's `{{ }}` holes, with the
// variables in scope at that place (the reserved names, the enclosing `vars`,
// a template's data parameters; `$item`, `$index`, `$parent` only in rows).
// The expansion (ConfigExpansion) checks the parameters that a template's body
// passes on.
//
// Walks the merged tree next to the walker in ConfigValidator.swift, which
// checks the theme and the sources and calls it. Paths are validator paths
// (`widgets.cpu.value`).

struct WidgetValidator: ConfigFindings {
    var warnings: [ConfigWarning] = []
    /// Inline source objects found under widgets, for the other walker's
    /// source checks, with the template parameters in scope.
    var inlineSources: [(definition: AnyJSON, path: String, params: Set<String>)] = []
    private var unsetVariables: Set<String> = []

    let top: [String: AnyJSON]
    let platform: ConfigPlatform
    let environment: ExprEnvironment
    let registry: TemplateRegistry
    let palette: RenderPalette
    let sourceNames: Set<String>
    let widgetNames: Set<String>
    /// The widgets that a view, a widget, a popup or a key shows by name.
    private(set) var namedWidgets: Set<String> = []
    private let viewNames: Set<String>
    /// Top-level keys and the keys of views that are always on, and where each is bound.
    private var boundKeys: [String: String] = [:]
    /// Where each host's key is set, by its place and name.
    private var hostKeys: [String: String] = [:]
    /// The view or popup being checked, which has its own keys.
    private var place = ""
    /// See `ExpandedConfig`.
    var removedWidgets: Set<String> = []

    /// Variables every widget expression may use.
    static let widgetVariables: Set<String> = ["value", "data", "sources", "meta", "history", "params", "widget",
                                               "view", "tz", "os", "boundKey"]
    static let rowVariables: Set<String> = ["item", "index", "parent"]

    struct Scope {
        var variables: Set<String>
        var inRow = false

        func adding(_ names: some Sequence<String>) -> Scope {
            var s = self
            s.variables.formUnion(names)
            return s
        }

        var all: Set<String> { inRow ? variables.union(WidgetValidator.rowVariables) : variables }
    }

    init(top: [String: AnyJSON], platform: ConfigPlatform) {
        self.top = top
        self.platform = platform
        environment = ExprEnvironment.forFunctions(ExprEnvironment.userFunctions(of: .object(top)))
        registry = TemplateRegistry(userTemplates: top["templates"], density: ThemeConfig.density(top["theme"]))
        palette = RenderPalette(theme: top["theme"])
        sourceNames = Set(top["sources"]?.objectValue?.keys.map { $0 } ?? [])
        widgetNames = Set(top["widgets"]?.objectValue?.keys.map { $0 } ?? [])
        viewNames = Set(top["views"]?.objectValue?.keys.map { $0 } ?? [])
        for key in (top["keys"]?.objectValue ?? [:]).keys { boundKeys[RenderKeyMap.normalize(key)] = "keys.\(key)" }
    }

    static var baseScope: Scope { Scope(variables: widgetVariables) }

    // MARK: Top level

    mutating func defaultView(_ value: AnyJSON) {
        guard let name = value.stringValue else { return }
        unknownName(name, "view", among: viewNames, "defaultView", severity: .error)
        if disabledViews.contains(name) {
            add(.invalidValue, "defaultView", "view \"\(name)\" is disabled; the first enabled page is shown instead",
                code: "disabled-view")
        }
    }

    /// Views with `enabled: false`.
    var disabledViews: Set<String> {
        var names = Set<String>()
        for (name, view) in top["views"]?.objectValue ?? [:] {
            if case .bool(false)? = view.objectValue?["enabled"] { names.insert(name) }
        }
        return names
    }

    /// Top-level `pages`.
    mutating func pages(_ value: AnyJSON) {
        let disabled = disabledViews
        var seen = Set<String>()
        for (i, item) in (value.objectValue?["order"]?.arrayValue ?? []).enumerated() {
            guard let name = item.stringValue else { continue }
            unknownName(name, "view", among: viewNames, "pages.order[\(i)]", "; it is skipped")
            if disabled.contains(name) {
                add(.invalidValue, "pages.order[\(i)]", "view \"\(name)\" is disabled; it is skipped", code: "disabled-view")
            } else if !seen.insert(name).inserted {
                add(.invalidValue, "pages.order[\(i)]", "\"\(name)\" is listed twice")
            }
        }
    }

    /// Global `keys`.
    mutating func keys(_ value: AnyJSON?, path: String, scope: Scope = WidgetValidator.baseScope) {
        let bindings = value?.objectValue ?? [:]
        for key in bindings.keys.sorted() {
            keyName(key, path: "\(path).\(key)", allowAuto: false)
            action(bindings[key]!, path: "\(path).\(key)", scope: scope)
        }
    }

    /// User `functions`.
    mutating func functions(_ value: AnyJSON) {
        guard case .object(let entries) = value else {
            if value != .null { add(.wrongType, "functions", "expected an object of name → jq body") }
            return
        }
        for (name, body) in entries.sorted(by: { $0.key < $1.key }) {
            guard body.stringValue != nil else {
                if body != .null { add(.wrongType, "functions.\(name)", "expected a jq expression (a string)", severity: .error) }
                continue
            }
            if let error = environment.functionErrors[name] {
                add(.invalidValue, "functions.\(name)", error.message, code: error.code, severity: .error,
                    suggestions: error.suggestion.map { [$0] } ?? [])
            } else if NewerNames.current.functions.contains(name) {
                warnings.append(NewerNames.note("function", name, path: "functions.\(name)"))
            }
        }
    }

    /// The user's template bodies, with their parameters in scope.
    mutating func templates() {
        for (name, template) in registry.user.sorted(by: { $0.key < $1.key }) {
            let data = template.params.filter(\.value.isData).map(\.key)
            let path = "templates.\(name)"
            if let body = template.widget {
                templateBody(body, path: "\(path).widget", scope: Self.baseScope.adding(data))
            } else if let body = template.source, case .object(let source) = body {
                sourceFields(source, path: "\(path).source", params: Set(data))
                let (params, variables) = loadTimeFields(of: ["type": .string(name)])
                for param in params {
                    loadTimeText(template.params[param]?.defaultValue, path: "\(path).params.\(param).default",
                                 scope: Self.loadTimeScope.adding(variables))
                }
            }
        }
    }

    /// A template body: a widget in which `{"param": …}` objects stand for
    /// values given later.
    mutating func templateBody(_ body: AnyJSON, path: String, scope: Scope) {
        widget(body, path: path, scope: scope, inTemplate: true)
    }

    // MARK: Views

    mutating func view(_ name: String, _ view: [String: AnyJSON]) {
        let path = "views.\(name)"
        if name == "popup" || name.hasPrefix("popup/") {
            add(.invalidValue, path, "the ids of popups start with \"popup/\", and this view's would too; rename it", code: "reserved-name")
        }
        if view["order"] != nil {
            add(.invalidValue, "\(path).order", "both children and order are set; children wins")
        }
        var seen = Set<String>()
        place = path
        defer { place = "" }
        for (i, child) in (view["children"]?.arrayValue ?? []).enumerated() {
            let childPath = "\(path).children[\(i)]"
            if let key = child.stringValue {
                if removedWidgets.contains(key), !widgetNames.contains(key) { continue }
                if !seen.insert(key).inserted, widgetNames.contains(key) {
                    add(.invalidValue, childPath, "\"\(key)\" is listed twice")
                    continue
                }
            }
            widget(child, path: childPath, scope: Self.baseScope)
        }
        expr(view["enabled"], path: "\(path).enabled", scope: Self.baseScope)
        text(view["title"], path: "\(path).title", scope: Self.baseScope)
        keys(view["keys"], path: "\(path).keys")
        guard let key = view["key"]?.stringValue else { return }
        guard keyName(key, path: "\(path).key", allowAuto: false), view["enabled"] != .bool(false) else { return }
        let name = RenderKeyMap.normalize(key)
        if let other = boundKeys[name] {
            add(.invalidValue, "\(path).key", "\"\(key)\" is already bound by \(other), so it never opens this view", code: "key-conflict", found: key)
        } else if view["enabled"]?.stringValue == nil {
            // One that an expression turns on and off leaves its key to a later view.
            boundKeys[name] = "\(path).key"
        }
    }

    // MARK: Widgets

    /// The entries of `widgets`.
    mutating func widgets(_ value: AnyJSON) {
        for (name, entry) in (object(value, "widgets") ?? [:]).sorted(by: { $0.key < $1.key }) {
            let path = "widgets.\(name)", first = warnings.count
            guard let members = object(entry, path, "widget ignored"), let type = entryType(members, path, what: "widget") else { continue }
            widget(entry, path: path, scope: Self.baseScope)
            // An original preset without its source has always been a warning here.
            guard registry.lookup(OriginalWidgets.canonicalType(type))?.isOriginal == true else { continue }
            for i in first..<warnings.count where warnings[i].path == "\(path).source" && warnings[i].code == "unknown-source" {
                warnings[i].severity = nil
            }
        }
    }

    /// A widget (object or widget key) anywhere a widget goes.
    mutating func widget(_ value: AnyJSON, path: String, scope: Scope, inTemplate: Bool = false) {
        switch value {
        case .string(let key):
            namedWidgets.insert(key)
            unknownName(key, "widget", among: widgetNames, path, severity: .error)
        case .object(let members):
            if inTemplate, Expander.parameterReference(value) != nil { return }
            guard let written = members["type"]?.stringValue else {
                if inTemplate, members["type"].flatMap(Expander.parameterReference) != nil { return }
                add(.missingKey, path, "a widget needs a \"type\"; the widget is not shown", code: "missing-required", severity: .error)
                return
            }
            let type = OriginalWidgets.canonicalType(written)
            if let entity = SchemaRegistry.engineWidgetTypes.first(where: { $0.name == type }) {
                primitive(members, entity, path: path, scope: scope, inTemplate: inTemplate)
            } else if let template = registry.lookup(type), !template.isSource {
                instance(members, template, path: path, scope: scope, inTemplate: inTemplate)
            } else {
                add(.unknownType, "\(path).type", "unknown widget type \"\(written)\"; the widget is not shown", code: "unknown-type", severity: .error,
                    suggestions: DidYouMean.suggestions(for: written, among: registry.widgetTypeNames), found: written)
            }
        default:
            add(.wrongType, path, "expected a widget (an object or a widget key), found \(value.kindDescription)",
                severity: .error, expected: "object", found: value.jsonTypeName)
        }
    }

    /// The common fields: source, input, vars, when, loading, style,
    /// the box fields, action and key. Returns the scope inside the widget.
    @discardableResult
    mutating func common(_ w: [String: AnyJSON], path: String, scope outer: Scope, inTemplate: Bool) -> Scope {
        var scope = outer
        for key in SchemaRegistry.commonWidgetKeys {
            guard let value = w[key.name], value != .null else { continue }
            let path = "\(path).\(key.name)"
            switch (key.name, value) {
            case ("source", .string(let name)):
                if !inTemplate { unknownName(name, "source", among: sourceNames, path, severity: .error) }
            case ("source", .object):
                inlineSource(value, path: path, scope: outer, inTemplate: inTemplate)
            case ("source", _):
                check(value, .sourceName, path)
            case ("vars", .object(let vars)):
                for name in vars.keys.sorted() where ExprEnvironment.reservedVariables.contains(name) {
                    add(.invalidValue, "\(path).\(name)", "\"\(name)\" is a reserved variable name; rename it",
                        code: "invalid-value", severity: .error)
                }
                scope = scope.adding(vars.keys)
                for name in vars.keys.sorted() { expr(vars[name], path: "\(path).\(name)", scope: scope) }
            case ("loading", .object):
                widget(value, path: path, scope: scope, inTemplate: inTemplate)
            case ("loading", _):
                oneOf(value.stringValue ?? value.canonicalText(), path, ["hide", "show", "a widget"])
            case ("action", _):
                action(value, path: path, scope: scope, inTemplate: inTemplate)
            default:
                field(value, key, path: path, scope: scope, inTemplate: inTemplate)
                if key.name == "key", case .string(let name) = value { keyName(name, path: path, allowAuto: true) }
            }
        }
        return scope
    }

    /// One of the engine's own types.
    private mutating func primitive(_ w: [String: AnyJSON], _ type: SchemaEntityType, path: String, scope outer: Scope,
                                    inTemplate: Bool) {
        let keys = SchemaRegistry.widgetKeys(type)
        unknownKeys(w.filter { $0.key != "type" && !WidgetTypes.internalKeys.contains($0.key) }, keys.map(\.name), path, for: "\(type.name) widgets")
        let scope = common(w, path: path, scope: outer, inTemplate: inTemplate)
        for key in type.keys {
            // An icon named "" is none.
            guard let value = w[key.name], key.type != .icon || value != .string("") else {
                if key.required {
                    add(.missingKey, path, "missing \"\(key.name)\", which \(type.name) needs",
                        code: "missing-required", severity: .warning)
                }
                continue
            }
            let fieldPath = "\(path).\(key.name)", first = warnings.count
            switch key.name {
            case "empty" where value.objectValue != nil:
                widget(value, path: fieldPath, scope: scope, inTemplate: inTemplate)
            case "items" where type.name == "keyValue":
                keyValueItems(value, key, path: fieldPath, scope: scope, inTemplate: inTemplate)
            case "rowAction":
                action(value, path: fieldPath, scope: rowScope(scope), inTemplate: inTemplate)
            case "from", "to":
                timelineTime(value, path: fieldPath, scope: scope)
            case "steps":
                steps(value, path: fieldPath, scope: scope, inTemplate: inTemplate)
            case "src" where value.stringValue == nil && !ComputedValue.isExpression(value):
                if !(inTemplate && containsParameter(value)) { check(value, .string, fieldPath) }
            default:
                field(value, key, path: fieldPath, scope: ["row", "rowId"].contains(key.name) ? rowScope(scope) : scope, inTemplate: inTemplate)
            }
            if key.name == "scale", let colors = value.arrayValue, colors.count != 2 {
                add(.invalidValue, fieldPath, "scale needs two colors, [low, high]", code: "invalid-value")
            }
            // In a chart these have always been errors, but for an expression that isn't computed.
            guard Self.chartTypes.contains(type.name), key.type != .format, key.type != .shape("style"),
                  !ComputedValue.isExpression(value) else { continue }
            for i in first..<warnings.count where warnings[i].severity == nil { warnings[i].severity = .error }
        }
    }

    private static let chartTypes: Set<String> = ["bars", "stackedBar", "heatmap", "timeline", "image"]

    /// A field by its kind and type in the registry.
    private mutating func field(_ value: AnyJSON?, _ key: SchemaKey, path: String, scope: Scope, inTemplate: Bool) {
        guard let value, value != .null || key.type == .widget, !(inTemplate && Expander.parameterReference(value) != nil) else { return }
        var key = key
        switch (key.type, value) {
        case _ where ComputedValue.isExpression(value) && (key.computed || key.type == .any):
            literal(value, path: path, scope: scope)
        case _ where key.kind == .text:
            text(value, path: path, scope: scope)
        case (_, .string) where key.kind == .expr:
            expr(value, path: path, scope: scope)
        case (.color, .string), (.color, .object):
            color(value, path: path, scope: scope, inTemplate: inTemplate)
        case (.icon, .string(let name)):
            icon(name, path, severity: .error)
        case (.widget, _):
            widget(value, path: path, scope: scope, inTemplate: inTemplate)
        case (.oneOrList(let one, let element), _):
            key.type = value.arrayValue == nil ? one : .list(element)
            field(value, key, path: path, scope: scope, inTemplate: inTemplate)
        case (.list(let element), .array(let items)):
            key.type = element
            for (i, item) in items.enumerated() { field(item, key, path: "\(path)[\(i)]", scope: scope, inTemplate: inTemplate) }
        case (.map(let element), .object(let members)):
            key.type = element
            for name in members.keys.sorted() { field(members[name], key, path: "\(path).\(name)", scope: scope, inTemplate: inTemplate) }
        // A sparkline's history is decoded, not drawn: only a plain whole number is a size there.
        case (.shape(let name), .object(let members)) where name != "sparkHistory":
            shape(members, name, path: path, scope: scope, inTemplate: inTemplate)
        case (.integer(let low, _), _) where TextStyle.size(value) != nil:
            // Drawn without its decimals, and as 1 when it is less.
            check(.int(Int(clamping: TextStyle.size(value)!, to: -1_000_000...1_000_000)), key.type, path, default: low == 1 ? .int(1) : nil)
        default:
            if !(inTemplate && containsParameter(value)) { check(value, key.type, path, default: key.defaultValue) }
        }
    }

    /// An object of the engine's widgets: a style, a border, a column, an item.
    private mutating func shape(_ members: [String: AnyJSON], _ name: String, except: Set<String> = [], path: String, scope: Scope, inTemplate: Bool) {
        let shape = SchemaRegistry.shape(name)
        unknownKeys(members, shape.keyNames, path, for: "\(name) objects")
        for key in shape.keys where !except.contains(key.name) {
            // A table's columns are read per row, but for their headers.
            let scope = name == "tableColumn" && key.name != "header" ? rowScope(scope) : scope
            field(members[key.name], key, path: "\(path).\(key.name)", scope: scope, inTemplate: inTemplate)
        }
        if name == "style", case .string(let spec)? = members["font"] { fontFamilies(spec, path: "\(path).font") }
    }

    /// A timeline's `from` or `to`: a number, a time written out (ISO 8601),
    /// or an expression.
    private mutating func timelineTime(_ value: AnyJSON, path: String, scope: Scope) {
        if let text = value.stringValue {
            if CivilDate.time(text) == nil { expr(value, path: path, scope: scope) }
        } else {
            literal(value, path: path, scope: scope)
        }
    }

    private func rowScope(_ scope: Scope) -> Scope {
        var s = scope
        s.inRow = true
        return s
    }

    /// A template instance: its parameters and its common fields.
    private mutating func instance(_ w: [String: AnyJSON], _ template: TemplateDefinition, path: String, scope outer: Scope,
                                   inTemplate: Bool) {
        // Code parameters are substituted into the body, where the
        // template's data parameters and the body's vars are in scope too.
        var bodyVars = Set<String>()
        if let body = template.widget { collectVars(body, into: &bodyVars) }
        let data = template.params.filter(\.value.isData).map(\.key)
        // The instance's own vars land on the body's root.
        let ownVars = w["vars"]?.objectValue?.keys.map { $0 } ?? []
        let inner = outer.adding(data).adding(bodyVars).adding(ownVars).adding(["value"])
        if !template.isOriginal {
            let known = Array(template.params.keys) + WidgetTypes.commonFields
            for key in w.keys.sorted() where !WidgetTypes.styleShorthands.union(WidgetTypes.internalKeys).union(known).contains(key) {
                add(.unknownKey, "\(path).\(key)",
                    "unknown key \"\(key)\" for a \(template.name) (parameters: \(template.params.keys.sorted().joined(separator: ", ")))",
                    suggestions: DidYouMean.suggestions(for: key, among: known))
            }
        } else if !inTemplate {
            presetKeys(w, SchemaRegistry.presetWidgetTypes.first { $0.name == template.name }!, path)
            presetRules(w, template.name, path)
        }
        if !inTemplate {
            // (A text with holes may become any value, in a popup.)
            for key in template.params.keys.sorted() where w[key] != .null && w[key]?.stringValue.map(TextTemplate.hasHoles) != true {
                if let problem = template.problem(key, w[key], path) { warnings.append(problem) }
            }
        }
        var commons: [String: AnyJSON] = [:]
        for (key, value) in w.sorted(by: { $0.key < $1.key }) where key != "type" {
            if let param = template.params[key] {
                let fieldPath = "\(path).\(key)"
                switch template.isOriginal && key == "source" ? "source" : param.type {
                case "expr": expr(value, path: fieldPath, scope: rowScope(inner))
                case "text": text(value, path: fieldPath, scope: rowScope(inner))
                case "widget" where param.accepts(value): widget(value, path: fieldPath, scope: inner, inTemplate: inTemplate)
                case "widgets":
                    if case .array(let children) = value {
                        for (i, child) in children.enumerated() {
                            widget(child, path: "\(fieldPath)[\(i)]", scope: inner, inTemplate: inTemplate)
                        }
                    }
                case "color": color(value, path: fieldPath, scope: inner, inTemplate: inTemplate)
                case "icon":
                    if let name = value.stringValue { icon(name, fieldPath, severity: .error) } else { literal(value, path: fieldPath, scope: inner) }
                case "source":
                    if case .string(let name) = value, !inTemplate {
                        // A popup's own is worked out when it opens.
                        if path == place, TextTemplate.hasHoles(name) { text(value, path: fieldPath, scope: rowScope(inner)); continue }
                        unknownName(name, "source", among: sourceNames, fieldPath, severity: .error)
                    } else if case .object = value {
                        inlineSource(value, path: fieldPath, scope: inner, inTemplate: inTemplate)
                    } else if template.isOriginal, key == "source" {
                        check(value, .sourceName, fieldPath)
                    }
                default:
                    literal(value, path: fieldPath, scope: rowScope(inner))
                    let known = template.builtin ? SchemaRegistry.parameterTypes["\(template.name).\(key)"] : nil
                    if let type = known ?? (param.type == "duration" ? .duration : nil), !inTemplate, value != param.defaultValue,
                       !ComputedValue.isExpression(value), param.accepts(value) {
                        check(value, type, fieldPath)
                    }
                }
                if let advice = template.adviceIfTooLate(key, value) {
                    add(.invalidValue, fieldPath, "\(template.name) reads this before it can be computed; \(advice)")
                }
            } else if WidgetTypes.commonFields.contains(key) {
                commons[key] = value
            }
        }
        common(commons, path: path, scope: outer.adding(data).adding(bodyVars), inTemplate: inTemplate)
        // Its own `source` replaces the body's.
        if w["source"] == nil {
            builtinSecrets(of: template, path: path)
            if let param = template.params["source"], param.type == "source", case .string(let name)? = param.defaultValue,
               !inTemplate, !sourceNames.contains(name) {
                add(.missingReference, path, "no source named \"\(name)\", which \(template.name) reads by default"
                    + (param.description.map { " (\($0))" } ?? "") + ": define it under \"sources\", or give the widget a \"source\"",
                    code: "unknown-source", severity: .error)
            }
        }
        if template.builtin, template.name == "homeAssistant",
           w["entities"]?.arrayValue?.contains(where: { $0.objectValue?["toggle"] == .bool(true) }) == true {
            if w["source"] != nil { undefinedSecret("homeAssistant", path: path) }
            if let url = w["url"]?.stringValue {
                if RequestAction.originEnd(url) == nil || TextTemplate.hasHoles(url) {
                    add(.invalidValue, "\(path).url", RequestAction.needsOrigin, code: "request-origin", severity: .error)
                }
            } else if !isAbsent(w["source"]), isAbsent(w["url"]) {
                add(.missingKey, path, "toggle sends to \"url\", not to where \"source\" reads: give the widget the same \"url\"", severity: .error)
            }
        }
        for key in SchemaRegistry.shape("style").keys where WidgetTypes.styleShorthands.contains(key.name) && template.params[key.name] == nil {
            field(w[key.name], key, path: "\(path).\(key.name)", scope: outer, inTemplate: inTemplate)
        }
    }

    // MARK: Original presets

    /// What the keys of an original preset need of each other and of their
    /// source. `presetKeys` checks each by itself.
    private mutating func presetRules(_ widget: [String: AnyJSON], _ preset: String, _ path: String) {
        switch preset {
        case "systemBar":
            guard widget["show"]?.arrayValue?.contains(.string("privacy")) == true, !LegacyAdapter.privacyShows(widget) else { return }
            add(.missingKey, "\(path).privacy",
                "\"privacy\" is in show, but privacy.command and privacy.stateFile are not both set; the item stays hidden")
        case "agendaList":
            presetSource(widget["source"], path, calendar: true)
        case "weatherCard":
            presetSource(widget["source"], path, calendar: false)
        case "keyValueList":
            let hasSource = !isAbsent(widget["source"])
            if hasSource { presetSource(widget["source"], path, calendar: false) }
            items(widget["items"], "\(path).items", hasSource: hasSource)
        case "systemHealth":
            let providers = registry.names.filter { registry.lookup($0)?.isSource == true && registry.lookup($0)?.params["url"] != nil }
            if let provider = widget["provider"]?.stringValue, !providers.contains(provider) {
                add(.invalidValue, "\(path).provider",
                    "unknown value \"\(provider)\" (expected a source template with a url parameter: \(ConfigValidator.alternatives(providers)))",
                    suggestions: DidYouMean.suggestions(for: provider, among: providers),
                    expected: "one of " + providers.joined(separator: ", "), found: provider)
            }
            hosts(widget["hosts"], "\(path).hosts")
        case "claudeUsage":
            ignoredClaudeOptions(widget, path)
        default:
            break
        }
    }

    /// A widget that shows events reads a calendar source, or a command, http
    /// or file source that returns the same JSON; the others never read a
    /// calendar source.
    private mutating func presetSource(_ source: AnyJSON?, _ path: String, calendar: Bool) {
        guard let source, source != .null else { return add(.missingKey, path, "missing \"source\"") }
        let name = source.stringValue
        guard let written = (name.map { top["sources"]?.objectValue?[$0] } ?? source)?.objectValue?["type"]?.stringValue else { return }
        let type = SourceConfig.canonicalType(registry.lookup(written)?.source?.objectValue?["type"]?.stringValue ?? written)
        guard SourceConfig.keysByType[type] != nil else { return }
        let what = name.map { "\"\($0)\"" } ?? "the inline source"
        if calendar && !["calendar", "command", "http", "file"].contains(type) {
            add(.invalidValue, "\(path).source", "\(what) is not a calendar, command, http or file source")
        } else if !calendar && type == "calendar" {
            add(.invalidValue, "\(path).source", "\(what) is a calendar source; this widget reads JSON")
        }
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
        keyName(key, path: path, allowAuto: true, severity: .warning)
        guard key != "auto" else { return }
        let name = RenderKeyMap.normalize(key)
        if let other = hostKeys["\(place) \(name)"] {
            add(.invalidValue, path, "\"\(name)\" is already the key of \(other)", code: "key-conflict", found: key)
        } else {
            hostKeys["\(place) \(name)"] = String(path.dropLast(".key".count))
        }
        let privacyTakesP = (top["widgets"]?.objectValue ?? [:]).values.contains { value in
            guard let bar = value.objectValue, bar["type"]?.stringValue == "systemBar", LegacyAdapter.privacyShows(bar) else { return false }
            return bar["privacyKey"].map { $0.stringValue == "p" } ?? true
        }
        if name == "p", !place.hasSuffix(".popup"), privacyTakesP {
            add(.invalidValue, path, "\"p\" is the system bar's privacy key: it works for whichever of the two is drawn first",
                code: "key-conflict", found: key)
        }
    }

    private mutating func items(_ value: AnyJSON?, _ path: String, hasSource: Bool) {
        for (i, entry) in (value?.arrayValue ?? []).enumerated() {
            let itemPath = "\(path)[\(i)]"
            guard let item = entry.objectValue else { continue }
            if let source = item["source"]?.stringValue {
                unknownName(source, "source", among: sourceNames, "\(itemPath).source")
            } else if !hasSource && isAbsent(item["source"]) {
                add(.missingKey, itemPath, "no \"source\" here or on the widget")
            }
            if isAbsent(item["pick"]) && isAbsent(item["picks"]) {
                add(.missingKey, itemPath, "needs \"pick\" or \"picks\"; item ignored")
            }
        }
    }

    /// A definition with `{"param"}` in it can't be checked as a source yet.
    private mutating func inlineSource(_ source: AnyJSON, path: String, scope: Scope, inTemplate: Bool) {
        let params = inTemplate ? scope.variables : []
        if inTemplate, containsParameter(source) {
            sourceFields(source.objectValue ?? [:], path: path, params: params)
        } else {
            inlineSources.append((source, path, params))
        }
    }

    private func collectVars(_ value: AnyJSON, into names: inout Set<String>) {
        switch value {
        case .object(let members):
            if case .object(let vars)? = members["vars"] { names.formUnion(vars.keys) }
            for (key, member) in members where key != "vars" { collectVars(member, into: &names) }
        case .array(let items):
            for item in items { collectVars(item, into: &names) }
        default:
            break
        }
    }

    private func containsParameter(_ value: AnyJSON) -> Bool {
        if Expander.parameterReference(value) != nil { return true }
        switch value {
        case .object(let members): return members.values.contains(where: containsParameter)
        case .array(let items): return items.contains(where: containsParameter)
        default: return false
        }
    }

    private mutating func keyValueItems(_ value: AnyJSON, _ key: SchemaKey, path: String, scope: Scope, inTemplate: Bool) {
        guard case .array(let items) = value else { return field(value, key, path: path, scope: scope, inTemplate: inTemplate) }
        for (i, entry) in items.enumerated() {
            let itemPath = "\(path)[\(i)]"
            if inTemplate, Expander.parameterReference(entry) != nil { continue }
            guard case .object(let item) = entry else { check(entry, .shape("keyValueItem"), itemPath); continue }
            // What an item shares with a widget.
            let shared: Set<String> = ["source", "vars", "action", "key"]
            let scope = common(item.filter { shared.contains($0.key) }, path: itemPath, scope: scope, inTemplate: inTemplate)
            shape(item, "keyValueItem", except: shared, path: itemPath, scope: scope, inTemplate: inTemplate)
        }
    }

    // MARK: Actions

    static let actionKeys = ["run", "request", "open", "copy", "refresh", "view", "popup", "close", "media", "audio", "timer", "toggleTodo", "toggleHabit", "hide"]
    private static let actionSiblings = ["timeout", "env", "method", "headers", "body", "optimistic", "refreshAfter", "width", "source", "repeat", "line",
                                          "match", "hash", "date", "done", "confirm"]

    mutating func action(_ value: AnyJSON, path: String, scope: Scope, inTemplate: Bool = false) {
        switch value {
        case .array(let list):
            for (i, item) in list.enumerated() { action(item, path: "\(path)[\(i)]", scope: scope, inTemplate: inTemplate) }
        case .object(let members):
            if inTemplate, Expander.parameterReference(value) != nil { return }
            let kinds = Self.actionKeys.filter { members[$0] != nil }
            let named = kinds.filter { $0 != "hide" }
            if named.isEmpty && members["hide"] == nil {
                add(.missingKey, path, "an action needs one of \(Self.actionKeys.joined(separator: ", "))", code: "missing-required",
                    severity: .error)
            } else if named.count > 1 {
                add(.invalidValue, path, "an action holds one of \(named.joined(separator: ", ")); use a list for several",
                    severity: .error)
            }
            unknownKeys(members, Self.actionKeys + Self.actionSiblings, path, for: "actions")
            if case .array(let argv)? = members["run"], !argv.isEmpty {
                for (i, arg) in argv.enumerated() { text(arg, path: "\(path).run[\(i)]", scope: scope) }
            } else if let run = members["run"], run != .null, !(inTemplate && Expander.parameterReference(run) != nil) {
                // The engine runs only an argv list; anything else would do nothing.
                add(.wrongType, "\(path).run", "expected the program and its arguments as a non-empty list of text, e.g. [\"playerctl\", \"next\"]",
                    severity: .error, expected: "array", found: run.jsonTypeName)
            }
            // The expansion checks where a `request` goes.
            for key in ["request", "open", "copy", "view", "toggleTodo", "match", "hash", "toggleHabit", "date", "done", "confirm"] {
                text(members[key], path: "\(path).\(key)", scope: scope)
            }
            actionTargets(members, path: path, inTemplate: inTemplate)
            if case .string(let command)? = members["timer"], !LoadTimeText.hasHoles(command), !TimerStore.commands.contains(command) {
                add(.invalidValue, "\(path).timer", "unknown timer command \"\(command)\" (use \(TimerStore.commands.joined(separator: ", ")))",
                    severity: .error, found: command)
            }
            if case .object(let env)? = members["env"] {
                for name in env.keys.sorted() { text(env[name], path: "\(path).env.\(name)", scope: scope) }
            }
            for field in ["headers", "body"] {
                if let member = members[field], ComputedValue.hasExpression(member) {
                    add(.invalidValue, "\(path).\(field)", "{\"expr\"} is not computed here, it is sent as written: use a {{ }} hole in a text")
                }
                loadTimeText(members[field], path: "\(path).\(field)", scope: scope.adding(Self.loadTimeScope.variables))
            }
            expr(members["optimistic"], path: "\(path).optimistic", scope: scope)
            if case .object(let popup)? = members["popup"] {
                // `{"expr"}` values are evaluated when the popup opens, in this scope.
                var fields = popup
                for (key, field) in popup {
                    if case .object(let o) = field, o.count == 1, o["expr"] != nil {
                        expr(o["expr"], path: "\(path).popup.\(key).expr", scope: scope)
                        fields[key] = .null
                        if key == "children" || key == "cases"
                            || popup["type"]?.stringValue.flatMap(registry.lookup)?.params[key]?.type == "widgets" {
                            add(.wrongType, "\(path).popup.\(key)", "a popup's widgets can't be computed, and none of these are shown; "
                                + "write them here and compute their fields")
                        }
                    }
                }
                let outer = place
                place = "\(path).popup"
                widget(.object(fields), path: place, scope: scope.adding(Self.rowVariables), inTemplate: inTemplate)
                place = outer
            }
        default:
            if inTemplate { return }
            add(.wrongType, path, "expected an action (an object) or a list of them", severity: .error,
                expected: "object", found: value.jsonTypeName)
        }
    }

    /// What an action names: as written, since only text fields are evaluated.
    private mutating func actionTargets(_ members: [String: AnyJSON], path: String, inTemplate: Bool) {
        let types: [String: SchemaType] = [
            "request": .string, "method": .oneOf(RequestAction.methods),
            "open": .string, "copy": .string, "view": .string, "toggleTodo": .string, "toggleHabit": .string, "date": .string, "confirm": .string, "source": .sourceName,
            "refresh": .listOrOne(.sourceName), "refreshAfter": .listOrOne(.sourceName),
            "media": .oneOf(["playPause", "next", "previous"]), "audio": .oneOf(["toggleMute", "volumeUp", "volumeDown"]),
        ]
        for (key, type) in types.sorted(by: { $0.key < $1.key }) {
            let refreshes = key.hasPrefix("refresh")
            if refreshes, case .bool? = members[key] { continue }
            /// The value without what isn't a name to look up: a parameter, every source, and a host's source, made by the expansion.
            func named(_ value: AnyJSON) -> AnyJSON {
                if inTemplate, Expander.parameterReference(value) != nil { return .null }
                switch value {
                case .array(let items): return .array(items.map(named))
                case .string(let name) where refreshes && (name == "*" || name.hasPrefix("host:")): return .null
                default: return value
                }
            }
            check(members[key].map(named), type, "\(path).\(key)", key == "confirm" ? "it asks without a question" : "it does nothing")
        }
        if let view = members["view"]?.stringValue, !TextTemplate.hasHoles(view) {
            unknownName(view, "view", among: viewNames, "\(path).view")
        }
    }

    // MARK: Keys

    static let namedKeys: Set<String> = Set([
        "tab", "space", "enter", "return", "escape", "esc", "left", "right", "up", "down", "home", "end",
        "pageup", "pagedown", "backspace", "delete",
    ]).union((1...20).map { "f\($0)" })
    static let modifiers: Set<String> = ["cmd", "super", "command", "ctrl", "control", "alt", "opt", "option", "shift"]

    /// False, and reported, when `key` can't be bound.
    @discardableResult
    mutating func keyName(_ key: String, path: String, allowAuto: Bool, severity: ConfigDiagnostic.Severity = .error) -> Bool {
        if allowAuto && key == "auto" { return true }
        let parts = key.lowercased().split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        let last = parts.last ?? ""
        let validLast = Self.namedKeys.contains(last) || (last.count == 1 && last.unicodeScalars.first.map { $0.value > 0x20 } == true)
        guard validLast, parts.dropLast().allSatisfy({ Self.modifiers.contains($0) }) else {
            add(.invalidValue, path, "\"\(key)\" is not a key (a letter, digit, tab, space, enter, left, f5, ... "
                + "with cmd, ctrl, alt and shift joined by +)", code: "invalid-key", severity: severity, found: key)
            return false
        }
        guard RenderKeyMap.reserved.contains(RenderKeyMap.normalize(key)) else { return true }
        add(.invalidValue, path, "\"\(key)\" is reserved (escape closes or hides, alt+i shows the info popup)",
            code: "key-conflict", severity: severity, found: key)
        return false
    }

    // MARK: Values

    /// A literal field, which may be `{"expr": …}` (R3).
    mutating func literal(_ value: AnyJSON?, path: String, scope: Scope) {
        guard case .object(let members)? = value else { return }
        if members.count == 1, case .string? = members["expr"] {
            expr(members["expr"], path: "\(path).expr", scope: scope.adding(["value"]))
        }
    }

    /// The families in a font value (a role, a family or a comma-separated
    /// list): a note for each that is neither bundled with vestal nor found
    /// in the system font directories. Drawing falls back to the role's
    /// default, so this is information only.
    mutating func fontFamilies(_ spec: String, path: String) {
        for part in spec.split(separator: ",") {
            let family = part.trimmingCharacters(in: .whitespaces)
            if family.isEmpty || Typefaces.roles.contains(family) || family.contains("{{") { continue }
            if !Typefaces.isAvailable(family) {
                add(.invalidValue, path, "font family \"\(family)\" is not bundled with vestal and was not found among the installed "
                    + "fonts; text uses the role's default instead", code: "unknown-font", severity: .info, found: family)
            }
        }
    }

    /// A color: a palette name, hex, `name@alpha`, `{"steps", "of"}`
    /// or `{"expr"}`.
    mutating func color(_ value: AnyJSON?, path: String, scope: Scope, inTemplate: Bool = false) {
        switch value {
        case .string(let text)?:
            color(text, path, severity: .error)
        case .object(let members)?:
            if inTemplate, Expander.parameterReference(value!) != nil { return }
            if case .string? = members["expr"] {
                expr(members["expr"], path: "\(path).expr", scope: scope.adding(["value"]))
            } else if case .array? = members["steps"] {
                steps(members["steps"]!, path: "\(path).steps", scope: scope, inTemplate: inTemplate)
                expr(members["of"], path: "\(path).of", scope: scope)
            } else {
                add(.invalidValue, path, "not a color: a name, hex, {\"steps\": …} or {\"expr\": …}",
                    code: "unknown-color", severity: .error)
            }
        default:
            break
        }
    }

    /// The [threshold, color] pairs of a color or a heatmap.
    private mutating func steps(_ value: AnyJSON, path: String, scope: Scope, inTemplate: Bool) {
        guard case .array(let stops) = value else {
            if inTemplate, Expander.parameterReference(value) != nil { return }
            return check(value, .list(.any), path)
        }
        for (i, stop) in stops.enumerated() {
            guard case .array(let pair) = stop, pair.count == 2, TextStyle.size(pair[0]) != nil else {
                add(.invalidValue, "\(path)[\(i)]", "a step is [threshold, color]", severity: .error)
                continue
            }
            color(pair[1], path: "\(path)[\(i)][1]", scope: scope, inTemplate: inTemplate)
        }
    }

    // MARK: Sources

    /// A source definition's expressions: `transform`, history values, and
    /// the load-time text (only `$secrets`, `$env` and the parameters).
    mutating func sourceFields(_ source: [String: AnyJSON], path: String, params: Set<String>) {
        expr(source["transform"], path: "\(path).transform", scope: Scope(variables: params.union(["params"])), checkVariables: true)
        if case .object(let histories)? = source["history"] {
            for name in histories.keys.sorted() {
                expr(histories[name]?.objectValue?["value"], path: "\(path).history.\(name).value", scope: Scope(variables: []))
            }
        }
        if let template = sourceTemplate(of: source) { builtinSecrets(of: template, path: path) }
        let (fields, variables) = loadTimeFields(of: source)
        let scope = Self.loadTimeScope.adding(params).adding(variables)
        for field in fields { loadTimeText(source[field], path: "\(path).\(field)", scope: scope) }
    }

    private func sourceTemplate(of source: [String: AnyJSON]) -> TemplateDefinition? {
        guard let type = source["type"]?.stringValue, SourceConfig.keysByType[SourceConfig.canonicalType(type)] == nil,
              let template = registry.lookup(type), template.isSource else { return nil }
        return template
    }

    /// The fields of `source` whose holes are evaluated. In an instance of a
    /// template these are the parameters that its body puts into load-time
    /// text with `{"param": …}`, where the template's data parameters
    /// (`variables`) are in scope; `{{ $name }}` inserts a value as it is.
    private func loadTimeFields(of source: [String: AnyJSON], depth: Int = 0) -> (names: [String], variables: Set<String>) {
        if let template = sourceTemplate(of: source) {
            guard depth < ConfigExpansion.maxDepth, let body = template.source?.objectValue else { return ([], []) }
            let inner = loadTimeFields(of: body, depth: depth + 1)
            var used = Set<String>()
            for field in inner.names { collectParameters(body[field] ?? .null, into: &used) }
            let data = template.params.filter(\.value.isData).map(\.key)
            return (used.intersection(template.params.keys).sorted(), inner.variables.union(data))
        }
        var names = ConfigExpansion.loadTimeFields
        if source["type"]?.stringValue.map(SourceConfig.canonicalType) == "flake",
           (source["behind"] ?? .bool(false)) == .bool(false) {
            // Not sent without `behind` (SourceConfig.mapLoadTimeText).
            names.removeAll { $0 == "headers" }
        }
        return (names, [])
    }

    /// The names that `{"param": "name"}` (or `"name.key"`) reads in `value`.
    private func collectParameters(_ value: AnyJSON, into names: inout Set<String>) {
        if let reference = Expander.parameterReference(value) {
            names.insert(String(reference.prefix { $0 != "." }))
        } else if case .object(let members) = value {
            for member in members.values { collectParameters(member, into: &names) }
        } else if case .array(let items) = value {
            for item in items { collectParameters(item, into: &names) }
        }
    }

    private static let loadTimeScope = Scope(variables: ["secrets", "env", "params"])

    /// Reports the undefined secrets that a built-in template reads by itself,
    /// at the instance: `haStates`, or `homeAssistant`, whose source it is.
    /// (A user's template is checked where it is written.)
    private mutating func builtinSecrets(of template: TemplateDefinition, path: String) {
        guard template.builtin else { return }
        var names = Set<String>()
        func walk(_ value: AnyJSON) {
            switch value {
            case .string(let text):
                guard text.contains("$secrets."), case .success(let parsed) = TextTemplate.parse(text) else { return }
                for case .success(let compiled) in parsed.holes.map({ environment.compile($0.0) }) {
                    names.formUnion(compiled.references.variables.filter { $0.name == "secrets" }.compactMap(\.path.first))
                }
            case .array(let items):
                items.forEach(walk)
            case .object(let members):
                if let used = members["type"]?.stringValue.flatMap(registry.lookup), used.builtin, let source = used.source {
                    walk(source)
                }
                members.values.forEach(walk)
            default:
                break
            }
        }
        if let body = template.source ?? template.widget { walk(body) }
        for name in names.sorted() { undefinedSecret(name, path: path) }
    }

    private mutating func undefinedSecret(_ name: String, path: String) {
        let defined = Set(top["secrets"]?.objectValue?.keys.map { $0 } ?? []).union(DefaultSecrets.definitions.keys)
        unknownName(name, "secret", among: defined, path, severity: .error, " (define it under \"secrets\")")
    }

    // MARK: Expressions

    /// An expr field: compiled, its variables checked against `scope`.
    mutating func expr(_ value: AnyJSON?, path: String, scope: Scope, checkVariables: Bool = true) {
        guard case .string(let source)? = value else { return }
        compile(source, path: path, offset: 0, scope: scope, checkVariables: checkVariables, legacyHint: true)
    }

    /// Every string in a load-time field: a text, a list, a map or a JSON `body`.
    private mutating func loadTimeText(_ value: AnyJSON?, path: String, scope: Scope) {
        switch value {
        case .string?:
            text(value, path: path, scope: scope)
        case .array(let items)?:
            for (i, item) in items.enumerated() { loadTimeText(item, path: "\(path)[\(i)]", scope: scope) }
        case .object(let members)?:
            for key in members.keys.sorted() { loadTimeText(members[key], path: "\(path).\(key)", scope: scope) }
        default:
            break
        }
    }

    /// A text field: its `{{ }}` holes compiled.
    mutating func text(_ value: AnyJSON?, path: String, scope: Scope) {
        guard case .string(let text)? = value, TextTemplate.hasHoles(text) else { return }
        switch TextTemplate.parse(text) {
        case .failure(let error):
            report(error, path: path)
        case .success(let template):
            for (expression, offset) in template.holes {
                compile(expression, path: path, offset: offset, scope: scope, checkVariables: true, legacyHint: false)
            }
        }
    }

    private mutating func compile(_ source: String, path: String, offset: Int, scope: Scope, checkVariables: Bool,
                                  legacyHint: Bool) {
        switch environment.compile(source) {
        case .failure(var error):
            error = error.shifted(by: offset)
            // A dot path in a jq field: suggest the jq form.
            let trimmed = source.trimmingCharacters(in: .whitespaces)
            if legacyHint, !trimmed.hasPrefix("."), JQExpression.isLegacyPath(trimmed),
               error.code == "expr-unknown-function" || error.code == "expr-syntax" {
                error.suggestion = JQExpression.normalizeLegacyPath(trimmed)
            }
            report(error, path: path)
        case .success(let compiled):
            guard checkVariables else { return }
            let known = scope.all
            if known.contains("secrets") {
                loadTimeNames(compiled, path: path)
                let used = compiled.references.variableNames, isLoadTime = !used.isDisjoint(with: ["secrets", "env"])
                if known.contains("data"), isLoadTime, !used.isSubset(of: ["secrets", "env"]) {
                    add(.invalidValue, path, "\"{{ \(source) }}\" reads data too: write that in a hole of its own", severity: .error)
                }
            }
            for use in compiled.references.variables where !known.contains(use.name) {
                let message: String
                if Self.rowVariables.contains(use.name) {
                    message = "$\(use.name) is only bound inside a list or table row"
                } else if use.name == "secrets" || use.name == "env" {
                    message = "$\(use.name) is only in scope in source definitions, and in the headers and the body of a request"
                } else {
                    message = "unknown variable '$\(use.name)'"
                }
                var warning = ConfigWarning(kind: .invalidValue, path: path, message: message, code: "expr-unknown-variable",
                                            severity: .error,
                                            suggestions: DidYouMean.suggestions(for: use.name, among: Array(known)).map { "$" + $0 })
                warning.exprOffset = offset + (Self.variableOffset(use.name, in: source) ?? 0)
                warnings.append(warning)
            }
        }
    }

    /// Load-time text that names a secret which neither the config nor
    /// `DefaultSecrets` defines, or an environment variable that is not set
    /// (a note, once each: the daemon's environment may differ).
    private mutating func loadTimeNames(_ compiled: JQExpression, path: String) {
        for use in compiled.references.variables where use.name == "secrets" {
            if let name = use.path.first { undefinedSecret(name, path: path) }
        }
        for use in compiled.references.variables where use.name == "env" {
            guard let name = use.path.first, ProcessInfo.processInfo.environment[name] == nil,
                  unsetVariables.insert(name).inserted else { continue }
            add(.missingReference, path, "$env.\(name) is not set here, so it is null (text functions, @uri and \"\\(…)\" need ($env.\(name) // \"\"))",
                code: "unset-variable", severity: .info)
        }
    }

    static func variableOffset(_ name: String, in source: String) -> Int? {
        guard let range = source.range(of: "$" + name) else { return nil }
        return source.utf8.distance(from: source.utf8.startIndex, to: range.lowerBound.samePosition(in: source.utf8) ?? source.utf8.startIndex)
    }

    private mutating func report(_ error: ExprError, path: String) {
        var message = error.message
        if let offset = error.offset { message += " in expression at \(offset)" }
        var warning = ConfigWarning(kind: .invalidValue, path: path, message: message, code: error.code, severity: .error,
                                    suggestions: error.suggestion.map { [$0] } ?? [])
        warning.exprOffset = error.offset
        warnings.append(warning)
    }
}

// MARK: - Checks for tests and docs

public enum ConfigChecks {
    /// Problems in the built-in templates' bodies (none, or a bug here).
    public static func builtinTemplateProblems() -> [ConfigWarning] {
        // The secret that `haStates` leaves to the config.
        let secrets = AnyJSON.object(["homeAssistant": .object([:])])
        var checker = WidgetValidator(top: ["widgets": .object([:]), "sources": .object([:]), "secrets": secrets], platform: .linux)
        for (name, template) in TemplateRegistry.standard.builtins.sorted(by: { $0.key < $1.key }) {
            let data = template.params.filter(\.value.isData).map(\.key)
            if let body = template.widget {
                checker.templateBody(body, path: "templates.\(name).widget", scope: WidgetValidator.baseScope.adding(data))
            } else if case .object(let source)? = template.source {
                checker.sourceFields(source, path: "templates.\(name).source", params: Set(data))
            }
        }
        // The compact bodies (`theme.density`), with the same parameters.
        for (name, body) in TemplateRegistry.compactBodies.sorted(by: { $0.key < $1.key }) {
            let data = TemplateRegistry.standard.builtins[name]!.params.filter(\.value.isData).map(\.key)
            checker.templateBody(body, path: "templates.\(name).widget (compact)", scope: WidgetValidator.baseScope.adding(data))
        }
        for source in checker.inlineSources {
            checker.sourceFields(source.definition.objectValue ?? [:], path: source.path, params: source.params)
        }
        return checker.warnings
    }
}
