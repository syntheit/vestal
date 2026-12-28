import Foundation

// MARK: - Templates
//
// A template is a named, parameterized widget or source, used like a type:
// `{"type": "<template>", "<param>": value, ...}`. The built-in ones
// (DefaultPresets) sit in their own registry; the user's `templates` are
// looked up first only when they don't clash with a built-in (but see
// NewerNames), or set `"override": true` to replace it whole.

/// The widget types the render engine draws itself.
public enum WidgetTypes {
    public static let containers: [String] = ["stack", "row", "grid", "list", "table", "switch"]
    public static let primitives: [String] = [
        "text", "icon", "progress", "gauge", "sparkline", "keyValue", "divider", "spacer",
        "bars", "stackedBar", "heatmap", "timeline", "image", "analog", "flip", "moon", "matrix",
    ]
    public static let all: Set<String> = Set(containers + primitives)

    /// Fields every widget takes. `span` places a grid child.
    public static let commonFields = Set(SchemaRegistry.commonWidgetKeys.map(\.name) + ["type"])

    /// Those that place and frame a widget: a `switch` lends its own to the
    /// case it shows.
    static let boxFields = commonFields.subtracting(["type", "id", "source", "input", "vars", "when", "loading", "style"])

    /// Style shorthands accepted on `text`, `icon` and template instances.
    public static let styleShorthands: Set<String> = ["size", "weight", "color"]

    /// Keys the expansion adds to a widget: the data parameters in scope
    /// (`$params`; computed ones are in `$vars` until they join `vars`), the
    /// template chain (`$template`), the `widgets` key it came from
    /// (`$widget`) and, until it is expanded, where a widget given to a
    /// template is written (`$path`). Never written by users.
    public static let internalKeys: Set<String> = ["$params", "$vars", "$template", "$widget", "$path"]
}

/// One parameter of a template.
public struct TemplateParam: Equatable, Sendable {
    public static let types: Set<String> = [
        "string", "number", "integer", "boolean", "array", "object", "any", "duration", "color", "icon",
        "expr", "text", "source", "widget", "widgets",
    ]
    /// Parameters holding code are substituted only; the others are also
    /// bound as `$<name>`.
    public static let codeTypes: Set<String> = ["expr", "text", "widget", "widgets"]

    public var name: String
    public var type: String
    public var defaultValue: AnyJSON?
    public var required: Bool
    public var description: String?
    public var enumValues: [AnyJSON]?

    public var isData: Bool { !Self.codeTypes.contains(type) }

    init(name: String, json: AnyJSON) {
        let object = json.objectValue ?? [:]
        self.name = name
        type = object["type"]?.stringValue ?? "any"
        defaultValue = object["default"]
        required = object["required"] == .bool(true)
        description = object["description"]?.stringValue
        enumValues = object["enum"]?.arrayValue
    }

    /// Whether `value` has this parameter's type.
    func accepts(_ value: AnyJSON) -> Bool {
        if case .object(let o) = value, o.count == 1, o["expr"] != nil, !Self.codeTypes.contains(type) {
            return true  // computed at render
        }
        if let computed = ComputedValue.value(of: value) {
            return type == "expr" || type == "text" || accepts(computed)
        }
        switch type {
        case "string", "text", "expr", "duration":
            return value.stringValue != nil
        case "number":
            if case .int = value { return true }
            if case .double = value { return true }
            return false
        case "integer":
            if case .int = value { return true }
            if case .double(let d) = value { return d == d.rounded() }
            return false
        case "boolean":
            if case .bool = value { return true }
            return false
        case "array", "widgets":
            return value.arrayValue != nil
        case "object":
            return value.objectValue != nil
        case "color", "icon":
            return value.stringValue != nil || value.objectValue != nil
        case "source":
            return value.stringValue != nil || value.objectValue != nil
        case "widget":
            return value.stringValue != nil || value.objectValue != nil
        default:
            return true
        }
    }

    /// What is wrong with `value`, if anything.
    func problem(_ value: AnyJSON) -> ConfigWarning? {
        guard accepts(value) else {
            return ConfigWarning(kind: .wrongType, message: "\"\(name)\" must be \(typeDescription), found \(value.kindDescription)",
                                 expected: type, found: value.jsonTypeName)
        }
        let raw = ComputedValue.raw(value)
        guard let enumValues, raw.objectValue == nil, !enumValues.contains(raw) else { return nil }
        return ConfigWarning(kind: .invalidValue, message: "\"\(name)\" must be one of \(enumValues.map { $0.canonicalText() }.joined(separator: ", "))",
                             suggestions: DidYouMean.suggestions(for: raw.stringValue ?? "", among: enumValues.compactMap(\.stringValue)),
                             found: raw.canonicalText())
    }

    var typeDescription: String {
        switch type {
        case "text", "expr", "duration": return "a string (\(type))"
        case "widgets": return "a list of widgets"
        default: return type
        }
    }
}

/// A template: a widget body or a source body, with parameters.
public struct TemplateDefinition: Equatable, Sendable {
    public var name: String
    public var description: String?
    /// In declaration order is not kept by JSON objects; sorted by name.
    public var params: [String: TemplateParam]
    public var widget: AnyJSON?
    /// Other widget bodies of a built-in template, picked by the value of
    /// the parameter `variantParam` (the `clock` preset's faces). A value
    /// without an entry takes `widget`.
    public var variants: [String: AnyJSON] = [:]
    public var variantParam: String?
    public var source: AnyJSON?
    public var builtin: Bool
    /// A user template that replaces a built-in of the same name.
    public var override: Bool

    /// Whether `title` is no parameter of its own but the header of a `section`
    /// drawn around it (`Expander.titled`).
    public private(set) var takesTitle = false

    public var isSource: Bool { source != nil }

    /// Whether this is one of the presets that are older than templates
    /// (`OriginalWidgets`), where a value of the wrong type counts as absent.
    var isOriginal: Bool { builtin && OriginalWidgets.keysByType[name] != nil }

    /// Whether a wrong value of `key` counts as absent.
    func isLenient(_ key: String) -> Bool { isOriginal || takesTitle && key == "title" }

    /// What is wrong with the parameter `key` of an instance at `path` that
    /// has `value` there, or nothing. The registry checks the keys that an
    /// original preset has always had.
    func problem(_ key: String, _ value: AnyJSON?, _ path: String) -> ConfigWarning? {
        guard let param = params[key], !isOriginal || key != "title" && !OriginalWidgets.keysByType[name]!.contains(key) else { return nil }
        guard let value else {
            guard param.required, param.defaultValue == nil else { return nil }
            return ConfigWarning(kind: .missingKey, path: path, message: "\(name) needs \"\(key)\"; the widget is not shown", severity: .error)
        }
        guard var problem = param.problem(value) else { return nil }
        problem.path = "\(path).\(key)"
        problem.message += !isLenient(key) ? "; the widget is not shown" : key == "title" ? "; no header is drawn" : "; the default is used"
        problem.severity = isLenient(key) ? nil : .error
        return problem
    }

    init(name: String, json: AnyJSON, builtin: Bool) {
        let object = json.objectValue ?? [:]
        self.name = name
        description = object["description"]?.stringValue
        var params: [String: TemplateParam] = [:]
        for (key, value) in object["params"]?.objectValue ?? [:] {
            params[key] = TemplateParam(name: key, json: value)
        }
        self.params = params
        widget = object["widget"]
        source = object["source"]
        if widget != nil, params["title"] == nil, name != "section" {
            takesTitle = true
            self.params["title"] = TemplateParam(name: "title", json: .object([
                "type": .string("text"), "description": .string("A header with a rule over the widget, as in a section; hidden with it. Default: none"),
            ]))
        }
        self.builtin = builtin
        override = object["override"] == .bool(true)
    }

    /// The default of a parameter in an instance with `values`: a
    /// `{"param": "<name>"}` in it is what that other parameter is there
    /// (one whose own default is plain).
    func defaultValue(_ name: String, _ values: [String: AnyJSON] = [:]) -> AnyJSON? {
        guard let value = params[name]?.defaultValue, value.objectValue != nil || value.arrayValue != nil else { return params[name]?.defaultValue }
        return Expander.substitute(value, params.compactMapValues(\.defaultValue).merging(values) { $1 })
    }

    /// The bodies of a widget template.
    private var bodies: [AnyJSON] { [widget].compactMap { $0 } + variants.values }

    /// The expression of a computed value (`{"expr"}`, a color's `steps` with
    /// `of`) for a parameter that a body reads as `$name`: it is evaluated where
    /// the instance starts. Nil for one that is only put in place with
    /// `{"param"}`, which is evaluated there, and for one that comes too late.
    func expression(for name: String, _ value: AnyJSON) -> String? {
        adviceIfTooLate(name, value) == nil ? computed(name, value) : nil
    }

    /// What to write instead when a body reads `$name` before it can be
    /// computed: it needs the `$value` of a widget inside, or the data that the
    /// body's `input` makes with it, or a step is a computed color itself.
    func adviceIfTooLate(_ name: String, _ value: AnyJSON) -> String? {
        guard let text = computed(name, value) else { return nil }
        if let stops = value.objectValue?["steps"]?.arrayValue {
            if stops.contains(where: { $0.arrayValue?.last?.objectValue != nil }) { return "give each step a plain color" }
            if value.objectValue?["of"] == nil { return "give the steps an \"of\"" }
        }
        let tooLate = Self.reads("value", in: .string(text)) || bodies.contains { Self.reads(name, in: $0.objectValue?["input"] ?? .null) }
        return tooLate ? "write the value, or an expression without $value" : nil
    }

    /// Whether a computed value is only put in place, where `$name` is still
    /// what it is around the instance.
    func onlyPlaces(_ name: String, _ value: AnyJSON) -> Bool {
        (ComputedValue.isExpression(value) || params[name]?.type == "color" && value.objectValue?["steps"] != nil)
            && !bodies.contains { Self.reads(name, in: $0, popups: true) }
    }

    private func computed(_ name: String, _ value: AnyJSON) -> String? {
        guard let type = params[name]?.type, type != "source", case .object(let members) = value,
              bodies.contains(where: { Self.reads(name, in: $0) }) else { return nil }
        if members.count == 1, let expression = members["expr"]?.stringValue { return expression }
        guard type == "color", case .array(let stops)? = members["steps"] else { return nil }
        return "(\(members["of"]?.stringValue ?? "$value")) | step(\(AnyJSON.array(stops).canonicalText()))"
    }

    /// Whether a text in `json` has the variable `$name`. A popup's don't count:
    /// a color it is given there is computed on the popup's own data.
    static func reads(_ name: String, in json: AnyJSON, popups: Bool = false) -> Bool {
        switch json {
        case .string(let text):
            return text.components(separatedBy: "$" + name).dropFirst().contains { rest in
                rest.first.map { !($0.isLetter || $0.isNumber || $0 == "_") } ?? true
            }
        case .array(let items): return items.contains { reads(name, in: $0, popups: popups) }
        case .object(let members): return members.contains { (popups || $0.key != "popup") && reads(name, in: $0.value, popups: popups) }
        default: return false
        }
    }

    /// The types of the widgets its body and its parameters' defaults hold. A
    /// popup's are left out: it is expanded when it opens. `*` is any type, one
    /// that a parameter gives.
    fileprivate var typesUsed: Set<String> {
        var types = Set<String>()
        func walk(_ json: AnyJSON) {
            switch json {
            case .array(let items): items.forEach(walk)
            case .object(let members):
                if let type = members["type"] { types.insert(type.stringValue.map(OriginalWidgets.canonicalType) ?? "*") }
                for (key, member) in members where key != "popup" { walk(member) }
            default: break
            }
        }
        (bodies + params.values.compactMap(\.defaultValue)).forEach(walk)
        return types
    }

    /// The JSON as written, for `print-config --templates` and `vestal docs`.
    public var json: AnyJSON {
        var object: [String: AnyJSON] = [:]
        if let description { object["description"] = .string(description) }
        var params: [String: AnyJSON] = [:]
        for (name, p) in self.params where !(takesTitle && name == "title") {
            var entry: [String: AnyJSON] = ["type": .string(p.type)]
            if let d = p.defaultValue { entry["default"] = d }
            if p.required { entry["required"] = .bool(true) }
            if let text = p.description { entry["description"] = .string(text) }
            if let values = p.enumValues { entry["enum"] = .array(values) }
            params[name] = .object(entry)
        }
        object["params"] = .object(params)
        if let widget { object["widget"] = widget }
        if let source { object["source"] = source }
        if override { object["override"] = .bool(true) }
        return .object(object)
    }
}

/// The templates one config can use: the built-ins and the user's.
public struct TemplateRegistry: Equatable, Sendable {
    public private(set) var builtins: [String: TemplateDefinition]
    public private(set) var user: [String: TemplateDefinition]
    /// Problems with the user's `templates` (clashes, bad bodies).
    public private(set) var problems: [ConfigWarning] = []

    /// The built-in presets alone.
    public static let standard = TemplateRegistry(userTemplates: nil)

    static let builtinTemplates = builtinTemplates(compact: false)
    static let compactBuiltinTemplates = builtinTemplates(compact: true)

    private static func builtinTemplates(compact: Bool) -> [String: TemplateDefinition] {
        var result: [String: TemplateDefinition] = [:]
        for (name, json) in DefaultPresets.templates(compact: compact) {
            result[name] = TemplateDefinition(name: name, json: json, builtin: true)
        }
        let faces = ClockFaces.bodies(compact: compact)
        result["clock"]?.variantParam = "face"
        result["clock"]?.variants = faces
        result["clock"]?.widget = faces[ClockFaces.defaultFace]
        result["clock"]?.params["face"]?.enumValues = ClockFaces.names.map(AnyJSON.string)
        return result
    }

    /// The compact bodies, by template name, of those that have one of their own.
    static let compactBodies = compactBuiltinTemplates.compactMapValues(\.widget).filter { $0.value != builtinTemplates[$0.key]?.widget }

    /// `density`: `theme.density` of the effective config; `compact` takes
    /// the compact bodies, anything else the standard ones.
    public init(userTemplates: AnyJSON?, density: String? = nil) {
        builtins = density == "compact" ? Self.compactBuiltinTemplates : Self.builtinTemplates
        user = [:]
        for (name, json) in (userTemplates?.objectValue ?? [:]).sorted(by: { $0.key < $1.key }) {
            let path = "templates.\(name)"
            guard json.objectValue != nil else {
                problems.append(ConfigWarning(kind: .wrongType, path: path, message: "expected an object; template ignored",
                                              severity: .error, expected: "object", found: json.jsonTypeName))
                continue
            }
            let definition = TemplateDefinition(name: name, json: json, builtin: false)
            if WidgetTypes.all.contains(name) || SourceConfig.keysByType[SourceConfig.canonicalType(name)] != nil {
                problems.append(ConfigWarning(kind: .invalidValue, path: path,
                                              message: "\"\(name)\" is a built-in type; a template can't reuse its name",
                                              code: "template-name", severity: .error))
                continue
            }
            if builtins[name] != nil && !definition.override {
                guard NewerNames.current.templates.contains(name) else {
                    problems.append(ConfigWarning(kind: .invalidValue, path: path,
                                                  message: "\"\(name)\" is a built-in template; set \"override\": true to replace it, "
                                                  + "or use a new name", code: "template-name", severity: .error))
                    continue
                }
                problems.append(NewerNames.note("template", name, path: path))
            }
            if (definition.widget == nil) == (definition.source == nil) {
                problems.append(ConfigWarning(kind: .missingKey, path: path,
                                              message: "a template needs exactly one of \"widget\" or \"source\"; template ignored",
                                              severity: .error))
                continue
            }
            // Only data parameters are bound as variables.
            for param in definition.params.keys.sorted()
            where ExprEnvironment.reservedVariables.contains(param) && definition.params[param]!.isData {
                problems.append(ConfigWarning(kind: .invalidValue, path: "\(path).params.\(param)",
                                              message: "\"\(param)\" is a reserved variable name; rename the parameter",
                                              severity: .error))
            }
            user[name] = definition
        }
    }

    /// The template called `name`, the user's first; `_name` is the built-in
    /// one of a newer name (`NewerNames`).
    public func lookup(_ name: String) -> TemplateDefinition? {
        user[name] ?? builtins[NewerNames.current.templates.first { "_" + $0 == name } ?? name]
    }

    /// Whether expanding `name` leads back to it.
    func usesItself(_ name: String) -> Bool {
        var seen = Set<String>(), left = [name]
        while let types = left.popLast().map({ lookup($0)?.typesUsed ?? [] }) {
            if types.contains(name) || types.contains("*") { return true }
            for type in types where seen.insert(type).inserted { left.append(type) }
        }
        return false
    }

    public var names: [String] { Array(Set(builtins.keys).union(user.keys)).sorted() }

    /// Every widget type a config may name: the primitives, containers and
    /// widget templates.
    public var widgetTypeNames: [String] {
        (Array(WidgetTypes.all) + names.filter { lookup($0)?.isSource == false }).sorted()
    }
}
