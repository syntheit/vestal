import Foundation

// MARK: - Which sources a config reads
//
// For scheduling (a source nothing on screen can read is not fetched) and
// `vestal sources`. Static, from the expanded tree, so a source counts before
// anything has loaded: `source` names, and what the expressions read, the
// user's functions included (`$sources.x`, `$history.x`, `meta("x")`,
// `history("x"; …)`, `host_health`). A computed name (`$sources[$x]`) may be
// any source, so it reads them all; asking for names and metadata alone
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
    /// in the default view, a page or a view with a key, or in `shared`.
    public private(set) var reachable: Set<String> = []

    private init() {}

    /// Without `actions`, what only a click or a key reads is left out: popups
    /// and `keys`.
    public init(model: RenderConfigModel, actions: Bool = true) {
        var scan = SourceScan(model: model, popups: actions)
        func add(_ reader: String, _ names: Set<String>, to readers: inout [String: [String]]) {
            for name in names where readers[name]?.contains(reader) != true { readers[name, default: []].append(reader) }
        }
        for (name, view) in model.views {
            var readers: [String: [String]] = [:]
            for (index, entry) in view.children.enumerated() {
                if case .string(let key) = entry {
                    add("\(name)/\(key)", scan.names(in: model.widgets[key] ?? .null), to: &readers)
                } else {
                    add("\(name)/\(index)", scan.names(in: entry), to: &readers)
                }
            }
            if actions {
                for (key, action) in view.keys.sorted(by: { $0.key < $1.key }) {
                    add("views/\(name)/keys/\(key)", scan.names(in: action), to: &readers)
                }
            }
            views[name] = readers
        }
        for (name, expression) in model.enabledExpressions {
            add("views/\(name)/enabled", scan.names(in: .string(expression)), to: &shared)
        }
        if actions {
            for (key, action) in model.keys { add("keys/\(key)", scan.names(in: action), to: &shared) }
        }
        if let background = model.backgroundSpec, background.isDynamic {
            let fields = [background.value, background.condition, background.artwork].compactMap { $0 }
            add("theme.background", scan.names(in: .array(fields)).union(background.source.map { [$0] } ?? []), to: &shared)
        }
        reachable = Set(shared.keys)
        let keyed = model.views.values.filter { $0.key != nil }.map(\.name)
        for name in [model.defaultView] + model.pageOrder + keyed { reachable.formUnion(sources(in: name)) }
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

    /// The sources `expression` (or text with holes) names.
    static func named(in expression: String, model: RenderConfigModel) -> Set<String> {
        var scan = SourceScan(model: model, popups: false)
        scan.collect(.string(expression), SourceScan.Scope())
        return scan.found
    }
}

/// Collects the sources a widget or action can read.
private struct SourceScan {
    /// What the templates around a value settled.
    struct Scope {
        /// Their data parameters by name, without those a `vars` hides.
        var params: [String: AnyJSON] = [:]
        /// The items the `show` of a usage preset or a system bar leaves out.
        var hidden: Set<String> = []
    }

    let model: RenderConfigModel
    let popups: Bool
    let environment: ExprEnvironment
    let functionNames: [String]
    /// The popups around the current value: one may hold a widget that opens
    /// it again.
    var open: [AnyJSON] = []
    var found: Set<String> = []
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
        collect(value, Scope())
        return readsAll ? found.union(model.sourceNames) : found
    }

    mutating func collect(_ value: AnyJSON, _ outer: Scope) {
        switch value {
        case .object(let members):
            var scope = outer
            if let params = members["$params"]?.objectValue {
                scope.params.merge(params) { _, new in new }
                scope.hidden = hiddenItems(members["$template"], show: params["show"])
            }
            for name in (members["vars"]?.objectValue ?? [:]).keys { scope.params[name] = nil }
            if isOff(members["when"], scope) { return }
            for (key, member) in members {
                if key == "popup", case .object = member {
                    if popups { collectPopup(member, scope) }
                } else if key == "source", case .string(let name) = member {
                    found.insert(name)
                } else if key == "source", !open.isEmpty, member.objectValue?["expr"] != nil {
                    readsAll = true
                } else if key == "cases", members["on"]?.stringValue == ".", case .object(let cases) = member {
                    for (name, widget) in cases where !scope.hidden.contains(name) { collect(widget, scope) }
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

    /// A popup is expanded when it opens, so here too.
    private mutating func collectPopup(_ popup: AnyJSON, _ scope: Scope) {
        guard !open.contains(popup) else { return }
        open.append(popup)
        var expander = Expander(registry: model.expanded.registry, raw: model.widgets)
        let widget = expander.widget(popup, path: "popup", depth: 0, chain: [])
        let named = ConfigExpansion.extractInlineSources(.object(["widgets": .object(["popup": widget])]))
        collect(named.objectValue?["widgets"]?.objectValue?["popup"] ?? .null, scope)
        open.removeLast()
    }

    /// The items a literal `show` leaves out of the built-in presets that
    /// draw one row per item.
    private func hiddenItems(_ templates: AnyJSON?, show: AnyJSON?) -> Set<String> {
        guard case .array(let list)? = show else { return [] }
        let shown = Set(list.compactMap(\.stringValue))
        func uses(_ name: String) -> Bool {
            templates?.arrayValue?.contains(.string(name)) == true && model.expanded.registry.lookup(name)?.builtin == true
        }
        if uses("systemBar") {
            return Set(WidgetConfig.systemBarItems).subtracting(shown.isEmpty ? Set(WidgetConfig.systemBarDefaultItems) : shown)
        }
        return uses("aiUsage") || uses("aiPlan") ? Set(["claude", "codex"]).subtracting(shown) : []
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

    /// `$sources | keys`: the names, not the data.
    private static let nameList = try! NSRegularExpression(pattern: #"\$sources\s*\|\s*keys(_unsorted)?\b"#)
    /// `$also[] | $sources[.]` and `$sources[$name]`: names a parameter holds.
    private static let parameterNames = [
        #"\$([A-Za-z_]\w*)\[\]\s*\|\s*\$sources\[\s*\.\s*\]"#,
        #"\$sources\[\s*\$([A-Za-z_]\w*)\s*\]"#,
    ].map { try! NSRegularExpression(pattern: $0) }

    static func withoutNameLists(_ text: String) -> String {
        guard text.contains("$sources") else { return text }
        return nameList.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "(null)")
    }

    private mutating func collect(text: String, _ scope: Scope) {
        guard text.contains("$") || text.contains("(") || functionNames.contains(where: text.contains) else { return }
        let text = resolveNames(Self.withoutNameLists(text), scope)
        var expressions = [text]
        if TextTemplate.hasHoles(text), case .success(let template) = TextTemplate.parse(text) {
            expressions = template.holes.map(\.expression)
        }
        for expression in expressions {
            guard case .success(let compiled) = environment.compile(expression) else { continue }
            for use in compiled.references.variables where use.name == "sources" || use.name == "history" {
                add(use.path.first)
            }
            for call in compiled.references.calls {
                switch call.name {
                case "meta":
                    if let name = call.arguments.first??.stringValue { found.insert(name) }
                case "history", "history_times":
                    add(call.arguments.first??.stringValue)
                case "host_health":
                    addHosts(scope.params["hosts"])
                default:
                    break
                }
            }
        }
    }

    private mutating func add(_ name: String?) {
        if let name { found.insert(name) } else { readsAll = true }
    }

    /// `text` without the lookups whose names are template parameters: those
    /// sources are added.
    private mutating func resolveNames(_ text: String, _ scope: Scope) -> String {
        guard text.contains("$sources[") else { return text }
        var text = text
        for pattern in Self.parameterNames {
            for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
                guard let whole = Range(match.range, in: text), let name = Range(match.range(at: 1), in: text) else { continue }
                switch scope.params[String(text[name])] {
                case .array(let names)?: found.formUnion(names.compactMap(\.stringValue))
                case .string(let source)?: found.insert(source)
                default: continue
                }
                text.replaceSubrange(whole, with: "(null)")
            }
        }
        return text
    }

    /// What `host_health` reads for a systemHealth's `hosts`: `system` for this
    /// machine, `host:<name>` for one with a `url` (a host's own `source` is
    /// found like any other). Every host when they aren't known here.
    private mutating func addHosts(_ hosts: AnyJSON?) {
        guard case .array(let hosts)? = hosts else {
            found.formUnion(model.sourceNames.filter { $0.hasPrefix("host:") })
            found.insert("system")
            return
        }
        for host in hosts.compactMap(\.objectValue) {
            if host["source"]?.stringValue == HostConfig.local {
                found.insert("system")
            } else if host["source"] == nil, let name = host["name"]?.stringValue {
                found.insert("host:\(name)")
            }
        }
    }
}
