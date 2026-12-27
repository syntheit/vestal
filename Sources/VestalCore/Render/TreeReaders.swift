import Foundation

// MARK: - Which sources a config reads
//
// For scheduling (a source nothing on screen can read is not fetched) and
// `vestal sources`. Static, from the expanded tree, so a source counts before
// anything has loaded: `source` names, and what the expressions read, the
// user's functions included (`$sources.x`, `$history.x`, `meta("x")`,
// `history("x"; …)`). A computed name (`$sources[$x]`, `host_health(.; "")`)
// may be any source, so it reads them all; asking for names and metadata alone
// (`$sources | keys | map(meta(.))`) reads none.

public struct TreeReaders: Sendable {
    /// View → source name → the view's widgets (`view/widget`, or
    /// `view/<index>` for an inline root child) and keys that read it, in
    /// view order. A widget's popups count as the widget.
    private var views: [String: [String: [String]]] = [:]
    /// What is read whichever view is current: the views' `enabled`
    /// expressions, the global keys and the background.
    private var shared: [String: [String]] = [:]
    /// The sources that can come on screen without a view named by hand: read
    /// in the default view, a page, a view with a key or one that an action
    /// of those opens, or in `shared`.
    public private(set) var reachable: Set<String> = []

    private init() {}

    /// Without `actions`, what only a click or a key reads is left out: popups
    /// and `keys`.
    public init(model: RenderConfigModel, actions: Bool = true) {
        var scan = SourceScan(model: model, popups: actions)
        func add(_ reader: String, _ value: AnyJSON, to readers: inout [String: [String]]) {
            for name in scan.names(in: value) where readers[name]?.contains(reader) != true { readers[name, default: []].append(reader) }
        }
        /// View → the views its actions open.
        var links: [String: Set<String>] = [:]
        for (name, view) in model.views {
            var readers: [String: [String]] = [:]
            scan.opened = []
            for (index, entry) in view.children.enumerated() {
                if case .string(let key) = entry {
                    add("\(name)/\(key)", model.widgets[key] ?? .null, to: &readers)
                } else {
                    add("\(name)/\(index)", entry, to: &readers)
                }
            }
            if actions {
                for (key, action) in view.keys.sorted(by: { $0.key < $1.key }) {
                    add("views/\(name)/keys/\(key)", action, to: &readers)
                }
            }
            views[name] = readers
            links[name] = scan.opened
        }
        for (name, expression) in model.enabledExpressions {
            add("views/\(name)/enabled", .string(expression), to: &shared)
        }
        scan.opened = []
        if actions {
            for (key, action) in model.keys { add("keys/\(key)", action, to: &shared) }
        }
        if let background = model.backgroundSpec, background.isDynamic {
            let source = background.source.map { AnyJSON.object(["source": .string($0)]) }
            let fields = [background.value, background.condition, background.artwork, source].compactMap { $0 }
            add("theme.background", .array(fields), to: &shared)
        }
        reachable = Set(shared.keys)
        let keyed = model.views.values.filter { $0.key != nil }.map(\.name)
        var left = scan.opened.union([model.defaultView] + model.pageOrder + keyed)
        while let name = left.popFirst() {
            reachable.formUnion(sources(in: name))
            left.formUnion(links.removeValue(forKey: name) ?? [])
        }
    }

    /// The readers of a loaded config; none for a `Config` made by hand.
    public init(config: Config) {
        guard let expanded = config.expanded else {
            self.init()
            return
        }
        self.init(model: RenderConfigModel(expanded: expanded))
    }

    /// The sources that can be read while `view` is current.
    public func sources(in view: String) -> Set<String> {
        Set(shared.keys).union((views[view] ?? [:]).keys)
    }

    /// Everything that reads `source`, in every view.
    public func readers(of source: String) -> [String] {
        views.keys.sorted().flatMap { views[$0]?[source] ?? [] } + (shared[source] ?? []).sorted()
    }

    /// The sources that `expressions` can read inside widgets with the fields
    /// `scopes`, outermost first. One that doesn't compile may read any.
    static func reads(_ expressions: [String], in scopes: [[String: AnyJSON]], model: RenderConfigModel) -> Set<String> {
        var scan = SourceScan(model: model, popups: false)
        return scan.names(in: expressions, scopes)
    }

    /// The sources `fields` of a widget can read.
    static func reads(_ fields: [String: AnyJSON], model: RenderConfigModel) -> Set<String> {
        var scan = SourceScan(model: model, popups: false)
        return scan.names(in: .object(fields))
    }

    /// The sources `expression` (or text with holes) names.
    static func named(in expression: String, model: RenderConfigModel) -> Set<String> {
        var scan = SourceScan(model: model, popups: false)
        scan.collect(.string(expression), SourceScan.Scope())
        return scan.found
    }
}

/// Collects the sources a widget or action can read, and the views it opens.
private struct SourceScan {
    /// What the templates around a value settled.
    struct Scope {
        /// Their data parameters by name. One that a `vars` hides is unknown.
        var params: [String: AnyJSON] = [:]
        /// The items the `show` of a usage preset or a system bar leaves out.
        var hidden: Set<String> = []
        /// Inside the built-in systemHealth.
        var isHealth = false
    }

    let model: RenderConfigModel
    let popups: Bool
    let environment: ExprEnvironment
    let functionNames: [String]
    /// The popup sees nothing of the widget that opens it.
    private struct Popup: Equatable {
        var widget: AnyJSON
        /// Opened by a systemHealth, whose hosts are found there.
        var isHealth: Bool
    }
    /// Each is scanned once, and past the limits of `ConfigExpansion` any
    /// source counts.
    private var popupsSeen: [Popup] = []
    private var inPopup = false
    var found: Set<String> = []
    /// The views that the actions seen so far open, until it is emptied.
    var opened: Set<String> = []
    /// Something reads a source by a computed name.
    var readsAll = false

    init(model: RenderConfigModel, popups: Bool) {
        self.model = model
        self.popups = popups
        let functions = ExprEnvironment.userFunctions(of: model.expanded.tree)
        functionNames = Array(functions.keys)
        environment = ExprEnvironment.forFunctions(functions.mapValues(Self.withoutNameLists))
    }

    mutating func names(in value: AnyJSON) -> Set<String> {
        found = []
        readsAll = false
        inPopup = false
        popupsSeen = []
        collect(value, Scope())
        inPopup = true
        var scanned = 0
        for _ in 0..<ConfigExpansion.maxClicks {
            let next = popupsSeen[scanned...]
            scanned = popupsSeen.count
            for popup in next { collect(popup) }
        }
        if scanned < popupsSeen.count { readsAll = true }
        return readsAll ? found.union(model.sourceNames) : found
    }

    mutating func names(in expressions: [String], _ scopes: [[String: AnyJSON]]) -> Set<String> {
        inPopup = true  // where a source's name may be computed
        var scope = Scope()
        for members in scopes {
            collect(.object(members), scope)
            scope = self.scope(of: members, in: scope)
        }
        for expression in expressions where !collect(expression: expression, scope) { readsAll = true }
        return readsAll ? found.union(model.sourceNames) : found
    }

    private func scope(of members: [String: AnyJSON], in outer: Scope) -> Scope {
        var scope = outer
        if let params = members["$params"]?.objectValue {
            // The names every expression has are not a parameter's.
            scope.params.merge(params.filter { !ExprEnvironment.reservedVariables.contains($0.key) }) { _, new in new }
            scope.hidden = hiddenItems(members["$template"], show: params["show"])
            scope.isHealth = scope.isHealth || uses("systemHealth", members["$template"])
        }
        for name in (members["vars"]?.objectValue ?? [:]).keys { scope.params[name] = ComputedValue.unknown }
        return scope
    }

    mutating func collect(_ value: AnyJSON, _ outer: Scope) {
        switch value {
        case .object(let members):
            let scope = self.scope(of: members, in: outer)
            if isOff(members["when"], scope) { return }
            for (key, member) in members {
                if key == "popup", case .object = member {
                    let popup = Popup(widget: member, isHealth: scope.isHealth)
                    guard popups, !popupsSeen.contains(popup) else { continue }
                    if popupsSeen.count < ConfigExpansion.maxPopups { popupsSeen.append(popup) } else { readsAll = true }
                } else if key == "source", inPopup, Self.isComputed(member) {
                    readsAll = true
                } else if key == "source", case .string(let name) = member {
                    found.insert(name)
                } else if key == "view", case .string(let name) = member {
                    opened.formUnion(TextTemplate.hasHoles(name) ? Set(model.views.keys) : [name])
                    collect(member, scope)
                } else if key == "vars" || key == "$params", case .object(let values) = member {
                    // Their names are the user's, whatever they look like.
                    // Only a preset's `source` parameter names a source.
                    if key == "$params", let name = values["source"]?.stringValue { found.insert(name) }
                    for value in values.values { collect(value, scope) }
                } else if key == "cases", case .object(let cases) = member {
                    // So are these.
                    let hidden = members["on"]?.stringValue == "." ? scope.hidden : []
                    for (name, widget) in cases where !hidden.contains(name) { collect(widget, scope) }
                } else {
                    collect(member, scope)
                }
            }
        case .array(let items):
            for item in items { collect(item, outer) }
        case .string(let text):
            collect(text: text, outer)
        default:
            break
        }
    }

    /// A popup is expanded when it opens, so here too, as it was when the
    /// config loaded. What works its values out reads sources of its own.
    private mutating func collect(_ popup: Popup) {
        var computed: [AnyJSON] = []
        let opened = ConfigExpansion.popup(popup.widget, registry: model.expanded.registry, widgets: model.widgets) { _, written in
            computed.append(written)
            return ComputedValue.unknown
        }
        collect(.array(computed + [opened.widget]), Scope(isHealth: popup.isHealth))
    }

    /// Whether a popup works the value out when it opens.
    private static func isComputed(_ value: AnyJSON) -> Bool {
        value.stringValue.map(TextTemplate.hasHoles) ?? (value.objectValue?["expr"] != nil || ComputedValue.value(of: value) != nil)
    }

    /// The names in a list, nil unless the config's own text settles them all.
    private static func names(in list: AnyJSON?) -> [String]? {
        guard case .array(let items)? = list else { return nil }
        let names = items.filter { !isComputed($0) }.compactMap(\.stringValue)
        return names.count == items.count ? names : nil
    }

    private func uses(_ name: String, _ templates: AnyJSON?) -> Bool {
        templates?.arrayValue?.contains(.string(name)) == true && model.expanded.registry.lookup(name)?.builtin == true
    }

    /// The items a literal `show` leaves out of the built-in presets that
    /// draw one row per item.
    private func hiddenItems(_ templates: AnyJSON?, show: AnyJSON?) -> Set<String> {
        guard let shown = Self.names(in: show).map(Set.init) else { return [] }
        if uses("systemBar", templates) {
            return Set(OriginalWidgets.systemBarItems).subtracting(shown.isEmpty ? Set(OriginalWidgets.systemBarDefaultItems) : shown)
        }
        return uses("aiUsage", templates) || uses("aiPlan", templates) ? Set(["claude", "codex"]).subtracting(shown) : []
    }

    /// A `when` that only asks for a template parameter, and the parameter
    /// says no.
    private func isOff(_ when: AnyJSON?, _ scope: Scope) -> Bool {
        guard let text = when?.stringValue, text.hasPrefix("$") else { return false }
        let words = text.dropFirst().split(separator: " ")
        switch (words.count, words.first.flatMap { scope.params[String($0)] }) {
        case (1, .bool(let value)?): return !value
        case (3, .bool(let value)?): return words[1] == "|" && words[2] == "not" && value
        default: return false
        }
    }

    // MARK: Expressions

    // Both only on one line, since a comment ends with it, and only where
    // nothing shares the pipe: `$sources | keys, .x` and
    // `"x", $also[] | $sources[.]` give other data too.

    /// `$sources | keys`: the names, not the data.
    private static let nameList = try! NSRegularExpression(
        pattern: #"\$sources[ \t]*\|[ \t]*keys(_unsorted)?(?=[ \t]*([|)\];]|\z))"#)
    /// `$also[] | $sources[.]`: names a parameter holds.
    private static let parameterNames = try! NSRegularExpression(
        pattern: #"(?<=\A|[|(\[;])[ \t]*\$([A-Za-z_]\w*)\[\][ \t]*\|[ \t]*\$sources\[[ \t]*\.[ \t]*\]"#)

    /// Not in an expression that defines functions: `keys` may be its own.
    static func withoutNameLists(_ text: String) -> String {
        guard text.contains("$sources"), text.range(of: #"\bdef\b"#, options: .regularExpression) == nil else { return text }
        return nameList.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "(null)")
    }

    private mutating func collect(text: String, _ scope: Scope) {
        guard text.contains("$") || text.contains("(") || functionNames.contains(where: text.contains) else { return }
        // An expression may hold a `{{` too, in a string.
        collect(expression: text, scope)
        if TextTemplate.hasHoles(text), case .success(let template) = TextTemplate.parse(text) {
            for hole in template.holes { collect(expression: hole.expression, scope) }
        }
    }

    /// False when the expression doesn't compile.
    @discardableResult
    private mutating func collect(expression: String, _ scope: Scope) -> Bool {
        if addPresetSources(expression, scope) { return true }
        let expression = resolveNames(Self.withoutNameLists(expression), scope)
        guard case .success(let compiled) = environment.compile(expression) else { return false }
        for use in compiled.references.variables where use.name == "sources" || use.name == "history" {
            add(use.path.first)
        }
        for call in compiled.references.calls {
            switch call.name {
            case "meta":
                if let name = call.arguments.first??.stringValue { found.insert(name) }
            case "history", "history_times":
                add(call.arguments.first??.stringValue)
            case "host_health", "kv_legacy":
                readsAll = true
            default:
                break
            }
        }
        return true
    }

    private mutating func add(_ name: String?) {
        if let name { found.insert(name) } else { readsAll = true }
    }

    /// `text` without the lookups whose names are template parameters: those
    /// sources are added. Not in an expression with variables of its own.
    private mutating func resolveNames(_ text: String, _ scope: Scope) -> String {
        guard text.contains("$sources["), text.range(of: #"\b(as|def)\b"#, options: .regularExpression) == nil else { return text }
        var text = text
        for match in Self.parameterNames.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let whole = Range(match.range, in: text), let name = Range(match.range(at: 1), in: text),
                  let names = Self.names(in: scope.params[String(text[name])]) else { continue }
            found.formUnion(names)
            text.replaceSubrange(whole, with: "(null)")
        }
        return text
    }

    /// Adds what the presets' own `host_health` and `kv_legacy` read, by the
    /// parameters they read it with. False for any other expression.
    private mutating func addPresetSources(_ expression: String, _ scope: Scope) -> Bool {
        let params = scope.params
        switch expression {
        case OriginalWidgets.healthRows:
            guard let hosts = params["hosts"]?.arrayValue else { return false }
            for host in hosts { addHost(host) }
        case OriginalWidgets.hostDetails:
            guard let host = params["host"] else { return false }
            if !scope.isHealth || !Self.isComputed(host) { addHost(host) }
        case OriginalWidgets.keyValueRows:
            guard let items = params["items"]?.arrayValue else { return false }
            for item in items { addSource(of: item, else: params["source"]) }
        default:
            return false
        }
        return true
    }

    /// `host_health(host; …)`: `system` for this machine, `host:<name>` for one
    /// without a `source`.
    private mutating func addHost(_ host: AnyJSON) {
        let source = host.objectValue?["source"], name = host.objectValue?["name"]
        if [host, source, name].contains(where: { $0.map(Self.isComputed) == true }) {
            readsAll = true
        } else if let source = source?.stringValue {
            found.insert(source == OriginalWidgets.localHost ? "system" : source)
        } else if let name = name?.stringValue {
            found.insert("host:\(name)")
        }
    }

    /// `kv_legacy(item; source)`.
    private mutating func addSource(of item: AnyJSON, else source: AnyJSON?) {
        let own = item.objectValue?["source"]
        if [item, own, source].contains(where: { $0.map(Self.isComputed) == true }) {
            readsAll = true
        } else if let name = own?.stringValue ?? source?.stringValue {
            found.insert(name)
        }
    }
}
