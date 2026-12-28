import Foundation

// MARK: - vestal explain
//
//   vestal explain <node id or widget key> [--view <name>] [--press <key>]... [--json] [--config <path>]
//                  [--cached|--fetch|--data <dir>] [--at <time>]
//
// Everything about one widget, for "why is my widget missing or wrong": its
// template chain, source (name and `$meta`), `input`, each `vars` value, the
// `when` result, the widget as written (expanded) and as rendered, its
// dependencies (sources, `now`), its key and action, and its diagnostics.
// A named widget is found wherever it is in the view, and a node id names the
// innermost widget around it. What the widget did is noted by a render
// (`WidgetTracer`), not worked out here.

extension RenderCommands {
    public static func explain(
        _ arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = CommandRunner.homeDirectory(),
        platform: SourcePlatform,
        client: Client,
        cache: SnapshotCache = SnapshotCache()
    ) -> Output {
        let takesValue = ["--view", "--config", "--data", "--at", "--press", "--timeout"]
        var rest = arguments
        let position = arguments.indices.first { index in
            (arguments[index] == "-" || !arguments[index].hasPrefix("-")) && (index == 0 || !takesValue.contains(arguments[index - 1]))
        }
        let target = position.map { rest.remove(at: $0) }
        func usage(_ message: String) -> Output {
            Output(status: 2, stderr: "vestal: \(message)\n"
                + "usage: vestal explain <node id or widget key> [--view <name>] [--press <key>]... [--json] "
                + "[--config <path>] [--cached|--fetch|--data <dir>] [--at <time>]\n")
        }
        guard let target else { return usage("give a widget key or a node id") }
        if let option = rest.first(where: { ["--strict", "--format"].contains($0) }) {
            return usage("unknown argument '\(option)'")
        }
        let options: Options
        switch parse(rest) {
        case .failure(let error): return usage(error.description)
        case .success(let parsed): options = parsed
        }
        let prepared: Prepared
        switch prepare(options, local: true, environment: environment, home: home, platform: platform, client: client,
                       cache: cache, then: { session, _, _ in
                           // What the widget itself reads, also when the view doesn't have it.
                           let widget = session.model.widgets[target]?.objectValue ?? [:]
                           return TreeReaders.reads(widget.filter { ["source", "input", "vars", "when", "$params", "$template"].contains($0.key) },
                                                    model: session.model)
                       }) {
        case .failure(let failure): return failure.output
        case .success(let result): prepared = result
        }
        guard let session = prepared.session, let data = prepared.data else { return Output(status: 1) }
        let (model, view, now, snapshot) = (session.model, session.view, prepared.now, prepared.snapshot)

        // Once more, noting what it does with the target.
        let widget = model.widgets[target]?.objectValue
        let tracer = WidgetTracer(target, isWidget: widget != nil)
        session.tracer = tracer
        _ = session.render(data: data, now: now)
        func drawn(_ id: String) -> RenderNode? { snapshot.root.drawn(by: id) ?? snapshot.popup?.node.drawn(by: id) }

        // The innermost widget around a node id, or itself.
        var trace = tracer.traces.last
        /// Nil for a widget that the render didn't come to.
        var id: String? = target
        var stopped: String?
        var report: [String: AnyJSON] = [:]
        if widget != nil {
            let places = tracer.traces.filter { $0.widget["$widget"] == .string(target) }
            trace = places.first { drawn($0.id) != nil } ?? places.first
            id = trace?.id
            if places.count > 1 { report["places"] = .int(places.count) }
            if trace == nil { stopped = tracer.whyNotReached(in: view, session: session) }
            if tracer.traces.isEmpty {
                // Its steps all the same, with nothing around it.
                let pass = RenderPass(model: model, data: data, now: now, view: view, locale: session.locale)
                pass.tracer = tracer
                _ = pass.renderRootChild(.string(target), index: 0)
                trace = tracer.traces.first
            }
        } else if trace == nil && drawn(target) == nil {
            let close = DidYouMean.suggestions(for: target, among: Array(model.widgets.keys))
            return Output(status: 4, stderr: "vestal: no widget or node \"\(target)\" in view \"\(view)\""
                + (close.isEmpty ? "" : "; did you mean \(close.map { "\"\($0)\"" }.joined(separator: " or "))?") + "\n")
        }
        let node = id.flatMap(drawn)
        var steps = trace?.steps ?? [:]
        if node == nil, stopped != nil || steps["stoppedAt"] == nil {
            steps["stoppedAt"] = .string(stopped ?? prepared.hidden.first { $0.id == id }?.why
                ?? "nothing to draw: no rows, no matching case, or everything in it (or around it) is hidden")
        }
        report["id"] = id.map(AnyJSON.string)
        report["view"] = .string(view)
        report["shown"] = .bool(node != nil)
        report["widget"] = widget != nil ? .string(target) : tracer.traces.last { $0.widget["$widget"] != nil }?.widget["$widget"]
        report["trace"] = .object(steps)
        if let written = trace?.widget ?? widget {
            report["templates"] = written["$template"] ?? .array([])
            report["written"] = .object(written.filter { !["$params", "$template", "$widget"].contains($0.key) })
            report["params"] = written["$params"]
        }
        if let child = trace?.child {
            report["dependencies"] = .object(["sources": .array(child.sources.sorted().map(AnyJSON.string)), "now": .bool(child.usesNow)])
        }
        if let node {
            report["resolved"] = RenderJSON.tree(node)
            report["key"] = session.widgetKeys.first { $0.value == node.id }.map { .string($0.key) }
            if let binding = session.actions[node.id] {
                var action: [String: AnyJSON] = ["action": binding.action, ".": binding.dot.anyJSON]
                action["source"] = binding.source.map(AnyJSON.string)
                report["action"] = .object(action)
            }
        }
        let diagnostics = snapshot.diagnostics.filter { d in id.map { d.id == $0 || d.id?.hasPrefix($0 + "/") == true } ?? false }
        report["diagnostics"] = RenderJSON.tree(diagnostics)
        if options.json {
            return Output(status: 0, stdout: AnyJSON.object(report).canonicalText(indent: 2) + "\n", stderr: prepared.notes)
        }
        return Output(status: 0, stdout: explainText(report, diagnostics), stderr: prepared.notes)
    }

    private static func explainText(_ report: [String: AnyJSON], _ diagnostics: [RenderDiagnostic]) -> String {
        let trace = report["trace"]?.objectValue ?? [:], vars = trace["vars"]?.objectValue ?? [:]
        var lines = ["id", "widget", "shown", "places", "templates"].map { ($0, report[$0]) }
        lines += ["source", "meta", "input"].map { ($0, trace[$0]) }
        lines += vars.keys.sorted().map { ("vars.\($0)", vars[$0]) }
        lines += [("when", trace["when"]), ("stopped at", trace["stoppedAt"]), ("params", report["params"]),
                  ("depends on", report["dependencies"]), ("key", report["key"]), ("action", report["action"]),
                  ("diagnostics", .int(diagnostics.count))]
        let width = max(14, 1 + (lines.map(\.0.count).max() ?? 0))
        var out = ""
        for case (let label, let value?) in lines {
            out += label.padding(toLength: width, withPad: " ", startingAt: 0) + (value.stringValue ?? value.canonicalText()) + "\n"
        }
        for diagnostic in diagnostics { out += RenderText.line(diagnostic) }
        if let resolved = report["resolved"] { out += "resolved\n" + resolved.canonicalText(indent: 2) + "\n" }
        if let written = report["written"] { out += "written\n" + written.canonicalText(indent: 2) + "\n" }
        return out
    }
}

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

private extension RenderNode {
    /// What the widget `id` drew: a `switch` is its case, `<id>/=<case>`.
    func drawn(by id: String) -> RenderNode? {
        if self.id == id || self.id.hasPrefix(id + "/=") { return self }
        for child in children {
            if let found = child.drawn(by: id) { return found }
        }
        return nil
    }
}
