import Dispatch
import Foundation

// MARK: - The live render engine
//
// Follows the runtime and keeps the render model current for an in-process
// UI (the macOS dashboard, the GTK UI) and, later, socket subscribers:
//
//   let engine = RenderEngine(runtime: runtime, loaded: loaded)
//   engine.observe { update in ... }   // .snapshot, .patch, .visibility, .effect
//   engine.setVisible(true)            // evaluates, sends a snapshot
//   engine.handle(.invoke(id: "main/systems/1/@nas"))
//   engine.handle(.key("h"))
//
// While hidden nothing is evaluated. On show the whole view is evaluated
// and a snapshot is sent; after that a source change re-evaluates only the
// root widgets that read it, and a 1 s tick aligned to the second those
// that call `now`; the difference goes out as a patch. Evaluation
// runs on a serial queue, never on the main actor, which never waits for
// it, so a slow or failing expression can't stall the UI (each one is
// limited to 50 ms, a source's transform to 250 ms). One evaluation runs at
// a time: what changes meanwhile is taken together by the next. Updates are
// delivered on the main actor.
//
// Actions: `popup`, `close` and `view` change the model. `hide` and Escape
// call `onHide` (the resident hides, which calls `setVisible(false)`).
// `copy` goes to the UI as an effect (with no UI observing, to the
// handler's clipboard fallback). `run`, `open`, `refresh`, `media` and
// `audio` go to the `actions` handler; `RenderActionRunner` is the default.
//
// Optimistic updates: a `run` action's `optimistic` expression, a
// play/pause and a mute or volume step replace their source's data at once.
// The replacement stays until a fetch that started after the action took
// effect (the original rule: a poll that began before the click can't undo it):
// the click for `media` and `audio`, the exit of the last command still
// running for `run` (the handler reports it with `actionFinished`).

public enum RenderUpdate: Sendable {
    case snapshot(RenderSnapshot)
    case patch(RenderPatch)
    case visibility(visible: Bool, view: String)
    case effect(RenderEffect)
}

public struct RenderObservation: Hashable, Sendable {
    fileprivate let id: Int
}

@MainActor
public final class RenderEngine {
    /// The latest model sent (nil before the first show).
    public private(set) var snapshot: RenderSnapshot?
    public private(set) var isVisible = false

    /// Keep evaluating while hidden (a `whileHidden` subscriber, a
    /// debugging aid): updates keep coming, with `visible: false`.
    public var evaluatesWhileHidden = false {
        didSet {
            guard evaluatesWhileHidden != oldValue, !isVisible else { return }
            if evaluatesWhileHidden {
                fullPending = true
                schedule()
            } else {
                tick?.cancel()
                tick = nil
            }
        }
    }

    /// Whether the model is kept current.
    private var isEvaluating: Bool { isVisible || evaluatesWhileHidden }
    public var view: String { currentView }

    /// Runs `run`, `open`, `refresh`, `media` and `audio` (nil: ignored).
    public var actions: RenderActionHandler?
    /// Called for `hide` actions and Escape without a popup: the host hides
    /// the dashboard (and calls `setVisible(false)`).
    public var onHide: (@MainActor () -> Void)?

    private let runtime: AppRuntime
    private var loaded: LoadedConfig
    private var model: RenderConfigModel
    /// The view on screen; the runtime fetches visible-only sources for it.
    private var currentView: String {
        didSet { if currentView != oldValue { runtime.setView(currentView) } }
    }
    let queue = DispatchQueue(label: "vestal.render", qos: .userInitiated)
    /// Lives on `queue`.
    private let worker: Worker
    private var observers: [(id: Int, handler: @MainActor (RenderUpdate) -> Void)] = []
    private var lastObserverID = 0
    private var runtimeObservation: RuntimeObservation?
    /// The image cache's observer: a fetched picture renders its widget again.
    private var imageObserver: Int?
    private var tick: Task<Void, Never>?
    private var changed: Set<String> = []
    private var fullPending = false
    private var tickPending = false
    /// Another evaluation is wanted: on the next main-queue turn, or when
    /// the one in flight ends.
    private var scheduled = false
    private var evaluating = false
    /// Invalidates results and view requests queued before a config reload.
    private var generation = 0
    /// Counts `show(view:)` calls, so that an older view from the queue
    /// doesn't replace the one asked for since.
    private var showRevision = 0
    /// The view asked for while the queue still evaluates its `enabled`.
    private var pendingView: String?
    private var seq = 0
    /// Send `visibility` after the next snapshot (a show).
    private var announce = false
    /// Sources whose data an optimistic action replaced.
    private var optimistic: [String: Replacement] = [:]
    /// Why the config file is not in effect; nil when it is.
    public var configProblem: String? {
        didSet { if configProblem != oldValue { schedule() } }
    }
    /// Actions that failed: until the dashboard hides after showing them, or
    /// an action of a later click succeeds. Of one click's actions, one that
    /// works doesn't hide that another failed.
    private var failures: [Failure] = []
    /// The number of the click or key whose actions `perform` starts, for
    /// `actionFinished`.
    public private(set) var click = 0
    /// What the line at the top of the view (the last one) and
    /// `diagnostics` report.
    var notices: [RenderDiagnostic] {
        let config = configProblem.map { RenderDiagnostic(field: "config", severity: "error", code: "config-not-loaded", message: $0) }
        return (config.map { [$0] } ?? []) + failures.map(\.diagnostic)
    }
    public var now: () -> Date = Date.init

    public init(runtime: AppRuntime, loaded: LoadedConfig, view: String? = nil) {
        self.runtime = runtime
        self.loaded = loaded
        let model = RenderConfigModel(loaded: loaded)
        self.model = model
        let initial = view.flatMap { model.views[$0] != nil ? $0 : nil } ?? model.defaultView
        currentView = initial
        worker = Worker(session: RenderSession(model: model, view: initial))
        runtime.setView(initial)
        runtimeObservation = runtime.observe { [weak self] name in self?.sourceChanged(name) }
        // A live dashboard fetches the pictures of `image` widgets.
        ImageCache.shared.fetchesRemote = true
        imageObserver = ImageCache.shared.observe { [weak self] key in
            Task { @MainActor [weak self] in self?.imageFetched(key) }
        }
    }

    deinit {
        tick?.cancel()
        if let imageObserver { ImageCache.shared.removeObserver(imageObserver) }
    }

    /// A picture arrived: the widgets that wait for it render again.
    private func imageFetched(_ key: String) {
        changed.insert(ImageCache.sourcePrefix + key)
        guard isEvaluating else { return }
        schedule()
    }

    // MARK: Observing

    @discardableResult
    public func observe(_ handler: @escaping @MainActor (RenderUpdate) -> Void) -> RenderObservation {
        lastObserverID += 1
        observers.append((lastObserverID, handler))
        return RenderObservation(id: lastObserverID)
    }

    public func removeObserver(_ observation: RenderObservation) {
        observers.removeAll { $0.id == observation.id }
    }

    private func send(_ update: RenderUpdate) {
        for observer in observers { observer.handler(update) }
    }

    // MARK: Visibility and views

    /// Shown: evaluate everything and send a snapshot, then visibility.
    /// Hidden: stop evaluating (and the tick), and forget a `show(view:)`
    /// that is still pending. The runtime's visible-only sources follow.
    /// Opens `defaultView` on show unless `show(view:)` named one.
    public func setVisible(_ visible: Bool) {
        if !visible {
            showRevision += 1
            pendingView = nil
            announce = false
        }
        guard visible != isVisible else { return }
        isVisible = visible
        runtime.setVisible(visible)
        if visible {
            fullPending = true
            announce = true
            schedule()
        } else {
            if evaluatesWhileHidden {
                fullPending = true
                schedule()
            } else {
                tick?.cancel()
                tick = nil
            }
            failures.removeAll(where: \.shown)
            queue.async { [worker] in
                worker.session.closePopup()
                worker.session.selected = nil
            }
            send(.visibility(visible: false, view: currentView))
        }
    }

    /// See `RenderConfigModel.unknownView`.
    public func unknownView(_ name: String) -> CLIError? { model.unknownView(name) }

    /// Switches to `view` (and shows the dashboard's content for it).
    public func show(view: String?) {
        let target = view.flatMap { model.views[$0] != nil ? $0 : nil } ?? model.defaultView
        showRevision += 1
        pendingView = nil
        if target != currentView, model.enabledExpressions[target] != nil {
            pendingView = target
            let generation = self.generation, revision = showRevision
            let data = collectData(), now = self.now(), hidden = !isVisible
            // `enabled` may depend on the local time.
            if hidden { NSTimeZone.resetSystemTimeZone() }
            queue.async { [worker, weak self] in
                if hidden { worker.followSystem() }
                let data = data()
                worker.session.refreshEnabled(data: data, now: now, changed: nil, tick: false)
                let enabled = worker.session.isActive(target)
                if enabled { worker.session.setView(target); worker.session.closePopup() }
                Task { @MainActor [weak self] in
                    guard let self, self.generation == generation, self.showRevision == revision else { return }
                    self.pendingView = nil
                    if enabled {
                        self.currentView = target
                        self.fullPending = true
                    }
                    if self.isVisible { self.schedule() } else { self.setVisible(true) }
                }
            }
            return
        }
        if target != currentView {
            currentView = target
            fullPending = true
        }
        // Also when `target` is current: a key press or an expression check
        // still on the queue may have moved the worker.
        queue.async { [worker] in
            guard worker.session.view != target else { return }
            worker.session.setView(target)
            worker.session.closePopup()
        }
        if isVisible { schedule() } else { setVisible(true) }
    }

    /// A new config (reload): same visibility, the model rebuilt. A pending
    /// `show(view:)` starts over with it.
    public func apply(_ fresh: LoadedConfig) {
        generation += 1
        showRevision += 1
        loaded = fresh
        model = RenderConfigModel(loaded: fresh)
        if model.views[currentView] == nil { currentView = model.defaultView }
        let model = self.model, view = currentView
        queue.async { [worker] in worker.session = RenderSession(model: model, view: view) }
        fullPending = true
        if isEvaluating { schedule() }
        if let pendingView { show(view: pendingView) }
    }

    // MARK: Input

    /// A message from the UI.
    public func handle(_ input: RenderInput) {
        switch input {
        case .invoke(let id): invoke(id: id)
        case .key(let key, let isRepeat): self.key(key, isRepeat: isRepeat)
        case .hide: onHide?()
        case .view(let name): show(view: name)
        case .page(let step): page(step: step)
        case .snapshot:
            fullPending = true
            schedule()
        }
    }

    /// Goes `step` pages on or back (a swipe).
    public func page(step: Int) {
        interact { session, _, _ in session.page(step: step) }
    }

    public func invoke(id: String) {
        interact { session, data, now in session.invoke(id, data: data, now: now) }
    }

    /// `bound` gets whether the key is bound to anything, before its action runs.
    public func key(_ key: String, isRepeat: Bool = false, bound: (@MainActor @Sendable (Bool) -> Void)? = nil) {
        interact { session, data, now in
            if let bound {
                let isBound = session.binding(for: key) != nil
                Task { @MainActor in bound(isBound) }
            }
            return session.key(key, isRepeat: isRepeat, data: data, now: now)
        }
    }

    /// Also while a `show(view:)` is pending: its view is ahead on the queue.
    private func interact(_ body: @escaping (RenderSession, RenderData, Date) -> [RenderActionEffect]) {
        guard isVisible || pendingView != nil else { return }
        let data = collectData()
        let now = self.now()
        let generation = self.generation, revision = showRevision
        queue.async { [worker, weak self] in
            let data = data()
            let effects = body(worker.session, data, now)
            let view = worker.session.view
            Task { @MainActor [weak self] in
                guard let self, self.generation == generation else { return }
                if self.showRevision == revision { self.currentView = view }
                self.perform(effects)
            }
        }
    }

    private func perform(_ effects: [RenderActionEffect]) {
        click += 1
        for effect in effects {
            switch effect {
            case .changed, .selected:
                schedule() // the session draws what is new; another view goes out whole
            case .hide:
                onHide?()
            case .copy(let text):
                // The UI owns the clipboard; without one, the handler's fallback.
                if observers.isEmpty { actions?.perform(effect, engine: self) } else { send(.effect(.copy(text))) }
            case .run(_, _, _, _, let optimistic, let source), .request(_, _, let optimistic, let source):
                if let optimistic, let source {
                    replace(source, .transformed(optimistic))
                    self.optimistic[source]?.runs += 1
                }
                actions?.perform(effect, engine: self)
            case .media(let command, let source):
                if command == "playPause", let source { edit(source, Self.optimisticPlayPause) }
                actions?.perform(effect, engine: self)
            case .audio(let command, let source):
                if let source { edit(source) { Self.optimisticAudio($0, command) } }
                actions?.perform(effect, engine: self)
            default:
                actions?.perform(effect, engine: self)
            }
        }
    }

    // MARK: Optimistic updates

    private struct Replacement {
        enum Contents {
            /// As fetched: the source's `transform` still applies.
            case raw(Data)
            /// As widgets see it.
            case transformed(JQValue)
        }

        var contents: Contents
        /// The last start (`AppRuntime.lastStart`) from before the action took
        /// effect: data from a later one replaces this, once no run is left.
        var since: Int
        /// Commands still running that replaced this source's data.
        var runs = 0
    }

    private func replace(_ source: String, _ contents: Replacement.Contents) {
        optimistic[source] = Replacement(contents: contents, since: runtime.lastStart, runs: optimistic[source]?.runs ?? 0)
        changed.insert(source)
        schedule()
    }

    /// Replaces `source`'s data (an earlier replacement first) with what
    /// `change` makes of it, if anything.
    private func edit(_ source: String, _ change: (AnyJSON) -> AnyJSON?) {
        if case .transformed(let value)? = optimistic[source]?.contents {
            let json = value.anyJSON
            if let changed = change(json), changed != json { replace(source, .transformed(JQValue(changed))) }
            return
        }
        var data = runtime.snapshot(source)?.data
        if case .raw(let replaced)? = optimistic[source]?.contents { data = replaced }
        guard let json = data.flatMap(AnyJSON.decode), let changed = change(json), changed != json else { return }
        replace(source, .raw(changed.canonicalData()))
    }

    /// A `media` reading with `state` flipped between playing and paused.
    public static func optimisticPlayPause(_ media: AnyJSON) -> AnyJSON? {
        guard var object = media.objectValue else { return nil }
        switch object["state"]?.stringValue {
        case "playing": object["state"] = .string("paused")
        case "paused": object["state"] = .string("playing")
        default: return nil
        }
        return .object(object)
    }

    /// A `system` reading with its `audio` muted or unmuted, or its volume
    /// a step (5) up or down.
    public static func optimisticAudio(_ system: AnyJSON, _ command: String) -> AnyJSON? {
        guard var object = system.objectValue, var audio = object["audio"]?.objectValue else { return nil }
        switch command {
        case "toggleMute":
            guard case .bool(let muted)? = audio["muted"] else { return nil }
            audio["muted"] = .bool(!muted)
        case "volumeUp", "volumeDown":
            let level: Int
            switch audio["volume"] {
            case .int(let v)?: level = v
            case .double(let v)?: level = Int(exactly: v.rounded()) ?? 0
            default: return nil
            }
            audio["volume"] = .int(max(0, min(100, level + (command == "volumeUp" ? 5 : -5))))
        default:
            return nil
        }
        object["audio"] = .object(audio)
        return .object(object)
    }

    private final class Failure: Sendable {
        let click: Int
        let diagnostic: RenderDiagnostic
        @MainActor var shown = false

        init(click: Int, diagnostic: RenderDiagnostic) {
            self.click = click
            self.diagnostic = diagnostic
        }
    }

    /// From the actions handler: an action of `click` ended (`error` says why
    /// it failed). When it was the source's last `run`, its optimistic data
    /// stays only until the next fetch. A failure is logged, shown (`notices`)
    /// and sent to the UI as a `notify` effect.
    public func actionFinished(_ effect: RenderActionEffect, click: Int, error: String?) {
        switch effect {
        case .run(_, _, _, _, .some, let source?), .request(_, _, .some, let source?):
            optimistic[source]?.runs -= 1
            optimistic[source]?.since = runtime.lastStart
        default: break
        }
        guard let raw = error else {
            if failures.contains(where: { $0.click < click }) {
                failures.removeAll { $0.click < click }
                schedule()
            }
            return
        }
        let scrubbed = runtime.scrub(raw)
        let error = scrubbed.count > 300 ? scrubbed.prefix(300) + "..." : scrubbed
        vestalLog("action: \(error)")
        failures.append(Failure(click: click, diagnostic: RenderDiagnostic(
            id: nil, field: "action", severity: "error", code: "action-failed", message: error)))
        if failures.count > 5 { failures.removeFirst(failures.count - 5) }
        send(.effect(.notify(level: "error", text: error)))
        schedule()
    }

    /// For action handlers: sends a `request`.
    func send(_ request: RequestAction) async throws { try await runtime.send(request) }

    /// For action handlers: the player a `media` source reads now (the
    /// one `auto` resolved to), else the first one it names.
    public func mediaPlayer(source: String?) -> String? {
        guard let source else { return nil }
        if let data = runtime.snapshot(source)?.data, let player = AnyJSON.decode(data)?.objectValue?["player"]?.stringValue,
           !player.isEmpty {
            return player
        }
        return (runtime.source(source) ?? model.sources[source])?.player?.first
    }

    /// For action handlers: the settings of the `timer` source named `source`
    /// (nil for a name that isn't one).
    public func timerSettings(source: String?) -> TimerSettings? {
        source.flatMap { runtime.source($0) ?? model.sources[$0] }.map { TimerSettings($0) }
    }

    /// For action handlers: fetch these sources now (`*`: all).
    public func refresh(_ names: [String]) {
        for name in names.contains("*") ? runtime.keys : names {
            Task { [runtime] in _ = await runtime.fetchNow(name) }
        }
    }

    // MARK: Updating

    private func sourceChanged(_ name: String) {
        if let replaced = optimistic[name], replaced.runs == 0, runtime.dataNumber(name) > replaced.since {
            optimistic[name] = nil
        }
        changed.insert(name)
        guard isEvaluating else { return }
        schedule()
    }

    /// Coalesces changes into one evaluation, on the next main-queue turn
    /// or after the one in flight.
    private func schedule() {
        guard isEvaluating, !scheduled else { return }
        scheduled = true
        if !evaluating { Task { @MainActor [weak self] in self?.evaluate() } }
    }

    private func evaluate() {
        scheduled = false
        guard isEvaluating else { return }
        let full = fullPending || snapshot == nil
        let changed = self.changed
        let isTick = tickPending
        self.changed = []
        fullPending = false
        tickPending = false
        evaluating = true
        let data = collectData(), notices = self.notices, failures = self.failures
        let now = self.now()
        let generation = self.generation, revision = showRevision
        queue.async { [worker, weak self] in
            if full { worker.followSystem() }
            worker.session.notices = notices
            let data = data()
            let next = worker.session.render(data: data, now: now, changed: full ? nil : changed, tick: isTick)
            let usesNow = worker.session.usesNow
            // A page came or went, or the current view with it: send the whole model.
            let moved = worker.session.viewsChanged
            worker.session.viewsChanged = false
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.generation == generation {
                    // The session leaves a view that is no longer enabled.
                    if self.showRevision == revision { self.currentView = next.view }
                    self.publish(next, full: full || moved, usesNow: usesNow)
                    if self.isVisible { for failure in failures { failure.shown = true } }
                }
                self.evaluating = false
                if self.scheduled { self.evaluate() }
            }
        }
    }

    private func publish(_ fresh: RenderSnapshot, full: Bool, usesNow: Bool) {
        guard isEvaluating else { return }
        var next = fresh
        next.visible = isVisible
        if full || snapshot?.view != next.view {
            // A show, a resync or a view change: the whole model.
            seq += 1
            next.seq = seq
            snapshot = next
            send(.snapshot(next))
            if announce {
                announce = false
                send(.visibility(visible: true, view: next.view))
            }
        } else if let base = snapshot {
            let (model, patch) = Self.patch(from: base, to: next)
            seq = model.seq
            snapshot = model
            if let patch { send(.patch(patch)) }
        }
        scheduleTick(usesNow)
    }

    /// `next` as the model after `previous` (same view), and the patch
    /// from one to the other. Nothing changed: no patch, and `previous`'s
    /// seq, or the next patch would not follow the last one a UI applied
    /// (which would then ask for the whole model again).
    public nonisolated static func patch(from previous: RenderSnapshot, to next: RenderSnapshot) -> (RenderSnapshot, RenderPatch?) {
        var model = next
        let ops = patchOps(from: previous, to: next)
        model.seq = ops.isEmpty ? previous.seq : previous.seq + 1
        return (model, ops.isEmpty ? nil : RenderPatch(seq: model.seq, base: previous.seq, ops: ops))
    }

    /// The ops that turn `previous` into `next` (same view): `replace` for
    /// the subtrees that changed, `root` or `popup` when a diff can't say.
    public nonisolated static func patchOps(from previous: RenderSnapshot, to next: RenderSnapshot) -> [RenderPatchOp] {
        var ops: [RenderPatchOp] = []
        if previous.view != next.view || previous.root.id != next.root.id {
            ops.append(.root(node: next.root, view: next.view))
        } else if let replaced = RenderDiff.ops(from: previous.root, to: next.root) {
            ops += replaced
        } else {
            ops.append(.root(node: next.root, view: next.view))
        }
        if previous.popup != next.popup {
            if let old = previous.popup, let new = next.popup, old.width == new.width,
               let replaced = RenderDiff.ops(from: old.node, to: new.node) {
                ops += replaced
            } else {
                ops.append(.popup(next.popup))
            }
        }
        // A background that reads data (load, weather, album art).
        if previous.theme != next.theme { ops.append(.theme(next.theme)) }
        if previous.diagnostics != next.diagnostics { ops.append(.diagnostics(next.diagnostics)) }
        return ops
    }

    /// The 1 s tick, aligned to the wall-clock second, while something
    /// calls `now`.
    private func scheduleTick(_ needed: Bool) {
        guard needed, isEvaluating else {
            tick?.cancel()
            tick = nil
            return
        }
        guard tick == nil else { return }
        tick = Task { [weak self] in
            while !Task.isCancelled {
                let now = Date().timeIntervalSince1970
                let wait = ceil(now + 0.001) - now
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                self.tickNow()
            }
        }
    }

    func tickNow() {
        tickPending = true
        schedule()
    }

    // MARK: Data

    /// Every source's data now, to be parsed and transformed on the queue.
    private func collectData() -> () -> RenderData {
        var inputs = RenderSources.inputs(runtime: runtime, names: model.sourceNames, definitions: model.sources)
        for i in inputs.indices {
            switch optimistic[inputs[i].name]?.contents {
            case .raw(let data)?: inputs[i].data = data
            case .transformed(let value)?: inputs[i].transformed = value
            case nil: break
            }
        }
        return { [inputs, values = runtime.values, names = model.sourceNames] in values.data(for: inputs, names: names) }
    }

    /// Owns the session, on the engine's queue.
    private final class Worker: @unchecked Sendable {
        var session: RenderSession

        init(session: RenderSession) { self.session = session }

        /// Takes on the system's time zone and locale, before a full render.
        func followSystem() {
            session.locale = SystemLocale.time()
            session.timeZone = .current
        }
    }
}

// MARK: - The runtime's data for a render

public enum RenderSources {
    /// Every source's snapshot, metadata and histories from the running
    /// runtime, raw (on the main actor: cheap, no parsing).
    @MainActor
    public static func inputs(runtime: AppRuntime, names: Set<String>, definitions: [String: SourceConfig]) -> [RenderSourceInput] {
        names.sorted().map { name in
            let snapshot = runtime.snapshot(name)
            var series: [String: [HistorySample]] = [:]
            for (history, values) in runtime.histories.histories(source: name) {
                series[history] = zip(values.times, values.values).map { HistorySample(time: $0, value: $1) }
            }
            return RenderSourceInput(name: name, definition: runtime.source(name) ?? definitions[name],
                                     data: snapshot?.data, meta: runtime.meta(name)?.json,
                                     histories: series)
        }
    }
}

// MARK: - Actions the host carries out

/// Runs the actions that reach outside the model.
@MainActor
public protocol RenderActionHandler: AnyObject {
    func perform(_ effect: RenderActionEffect, engine: RenderEngine)
}

/// The default handler, portable, with the platform's providers:
/// - `run`: through CommandRunner (no shell, `~` expanded, off the main
///   actor, killed after `timeout`, 30 s by default), then the sources in
///   `refreshAfter` are fetched. A launch failure or a non-zero exit goes
///   back to the engine (`actionFinished`), which reports it.
/// - `request`: with the runtime's secrets, then as `run`. Anything but a
///   2xx answer is a failure.
/// - `open`: `open` on macOS, `xdg-open` elsewhere, detached and without a
///   time limit; it may have to start the browser itself.
/// - `copy`, reached only when no UI observes the engine: `wl-copy` on
///   Linux (a UI puts it on its clipboard itself).
/// - `refresh`: through the runtime.
/// - `media`: the source's player (the one `auto` resolved to) through
///   `media` (AppleScript or playerctl).
/// - `audio`: the default output through `audio` (CoreAudio or wpctl).
/// - `timer`: the process's pomodoro timer (`TimerStore`), then the source
///   is fetched.
/// - `toggleTodo`, `toggleHabit`: `TodoChecklist.toggle` or `HabitsFile.mark`,
///   off the main actor, then the source is fetched.
@MainActor
public final class RenderActionRunner: RenderActionHandler {
    public nonisolated static let defaultTimeout: TimeInterval = 30

    public var media: MediaBackend?
    public var audio: AudioProvider?
    /// Runs an argv; tests replace it. The default is CommandRunner.
    public var runCommand: @Sendable ([String], TimeInterval, [String: String]) async throws -> CommandResult
    /// Starts an argv for `open`; tests replace it. The default is CommandRunner.
    public var launch: @Sendable ([String]) async throws -> CommandResult?

    public init(media: MediaBackend? = nil, audio: AudioProvider? = nil) {
        self.media = media
        self.audio = audio
        runCommand = { argv, timeout, env in try await CommandRunner.run(argv, timeout: timeout, environment: env) }
        launch = { try await CommandRunner.launch($0) }
    }

    public func perform(_ effect: RenderActionEffect, engine: RenderEngine) {
        let click = engine.click
        let finished: @MainActor (String?) -> Void = { [weak engine] in
            engine?.actionFinished(effect, click: click, error: $0)
        }
        /// Runs `edit`, of a file, off the main actor; then `source` reads the file again, changed or not.
        func write(_ source: String?, _ edit: @escaping @Sendable () throws -> Void) {
            Task { @MainActor [weak engine] in
                let result = await Task.detached { Result(catching: edit) }.value
                if case .failure(let error) = result { finished("\(error)") } else { finished(nil) }
                if let source { engine?.refresh([source]) }
            }
        }
        switch effect {
        case .run(let argv, let env, let timeout, let refreshAfter, _, _):
            guard let name = argv.first, !name.isEmpty else {
                finished("run: empty command")
                return
            }
            let run = runCommand
            Task { @MainActor [weak engine] in
                var failure: String?
                do {
                    let result = try await run(argv, timeout ?? Self.defaultTimeout, env)
                    // The engine scrubs secret values from it before it is
                    // logged or shown.
                    failure = result.failure(of: name)
                } catch {
                    failure = "\(name): \(error)"
                }
                finished(failure)
                engine?.refresh(refreshAfter)
            }
        case .open(let target):
            // A target that looks like an option is a relative path.
            let operand = target.hasPrefix("-") ? "./" + target : target
            #if os(macOS)
            let argv = ["open", operand]
            #else
            let argv = ["xdg-open", operand]
            #endif
            let launch = self.launch
            Task { @MainActor in
                do {
                    let failure = try await launch(argv)?.failure(of: "\(argv[0]) \(target)")
                    finished(failure)
                } catch {
                    finished("\(argv[0]): \(error)")
                }
            }
        case .request(let request, let refreshAfter, _, _):
            Task { @MainActor [weak engine] in
                var failure: String?
                do { try await engine?.send(request) } catch { failure = "request \(request.source.url ?? ""): \(error)" }
                finished(failure)
                engine?.refresh(refreshAfter)
            }
        case .requestRefused(let reason):
            finished("request: not sent, \(reason)")
        case .openRefused(let target):
            let shown = target.count > 80 ? String(target.prefix(80)) + "..." : target
            finished("open: refused \(AnyJSON.string(shown).canonicalText()), data-derived targets may only be http, https or mailto links")
        case .copy(let text):
            #if os(Linux)
            // wl-copy forks to serve the clipboard; the text is an argument.
            let run = runCommand
            Task { @MainActor in
                do { _ = try await run(["wl-copy", "--", text], 5, [:]) } catch {
                    finished("copy: \(error)")
                }
            }
            #else
            finished("copy: no UI to put the text on the clipboard")
            #endif
        case .refresh(let names):
            engine.refresh(names)
        case .media(let command, let source):
            guard let media, let player = engine.mediaPlayer(source: source) else { return }
            let provider = media.provider(for: player)
            switch command {
            case "playPause": provider.playPause()
            case "next": provider.next()
            case "previous": provider.previous()
            default: finished("media: unknown command \"\(command)\"")
            }
        case .audio(let command, _):
            guard let audio else { return }
            switch command {
            case "toggleMute": audio.toggleMute()
            case "volumeUp": audio.volumeUp()
            case "volumeDown": audio.volumeDown()
            default: finished("audio: unknown command \"\(command)\"")
            }
        case .timer(let command, let source):
            guard TimerStore.commands.contains(command) else {
                finished("timer: unknown command \"\(command)\"")
                return
            }
            TimerStore.shared.apply(command, settings: engine.timerSettings(source: source), at: engine.now())
            if let source { engine.refresh([source]) }
        case .toggleTodo(let path, let line, let match, let hash, let done, let source):
            write(source) { try TodoChecklist.toggle(path: path, line: line, match: match, hash: hash, done: done) }
        case .toggleHabit(let name, let date, let done, let path, let source):
            guard let path else {
                finished("toggleHabit: \(source.map { "\"\($0)\" is not a file source" } ?? "it needs a source")")
                return
            }
            write(source) { try HabitsFile.mark(name, on: date, done: done, path: path) }
        case .hide, .changed, .selected:
            break
        }
    }
}
