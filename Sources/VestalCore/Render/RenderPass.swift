import Foundation

// MARK: - One render pass
//
// Evaluates the expanded widget tree against one data snapshot and builds
// the render model's nodes. Per widget, in order: `source` (sets `.`,
// `$data`, `$meta`; the loading rule), `input`, `vars` (in dependency order),
// `when`; then the type's own fields. A runtime error makes its field null
// and is reported once in `diagnostics`; a compile error hides the widget.
// Hidden widgets don't exist in the model.
//
// A pass renders each root child of the view separately and records what it
// read (sources, `now`), so the engine re-evaluates only the root children
// whose inputs changed. A root child rendered again only for the clock's tick
// replays the last tick's results up to its first expression that reads the
// time (or `$meta`, whose age moves with it): with the same data and the same
// results before it, everything before that one evaluates to what it did a
// second ago, so only what follows is evaluated again. That saves 0 to 31% of
// a tick's instructions: 31% on the default dashboard, 28% on a full one, 23%
// on the markets starter, 2% and 0% on media and homelab.
// Not thread-safe: one pass, one thread.

/// An action as written and the scope it was written in, for `invoke` and
/// keys.
public struct RenderActionBinding {
    public var action: AnyJSON
    public var dot: JQValue
    public var variables: [String: JQValue]
    /// The nearest source (the widget's source for `refresh`, `media`).
    public var source: String?
    /// The table row a cell belongs to: its cells have one action.
    var row: String?
}

/// A widget key before assignment.
struct KeyCandidate: Equatable {
    /// An explicit key, normalized; nil for `auto`.
    var key: String?
    /// Letters `auto` tries, in order.
    var hint: String
    var nodeId: String
}

/// One root child of a view, rendered, with what it depends on.
struct RenderedChild {
    var node: RenderNode?
    var diagnostics: [RenderDiagnostic] = []
    var actions: [String: RenderActionBinding] = [:]
    var keys: [KeyCandidate] = []
    /// Sources it read; "*" means any.
    var sources: Set<String> = []
    /// Whether it lists the failing sources: every change of a source counts.
    var asksFailures = false
    var usesNow = false
    /// Whether it read `$boundKey`.
    var readsBoundKey = false
    /// Its evaluations before the first that read the time, for the next tick.
    var memo: [RenderPass.MemoEntry] = []
    var hidden: [HiddenWidget] = []

    func dependsOn(_ changed: Set<String>) -> Bool {
        asksFailures || sources.contains("*") || !sources.isDisjoint(with: changed)
    }
}

/// A widget that isn't drawn because its source has no data.
public struct HiddenWidget: Equatable, Sendable, Codable {
    public var id: String
    public var source: String
    /// Why, when it is known.
    public var reason: String?

    var why: String { "source \(source): \(reason ?? "no data yet")" }
}

final class RenderPass {
    let model: RenderConfigModel
    let data: RenderData
    let now: Date
    let timeZone: TimeZone
    let locale: Locale
    let os: String
    let view: String

    private(set) var diagnostics: [RenderDiagnostic] = []
    private var diagnosticKeys: Set<String> = []
    private var actions: [String: RenderActionBinding] = [:]
    private var keys: [KeyCandidate] = []
    var sources: Set<String> = []
    var usesNow = false
    /// Node id → its key as last assigned, for `$boundKey`.
    var boundKeys: [String: String] = [:]
    private var readsBoundKey = false
    private var hidden: [HiddenWidget] = []
    /// Notes what `build` does with some widgets, for `vestal explain`.
    var tracer: WidgetTracer?

    /// One evaluation, as the next tick replays it.
    struct MemoEntry {
        var expression: String
        var id: String
        var field: String
        var all: Bool
        /// Nil: evaluate it again (it failed, or read the time).
        var outputs: [JQValue]?
    }

    /// The last tick's evaluations of the root child being rendered (set
    /// only for a render that nothing but the tick asked for).
    private var replay: [MemoEntry] = []
    private var replayed = 0
    private var recorded: [MemoEntry] = []
    /// An evaluation read the time or `$meta`: from here on, nothing is
    /// replayed or recorded.
    private var moved = false
    /// The code given to the templates of the popup being rendered.
    private var popupCode: Set<String> = []

    init(model: RenderConfigModel, data: RenderData, now: Date, view: String,
         timeZone: TimeZone = .current, locale: Locale = .current, os: String = RenderPass.currentOS) {
        self.model = model
        self.data = data
        self.now = now
        self.view = view
        self.timeZone = timeZone
        self.locale = locale
        self.os = os
    }

    static var currentOS: String {
        #if os(macOS)
        return "macos"
        #else
        return "linux"
        #endif
    }

    // MARK: Scope

    struct Scope {
        var dot: JQValue = .null
        var vars: [String: JQValue]
        var source: String?
        var style: TextStyle
    }

    func baseScope() -> Scope {
        var vars: [String: JQValue] = [
            "sources": data.sourcesValue,
            "history": data.historyValue,
            "tz": .string(timeZone.identifier),
            "os": .string(os),
            "view": .string(view),
            "widget": .string(""),
            "params": .object(JQObject()),
            "data": .null,
            "meta": .null,
            "boundKey": .null,
        ]
        vars["item"] = nil
        return Scope(vars: vars, source: nil, style: TextStyle(size: 13 * model.scale, scale: model.scale))
    }

    // MARK: Views

    /// One root child of `spec`: a widget key or an inline widget.
    /// `replay`: its evaluations at the last tick (`RenderedChild.memo`),
    /// when only the tick asks for it again.
    func renderRootChild(_ entry: AnyJSON, index: Int, axis: RenderAxis = .v, replay: [MemoEntry] = []) -> RenderedChild {
        begin(replay: replay)
        var node: RenderNode?
        switch entry {
        case .string(let key):
            if let widget = model.widgets[key]?.objectValue {
                var scope = baseScope()
                scope.vars["widget"] = .string(key)
                node = build(widget, id: "\(view)/\(Self.encode(key))", scope: scope, axis: axis)
            } else if !model.expanded.removedWidgets.contains(key) {
                report(id: "\(view)/\(key)", field: nil, severity: "error", code: "unknown-widget",
                       message: "no widget named \"\(key)\"")
            }
        case .object(let widget):
            let id = widget["id"]?.stringValue.map { "\(view)/\(Self.encode($0))" } ?? "\(view)/\(index)"
            node = build(widget, id: id, scope: baseScope(), axis: axis)
        default:
            break
        }
        return finish(node)
    }

    /// The view's root node around its rendered children, `notice` above them.
    func root(_ spec: ViewSpec, children: [RenderedChild], notice: String?) -> RenderNode {
        var nodes = children.compactMap(\.node)
        let align = RenderAlign(rawValue: spec.align) ?? .center
        let line = notice.map {
            RenderNode(id: "\(view)/^notice", .text(.init(
                text: $0, size: 12 * model.scale, weight: 500, color: "warn", lines: 2,
                textAlign: align == .center ? .center : .start)))
        }
        if let line, spec.layout == "stack" {
            nodes.insert(line, at: 0)
        }
        var node: RenderNode
        switch spec.layout {
        case "grid":
            node = RenderNode(id: view, .grid(.init(
                columns: Array(repeating: .init(width: .fill), count: spec.columns),
                gap: spec.gap, rowGap: spec.gap, children: nodes)))
        default:
            node = RenderNode(id: view, .stack(.init(
                axis: spec.layout == "row" ? .h : .v, gap: spec.gap, align: align, children: nodes)))
        }
        // Above a row or a grid, not one of its columns or cells.
        if let line, spec.layout != "stack" {
            node.id = "\(view)/^view"
            node.width = .fill
            node = RenderNode(id: view, .stack(.init(axis: .v, gap: spec.gap, align: .center, children: [line, node])))
        }
        // A fixed size: `theme.scale` multiplies it.
        node.maxWidth = spec.maxWidth * model.scale
        node.padding = RenderInsets(top: spec.padding[0], right: spec.padding[1], bottom: spec.padding[2], left: spec.padding[3])
        node.width = .fill
        return node
    }

    /// A popup: its widget is already expanded and its `{"expr"}`
    /// values filled in. `code` is what its templates were given.
    func renderPopup(_ widget: [String: AnyJSON], code: Set<String>, replay: [MemoEntry] = []) -> RenderedChild {
        begin(replay: replay)
        popupCode = code
        defer { popupCode = [] }
        let node = build(widget, id: "popup/0", scope: baseScope(), axis: .v)
        return finish(node)
    }

    /// A view's `enabled` expression: whether it holds, with what it read.
    /// Like `when`, false, null and an error (reported) all mean no.
    func renderEnabled(_ expression: String, view name: String) -> (enabled: Bool, child: RenderedChild) {
        begin()
        var scope = baseScope()
        scope.vars["view"] = .string(name)
        let result = eval(expression, id: "views/\(Self.encode(name))", field: "enabled", scope: scope)
        return (result?.isTruthy ?? false, finish(nil))
    }

    private func begin(replay: [MemoEntry] = []) {
        diagnostics = []
        diagnosticKeys = []
        actions = [:]
        keys = []
        sources = []
        usesNow = false
        readsBoundKey = false
        hidden = []
        self.replay = replay
        replayed = 0
        recorded = []
        moved = false
        data.resetReads()
    }

    private func finish(_ node: RenderNode?) -> RenderedChild {
        let sources = sources.union(data.reads)
        for trace in tracer?.traces ?? [] where trace.child == nil { trace.child = (sources, usesNow) }
        return RenderedChild(node: node, diagnostics: diagnostics, actions: actions, keys: keys,
                             sources: sources, asksFailures: data.asksFailures, usesNow: usesNow,
                             readsBoundKey: readsBoundKey, memo: recorded, hidden: hidden)
    }

    // MARK: Widgets

    /// A widget's node, or nil when it is hidden.
    func build(_ w: [String: AnyJSON], id: String, scope parent: Scope, axis: RenderAxis) -> RenderNode? {
        guard let type = w["type"]?.stringValue, type != "$error" else { return nil }
        var scope = parent
        if let key = w["$widget"]?.stringValue { scope.vars["widget"] = .string(key) }
        if w["key"] != nil { scope.vars["boundKey"] = boundKeys[id].map(JQValue.string) ?? .null }
        if case .object(let params)? = w["$params"] {
            scope.vars["params"] = JQValue(AnyJSON.object(params))
            for (name, value) in params { scope.vars[name] = JQValue(value) }
        }
        let trace = tracer?.begin(w, id: id)

        // source → loading rule
        if let source = w["source"] {
            var loaded = false
            switch source {
            case .string(let name):
                if !model.sourceNames.contains(name) {
                    report(id: id, field: "source", severity: "error", code: "unknown-source",
                           message: "no source named \"\(name)\"")
                }
                loaded = bindSource(name, in: &scope)
            default:
                // An inline source that isn't usable (a preset's optional
                // file source left without a path): never loaded.
                if ConfigExpansion.isComputed(source: source) {
                    report(id: id, field: "source", severity: "error", code: "unknown-source",
                           message: "an inline source can't use a value that is computed when it is drawn or its popup opens")
                }
                scope.source = nil
                scope.dot = .null
                scope.vars["data"] = .null
                scope.vars["meta"] = .null
            }
            trace?.steps["source"] = scope.source.map(AnyJSON.string)
            trace?.steps["meta"] = scope.vars["meta"]?.anyJSON
            if !loaded {
                switch w["loading"] {
                case .string("show")?:
                    break
                case .object(let alternative)?:
                    return build(alternative, id: id, scope: scope, axis: axis)
                default:
                    hide(id, scope)
                    trace?.steps["stoppedAt"] = .string("source \(scope.source.map { "\"\($0)\" " } ?? "")has no data yet (loading: hide)")
                    return nil
                }
            }
        }
        if case .string(let input)? = w["input"] {
            scope.dot = eval(input, id: id, field: "input", scope: scope) ?? .null
            trace?.steps["input"] = scope.dot.anyJSON
        }
        if case .object(let vars)? = w["vars"] {
            bindVars(vars, id: id, scope: &scope)
            trace?.steps["vars"] = .object(Dictionary(uniqueKeysWithValues: vars.keys.map { ($0, scope.vars[$0]?.anyJSON ?? .null) }))
        }
        if let when = w["when"] {
            var result = JQValue(when)
            if case .string(let expression) = when { result = eval(expression, id: id, field: "when", scope: scope) ?? .null }
            trace?.steps["when"] = result.anyJSON
            guard result.isTruthy else {
                trace?.steps["stoppedAt"] = .string("when is \(result.jsonText())")
                return nil
            }
        }
        // Widgets with a value apply their own style once it is known
        // (style fields may use `$value`).
        if !Self.valueTypes.contains(type) {
            scope.style = style(w["style"], over: scope.style, id: id, scope: scope)
        }

        var node: RenderNode?
        switch type {
        case "stack", "row": node = stack(w, id: id, scope: scope, axis: type == "row" ? .h : .v)
        case "grid": node = grid(w, id: id, scope: scope)
        case "list": node = list(w, id: id, scope: scope)
        case "table": node = table(w, id: id, scope: scope)
        case "switch": return switchCase(w, id: id, scope: scope, axis: axis)
        case "text": node = text(w, id: id, scope: scope)
        case "icon": node = icon(w, id: id, scope: scope)
        case "progress": node = progress(w, id: id, scope: scope)
        case "gauge": node = gauge(w, id: id, scope: scope)
        case "sparkline": node = sparkline(w, id: id, scope: scope)
        case "keyValue": node = keyValue(w, id: id, scope: scope)
        case "divider": node = divider(w, id: id, scope: scope)
        case "spacer": node = spacer(w, id: id, scope: scope, axis: axis)
        case "bars": node = bars(w, id: id, scope: scope)
        case "stackedBar": node = stackedBar(w, id: id, scope: scope)
        case "heatmap": node = heatmap(w, id: id, scope: scope)
        case "timeline": node = timeline(w, id: id, scope: scope)
        case "image": node = image(w, id: id, scope: scope)
        case "analog": node = analog(w, id: id, scope: scope)
        case "flip": node = flip(w, id: id, scope: scope)
        case "moon": node = moon(w, id: id, scope: scope)
        case "matrix": node = matrix(w, id: id, scope: scope)
        default:
            report(id: id, field: "type", severity: "error", code: "unknown-type", message: "unknown widget type \"\(type)\"")
            return nil
        }
        guard var built = node else { return nil }
        box(w, into: &built, scope: scope, sizesBar: ["progress", "bars", "stackedBar"].contains(type))
        bind(w, node: &built, scope: scope)
        propagateFill(&built)
        return built
    }

    static let valueTypes: Set<String> = ["text", "progress", "gauge", "sparkline"]

    // MARK: Containers

    private func stack(_ w: [String: AnyJSON], id: String, scope: Scope, axis: RenderAxis) -> RenderNode? {
        let children = childNodes(w["children"], parent: id, scope: scope, axis: axis)
        if case .array(let written)? = w["children"], written.count > 1,
           bool(w["hideEmpty"], id: id, field: "hideEmpty", scope: scope) == true {
            let heading = childId(written[0], 0, parent: id)
            if children.allSatisfy({ $0.id == heading || Self.isBlank($0) }) { return nil }
        }
        let defaultAlign: RenderAlign = axis == .h ? .center : .start
        return RenderNode(id: id, .stack(.init(
            axis: axis,
            gap: number(w["gap"], id: id, field: "gap", scope: scope) ?? 8,
            align: align(w["align"], id: id, scope: scope) ?? defaultAlign,
            justify: RenderJustify(rawValue: string(w["justify"], id: id, field: "justify", scope: scope) ?? "") ?? .start,
            children: children)))
    }

    /// Whether a node is a stack without anything to see or click in it and no
    /// height of its own, as a preset whose list has no rows.
    private static func isBlank(_ node: RenderNode) -> Bool {
        guard case .stack(let stack) = node.content, node.background == nil, node.border == nil, !node.action, node.minHeight == nil else { return false }
        if case .points? = node.height { return false }
        return stack.children.allSatisfy { child in
            if case .spacer = child.content { return child.background == nil && child.border == nil }
            return isBlank(child)
        }
    }

    private func childId(_ child: AnyJSON, _ index: Int, parent: String) -> String {
        let widget = child.stringValue.flatMap { model.widgets[$0] } ?? child
        let id = widget.objectValue?["id"]?.stringValue.map(Self.encode)
        return "\(parent)/\(id ?? String(index))"
    }

    private func childNodes(_ value: AnyJSON?, parent: String, scope: Scope, axis: RenderAxis) -> [RenderNode] {
        guard case .array(let children)? = value else { return [] }
        var nodes: [RenderNode] = []
        for (index, child) in children.enumerated() {
            let object: [String: AnyJSON]?
            var childScope = scope
            switch child {
            case .string(let key):
                object = model.widgets[key]?.objectValue
                childScope.vars["widget"] = .string(key)
                if object == nil {
                    report(id: "\(parent)/\(index)", field: nil, severity: "error", code: "unknown-widget",
                           message: "no widget named \"\(key)\"")
                }
            case .object(let o):
                object = o
            default:
                object = nil
            }
            guard let object else { continue }
            if let node = build(object, id: childId(child, index, parent: parent), scope: childScope, axis: axis) { nodes.append(node) }
        }
        return nodes
    }

    private func grid(_ w: [String: AnyJSON], id: String, scope: Scope) -> RenderNode {
        let columns = gridColumns(w["columns"], id: id, scope: scope, fallback: 2)
        let gap = number(w["gap"], id: id, field: "gap", scope: scope) ?? 12
        return RenderNode(id: id, .grid(.init(
            columns: columns, gap: gap,
            rowGap: number(w["rowGap"], id: id, field: "rowGap", scope: scope) ?? gap,
            children: childNodes(w["children"], parent: id, scope: scope, axis: .h))))
    }

    private func gridColumns(_ value: AnyJSON?, id: String, scope: Scope, fallback: Int) -> [RenderNode.Grid.Column] {
        let resolved = literal(value, id: id, field: "columns", scope: scope)
        if case .array(let specs)? = resolved {
            return specs.map { spec in
                let spec = spec.objectValue ?? [:]
                return column(spec, fills: spec["fill"] == .bool(true), scope: scope)
            }
        }
        let count = Int(clamping: TextStyle.size(resolved) ?? Double(fallback), to: 1...100)
        return Array(repeating: RenderNode.Grid.Column(width: .fill), count: count)
    }

    /// One of a grid's or a table's `columns`. `fills`: it is as wide as
    /// possible when its `width` doesn't say otherwise.
    private func column(_ spec: [String: AnyJSON], fills: Bool, scope: Scope) -> RenderNode.Grid.Column {
        let width: RenderNode.Grid.Column.Width
        switch spec["width"] {
        case .string("fill")?: width = .fill
        case .string("fit")?, nil: width = fills ? .fill : .fit
        case let other?: width = TextStyle.size(other).map { .points($0 * scope.style.scale) } ?? .fit
        }
        return .init(width: width, align: Self.textAlign(spec))
    }

    private static func textAlign(_ spec: [String: AnyJSON]) -> RenderTextAlign {
        spec["align"]?.stringValue.flatMap(RenderTextAlign.init) ?? .start
    }

    /// `items`: every output collected; a single array output is used
    /// as it is. A literal array is static data.
    private func items(_ w: [String: AnyJSON], id: String, scope: Scope) -> [JQValue] {
        var items: [JQValue]
        switch w["items"] {
        case .string(let expression)?:
            guard let outputs = outputs(expression, id: id, field: "items", scope: scope) else { return [] }
            items = outputs
        case .array(let array)?:
            items = array.map(JQValue.init)
        default:
            items = []
        }
        if case .string(let filter)? = w["filter"] {
            items = items.filter { item in
                var s = scope
                s.dot = item
                return eval(filter, id: id, field: "filter", scope: s)?.isTruthy == true
            }
        }
        if case .string(let sortBy)? = w["sortBy"] {
            let keyed = items.map { item -> (JQValue, JQValue) in
                var s = scope
                s.dot = item
                return (eval(sortBy, id: id, field: "sortBy", scope: s) ?? .null, item)
            }
            items = keyed.enumerated().sorted { a, b in
                let c = JQValue.compare(a.element.0, b.element.0)
                return c != 0 ? c < 0 : a.offset < b.offset
            }.map(\.element.1)
        }
        if bool(w["reverse"], id: id, field: "reverse", scope: scope) == true { items.reverse() }
        if let limit = number(w["limit"], id: id, field: "limit", scope: scope), limit >= 0 {
            items = Array(items.prefix(Int(clamping: limit, to: 0...100_000)))
        }
        return items
    }

    /// Each row's id segment: `@<rowId>`, percent-encoded, with
    /// `~2`, `~3` for duplicates.
    private func rowIds(_ items: [JQValue], w: [String: AnyJSON], id: String, scope: Scope) -> [String] {
        var seen: [String: Int] = [:]
        return items.enumerated().map { index, item in
            var raw = String(index)
            if case .string(let expression)? = w["rowId"] {
                if let value = eval(expression, id: id, field: "rowId", scope: rowScope(scope, item: item, index: index)),
                   value != .null {
                    raw = TextTemplate.stringify(value)
                }
            }
            var segment = "@" + Self.encode(raw)
            let count = (seen[segment] ?? 0) + 1
            seen[segment] = count
            if count > 1 {
                report(id: id, field: "rowId", severity: "warning", code: "duplicate-row-id",
                       message: "row id \"\(raw)\" appears more than once")
                segment += "~\(count)"
            }
            return "\(id)/\(segment)"
        }
    }

    private func rowScope(_ scope: Scope, item: JQValue, index: Int) -> Scope {
        var s = scope
        s.vars["parent"] = scope.vars["item"] ?? .null
        s.vars["item"] = item
        s.vars["index"] = .number(Double(index))
        s.dot = item
        return s
    }

    private func list(_ w: [String: AnyJSON], id: String, scope: Scope) -> RenderNode? {
        let rows = items(w, id: id, scope: scope)
        let direction = string(w["direction"], id: id, field: "direction", scope: scope) ?? "column"
        let axis: RenderAxis = direction == "row" ? .h : .v
        var children: [RenderNode] = []
        if let row = w["row"]?.objectValue {
            let ids = rowIds(rows, w: w, id: id, scope: scope)
            for (index, item) in rows.enumerated() {
                if let node = build(row, id: ids[index], scope: rowScope(scope, item: item, index: index), axis: axis) {
                    children.append(node)
                }
            }
        }
        if children.isEmpty {
            // One whose `empty` widget is hidden still takes its place.
            guard w["empty"]?.stringValue != nil || w["empty"]?.objectValue != nil else { return nil }
            children = emptyNode(w, id: id, scope: scope, axis: axis).map { [$0] } ?? []
        }
        let gap = number(w["gap"], id: id, field: "gap", scope: scope) ?? 8
        if direction == "grid" {
            let columns = gridColumns(w["columns"], id: id, scope: scope, fallback: 2)
            return RenderNode(id: id, .grid(.init(columns: columns, gap: gap, rowGap: gap, children: children)))
        }
        let align = align(w["align"], id: id, scope: scope) ?? (axis == .h ? .center : .start)
        return RenderNode(id: id, .stack(.init(axis: axis, gap: gap, align: align, children: children)))
    }

    /// What a list or a table without rows shows, if anything.
    private func emptyNode(_ w: [String: AnyJSON], id: String, scope: Scope, axis: RenderAxis) -> RenderNode? {
        switch w["empty"] {
        case .string(let text)?:
            return textNode(id: "\(id)/empty", text: renderText(text, id: id, field: "empty", scope: scope),
                            style: scope.style, lines: nil, align: .start)
        case .object(let widget)?:
            return build(widget, id: "\(id)/empty", scope: scope, axis: axis)
        default:
            return nil
        }
    }

    private func table(_ w: [String: AnyJSON], id: String, scope: Scope) -> RenderNode? {
        let specs = (w["columns"]?.arrayValue ?? []).compactMap(\.objectValue)
        let rows = items(w, id: id, scope: scope)
        var cells: [RenderNode] = []
        if bool(w["header"], id: id, field: "header", scope: scope) ?? true {
            var header = partStyle(nil, size: 10, weight: 600, color: "dim", id: id, scope: scope)
            header.textCase = "upper"
            for (c, spec) in specs.enumerated() {
                let title = spec["header"]?.stringValue.map { renderText($0, id: id, field: "header", scope: scope) } ?? ""
                cells.append(textNode(id: "\(id)/h/\(c)", text: title, style: header, lines: 1, align: Self.textAlign(spec)))
            }
        }
        let ids = rowIds(rows, w: w, id: id, scope: scope)
        for (index, item) in rows.enumerated() {
            let s = rowScope(scope, item: item, index: index)
            for (c, spec) in specs.enumerated() {
                let content: String
                var value: JQValue = .null
                if case .string(let expression)? = spec["value"] {
                    let result = eval(expression, id: id, field: "columns[\(c)].value", scope: s)
                    value = result ?? .null
                    content = result.map { formatted($0, spec["format"], id: id, scope: s) } ?? "–"
                } else {
                    content = renderText(spec["text"]?.stringValue ?? "", id: id, field: "columns[\(c)].text", scope: s)
                }
                var cellStyle = style(spec["style"], over: s.style, id: id, scope: s, value: value)
                cellStyle.color = color(spec["color"], id: id, field: "color", scope: s, value: value) ?? cellStyle.color
                var cell = textNode(id: "\(ids[index])/\(c)", text: content, style: cellStyle, lines: 1, align: Self.textAlign(spec))
                if let action = w["rowAction"] {
                    cell.action = true
                    actions[cell.id] = RenderActionBinding(action: action, dot: s.dot, variables: s.vars, source: s.source, row: ids[index])
                }
                cells.append(cell)
            }
        }
        if rows.isEmpty { return emptyNode(w, id: id, scope: scope, axis: .v) }
        // Unlike in a grid, a written `"width": "fit"` beats `fill`.
        let columns = specs.map { column($0, fills: $0["width"] == nil && $0["fill"] == .bool(true), scope: scope) }
        return RenderNode(id: id, .grid(.init(
            columns: columns, gap: number(w["gap"], id: id, field: "gap", scope: scope) ?? 12,
            rowGap: number(w["rowGap"], id: id, field: "rowGap", scope: scope) ?? 6, children: cells)))
    }

    /// The chosen case, with the switch's own box fields where the case
    /// doesn't set them (a switch is its chosen case).
    private func switchCase(_ w: [String: AnyJSON], id: String, scope: Scope, axis: RenderAxis) -> RenderNode? {
        let on = w["on"]?.stringValue.flatMap { eval($0, id: id, field: "on", scope: scope) } ?? .null
        let key: String
        if case .string(let s) = on { key = s } else { key = on.textValue }
        let chosen: [String: AnyJSON]
        let segment: String
        if let match = w["cases"]?.objectValue?[key]?.objectValue {
            chosen = match
            segment = "=" + Self.encode(key)
        } else if let fallback = w["default"]?.objectValue {
            chosen = fallback
            segment = "=*"
        } else {
            return nil
        }
        var merged = chosen
        merged.merge(w.filter { WidgetTypes.boxFields.contains($0.key) }) { own, _ in own }
        return build(merged, id: "\(id)/\(segment)", scope: scope, axis: axis)
    }

    // MARK: Primitives

    private func text(_ w: [String: AnyJSON], id: String, scope: Scope) -> RenderNode {
        var value: JQValue?
        var content: String
        if case .string(let expression)? = w["value"] {
            value = eval(expression, id: id, field: "value", scope: scope)
        }
        var s = scope
        if let value { s.vars["value"] = value } else if w["value"] != nil { s.vars["value"] = .null }
        let own = self.style(w["style"], over: s.style, id: id, scope: s, value: s.vars["value"])
        let style = shorthands(w, over: own, id: id, scope: s, value: s.vars["value"])
        if w["value"] != nil {
            if let value, value != .null {
                content = renderText(w["prefix"]?.stringValue ?? "", id: id, field: "prefix", scope: s)
                    + formatted(value, w["format"], id: id, scope: s)
                    + renderText(w["suffix"]?.stringValue ?? "", id: id, field: "suffix", scope: s)
            } else {
                content = renderText(w["placeholder"]?.stringValue ?? "–", id: id, field: "placeholder", scope: s)
            }
        } else {
            switch w["text"] {
            case .string(let t)?: content = renderText(t, id: id, field: "text", scope: s)
            case .object?: content = TextTemplate.stringify(literal(w["text"], id: id, field: "text", scope: s).map(JQValue.init))
            case let other?: content = TextTemplate.stringify(JQValue(other))
            case nil: content = ""
            }
        }
        let lines = number(w["lines"], id: id, field: "lines", scope: s).map { Int(clamping: $0, to: 1...10_000) }
        let textAlign = RenderTextAlign(rawValue: string(w["align"], id: id, field: "align", scope: s) ?? "start") ?? .start
        guard let iconName = string(w["icon"], id: id, field: "icon", scope: s), !iconName.isEmpty else {
            return textNode(id: id, text: content, style: style, lines: lines, align: textAlign)
        }
        let iconSize = number(w["iconSize"], id: id, field: "iconSize", scope: s).map { $0 * style.scale } ?? style.size * 0.8
        let iconColor = color(w["iconColor"], id: id, field: "iconColor", scope: s, value: value) ?? style.color
        let weight = string(w["iconWeight"], id: id, field: "iconWeight", scope: s) ?? "regular"
        let glyph = iconNode(id: "\(id)/icon", name: iconName, weight: weight, size: iconSize, color: iconColor)
        let label = textNode(id: "\(id)/text", text: content, style: style, lines: lines, align: textAlign)
        return RenderNode(id: id, .stack(.init(axis: .h, gap: number(w["gap"], id: id, field: "gap", scope: s) ?? 5,
                                              align: .center, children: [glyph, label])))
    }

    func textNode(id: String, text: String, style: TextStyle, lines: Int?, align: RenderTextAlign) -> RenderNode {
        let text = lines.map { Self.limit(text, toLines: $0) } ?? text
        return RenderNode(id: id, .text(.init(text: style.cased(text), size: style.size, weight: style.weight, font: style.font,
                                       color: style.color, tracking: style.tracking, lines: lines, textAlign: align)))
    }

    /// `text` in at most `lines` lines before wrapping, which is all that a UI
    /// limits: on one line newlines are spaces, else the last line kept ends in
    /// an ellipsis.
    static func limit(_ text: String, toLines lines: Int) -> String {
        guard text.contains(where: \.isNewline) else { return text }
        var kept = text.split(omittingEmptySubsequences: lines == 1, whereSeparator: \.isNewline)
        if lines == 1 { return kept.joined(separator: " ") }
        while kept.last?.isEmpty == true { kept.removeLast() }
        return kept.prefix(lines).joined(separator: "\n") + (kept.count > lines ? "…" : "")
    }

    private func icon(_ w: [String: AnyJSON], id: String, scope: Scope) -> RenderNode {
        let name = string(w["name"], id: id, field: "name", scope: scope) ?? ""
        let weight = string(w["weight"], id: id, field: "weight", scope: scope) ?? "regular"
        let size = number(w["size"], id: id, field: "size", scope: scope).map { $0 * scope.style.scale } ?? 13 * scope.style.scale
        let color = color(w["color"], id: id, field: "color", scope: scope)
            ?? color(w["style"]?.objectValue?["color"], id: id, field: "color", scope: scope)
            ?? scope.style.color
        return iconNode(id: id, name: name, weight: weight, size: size, color: color)
    }

    private func iconNode(id: String, name: String, weight: String, size: Double, color: String) -> RenderNode {
        let weight = weight == "fill" ? "fill" : "regular"
        var glyph: String?
        if !name.hasPrefix("sf:") {
            glyph = IconMap.glyph(name, weight: weight)
            if glyph == nil {
                report(id: id, field: "name", severity: "warning", code: "unknown-icon", message: "unknown icon \"\(name)\"")
            }
        }
        return RenderNode(id: id, .icon(.init(name: name, glyph: glyph, weight: weight, size: size, color: color)))
    }

    /// What a progress and a gauge share: the value; the scope with `$value`
    /// and the widget's style; where a number is between `min` and `max`, 0
    /// to 1; and the color.
    private func meter(_ w: [String: AnyJSON], id: String, scope: Scope)
        -> (value: Double?, scope: Scope, fraction: (Double?) -> Double?, color: String) {
        let value = numeric(w["value"], id: id, field: "value", scope: scope)
        var s = scope
        s.vars["value"] = value.map { .number($0) } ?? .null
        s.style = style(w["style"], over: scope.style, id: id, scope: s, value: s.vars["value"])
        let low = numeric(w["min"], id: id, field: "min", scope: s) ?? 0
        let high = numeric(w["max"], id: id, field: "max", scope: s) ?? 100
        return (value, s, { $0.flatMap { high > low ? min(max(($0 - low) / (high - low), 0), 1) : nil } },
                color(w["color"], id: id, field: "color", scope: s, value: s.vars["value"]) ?? "accent")
    }

    private func progress(_ w: [String: AnyJSON], id: String, scope: Scope) -> RenderNode {
        let (value, scope, fraction, barColor) = meter(w, id: id, scope: scope)
        var bar = RenderNode.Bar(value: fraction(value) ?? 0,
                                 radius: (number(w["radius"], id: id, field: "radius", scope: scope) ?? 2) * scope.style.scale)
        if let overlay = fraction(numeric(w["overlay"], id: id, field: "overlay", scope: scope)), overlay > 0 {
            bar.overlay = overlay
            bar.overlayColor = color(w["overlayColor"], id: id, field: "overlayColor", scope: scope) ?? "#ffffff33"
        }
        if let position = string(w["overlayPosition"], id: id, field: "overlayPosition", scope: scope), position == "below" {
            bar.overlayPosition = "below"
        }
        if let start = fraction(numeric(w["start"], id: id, field: "start", scope: scope)), start > 0 { bar.start = start }
        if let tick = fraction(numeric(w["tick"], id: id, field: "tick", scope: scope)) {
            bar.tick = tick
            bar.tickColor = color(w["tickColor"], id: id, field: "tickColor", scope: scope) ?? "#ffffff8c"
            bar.tickOverhang = max(0, number(w["tickOverhang"], id: id, field: "tickOverhang", scope: scope) ?? 0) * scope.style.scale
        }
        if case .array(let stops)? = w["gradient"] {
            let colors = stops.compactMap { color($0, id: id, field: "gradient", scope: scope) }
            if colors.count >= 2 {
                bar.gradient = colors
            } else {
                report(id: id, field: "gradient", severity: "warning", code: "invalid-value",
                       message: "gradient takes a list of two or more colors")
            }
        }
        bar.color = barColor
        bar.trackColor = color(w["trackColor"], id: id, field: "trackColor", scope: scope)
            ?? model.palette.rgba(barColor)?.withAlpha(0.15).hex
        var barNode = RenderNode(id: "\(id)/1", .bar(bar))
        barNode.width = length(w["width"], id: id, field: "width", scope: scope) ?? .fill
        barNode.height = length(w["height"], id: id, field: "height", scope: scope) ?? .points(6 * scope.style.scale)
        var children: [RenderNode] = []
        if let label = w["label"]?.stringValue {
            let labelStyle = partStyle(w["labelStyle"], size: 9, weight: 600, color: "dim", id: id, scope: scope)
            var node = textNode(id: "\(id)/0", text: renderText(label, id: id, field: "label", scope: scope),
                                style: labelStyle, lines: 1, align: .end)
            node.minWidth = minimumWidth(w["labelWidth"], id: id, field: "labelWidth", scope: scope)
            children.append(node)
        }
        children.append(barNode)
        let textTemplate = w["text"]?.stringValue ?? "{{ $value | round }}%"
        if !textTemplate.isEmpty {
            let textStyle = partStyle(w["textStyle"], size: 10, weight: 400, font: "mono", color: "subtle", id: id, scope: scope,
                                      value: scope.vars["value"])
            let content = value == nil ? "–" : renderText(textTemplate, id: id, field: "text", scope: scope)
            var node = textNode(id: "\(id)/2", text: content, style: textStyle, lines: 1, align: .start)
            node.minWidth = minimumWidth(w["textWidth"], id: id, field: "textWidth", scope: scope)
            children.append(node)
        }
        return RenderNode(id: id, .stack(.init(axis: .h, gap: number(w["gap"], id: id, field: "gap", scope: scope) ?? 4,
                                              align: .center, children: children)))
    }

    private func gauge(_ w: [String: AnyJSON], id: String, scope: Scope) -> RenderNode {
        let (value, scope, fraction, ringColor) = meter(w, id: id, scope: scope)
        let textStyle = partStyle(w["textStyle"], size: 15, weight: 600, font: "mono", color: "text", id: id, scope: scope,
                                  value: scope.vars["value"])
        let centerText = value == nil ? "–" : renderText(w["text"]?.stringValue ?? "{{ $value | round }}", id: id, field: "text", scope: scope)
        let center = textNode(id: "\(id)/0/0", text: centerText, style: textStyle, lines: 1, align: .center)
        let size = (number(w["size"], id: id, field: "size", scope: scope) ?? 64) * scope.style.scale
        var ringContent = RenderNode.Ring(
            value: fraction(value) ?? 0,
            sweep: number(w["sweep"], id: id, field: "sweep", scope: scope) ?? 270,
            thickness: (number(w["thickness"], id: id, field: "thickness", scope: scope) ?? 6) * scope.style.scale,
            color: ringColor,
            trackColor: color(w["trackColor"], id: id, field: "trackColor", scope: scope)
                ?? model.palette.rgba(ringColor)?.withAlpha(0.15).hex,
            center: center)
        // A widget of its own in the middle (a time and a line under it).
        if case .object(let widget)? = w["center"] {
            ringContent.center = build(widget, id: "\(id)/0/0", scope: scope, axis: .v)
        }
        if bool(w["dot"], id: id, field: "dot", scope: scope) == true {
            ringContent.dot = true
            ringContent.dotColor = color(w["dotColor"], id: id, field: "dotColor", scope: scope, value: scope.vars["value"])
        }
        ringContent.ticks = Int(clamping: number(w["ticks"], id: id, field: "ticks", scope: scope) ?? 0, to: 0...120)
        if case .array(let labels)? = w["labels"] {
            ringContent.labels = labels.prefix(4).map { label in
                label.stringValue.map { renderText($0, id: id, field: "labels", scope: scope) } ?? ""
            }
        }
        var ring = RenderNode(id: "\(id)/0", .ring(ringContent))
        ring.width = .points(size)
        ring.height = .points(size)
        var children = [ring]
        // A bare ring (an empty `text`) is named by its value.
        var name = [centerText.isEmpty ? renderText("{{ $value | round }}", id: id, field: "text", scope: scope) : centerText]
        if let label = w["label"]?.stringValue {
            let labelStyle = partStyle(w["labelStyle"], size: 10, weight: 600, color: "subtle", id: id, scope: scope)
            let text = renderText(label, id: id, field: "label", scope: scope)
            children.append(textNode(id: "\(id)/1", text: text, style: labelStyle, lines: 1, align: .center))
            name.insert(text, at: 0)
        }
        var node = RenderNode(id: id, .stack(.init(axis: .v, gap: 4, align: .center, children: children)))
        // A widget of its own in the middle is read by itself.
        if ringContent.center == center { node.alt = name.filter { !$0.isEmpty }.joined(separator: " ") }
        return node
    }

    private func sparkline(_ w: [String: AnyJSON], id: String, scope: Scope) -> RenderNode {
        var values: [Double] = []
        if case .string(let expression)? = w["values"], let result = eval(expression, id: id, field: "values", scope: scope) {
            values = (result.arrayValue ?? []).compactMap(Self.number)
        } else if w["history"] != nil, case .string(let expression)? = w["value"], let source = scope.source {
            values = data.history(source, ConfigExpansion.sparklineHistoryName(expression)).map(\.value)
        }
        var s = scope
        s.vars["value"] = values.last.map { .number($0) } ?? .null
        var spark = RenderNode.Spark(values: values)
        spark.min = numeric(w["min"], id: id, field: "min", scope: s)
        spark.max = numeric(w["max"], id: id, field: "max", scope: s)
        spark.color = color(w["color"], id: id, field: "color", scope: s, value: s.vars["value"]) ?? "accent"
        spark.fill = color(w["fill"], id: id, field: "fill", scope: s, value: s.vars["value"])
        spark.strokeWidth = (number(w["strokeWidth"], id: id, field: "strokeWidth", scope: s) ?? 1.5) * scope.style.scale
        spark.dot = bool(w["dot"], id: id, field: "dot", scope: s) ?? false
        if let at = numeric(w["dotAt"], id: id, field: "dotAt", scope: s) {
            spark.dotAt = Swift.min(Swift.max(at, 0), 1)
            spark.dotColor = color(w["dotColor"], id: id, field: "dotColor", scope: s, value: s.vars["value"])
        }
        var node = RenderNode(id: id, .spark(spark))
        node.width = .fill
        node.height = .points(24 * scope.style.scale)
        node.alt = "sparkline: no data"
        if let last = values.last, let low = values.min(), let high = values.max() {
            node.alt = "sparkline: last \(Self.shortNumber(last)), lowest \(Self.shortNumber(low)), highest \(Self.shortNumber(high))"
        }
        return node
    }

    private func keyValue(_ w: [String: AnyJSON], id: String, scope: Scope) -> RenderNode? {
        var children: [RenderNode] = []
        for (index, entry) in (w["items"]?.arrayValue ?? []).enumerated() {
            guard let item = entry.objectValue else { continue }
            let itemId = "\(id)/\(index)"
            var s = scope
            if case .string(let name)? = item["source"] {
                guard bindSource(name, in: &s) else {
                    hide(itemId, s)
                    continue
                }
            }
            if case .object(let vars)? = item["vars"] { bindVars(vars, id: itemId, scope: &s) }
            if item["when"] == .bool(false) { continue }
            if case .string(let when)? = item["when"] {
                guard let result = eval(when, id: itemId, field: "when", scope: s), result.isTruthy else { continue }
            }
            let content: String
            var value: JQValue?
            if case .string(let text)? = item["text"] {
                content = renderText(text, id: itemId, field: "text", scope: s)
            } else if case .string(let expression)? = item["value"] {
                value = eval(expression, id: itemId, field: "value", scope: s)
                guard let value, value != .null else { continue }
                s.vars["value"] = value
                content = formatted(value, item["format"], id: itemId, scope: s)
            } else {
                continue
            }
            let labelStyle = partStyle(w["labelStyle"], size: 10, weight: 600, color: "subtle", id: id, scope: s)
            var valueStyle = partStyle(w["valueStyle"], size: 14, id: id, scope: s, value: value)
            valueStyle.color = color(item["color"], id: itemId, field: "color", scope: s, value: value) ?? valueStyle.color
            var node = RenderNode(id: itemId, .stack(.init(
                axis: .v, gap: 3, align: align(w["align"], id: id, scope: scope) ?? .center,
                children: [
                    textNode(id: "\(itemId)/0", text: renderText(item["label"]?.stringValue ?? "", id: itemId, field: "label", scope: s),
                             style: labelStyle, lines: nil, align: .start),
                    textNode(id: "\(itemId)/1", text: content, style: valueStyle, lines: nil, align: .start),
                ])))
            bind(item, node: &node, scope: s)
            children.append(node)
        }
        guard !children.isEmpty else { return nil }
        return RenderNode(id: id, .stack(.init(axis: .h, gap: number(w["gap"], id: id, field: "gap", scope: scope) ?? 24,
                                              align: .center, children: children)))
    }

    private func divider(_ w: [String: AnyJSON], id: String, scope: Scope) -> RenderNode {
        let axis: RenderAxis = string(w["axis"], id: id, field: "axis", scope: scope) == "v" ? .v : .h
        var node = RenderNode(id: id, .divider(.init(
            axis: axis,
            thickness: number(w["thickness"], id: id, field: "thickness", scope: scope) ?? 0.5,
            color: color(w["color"], id: id, field: "color", scope: scope) ?? "dim@0.65")))
        if axis == .h { node.width = .fill }
        return node
    }

    private func spacer(_ w: [String: AnyJSON], id: String, scope: Scope, axis: RenderAxis) -> RenderNode {
        var node = RenderNode(id: id, .spacer(.init(min: number(w["min"], id: id, field: "min", scope: scope) ?? 0)))
        // Fixed when sized; else flexible along the parent's axis.
        if w["width"] == nil && w["height"] == nil {
            if axis == .h { node.width = .fill } else { node.height = .fill }
        }
        return node
    }

    // MARK: Common fields

    /// Box fields. A progress widget's `width` and `height`
    /// size its bar instead.
    func box(_ w: [String: AnyJSON], into node: inout RenderNode, scope: Scope, sizesBar: Bool) {
        let id = node.id
        if !sizesBar {
            if let width = length(w["width"], id: id, field: "width", scope: scope) { node.width = width }
            if let height = length(w["height"], id: id, field: "height", scope: scope) { node.height = height }
        }
        let scale = scope.style.scale
        if let v = number(w["minWidth"], id: id, field: "minWidth", scope: scope) { node.minWidth = v * scale }
        if let v = number(w["maxWidth"], id: id, field: "maxWidth", scope: scope) { node.maxWidth = v * scale }
        if let v = number(w["minHeight"], id: id, field: "minHeight", scope: scope) { node.minHeight = v * scale }
        if let v = number(w["maxHeight"], id: id, field: "maxHeight", scope: scope) { node.maxHeight = v * scale }
        switch literal(w["padding"], id: id, field: "padding", scope: scope) {
        case .array(let items)? where items.count == 4:
            let p = items.map { TextStyle.size($0) ?? 0 }
            node.padding = RenderInsets(top: p[0], right: p[1], bottom: p[2], left: p[3])
        case let value?:
            if let p = TextStyle.size(value) { node.padding = RenderInsets(top: p, right: p, bottom: p, left: p) }
        case nil:
            break
        }
        node.background = color(w["background"], id: id, field: "background", scope: scope)
        if case .object(let border)? = w["border"] {
            let width = number(border["width"], id: id, field: "border.width", scope: scope) ?? 1
            if width > 0 {
                let tint = color(border["color"] ?? .string("dim@0.65"), id: id, field: "border.color", scope: scope) ?? "dim@0.65"
                node.border = RenderBorder(color: tint, width: width)
            }
        }
        if let v = number(w["radius"], id: id, field: "radius", scope: scope), !node.drawsRadius { node.radius = v * scale }
        if let v = number(w["opacity"], id: id, field: "opacity", scope: scope) { node.opacity = Swift.min(Swift.max(v, 0), 1) }
        if let v = bool(w["clip"], id: id, field: "clip", scope: scope) { node.clip = v }
        if let v = number(w["spaceBefore"], id: id, field: "spaceBefore", scope: scope) { node.spaceBefore = v }
        if let v = string(w["alignSelf"], id: id, field: "alignSelf", scope: scope), let a = RenderAlign(rawValue: v), a != .baseline {
            node.alignSelf = a
        }
        if let v = number(w["span"], id: id, field: "span", scope: scope) { node.span = Int(clamping: v, to: 1...100) }
        if case .string(let alt)? = w["alt"] { node.alt = renderText(alt, id: id, field: "alt", scope: scope) }
    }

    /// Records the widget's action and key.
    private func bind(_ w: [String: AnyJSON], node: inout RenderNode, scope: Scope) {
        guard let action = w["action"], action != .null else { return }
        node.action = true
        if node.alt == nil, !Self.isNamed(node) {
            node.alt = Self.firstIcon(node)?.replacingOccurrences(of: "-", with: " ")
        }
        actions[node.id] = RenderActionBinding(action: action, dot: scope.dot, variables: scope.vars, source: scope.source)
        guard let key = string(w["key"], id: node.id, field: "key", scope: scope), !key.isEmpty else { return }
        let hint: String
        if case .string(let text)? = w["keyHint"] {
            hint = renderText(text, id: node.id, field: "keyHint", scope: scope)
        } else {
            hint = Self.firstText(node) ?? ""
        }
        keys.append(KeyCandidate(key: key == "auto" ? nil : RenderKeyMap.normalize(key), hint: hint, nodeId: node.id))
    }

    static func firstText(_ node: RenderNode) -> String? {
        if case .text(let t) = node.content { return t.text }
        for child in node.children {
            if let text = firstText(child) { return text }
        }
        return nil
    }

    /// Whether a screen reader finds something to say in `node`.
    private static func isNamed(_ node: RenderNode) -> Bool {
        if case .text(let text) = node.content, !text.text.isEmpty { return true }
        return node.alt?.isEmpty == false || node.children.contains(where: isNamed)
    }

    private static func firstIcon(_ node: RenderNode) -> String? {
        if case .icon(let icon) = node.content { return icon.name }
        return node.children.lazy.compactMap(firstIcon).first
    }

    /// Layout rule 1: a container with a `fill` child on an axis fills on
    /// that axis too, unless its size there is fixed.
    private func propagateFill(_ node: inout RenderNode) {
        switch node.content {
        case .stack, .grid:
            let children = node.children
            if node.width == nil, children.contains(where: { $0.width == .fill }) { node.width = .fill }
            if node.height == nil, children.contains(where: { $0.height == .fill }) { node.height = .fill }
        default:
            break
        }
    }

    // MARK: Styles

    /// `style` over the inherited one. Fields may be `{"expr"}`.
    func style(_ value: AnyJSON?, over base: TextStyle, id: String, scope: Scope, value current: JQValue? = nil) -> TextStyle {
        guard case .object(let fields)? = value else { return base }
        var style = base
        var s = scope
        if let current { s.vars["value"] = current }
        if let scale = number(fields["scale"], id: id, field: "style.scale", scope: s) { style.scale *= scale }
        if let size = literal(fields["size"], id: id, field: "style.size", scope: s).flatMap(TextStyle.size) {
            style.size = size * style.scale
        }
        if let weight = literal(fields["weight"], id: id, field: "style.weight", scope: s).flatMap(TextStyle.weight) {
            style.weight = weight
        }
        if let spec = string(fields["font"], id: id, field: "style.font", scope: s),
           let font = TextStyle.font(spec, display: model.theme.fonts.display) {
            style.font = font
        }
        style.color = color(fields["color"], id: id, field: "style.color", scope: s, value: current) ?? style.color
        if let tracking = number(fields["tracking"], id: id, field: "style.tracking", scope: s) { style.tracking = tracking }
        if let textCase = string(fields["case"], id: id, field: "style.case", scope: s) { style.textCase = textCase }
        switch string(fields["emphasis"], id: id, field: "style.emphasis", scope: s) {
        case "strong"?:
            style.weight = Swift.min(style.weight + 200, 900)
            style.color = "text"
        case "muted"?: style.color = "subtle"
        case "faint"?: style.color = "dim"
        default: break
        }
        return style
    }

    /// The style of a widget's label, value or other text: the widget's own at
    /// this size, with the field for it (`labelStyle`, …) on top.
    func partStyle(_ field: AnyJSON?, size: Double, weight: Int? = nil, font: String? = nil, color: String? = nil,
                   id: String, scope: Scope, value: JQValue? = nil) -> TextStyle {
        var base = scope.style
        base.size = size * base.scale
        base.weight = weight ?? base.weight
        base.font = font ?? base.font
        base.color = color ?? base.color
        return style(field, over: base, id: id, scope: scope, value: value)
    }

    /// `size`, `weight` and `color` given on a text directly.
    private func shorthands(_ w: [String: AnyJSON], over base: TextStyle, id: String, scope: Scope, value: JQValue?) -> TextStyle {
        var fields: [String: AnyJSON] = [:]
        for key in WidgetTypes.styleShorthands { if let v = w[key] { fields[key] = v } }
        guard !fields.isEmpty else { return base }
        return style(.object(fields), over: base, id: id, scope: scope, value: value)
    }

    /// A color field: a name, hex, `name@alpha`, `{"steps", "of"}`
    /// or `{"expr"}`. Unknown names are reported and draw as `text`.
    ///
    /// An `{"expr"}` may give a color that holds code itself, as `$color` does
    /// in a template used with `"color": {"expr": …}`. That code runs only when
    /// it is written in the config, so fetched data can't add any, and `depth`
    /// stops data that leads back to the same expression.
    func color(_ value: AnyJSON?, id: String, field: String, scope: Scope, value current: JQValue? = nil, depth: Int = 0) -> String? {
        switch value {
        case .string(let text)?:
            if let resolved = model.palette.resolve(text) { return resolved }
            report(id: id, field: field, severity: "warning", code: "unknown-color", message: "unknown color \"\(text)\"")
            return "text"
        case .object(let members)?:
            if case .string(let expression)? = members["expr"] {
                var s = scope
                if let current { s.vars["value"] = current }
                guard let result = eval(expression, id: id, field: field, scope: s), result != .null else { return nil }
                var color = result.anyJSON
                if case .object = color { color = ComputedValue.plain(color, keeping: depth < 8 ? model.writtenCode.union(popupCode) : []) }
                return self.color(color, id: id, field: field, scope: scope, value: current, depth: depth + 1)
            }
            if case .array(let stops)? = members["steps"] {
                var input: JQValue? = current
                if case .string(let of)? = members["of"] { input = eval(of, id: id, field: field, scope: scope) }
                guard let x = input.flatMap(Self.number) else { return nil }
                // The last stop whose threshold ≤ x, else the first (step()).
                var first: AnyJSON?
                var chosen: AnyJSON?
                for stop in stops {
                    guard case .array(let pair) = stop, pair.count == 2, let threshold = TextStyle.size(pair[0]) else { continue }
                    if first == nil { first = pair[1] }
                    if x >= threshold { chosen = pair[1] }
                }
                return color(chosen ?? first, id: id, field: field, scope: scope, value: current, depth: depth)
            }
            report(id: id, field: field, severity: "warning", code: "unknown-color", message: "not a color")
            return nil
        default:
            return nil
        }
    }

    // MARK: Values

    /// `{"expr"}` evaluated; anything else as written.
    func literal(_ value: AnyJSON?, id: String, field: String, scope: Scope) -> AnyJSON? {
        guard let value else { return nil }
        if case .object(let members) = value, members.count == 1, case .string(let expression)? = members["expr"] {
            return eval(expression, id: id, field: field, scope: scope)?.anyJSON
        }
        return value
    }

    func number(_ value: AnyJSON?, id: String, field: String, scope: Scope) -> Double? {
        literal(value, id: id, field: field, scope: scope).flatMap(TextStyle.size)
    }

    func bool(_ value: AnyJSON?, id: String, field: String, scope: Scope) -> Bool? {
        if case .bool(let b)? = literal(value, id: id, field: field, scope: scope) { return b }
        return nil
    }

    func string(_ value: AnyJSON?, id: String, field: String, scope: Scope) -> String? {
        literal(value, id: id, field: field, scope: scope)?.stringValue
    }

    /// An expr-or-literal number field (`value`, `min`, `max`, `overlay`).
    func numeric(_ value: AnyJSON?, id: String, field: String, scope: Scope) -> Double? {
        switch value {
        case .string(let expression)?:
            return eval(expression, id: id, field: field, scope: scope).flatMap(Self.number)
        case let other?:
            return literal(other, id: id, field: field, scope: scope).flatMap(TextStyle.size)
        case nil:
            return nil
        }
    }

    /// A `width` or `height`: `fill`, fit (nil), or a fixed size, which
    /// `theme.scale` and `style.scale` multiply like text and icons.
    func length(_ value: AnyJSON?, id: String, field: String, scope: Scope) -> RenderLength? {
        switch literal(value, id: id, field: field, scope: scope) {
        case .string("fill")?: return .fill
        case .string("fit")?, nil: return nil
        case let other?: return TextStyle.size(other).map { .points($0 * scope.style.scale) }
        }
    }

    /// A minimum width (a progress widget's `labelWidth` and `textWidth`),
    /// scaled like `length`: the text is at least this wide and grows
    /// rather than truncating when a font sets it wider.
    private func minimumWidth(_ value: AnyJSON?, id: String, field: String, scope: Scope) -> Double? {
        if case .points(let w)? = length(value, id: id, field: field, scope: scope) { return w }
        return nil
    }

    private func align(_ value: AnyJSON?, id: String, scope: Scope) -> RenderAlign? {
        string(value, id: id, field: "align", scope: scope).flatMap(RenderAlign.init(rawValue:))
    }

    static func number(_ value: JQValue) -> Double? {
        switch value {
        case .number(let d): return d.isFinite ? d : nil
        case .string(let s): return Double(s.trimmingCharacters(in: .whitespaces)).flatMap { $0.isFinite ? $0 : nil }
        default: return nil
        }
    }

    /// `format`: a name for one of the vestal functions.
    func formatted(_ value: JQValue, _ format: AnyJSON?, id: String, scope: Scope) -> String {
        guard let name = literal(format, id: id, field: "format", scope: scope)?.stringValue, !name.isEmpty else {
            return TextTemplate.stringify(value)
        }
        guard let expression = Self.formatExpression(name) else {
            report(id: id, field: "format", severity: "warning", code: "invalid-value", message: "unknown format \"\(name)\"")
            return TextTemplate.stringify(value)
        }
        var s = scope
        s.dot = value
        return TextTemplate.stringify(eval(expression, id: id, field: "format", scope: s))
    }

    static func formatExpression(_ name: String) -> String? {
        VestalFunctions.format(name).map { function, argument in
            argument.map { "\(function)(\($0.jsonText()))" } ?? function
        }
    }

    // MARK: Expressions

    /// Makes `name` the source of `scope`: `.`, `$data` and `$meta`. False
    /// when it has no data yet.
    func bindSource(_ name: String, in scope: inout Scope) -> Bool {
        sources.insert(name)
        let value = data.data(name)
        scope.source = name
        scope.dot = value ?? .null
        scope.vars["data"] = scope.dot
        scope.vars["meta"] = data.meta(name) ?? .null
        return value != nil
    }

    /// Notes a widget that isn't drawn because its source has no data.
    private func hide(_ id: String, _ scope: Scope) {
        guard let source = scope.source else { return }
        let error = scope.vars["meta"]?.anyJSON.objectValue?["error"]?.stringValue
        hidden.append(HiddenWidget(id: id, source: source, reason: error))
    }

    /// `vars` in dependency order (a var may use the ones it names).
    private func bindVars(_ vars: [String: AnyJSON], id: String, scope: inout Scope) {
        var pending = vars.keys.sorted()
        var dependencies: [String: Set<String>] = [:]
        for name in pending {
            if let expression = vars[name]?.stringValue ?? vars[name]?.objectValue?["expr"]?.stringValue,
               case .success(let compiled) = model.environment.compile(expression) {
                dependencies[name] = compiled.references.variableNames.intersection(vars.keys).subtracting([name])
            }
        }
        var bound = Set<String>()
        while !pending.isEmpty {
            let ready = pending.first { (dependencies[$0] ?? []).isSubset(of: bound) } ?? pending[0]
            pending.removeAll { $0 == ready }
            switch vars[ready] {
            case .string(let expression)?:
                scope.vars[ready] = eval(expression, id: id, field: "vars.\(ready)", scope: scope) ?? .null
            case let other?:
                scope.vars[ready] = JQValue(literal(other, id: id, field: "vars.\(ready)", scope: scope) ?? .null)
            case nil:
                break
            }
            bound.insert(ready)
        }
    }

    /// A text field: literal runs and `{{ }}` holes.
    func renderText(_ text: String, id: String, field: String, scope: Scope) -> String {
        guard TextTemplate.hasHoles(text) else { return text }
        switch model.template(text) {
        case .failure(let error):
            report(id: id, field: field, severity: "error", code: error.code, message: error.message)
            return text
        case .success(let template):
            var out = ""
            for part in template.parts {
                switch part {
                case .literal(let literal): out += literal
                case .hole(let expression, _): out += TextTemplate.stringify(eval(expression, id: id, field: field, scope: scope))
                }
            }
            return out
        }
    }

    /// The first output of `expression`; nil for none or an error (reported).
    func eval(_ expression: String, id: String, field: String, scope: Scope) -> JQValue? {
        guard let outputs = run(expression, id: id, field: field, scope: scope, all: false) else { return nil }
        return outputs.first
    }

    /// The array that is the only output of `expression`, else its outputs
    /// other than null; nil without any or for an error (reported).
    func outputs(_ expression: String, id: String, field: String, scope: Scope) -> [JQValue]? {
        guard let outputs = run(expression, id: id, field: field, scope: scope, all: true) else { return nil }
        if outputs.count == 1, case .array(let array) = outputs[0] { return array }
        let present = outputs.filter { $0 != .null }
        return present.isEmpty ? nil : present
    }

    private func run(_ expression: String, id: String, field: String, scope: Scope, all: Bool) -> [JQValue]? {
        let compiled: JQExpression
        switch model.environment.compile(expression) {
        case .failure(let error):
            report(id: id, field: field, severity: "error", code: error.code,
                   message: error.message + (error.suggestion.map { "; did you mean '\($0)'?" } ?? ""))
            return nil
        case .success(let c):
            compiled = c
        }
        for use in compiled.references.variables {
            switch use.name {
            case "sources", "history": sources.insert(use.path.first ?? "*")
            case "boundKey": readsBoundKey = true
            default: break
            }
        }
        // Before anything read the time, the same evaluation as at the last
        // tick, in the same scope: its result then.
        let steady = !moved && !usesNow
        if steady, replayed < replay.count {
            let last = replay[replayed]
            if last.expression == expression, last.id == id, last.field == field, last.all == all {
                replayed += 1
                if let outputs = last.outputs {
                    recorded.append(last)
                    return outputs
                }
            } else {
                replay = []
            }
        }
        let metaReads = data.metaReads
        let context = JQEvalContext(now: now, timeZone: timeZone, userInfo: [
            VestalFunctions.dataKey: data,
            VestalFunctions.localeKey: locale,
            VestalFunctions.paletteKey: model.palette.colors,
            VestalFunctions.modelKey: model,
        ])
        let result: Result<[JQValue], ExprError>
        if all {
            result = model.environment.run(compiled, input: scope.dot, variables: scope.vars, context: context)
        } else {
            result = model.environment.first(compiled, input: scope.dot, variables: scope.vars, context: context).map { $0.map { [$0] } ?? [] }
        }
        let metaPaths = compiled.references.variables.filter { $0.name == "meta" }.map(\.path)
        // A source's age and staleness move with the clock, the rest of its
        // metadata with a fetch. What is read of a `meta(name)` isn't known.
        if context.nowWasCalled || metaPaths.contains(where: { $0.first.map(["age", "stale"].contains) ?? true })
            || compiled.references.calls.contains(where: { $0.name == "meta" }) {
            usesNow = true
        }
        if steady {
            let reads = context.nowWasCalled || data.metaReads != metaReads || !metaPaths.isEmpty
            if reads { moved = true }
            recorded.append(MemoEntry(expression: expression, id: id, field: field, all: all,
                                      outputs: reads ? nil : try? result.get()))
        }
        switch result {
        case .success(let outputs):
            return outputs
        case .failure(let error):
            report(id: id, field: field, severity: "error", code: error.code, message: error.message)
            return nil
        }
    }

    // MARK: Background

    /// What the library background reads from its source, at this moment
    /// (`load`'s 0 to 100 as 0 to 1, `weather`'s condition, `artmesh`'s
    /// picture), with the problems found. Nothing is read from a source
    /// that has no data yet.
    func renderBackground(_ spec: BackgroundSpec) -> (params: RenderBackground, child: RenderedChild) {
        begin()
        let id = "theme.background"
        var scope = baseScope()
        if let source = spec.source {
            if !model.sourceNames.contains(source) {
                report(id: nil, field: id + ".source", severity: "error", code: "unknown-source",
                       message: "no source named \"\(source)\"")
            }
            _ = bindSource(source, in: &scope)
        }
        var params = RenderBackground(colors: spec.colors.isEmpty ? nil : spec.colors)
        let loaded = scope.dot != .null
        switch spec.type {
        case "load":
            if loaded, let percent = numeric(spec.value, id: id, field: "value", scope: scope) {
                params.load = min(max(percent / 100, 0), 1)
            }
        case "weather":
            if loaded, let condition = backgroundCondition(spec.condition, scope: scope) { params.condition = condition }
        case "artmesh":
            if loaded, case .string(let text)? = spec.artwork.flatMap({ literalOrExpression($0, field: "artwork", scope: scope) }) {
                params.artwork = picturePath(text, origin: .data(literalPrefix: ""))
            }
        default:
            break
        }
        return (params, finish(nil))
    }

    /// A string field that is an expression (a `{"expr"}` wrapper also works).
    private func literalOrExpression(_ value: AnyJSON, field: String, scope: Scope) -> AnyJSON? {
        switch value {
        case .string(let expression):
            return eval(expression, id: "theme.background", field: field, scope: scope)?.anyJSON
        default:
            return literal(value, id: "theme.background", field: field, scope: scope)
        }
    }

    /// `weather`'s condition: a word that already is one, else the
    /// expression's result read as a condition, a description or a code.
    private func backgroundCondition(_ value: AnyJSON?, scope: Scope) -> String? {
        guard let value else { return nil }
        if case .string(let text) = value, Backgrounds.conditions.contains(text.trimmingCharacters(in: .whitespaces)) {
            return text.trimmingCharacters(in: .whitespaces)
        }
        guard let result = literalOrExpression(value, field: "condition", scope: scope), result != .null else { return nil }
        guard let condition = Backgrounds.condition(result) else {
            report(id: nil, field: "theme.background.condition", severity: "warning", code: "invalid-value",
                   message: "\"\(result.canonicalText())\" is not a condition: use clear, rain, snow or storm, a description, or a WMO or wttr.in code")
            return nil
        }
        return condition
    }

    /// The local file of a picture named by path or URL. A URL is fetched once:
    /// nil until it lands, when `image:<key>` changes and what asked renders
    /// again.
    func picturePath(_ text: String, origin: ImageOrigin) -> String? {
        let source = text.trimmingCharacters(in: .whitespaces)
        guard ImageCache.isRemote(source) else {
            return source.isEmpty ? nil : ImageCache.localFile(source, origin: origin)
        }
        guard ImageGuard.allowsRemote(source, origin: origin) else { return nil }
        if let path = ImageCache.shared.cachedPath(for: source, origin: origin) { return path }
        sources.insert(ImageCache.sourcePrefix + ImageCache.key(for: source, origin: origin))
        ImageCache.shared.request(source, origin: origin)
        return nil
    }

    // MARK: Diagnostics

    func report(id: String?, field: String?, severity: String, code: String, message: String) {
        let key = "\(id ?? "")|\(field ?? "")|\(code)|\(message)"
        guard diagnosticKeys.insert(key).inserted else { return }
        diagnostics.append(RenderDiagnostic(id: id, field: field, severity: severity, code: code, message: message))
    }

    /// An id segment: `/`, `@`, `%`, `=` and `~` percent-encoded.
    static func encode(_ segment: String) -> String {
        var out = ""
        for scalar in segment.unicodeScalars {
            switch scalar {
            case "/", "@", "%", "=", "~":
                out += String(format: "%%%02X", scalar.value)
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }
}
