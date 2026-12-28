// MARK: - What a render did with a widget, for `vestal explain`

/// What `RenderPass.build` did with one widget, as expanded.
final class WidgetTrace {
    let id: String
    let widget: [String: AnyJSON]
    /// `source`, `meta`, `input`, `vars`, `when` and, when it is hidden, `stoppedAt`.
    var steps: [String: AnyJSON] = [:]
    /// What the root child it is in depends on.
    var child: (sources: Set<String>, usesNow: Bool)?

    init(id: String, widget: [String: AnyJSON]) {
        self.id = id
        self.widget = widget
    }
}

/// Traces the widget `target`, a key of `widgets` or a node id, and those
/// around it, outermost first. A named one is traced wherever it is.
final class WidgetTracer {
    private let target: String
    private let isWidget: Bool
    private(set) var traces: [WidgetTrace] = []

    init(_ target: String, isWidget: Bool) {
        self.target = target
        self.isWidget = isWidget
    }

    func begin(_ widget: [String: AnyJSON], id: String) -> WidgetTrace? {
        guard isWidget ? Self.holds(.object(widget), target) : target == id || target.hasPrefix(id + "/"),
              // The `loading` widget of the one before.
              traces.last?.id != id else { return nil }
        traces.append(WidgetTrace(id: id, widget: widget))
        return traces.last
    }

    /// Why the render didn't come to the widget `target`.
    func whyNotReached(in view: String, session: RenderSession) -> String {
        let model = session.model
        if let hidden = traces.first(where: { $0.steps["stoppedAt"] != nil }) {
            return "it is in \(hidden.id), hidden: \(hidden.steps["stoppedAt"]?.stringValue ?? "")"
        }
        if let outer = traces.last { return "it is in \(outer.id), which doesn't draw it now" }
        if let widget = model.widgets[target]?.objectValue, widget["type"] == .string("$error") {
            return widget["message"]?.stringValue ?? ""
        }
        let views = model.views.values.filter { spec in
            spec.children.contains { $0 == .string(target) || Self.holds($0.stringValue.flatMap { model.widgets[$0] } ?? $0, target) }
        }.map(\.name).sorted()
        func quoted(_ names: [String]) -> String { names.map { "\"\($0)\"" }.joined(separator: ", ") }
        let on = views.filter(session.isActive)
        if !on.isEmpty { return "it is not in view \"\(view)\" but in \(quoted(on)): give that with --view" }
        return views.isEmpty ? "it is in no view that is on; if a popup has it, open that with --press"
            : "it is only in view \(quoted(views)), not enabled now"
    }

    /// Whether `value` is the widget `key` or has it inside.
    private static func holds(_ value: AnyJSON, _ key: String) -> Bool {
        switch value {
        case .object(let members): return members["$widget"] == .string(key) || members.values.contains { holds($0, key) }
        case .array(let items): return items.contains { holds($0, key) }
        default: return false
        }
    }
}
