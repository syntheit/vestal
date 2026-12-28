import Foundation

// MARK: - Actions and keys
//
// A click (`invoke`) or a key resolves to a widget's action, evaluated in
// the scope the widget was written in (so `.` is the row's item). The
// session carries out what only changes the model (`popup`, `close`,
// `view`); everything else comes back as effects for the host to run
// (`run`, `request`, `open`, `copy`, `refresh`, `media`, `audio`, `timer`,
// `toggleTodo`, `toggleHabit`, `hide`). `vestal render --press` runs only the model's part:
// rendering never runs a command.

/// What an `open` action may open when its target is built from data.
public enum OpenTarget {
    /// `http:`, `https:` or `mailto:` (lowercase, no leading space, no
    /// whitespace or control characters); anything else, such as `file:`,
    /// `smb:`, `javascript:`, `//host` or a bare path, is refused.
    public static func isDataSafe(_ target: String) -> Bool {
        guard ["http://", "https://", "mailto:"].contains(where: { target.hasPrefix($0) }) else { return false }
        return !target.unicodeScalars.contains { $0.properties.isWhitespace || $0.value < 0x20 || $0.value == 0x7f }
    }
}

public enum RenderActionEffect: Equatable, Sendable {
    /// Run an argv without a shell (`~` expanded), then refresh `refreshAfter`
    /// (nil: the widget's source). `optimistic` replaces the source's data
    /// (as widgets see it, after `transform`) until the next fetch.
    case run(argv: [String], env: [String: String], timeout: TimeInterval?, refreshAfter: [String],
             optimistic: JQValue?, source: String?)
    /// Send this, then as `run`.
    case request(RequestAction, refreshAfter: [String], optimistic: JQValue?, source: String?)
    /// A `request` that must not or can't be sent, and why.
    case requestRefused(String)
    case open(String)
    /// An `open` whose target came from data and is not a web or mail link;
    /// it is reported as a failed action, nothing is opened.
    case openRefused(String)
    case copy(String)
    /// Fetch these sources now (`*`: all).
    case refresh([String])
    /// `playPause`, `next` or `previous` on a media source.
    case media(String, source: String?)
    /// `toggleMute`, `volumeUp` or `volumeDown`; `source` is the widget's
    /// (the `system` source whose `audio` it shows), for the optimistic flip.
    case audio(String, source: String?)
    /// `start`, `pause`, `toggle`, `reset` or `skip` on the process's timer;
    /// `source` is the `timer` source whose settings apply.
    case timer(String, source: String?)
    /// Makes one item of a markdown checklist done, or open again
    /// (`TodoChecklist.toggle`); `source` is refreshed afterwards.
    case toggleTodo(path: String, line: Int, match: String, hash: String, done: Bool, source: String?)
    /// Marks a day of a habit done, or clears it (`HabitsFile.mark`), in the
    /// file that `source` reads (nil: it isn't a `file` source).
    case toggleHabit(name: String, date: String, done: Bool, path: String?, source: String?)
    case hide
    /// The popup opened, closed, or the view changed: re-render.
    case changed
    /// This node is the selected one now: draw it so.
    case selected(String)
}

/// What a key is bound to, for `vestal press --dry-run`.
public struct RenderKeyBinding: Equatable, Sendable {
    /// `reserved` (escape, alt+i), `popup` or `widget` (a widget's key),
    /// `view` (the view's `keys`), `global` (top-level `keys`), `view-key`
    /// (a view's `key` shorthand), `tab`, `page` (left and right), `select`
    /// (up, down and enter) or `help` (`?`).
    public var level: String
    /// The widget's node id, for widget keys and for enter.
    public var id: String?
    /// The action as written (for vestal's own keys, a description).
    public var action: AnyJSON
}

extension RenderSession {
    /// What a click on node `id` does.
    public func invoke(_ id: String, data: RenderData, now: Date) -> [RenderActionEffect] {
        guard let binding = actions[id] else { return [] }
        return perform(binding, data: data, now: now)
    }

    /// What `key` is bound to in the current view and popup, or nil. Nothing runs.
    public func binding(for key: String) -> RenderKeyBinding? {
        let key = RenderKeyMap.normalize(key)
        if key == "escape" {
            return RenderKeyBinding(level: "reserved", action: popupShows ? .object(["close": .bool(true)]) : .object(["hide": .bool(true)]))
        }
        if key == "alt+i" {
            return RenderKeyBinding(level: "reserved", action: toggle("vestal.info"))
        }
        if let id = widgetKeys[key], let binding = actions[id] {
            return RenderKeyBinding(level: id.hasPrefix("popup/") ? "popup" : "widget", id: id, action: binding.action)
        }
        if let action = model.views[view]?.keys.first(where: { RenderKeyMap.normalize($0.key) == key })?.value {
            return RenderKeyBinding(level: "view", action: action)
        }
        if let action = model.keys.first(where: { RenderKeyMap.normalize($0.key) == key })?.value {
            return RenderKeyBinding(level: "global", action: action)
        }
        if let target = viewInfos.first(where: { $0.key.map(RenderKeyMap.normalize) == key })?.name {
            return RenderKeyBinding(level: "view-key", action: .object(["view": .string(target)]))
        }
        if key == "tab" || key == "shift+tab", let target = pageTarget(step: key == "tab" ? 1 : -1, wrap: true) {
            return RenderKeyBinding(level: "tab", action: .object(["view": .string(target)]))
        }
        if key == "left" || key == "right", let target = pageTarget(step: key == "right" ? 1 : -1) {
            return RenderKeyBinding(level: "page", action: .object(["view": .string(target)]))
        }
        if ["up", "down", "enter"].contains(key) {
            let ids = selectable
            if key == "enter", let selected, ids.contains(selected), let binding = actions[selected] {
                return RenderKeyBinding(level: "select", id: selected, action: binding.action)
            }
            return ids.isEmpty ? nil : RenderKeyBinding(level: "select", action: .object(["select": .string(key)]))
        }
        return key == "?" ? RenderKeyBinding(level: "help", action: toggle("vestal.keys")) : nil
    }

    /// What the key of a built-in popup does: open it, or close it again.
    private func toggle(_ popup: String) -> AnyJSON {
        builtInPopup == popup ? .object(["close": .bool(true)]) : .object(["popup": .string(popup)])
    }

    /// The page `step` away from the current view (wrapping with `pages.wrap`,
    /// unless `wrap` says), or nil at an end or when the view is not a page.
    public func pageTarget(step: Int, wrap: Bool? = nil) -> String? {
        let order = pageOrder
        return RenderPages.page(step, from: order.firstIndex(of: view), count: order.count, wrap: wrap ?? model.pages.wrap)
            .map { order[$0] }
    }

    /// Goes `step` pages on (a swipe). Nothing at an end without `wrap`.
    public func page(step: Int) -> [RenderActionEffect] {
        guard let target = pageTarget(step: step) else { return [] }
        setView(target, direction: step > 0 ? 1 : -1)
        closePopup()
        return [.changed]
    }

    /// What key `key` does: widget keys (the popup's
    /// first), the view's `keys`, global `keys` and view shorthands, then
    /// vestal's own. `escape` closes the popup, else hides; `alt+i` and `?`
    /// open or close theirs. A repeat of a held key only moves through the
    /// pages or the selection, or does what `repeats` allows.
    public func key(_ key: String, isRepeat: Bool = false, data: RenderData, now: Date) -> [RenderActionEffect] {
        let key = RenderKeyMap.normalize(key)
        actionReads = []
        guard let resolved = binding(for: key) else { return [] }
        if isRepeat, ["reserved", "help"].contains(resolved.level) { return [] }
        if key == "escape" {
            let shown = popupShows
            closePopup()
            return [shown ? .changed : .hide]
        }
        if ["reserved", "help"].contains(resolved.level), let name = resolved.action.objectValue?["popup"]?.stringValue {
            closePopup()
            let (json, width) = name == "vestal.info" ? (Self.infoPopup(model), 360) : keysPopup()
            openBuiltIn(name, json, width: width)
            return [.changed]
        }
        if resolved.level == "select", key != "enter" { return select(key == "down" ? 1 : -1) }
        if let id = resolved.id, let binding = actions[id] {
            return perform(binding, isRepeat: isRepeat, data: data, now: now)
        }
        if resolved.level == "tab" || resolved.level == "page", let target = resolved.action.objectValue?["view"]?.stringValue {
            // Tab and the arrow keys move through the pages: the direction
            // is the key's, also when tab wraps round.
            setView(target, direction: key == "tab" || key == "right" ? 1 : -1)
            closePopup()
            return [.changed]
        }
        return perform(RenderActionBinding(action: resolved.action, dot: .null, variables: [:], source: nil),
                       isRepeat: isRepeat, data: data, now: now)
    }

    /// Opens one of vestal's own popups.
    private func openBuiltIn(_ name: String, _ json: String, width: Double) {
        guard case .success(let widget) = AnyJSON.parse(Data(json.utf8)) else { return }
        var expander = Expander(registry: .standard, raw: [:])
        let expanded = expander.widget(widget, path: "popup", depth: 0, chain: [])
        openPopup(expanded.objectValue ?? [:], width: width)
        builtInPopup = name
    }

    /// `text` for a text field, as it is: `{{` escaped, then JSON-encoded.
    static func literal(_ text: String) -> String {
        AnyJSON.string(text.replacingOccurrences(of: "{{", with: "{{{{")).canonicalText()
    }

    /// The info popup's widget, as JSON text: version, build, the config file
    /// and its version, as the original InfoView showed them, and the sources
    /// that fail.
    static func infoPopup(_ model: RenderConfigModel) -> String {
        func row(_ label: String, _ value: String) -> String {
            """
            { "type": "row", "gap": 12, "width": "fill", "children": [
              { "type": "text", "text": \(literal(label)), "width": 60,
                "style": { "size": 11, "weight": "medium", "font": "mono", "color": "dim" } },
              { "type": "text", "text": \(literal(value)), "lines": 1, "style": { "size": 13, "font": "mono" } },
              { "type": "spacer" } ] }
            """
        }
        var rows = [row("version", BuildInfo.version), row("build", BuildInfo.commit), row("config", "v\(model.configVersion)")]
        if let path = model.configPath { rows.append(row("file", path)) }
        return builtInPopup("VESTAL", """
            { "type": "stack", "gap": 8, "width": "fill", "children": [\(rows.joined(separator: ", "))] },
            { "type": "problems" }
            """)
    }

    /// A built-in popup's widget: its title, `esc`, and `children`.
    static func builtInPopup(_ title: String, _ children: String) -> String {
        """
            { "type": "stack", "gap": 16, "padding": 20, "width": "fill", "children": [
              { "type": "row", "align": "baseline", "width": "fill", "children": [
                { "type": "text", "text": \(literal(title)), "width": "fill", "style": { "size": 18, "weight": "semibold", "font": "mono", "tracking": 2 } },
                { "type": "text", "text": "esc", "background": "track", "radius": 4, "padding": [2, 6, 2, 6],
                  "style": { "size": 10, "weight": "medium", "color": "dim" } } ] },
              \(children) ] }
            """
    }

    /// Whether a held key runs an action again: its `repeat`, else only a
    /// change of view or of the volume.
    private static func repeats(_ action: [String: AnyJSON]) -> Bool {
        if case .bool(let explicit)? = action["repeat"] { return explicit }
        return action["view"] != nil || ["volumeUp", "volumeDown"].contains(action["audio"]?.stringValue)
    }

    /// An action or a list of them, in order; for the repeat of a held key,
    /// those that repeat.
    private func perform(_ binding: RenderActionBinding, isRepeat: Bool = false, data: RenderData, now: Date) -> [RenderActionEffect] {
        let pass = RenderPass(model: model, data: data, now: now, view: view, timeZone: timeZone, locale: locale, os: os)
        var scope = pass.baseScope()
        scope.dot = binding.dot
        scope.vars.merge(binding.variables) { _, new in new }
        scope.source = binding.source
        data.resetReads()
        let effects = perform((binding.action.arrayValue ?? [binding.action]).compactMap(\.objectValue), isRepeat: isRepeat, pass: pass, scope: scope)
        actionReads = pass.sources.union(data.reads)
        return effects
    }

    /// The actions up to one with a `confirm`, which holds itself and the rest.
    private func perform(_ actions: [[String: AnyJSON]], isRepeat: Bool = false, pass: RenderPass, scope: RenderPass.Scope,
                         live: RenderData? = nil) -> [RenderActionEffect] {
        var effects: [RenderActionEffect] = []
        for (index, members) in actions.enumerated() {
            if members["confirm"] ?? .null != .null {
                return isRepeat ? effects : effects + ask(Array(actions[index...]), pass: pass, scope: scope)
            }
            if !isRepeat || Self.repeats(members) { effects += perform(members, pass: pass, scope: scope, live: live) }
        }
        return effects
    }

    /// Opens the question of the first of `actions`, with what a yes does.
    private func ask(_ actions: [[String: AnyJSON]], pass: RenderPass, scope: RenderPass.Scope) -> [RenderActionEffect] {
        func text(_ template: String) -> String { pass.renderText(template, id: "action", field: "confirm", scope: scope) }
        let question = text(actions[0]["confirm"]?.stringValue ?? "")
        // A later one with a `confirm` asks for itself.
        let does = (actions.prefix(1) + actions.dropFirst().prefix { $0["confirm"] == nil }).map { members in
            guard members["request"] != nil else { return describe(.object(members), text) }
            switch request(members, pass: pass, scope: scope) {
            case .success(let request): return "request \(request.summary)"
            case .failure(let error): return "request nothing: \(error)"
            }
        }
        let lines = does.map {
            #"{ "type": "text", "text": \#(Self.literal($0)), "lines": 12, "style": { "size": 12, "font": "mono", "color": "subtle" } }"#
        }
        openBuiltIn("vestal.confirm", Self.builtInPopup(question, """
            { "type": "stack", "gap": 6, "width": "fill", "children": [\(lines.joined(separator: ", "))] },
            { "type": "row", "id": "yes", "gap": 10, "alignSelf": "end", "background": "accent@0.2", "radius": 6, "padding": [6, 12, 6, 12],
              "key": "enter", "action": { "vestal.confirm": true }, "children": [
                { "type": "text", "text": "Yes", "style": { "weight": "semibold" } },
                { "type": "text", "text": "enter", "style": { "size": 10, "weight": "medium", "color": "dim" } } ] }
            """), width: 420)
        asked = Question(text: question, does: does, actions: actions, pass: pass, scope: scope)
        return [.changed]
    }

    /// `live`: the data now, when `pass` is the one of an answered question.
    private func perform(_ members: [String: AnyJSON], pass: RenderPass, scope: RenderPass.Scope, live: RenderData?) -> [RenderActionEffect] {
        func text(_ value: AnyJSON?) -> String? {
            guard case .string(let t)? = value else { return nil }
            return pass.renderText(t, id: "action", field: "action", scope: scope)
        }
        /// The direction of a tick.
        var done: Bool { members["done"] != .bool(false) && text(members["done"]) != "false" }
        var effects: [RenderActionEffect] = []
        var hides = false
        if case .object(let widget)? = members["popup"] {
            let (expanded, code) = expandPopup(widget, pass: pass, scope: scope)
            // A popup that opens another may pass it a color with code.
            openPopup(expanded, width: TextStyle.size(members["width"]) ?? 520, code: code.union(popupCode))
            effects.append(.changed)
        } else if members["vestal.confirm"] != nil, let asked {
            closePopup()
            var actions = asked.actions
            actions[0]["confirm"] = nil
            let done = perform(actions, pass: asked.pass, scope: asked.scope, live: pass.data)
            return done.contains(.changed) ? done : [.changed] + done
        } else if members["close"] != nil {
            closePopup()
            effects.append(.changed)
        } else if let name = text(members["view"]) {
            if isActive(name) {
                setView(name)
                closePopup()
                effects.append(.changed)
            }
        } else if case .array(let argv)? = members["run"] {
            let resolved = argv.compactMap { text($0) }
            var env: [String: String] = [:]
            for (key, value) in members["env"]?.objectValue ?? [:] { env[key] = text(value) ?? "" }
            effects.append(.run(argv: resolved, env: env,
                                timeout: members["timeout"]?.stringValue.flatMap(ConfigDuration.seconds),
                                refreshAfter: refreshAfter(members, scope), optimistic: optimistic(members, pass, scope, live),
                                source: scope.source))
        } else if members["request"] != nil {
            switch request(members, pass: pass, scope: scope) {
            case .success(let request):
                effects.append(.request(request, refreshAfter: refreshAfter(members, scope),
                                        optimistic: optimistic(members, pass, scope, live), source: scope.source))
            case .failure(let error):
                effects.append(.requestRefused(error.description))
            }
        } else if let url = text(members["open"]) {
            // A target with a `{{ }}` hole may carry fetched data (a feed
            // link): only web and mail links. A literal target is the user's.
            if case .string(let raw)? = members["open"], TextTemplate.hasHoles(raw), !OpenTarget.isDataSafe(url) {
                effects.append(.openRefused(url))
            } else {
                effects.append(.open(url))
                hides = true
            }
        } else if let copied = text(members["copy"]) {
            effects.append(.copy(copied))
        } else if let refresh = members["refresh"] {
            switch refresh {
            case .bool(true): effects.append(.refresh(scope.source.map { [$0] } ?? []))
            case .string(let name): effects.append(.refresh([name]))
            case .array(let names): effects.append(.refresh(names.compactMap(\.stringValue)))
            default: break
            }
        } else if let command = members["media"]?.stringValue {
            effects.append(.media(command, source: members["source"]?.stringValue ?? scope.source))
        } else if let command = members["audio"]?.stringValue {
            effects.append(.audio(command, source: members["source"]?.stringValue ?? scope.source))
        } else if let command = members["timer"]?.stringValue {
            effects.append(.timer(command, source: members["source"]?.stringValue ?? scope.source))
        } else if let path = text(members["toggleTodo"]) {
            let line = text(members["line"]).flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } ?? 0
            effects.append(.toggleTodo(path: path, line: line, match: text(members["match"]) ?? "",
                                       hash: text(members["hash"]) ?? "", done: done, source: scope.source))
        } else if let name = text(members["toggleHabit"]) {
            let source = members["source"]?.stringValue ?? scope.source
            let file = source.flatMap { model.sources[$0] }.flatMap { $0.type == "file" ? $0.path : nil }
            effects.append(.toggleHabit(name: name, date: text(members["date"]) ?? "", done: done, path: file, source: source))
        } else if members["hide"] == .bool(true) && members.count == 1 {
            return [.hide]
        }
        if case .bool(let explicit)? = members["hide"] { hides = explicit }
        if hides { effects.append(.hide) }
        return effects
    }

    /// The sources to fetch when a `run` or a `request` is done.
    private func refreshAfter(_ members: [String: AnyJSON], _ scope: RenderPass.Scope) -> [String] {
        switch members["refreshAfter"] {
        case .bool(false)?: return []
        case .array(let names)?: return names.compactMap(\.stringValue)
        case .string(let name)?: return [name]
        default: return scope.source.map { [$0] } ?? []
        }
    }

    private func optimistic(_ members: [String: AnyJSON], _ pass: RenderPass, _ scope: RenderPass.Scope, _ live: RenderData?) -> JQValue? {
        guard case .string(let expression)? = members["optimistic"] else { return nil }
        var scope = scope
        if let data = scope.source.flatMap({ live?.data($0) }) {
            if scope.dot == scope.vars["data"] { scope.dot = data }
            scope.vars["data"] = data
        }
        return pass.eval(expression, id: "action", field: "optimistic", scope: scope)
    }

    /// The request that `members` ask for, with the data of the click. A hole
    /// that fails stops it, also when a question's yes asks again.
    private func request(_ members: [String: AnyJSON], pass: RenderPass, scope: RenderPass.Scope) -> Result<RequestAction, SourceError> {
        do {
            return .success(try RequestAction(members) { expression in
                if case .success(let compiled) = pass.model.environment.compile(expression),
                   !compiled.references.variableNames.isDisjoint(with: ["secrets", "env"]) { return nil }
                let field = "request {{ \(expression) }}"
                let value = pass.eval(expression, id: "action", field: field, scope: scope)
                if let problem = pass.diagnostics.first(where: { $0.field == field }) {
                    throw SourceError("\"{{ \(expression) }}\": \(problem.message)")
                }
                return TextTemplate.stringify(value)
            })
        } catch {
            return .failure(error as? SourceError ?? SourceError("\(error)"))
        }
    }

    /// A popup's widget at click time: its `{"expr"}` values evaluated in the
    /// clicked widget's scope, its text-valued parameters too, then
    /// templates expanded. What was evaluated stays data (`ComputedValue`).
    /// Also the code its templates were given.
    private func expandPopup(_ widget: [String: AnyJSON], pass: RenderPass, scope: RenderPass.Scope)
        -> (widget: [String: AnyJSON], code: Set<String>) {
        let popup = ConfigExpansion.popup(.object(widget), registry: model.expanded.registry, widgets: model.widgets) { key, written in
            if case .string(let text) = written {
                return ComputedValue.mark(.string(pass.renderText(text, id: "popup", field: key, scope: scope)))
            }
            let expression = written.objectValue?["expr"]?.stringValue ?? ""
            return ComputedValue.mark(pass.eval(expression, id: "popup", field: key, scope: scope)?.anyJSON ?? .null)
        }
        return (ComputedValue.seal(popup.widget.objectValue ?? [:]), popup.expander.code)
    }
}
