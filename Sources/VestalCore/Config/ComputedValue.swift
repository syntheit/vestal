import Foundation

// MARK: - Computed popup values
//
// When a popup opens, its `{"expr"}` fields and the holes of its data
// parameters are evaluated, and the results may be fetched data: a feed's
// title, say. They must stay data. So a result travels through the template
// expansion as `{"$computed": value}`, and `seal` then writes it where it
// landed: as a constant in an expression, as a hole holding that constant in
// a text field, and in any other field as the value itself.
//
// The hole is also what tells an action that its text came from data
// (`TextTemplate.hasHoles`): `open` and `image` hold it to their checks.
//
// A value can't become a widget, an action or a source definition. There,
// and anywhere `seal` doesn't look, the marked object stays, which the render
// pass takes for nothing.

enum ComputedValue {
    static let key = "$computed"

    /// Stands for a value that is computed only when the popup opens.
    static let unknown = mark(.object(["expr": .string("null")]))

    static func mark(_ value: AnyJSON) -> AnyJSON {
        value == .null ? .null : .object([key: value])
    }

    /// The value inside a marked one, else nil.
    static func value(of json: AnyJSON?) -> AnyJSON? {
        guard case .object(let members)? = json, members.count == 1 else { return nil }
        return members[key]
    }

    /// Whether `json` is, or holds, a marked value.
    static func isIn(_ json: AnyJSON) -> Bool {
        switch json {
        case .array(let items): return items.contains(where: isIn)
        case .object(let members): return value(of: json) != nil || members.values.contains(where: isIn)
        default: return false
        }
    }

    /// `{"expr": "…"}`: a field computed when it is drawn.
    static func isExpression(_ json: AnyJSON) -> Bool {
        guard case .object(let members) = json, members.count == 1 else { return false }
        return members["expr"]?.stringValue != nil
    }

    /// Whether `json` is, or holds, an `{"expr"}`.
    static func hasExpression(_ json: AnyJSON) -> Bool {
        switch json {
        case .array(let items): return items.contains(where: hasExpression)
        case .object(let members): return isExpression(json) || members.values.contains(where: hasExpression)
        default: return false
        }
    }

    /// `json` without marks, for `$name`.
    static func raw(_ json: AnyJSON) -> AnyJSON {
        if let computed = value(of: json) { return computed }
        switch json {
        case .array(let items): return .array(items.map(raw))
        case .object(let members): return .object(members.mapValues(raw))
        default: return json
        }
    }

    /// A marked object as an object of marked members.
    static func spread(_ json: AnyJSON) -> AnyJSON {
        guard case .object(let members)? = value(of: json) else { return json }
        return .object(members.mapValues(mark))
    }

    // MARK: Writing them into an expanded widget

    static func seal(_ widget: [String: AnyJSON]) -> [String: AnyJSON] {
        guard let name = widget["type"]?.stringValue,
              let type = SchemaRegistry.engineWidgetTypes.first(where: { $0.name == name }) else { return widget }
        return seal(widget, keys: SchemaRegistry.widgetKeys(type))
    }

    private static func seal(_ members: [String: AnyJSON], keys: [SchemaKey]) -> [String: AnyJSON] {
        var members = members
        for key in keys {
            guard let member = members[key.name] else { continue }
            switch (key.name, value(of: member)) {
            case ("action", _), ("rowAction", _):
                members[key.name] = action(member)
            case ("source", nil):
                break
            case ("source", let computed?), ("loading", let computed?):
                if case .string = computed { members[key.name] = computed }
            case (_, .string("")?) where key.kind == .text:
                members[key.name] = .string("")  // a field may treat no text apart
            default:
                members[key.name] = seal(member, key.type, key.kind)
            }
        }
        return members
    }

    private static func seal(_ json: AnyJSON, _ type: SchemaType, _ kind: SchemaKind) -> AnyJSON {
        let computed = value(of: json)
        func inner(_ member: AnyJSON) -> AnyJSON { computed == nil ? member : mark(member) }
        switch (type, computed ?? json) {
        case (.widget, _) where computed != nil:
            return json
        case (.list(let element), .array(let items)):
            return .array(items.map { seal(inner($0), element, kind) })
        case (.map(let element), .object(let members)):
            return .object(members.mapValues { seal(inner($0), element, kind) })
        case (.shape(let name), .object(let members)):
            return .object(seal(members.mapValues(inner), keys: SchemaRegistry.shape(name).keys))
        default:
            guard let computed else { return nested(json) }
            switch kind {
            case .expr: return .string(constant(computed))
            case .text: return .string("{{ \(constant(computed)) }}")
            case .literal: return plain(computed)
            }
        }
    }

    /// An expression that yields `json`. A list or an object goes through
    /// `fromjson`: the expression parser is many times slower on a long list,
    /// and has no limit on depth.
    static func constant(_ json: AnyJSON) -> String {
        switch json {
        case .array, .object: return AnyJSON.string(json.canonicalText()).canonicalText() + " | fromjson"
        default: return json.canonicalText()
        }
    }

    /// The members of an object that are expressions in any field:
    /// `{"expr"}`, and the `of` of a color's `steps`.
    private static let expressionKeys: Set<String> = ["expr", "of"]

    /// Marked values inside a widget, and inside an object or a list the
    /// schema has no shape for.
    private static func nested(_ json: AnyJSON) -> AnyJSON {
        if let computed = value(of: json) { return plain(computed) }
        switch json {
        case .array(let items):
            return .array(items.map(nested))
        case .object(let widget) where WidgetTypes.all.contains(widget["type"]?.stringValue ?? ""):
            return .object(seal(widget))
        case .object(var members):
            for (key, member) in members {
                members[key] = expressionKeys.contains(key) ? seal(member, .string, .expr) : nested(member)
            }
            return .object(members)
        default:
            return json
        }
    }

    /// `json` without the members a literal field would evaluate, except
    /// those whose expression is in `code`.
    static func plain(_ json: AnyJSON, keeping code: Set<String> = []) -> AnyJSON {
        switch json {
        case .array(let items):
            return .array(items.map { plain($0, keeping: code) })
        case .object(let members):
            return .object(members.filter { key, member in
                !expressionKeys.contains(key) || member.stringValue.map(code.contains) == true
            }.mapValues { plain($0, keeping: code) })
        default:
            return json
        }
    }

    /// The expressions `plain` looks for, wherever they are in `json` except
    /// in a marked value.
    static func collectCode(_ json: AnyJSON, into code: inout Set<String>) {
        guard value(of: json) == nil else { return }
        switch json {
        case .array(let items):
            for item in items { collectCode(item, into: &code) }
        case .object(let members):
            for (key, member) in members {
                if expressionKeys.contains(key), case .string(let text) = member { code.insert(text) }
                collectCode(member, into: &code)
            }
        default:
            break
        }
    }

    /// The JSON of a `request`, whose strings all are text.
    private static func body(_ json: AnyJSON) -> AnyJSON {
        if let computed = value(of: json) { return computed.mapStrings { "{{ \(constant(.string($0))) }}" } }
        switch json {
        case .array(let items): return .array(items.map(body))
        case .object(let members): return .object(members.mapValues(body))
        default: return json
        }
    }

    private static func action(_ json: AnyJSON) -> AnyJSON {
        if case .array(let actions) = json { return .array(actions.map(action)) }
        guard case .object(var members) = json, value(of: json) == nil else { return json }
        for (key, member) in members {
            switch key {
            case "popup":
                // A written one is sealed when it opens.
                if value(of: member) != nil { members[key] = nil }
            case "optimistic": members[key] = seal(member, .string, .expr)
            case "body": members[key] = body(member)
            case "run":
                // Data may fill in an argument, not choose the program. Items
                // that aren't strings are skipped when it runs, so the first
                // has to be one that was written.
                if case .string? = member.arrayValue?.first {
                    members[key] = seal(member, .list(.string), .text)
                } else {
                    members[key] = nil
                }
            case "env", "headers":
                members[key] = value(of: member) == nil ? seal(member, .map(.string), .text) : nil
            case "open", "request", "copy", "view", "toggleTodo", "line", "match", "hash", "toggleHabit", "date", "done", "confirm": members[key] = seal(member, .string, .text)
            default: members[key] = seal(member, .any, .literal)
            }
        }
        return .object(members)
    }
}
