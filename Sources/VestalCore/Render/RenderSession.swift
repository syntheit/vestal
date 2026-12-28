import Foundation

// MARK: - Keys

public enum RenderKeyMap {
    /// Bound by the core; a config may not bind them.
    public static let reserved: Set<String> = ["escape", "alt+i"]
    /// `auto` never assigns these (p is privacy, i is info).
    static let autoReserved: Set<Character> = ["i", "p"]

    static let modifierOrder = ["cmd", "ctrl", "alt", "shift"]
    static let modifierAliases = ["super": "cmd", "command": "cmd", "control": "ctrl", "opt": "alt", "option": "alt"]
    static let keyAliases = ["esc": "escape", "return": "enter", "spacebar": "space"]

    /// A key in the form the UIs send: lowercase, modifiers first in the
    /// order cmd, ctrl, alt, shift (`shift+tab`, `cmd+r`, `h`).
    public static func normalize(_ key: String) -> String {
        let parts = key.lowercased().split(separator: "+", omittingEmptySubsequences: false).map {
            String($0).trimmingCharacters(in: .whitespaces)
        }
        guard let last = parts.last, !last.isEmpty else { return key.lowercased() }
        let modifiers = Set(parts.dropLast().map { modifierAliases[$0] ?? $0 })
        let ordered = modifierOrder.filter { modifiers.contains($0) }
        return (ordered + [keyAliases[last] ?? last]).joined(separator: "+")
    }

    /// Widget keys: explicit ones first (the first binding of a key wins),
    /// then `auto` ones in tree order, each taking the first letter of its
    /// hint that is free and not in `taken`, never i or p. Returns key → node id.
    static func assign(_ candidates: [KeyCandidate], taken: Set<String>) -> [String: String] {
        var map: [String: String] = [:]
        for candidate in candidates {
            guard let key = candidate.key, !reserved.contains(key), map[key] == nil else { continue }
            map[key] = candidate.nodeId
        }
        for candidate in candidates where candidate.key == nil {
            for ch in candidate.hint.lowercased() where ch.isLetter && ch.isASCII && !autoReserved.contains(ch) {
                let key = String(ch)
                if map[key] == nil && !taken.contains(key) {
                    map[key] = candidate.nodeId
                    break
                }
            }
        }
        return map
    }
}

// MARK: - Diff

public enum RenderDiff {
    /// `replace` ops that turn `old` into `new`: top-down, a node whose own
    /// fields or ordered child ids differ is replaced whole. Nil when the
    /// roots themselves differ (send a `root` op).
    public static func ops(from old: RenderNode, to new: RenderNode) -> [RenderPatchOp]? {
        guard old.id == new.id else { return nil }
        var ops: [RenderPatchOp] = []
        diff(old, new, into: &ops)
        return ops
    }

    private static func diff(_ old: RenderNode, _ new: RenderNode, into ops: inout [RenderPatchOp]) {
        guard old != new else { return }
        if !sameOwnFields(old, new) || old.children.map(\.id) != new.children.map(\.id) {
            ops.append(.replace(id: new.id, node: new))
            return
        }
        for (a, b) in zip(old.children, new.children) { diff(a, b, into: &ops) }
    }

    /// Everything but `children` and a ring's `center`.
    public static func sameOwnFields(_ a: RenderNode, _ b: RenderNode) -> Bool {
        var x = a, y = b
        x.children = x.children.map { RenderNode(id: $0.id, .spacer(.init())) }
        y.children = y.children.map { RenderNode(id: $0.id, .spacer(.init())) }
        return x == y
    }
}

// MARK: - A rendering session

/// Renders one config's views, keeping each root child's result so a change
/// re-evaluates only the root children that read it, and the `now` tick
/// only those that call `now`. The live engine and `vestal render`
/// both use it. Not thread-safe.
public final class RenderSession {
    public let model: RenderConfigModel
    public private(set) var view: String
    public var timeZone: TimeZone = .current
    public var locale: Locale = SystemLocale.time()
    public var os: String = RenderPass.currentOS

    /// The open popup: its widget (expanded, `{"expr"}` values filled) and width.
    public private(set) var popup: (widget: [String: AnyJSON], width: Double)?
    /// The code given to its templates, which may be complete only once their
    /// parameters are filled in (`RenderPass.color`).
    private(set) var popupCode: Set<String> = []

    private(set) var children: [RenderedChild] = []
    private(set) var popupChild: RenderedChild?
    /// What the library background read from its source, with what it depends on.
    private var background: (params: RenderBackground, child: RenderedChild)?
    private var renderedView: String?
    /// Key → node id of what is drawn (widget keys, popup first).
    public var widgetKeys: [String: String] {
        let configured = Array(model.views[view]?.keys.keys ?? [:].keys) + Array(model.keys.keys) + viewInfos.compactMap(\.key)
        return RenderKeyMap.assign((popupChild?.keys ?? []) + children.flatMap(\.keys),
                                   taken: Set(configured.map(RenderKeyMap.normalize)))
    }
    /// Node id → its key, as last drawn.
    private var boundKeys: [String: String] = [:]
    public private(set) var actions: [String: RenderActionBinding] = [:]
    /// For `vestal explain`: what the next renders do with one widget.
    var tracer: WidgetTracer?
    /// The widgets the last render left out for lack of data, in tree order.
    public var hidden: [HiddenWidget] { rendered.flatMap(\.hidden) }
    /// What the action of the last key or click read.
    var actionReads: Set<String> = []
    /// The node that `up` or `down` picked, gone with its node, the view or
    /// the dashboard.
    var selected: String?

    public init(model: RenderConfigModel, view: String? = nil) {
        self.model = model
        self.view = view.flatMap { model.views[$0] != nil ? $0 : nil } ?? model.defaultView
    }

    /// +1 or -1 when the last change of view went to a later or earlier
    /// page; nil when it had no direction. Reported in the snapshot's
    /// `pages` so a UI knows which way to slide.
    public private(set) var pageDirection: Int?

    // MARK: Enabled views

    /// The last result of each `enabled` expression, with what it read.
    private var enabledStates: [String: (enabled: Bool, child: RenderedChild)] = [:]
    /// The pages or the current view moved in the last render, so a UI
    /// needs the whole model (the patch has no op for `pages`).
    public var viewsChanged = false

    /// Whether `name` is a view that is enabled now. A view whose
    /// `enabled` expression has not been evaluated yet counts as enabled.
    public func isActive(_ name: String) -> Bool {
        model.views[name] != nil && enabledStates[name]?.enabled != false
    }

    /// The model's paging order without the views that are not enabled now.
    public var pageOrder: [String] {
        model.enabledExpressions.isEmpty ? model.pageOrder : model.pageOrder.filter(isActive)
    }

    /// The views as the snapshot lists them, those enabled now.
    public var viewInfos: [RenderViewInfo] {
        model.enabledExpressions.isEmpty ? model.viewInfos : model.infos(of: model.viewNames.filter(isActive))
    }

    /// Evaluates the `enabled` expressions that depend on `changed` (all on
    /// `changed == nil`; those that call `now` on a tick), then leaves a
    /// current view that is no longer enabled.
    func refreshEnabled(data: RenderData, now: Date, changed: Set<String>?, tick: Bool) {
        guard !model.enabledExpressions.isEmpty else { return }
        let before = Set(model.enabledExpressions.keys.filter { !isActive($0) })
        let pass = RenderPass(model: model, data: data, now: now, view: view, timeZone: timeZone, locale: locale, os: os)
        for (name, expression) in model.enabledExpressions.sorted(by: { $0.key < $1.key }) {
            if let old = enabledStates[name]?.child, let changed, !old.dependsOn(changed), !(tick && old.usesNow) { continue }
            enabledStates[name] = pass.renderEnabled(expression, view: name)
        }
        let after = Set(model.enabledExpressions.keys.filter { !isActive($0) })
        if after != before { viewsChanged = true }
        guard !isActive(view) else { return }
        // The current view went away: the nearest enabled page (the one
        // after it first), else the default view, else the first page.
        let order = model.pageOrder
        var target: String?
        if let index = order.firstIndex(of: view) {
            for distance in 1..<max(order.count, 1) {
                if index + distance < order.count, isActive(order[index + distance]) { target = order[index + distance]; break }
                if index - distance >= 0, isActive(order[index - distance]) { target = order[index - distance]; break }
            }
        }
        target = target ?? (isActive(model.defaultView) ? model.defaultView : nil)
            ?? order.first(where: isActive) ?? model.cycleOrder.first(where: isActive)
        guard let target else { return }
        setView(target)
        closePopup()
        viewsChanged = true
    }

    /// Switches to `name`. The direction of the change is `direction`, else
    /// taken from where the two views sit in the paging order.
    public func setView(_ name: String, direction: Int? = nil) {
        guard isActive(name) else { return }
        if name != view {
            if let direction {
                pageDirection = direction
            } else if let from = model.pageOrder.firstIndex(of: view), let to = model.pageOrder.firstIndex(of: name) {
                pageDirection = to > from ? 1 : -1
            } else {
                pageDirection = nil
            }
            selected = nil
        }
        view = name
    }

    /// The open popup when it is one of vestal's own: `vestal.info`,
    /// `vestal.keys` or `vestal.confirm`.
    var builtInPopup: String?

    /// What an action's `confirm` holds, with the pass and the scope of the
    /// click: a yes does what was asked, whatever the row shows by then.
    struct Question {
        var text: String
        /// In words, what a yes does.
        var does: [String]
        var actions: [[String: AnyJSON]]
        var pass: RenderPass
        var scope: RenderPass.Scope
    }

    /// The open question, gone with its popup.
    var asked: Question?

    /// Opens `widget` as the popup, `width` points wide before `theme.scale`
    /// (a fixed size).
    public func openPopup(_ widget: [String: AnyJSON], width: Double) {
        openPopup(widget, width: width, code: [])
    }

    func openPopup(_ widget: [String: AnyJSON], width: Double, code: Set<String>) {
        closePopup()
        popup = (widget, width * model.scale)
        popupCode = code
        // Every popup has the same ids: what was selected in the last one is not selected in this one.
        if selected?.hasPrefix("popup") == true { selected = nil }
    }

    public func closePopup() {
        popup = nil
        popupCode = []
        popupChild = nil
        builtInPopup = nil
        asked = nil
    }

    /// Whether a popup is open that shows something, or may: one not drawn yet.
    /// One without data, or hidden by its `when`, is as good as closed.
    var popupShows: Bool { popup != nil && (popupChild == nil || popupChild?.node != nil) }

    /// Problems from outside the view, all in `diagnostics` and the last one
    /// also at the top of the view.
    var notices: [RenderDiagnostic] = []

    /// The model now. `changed` names the sources whose data changed since
    /// the last render (nil: everything, as on show); `tick` re-evaluates
    /// what calls `now`.
    public func render(data: RenderData, now: Date, changed: Set<String>? = nil, tick: Bool = false) -> RenderSnapshot {
        refreshEnabled(data: data, now: now, changed: changed, tick: tick)
        let pass = RenderPass(model: model, data: data, now: now, view: view, timeZone: timeZone, locale: locale, os: os)
        pass.boundKeys = boundKeys
        pass.tracer = tracer
        let spec = model.views[view] ?? ViewSpec(name: view, json: [:], density: model.density)
        let active = isActive(view)
        let full = changed == nil || renderedView != view || children.count != spec.children.count
        let axis: RenderAxis = spec.layout == "row" ? .h : .v
        if !active {
            children = []
            renderedView = nil
            closePopup()
        } else if full {
            children = spec.children.enumerated().map { pass.renderRootChild($1, index: $0, axis: axis) }
        } else {
            for (index, entry) in spec.children.enumerated() {
                let old = children[index]
                if old.dependsOn(changed ?? []) {
                    children[index] = pass.renderRootChild(entry, index: index, axis: axis)
                } else if tick && old.usesNow {
                    children[index] = Self.ticked(old, pass.renderRootChild(entry, index: index, axis: axis, replay: old.memo))
                }
            }
        }
        if active { renderedView = view }
        if let popup {
            if full || popupChild == nil || popupChild!.dependsOn(changed ?? []) {
                popupChild = pass.renderPopup(popup.widget, code: popupCode)
            } else if tick, let old = popupChild, old.usesNow {
                popupChild = Self.ticked(old, pass.renderPopup(popup.widget, code: popupCode, replay: old.memo))
            }
        }
        var theme = model.theme
        if let spec = model.backgroundSpec, spec.isDynamic {
            if full || background.map({ $0.child.dependsOn(changed ?? []) || tick && $0.child.usesNow }) ?? true {
                background = pass.renderBackground(spec)
            }
            theme.backgroundParams = background?.params
        }

        // Keys and actions: popup first (popup keys first), then the view.
        let assigned = Dictionary(widgetKeys.map { ($1, $0) }, uniquingKeysWith: min)
        if assigned != boundKeys {
            // What shows its key is drawn once more, with the key it has now.
            boundKeys = assigned
            pass.boundKeys = boundKeys
            for (index, entry) in spec.children.enumerated() where active && children[index].readsBoundKey {
                children[index] = pass.renderRootChild(entry, index: index, axis: axis)
            }
            if let popup, popupChild?.readsBoundKey == true {
                popupChild = pass.renderPopup(popup.widget, code: popupCode)
            }
        }
        actions = children.reduce(into: popupChild?.actions ?? [:]) { $0.merge($1.actions) { a, _ in a } }
        if let selected, actions[selected] == nil { self.selected = nil }
        var root = pass.root(spec, children: children, notice: notices.last?.message)
        markSelected(in: &root)

        var diagnostics: [RenderDiagnostic] = []
        for problem in model.palette.problems {
            diagnostics.append(RenderDiagnostic(severity: "warning", code: "unknown-color", message: problem))
        }
        for (source, problem) in data.problems.sorted(by: { $0.key < $1.key }) {
            diagnostics.append(RenderDiagnostic(id: nil, field: source, severity: "error", code: problem.code,
                                                message: "source \(source): \(problem.message)"))
        }
        for child in enabledStates.sorted(by: { $0.key < $1.key }) { diagnostics += child.value.child.diagnostics }
        for child in children { diagnostics += child.diagnostics }
        if let popupChild { diagnostics += popupChild.diagnostics }
        diagnostics += (background?.child.diagnostics ?? []) + notices

        var renderedPopup = popup.flatMap { state in
            popupChild?.node.map { RenderPopup(width: state.width, node: $0) }
        }
        if renderedPopup != nil { markSelected(in: &renderedPopup!.node) }
        return RenderSnapshot(seq: 1, view: view, views: viewInfos,
                              pages: model.renderPages(view: view, direction: pageDirection, order: pageOrder),
                              visible: true, theme: theme, root: root, popup: renderedPopup, diagnostics: diagnostics)
    }

    /// A child rendered again for the tick: what it replayed read the same
    /// sources and key as before.
    private static func ticked(_ old: RenderedChild, _ new: RenderedChild) -> RenderedChild {
        var child = new
        child.sources.formUnion(old.sources)
        child.asksFailures = new.asksFailures || old.asksFailures
        child.readsBoundKey = new.readsBoundKey || old.readsBoundKey
        return child
    }

    /// `render`, then each of `keys` pressed in order, with the sources all
    /// of it takes: those it read. A widget that asks `$sources` for every name
    /// reads them all and may need none, so for it they are those `readers`
    /// knows of.
    func render(data: RenderData, now: Date, pressing keys: [String], readers: TreeReaders) -> (RenderSnapshot, reads: Set<String>) {
        var snapshot = render(data: data, now: now)
        var known = readers.sources(in: view)
        func taken(_ read: Set<String>) -> Set<String> { read.contains("*") ? known : read }
        func drawn() -> Set<String> { rendered.reduce(into: []) { $0.formUnion(taken($1.sources)) } }
        var reads = drawn()
        for key in keys {
            let before = selected
            let effects = self.key(key, data: data, now: now)
            reads.formUnion(taken(actionReads))
            guard effects.contains(.changed) || selected != before else { continue }
            snapshot = render(data: data, now: now)
            known = readers.sources(in: view)
            reads.formUnion(drawn())
        }
        return (snapshot, reads)
    }

    /// Every source read for the last render.
    public var sourcesRead: Set<String> {
        rendered.reduce(into: []) { $0.formUnion($1.sources) }
    }

    /// Whether anything rendered moves with the clock (the 1 s tick is needed).
    public var usesNow: Bool {
        rendered.contains(where: \.usesNow)
    }

    private var rendered: [RenderedChild] {
        children + enabledStates.values.map(\.child) + [popupChild, background?.child].compactMap { $0 }
    }
}
