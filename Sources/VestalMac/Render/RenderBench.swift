#if os(macOS)
import AppKit
import Foundation
import QuartzCore
import SwiftUI
import VestalCore

// MARK: - Headless render benchmark (`vestal bench-render`)
//
//   vestal bench-render --config <path> --data <dir> [--seconds <n>] [--at <time>]
//                       [--size <w>x<h>] [--view <name>] [--poll <n>] [--other <dir>] [--realtime] [--verify]
//   vestal bench-render --steps --config <path> --data <dir> [--at <time>] [--size <w>x<h>] [--view <name>]
//
// What a shown dashboard does every second, with nothing on screen: the session
// renders the `now` tick (as the engine's queue does), the engine's diff
// turns it into a patch, the store applies it, and SwiftUI updates and lays
// out the dashboard in a window that is never shown (without one, SwiftUI
// does not draw what it animates). The ticks run back to back with the clock
// moved a second each (`--realtime`: one a second, on the run loop). Prints
// the CPU time per tick of each step, the layout calls per tick and the
// node ids the first patch replaces. `--poll <n>`: every n ticks, every
// source the view reads is fetched again with the same data (what the
// runtime's polls mostly bring), or with `--other <dir>` with that folder's
// and the first one's in turn, so rows come, go and change places. A patch
// the store refuses is answered as the app does, with the whole model.
// `theme.background` is not drawn: the numbers are those of
// `background: "none"`.
//
// `--verify` checks that each tick's model is the one a whole render gives
// (what the tick replays is still true). Each tick also lengthens some texts
// (sizes change deep in the tree) and recolors others and some icons, also in
// the key help, which is open as a popup. A node that stays must keep its
// view. After each poll and at the end, once the rows have moved, every node's
// frame and the picture must be those of a fresh render: no view and no layout
// cache is stale. It prints no times. Exit 1 when anything differs.
//
// `--steps` times what a person waits for instead of ticks: a whole model,
// the key help opening as a popup, and the next page and back, from the change
// to a finished layout. Drawing it comes on top.

public enum RenderBench {
    static let usage = """
    usage: vestal bench-render --config <path> --data <dir> [--seconds <n>] [--at <time>] [--size <w>x<h>]
                               [--view <name>] [--poll <n>] [--other <dir>] [--realtime] [--verify]
           vestal bench-render --steps --config <path> --data <dir> [--at <time>] [--size <w>x<h>] [--view <name>]
    """

    static func fail(_ message: String) -> Int32 {
        FileHandle.standardError.write(Data("vestal bench-render: \(message)\n".utf8))
        return 2
    }

    public static func run(_ arguments: [String]) -> Int32 {
        var rest: [String] = []
        var seconds = 20
        var width = 1512.0, height = 982.0
        var realtime = false
        var verify = false
        var steps = false
        var churn = 0
        var folder: String?
        var i = 0
        func value() -> String? {
            i += 1
            return i < arguments.count ? arguments[i] : nil
        }
        while i < arguments.count {
            let argument = arguments[i]
            switch argument {
            case "--seconds":
                guard let v = value().flatMap(Int.init), v > 0 else { return fail("--seconds takes a count\n\(usage)") }
                seconds = v
            case "--size":
                let parts = value()?.split(separator: "x").compactMap { Double($0) } ?? []
                guard parts.count == 2, parts.allSatisfy({ $0 >= 1 }) else { return fail("--size takes <w>x<h>\n\(usage)") }
                width = parts[0]; height = parts[1]
            case "--realtime":
                realtime = true
            case "--verify":
                verify = true
            case "--steps":
                steps = true
            case "--poll":
                guard let v = value().flatMap(Int.init), v >= 0 else { return fail("--poll takes a count of seconds\n\(usage)") }
                churn = v
            case "--other":
                guard let v = value() else { return fail("--other takes a folder\n\(usage)") }
                folder = v
            case "--config", "--data", "--at", "--view":
                guard let v = value() else { return fail("\(argument) needs a value\n\(usage)") }
                rest += [argument, v]
            default:
                return fail("unknown argument '\(argument)'\n\(usage)")
            }
            i += 1
        }
        guard rest.contains("--data") else { return fail("give the fixtures with --data\n\(usage)") }
        let options: RenderCommands.Options
        do { options = try RenderCommands.parse(rest) } catch { return fail("\(error)\n\(usage)") }
        func prepare(_ change: (inout RenderCommands.Options) -> Void = { _ in }) -> Result<RenderCommands.Prepared, RenderCommands.Failure> {
            var options = options
            change(&options)
            return RenderCommands.prepare(options, local: true, platform: VestalApp.sourcePlatform,
                                          client: { try IPCClient.send($0) })
        }
        let prepared: RenderCommands.Prepared
        switch prepare() {
        case .failure(let failure):
            FileHandle.standardError.write(Data(failure.output.stderr.utf8))
            return failure.output.status
        case .success(let p):
            prepared = p
        }
        guard let session = prepared.session, var data = prepared.data else { return fail("no local session") }
        let help = try? prepare({ $0.press = ["?"] }).get().snapshot
        if steps || verify, help?.popup == nil { return fail("the key help did not open") }
        if steps, let help {
            guard let next = try? prepare({ $0.press = ["right"] }).get().snapshot, next.view != prepared.snapshot.view else {
                return fail("--steps needs a view with a page to its right")
            }
            MainActor.assumeIsolated { timeSteps(prepared.snapshot, help: help, next: next, width: width, height: height) }
            return 0
        }
        var other = data
        if let folder {
            guard let read = try? prepare({ $0.mode = .fixtures(folder) }).get().data else { return fail("--other: no data in \(folder)") }
            other = read
        }

        return MainActor.assumeIsolated {
            let store = RenderStore { _ in }
            /// What `--verify` shows in place of the session's model.
            func dressed(_ snapshot: RenderSnapshot, tick: Int?) -> RenderSnapshot {
                guard verify else { return snapshot }
                var snapshot = snapshot
                snapshot.popup = help?.popup
                if let tick {
                    snapshot.root = reword(snapshot.root, tick: tick)
                    if let node = snapshot.popup?.node { snapshot.popup?.node = reword(node, tick: tick) }
                }
                return snapshot
            }
            var snapshot = dressed(prepared.snapshot, tick: nil)
            store.apply(snapshot)
            let collector = verify ? FrameCollector() : nil
            let window = host(store, collector: collector, width: width, height: height)

            var engine = 0.0, apply = 0.0, layout = 0.0
            var sizes = 0, places = 0, alignments = 0, ops = 0, resyncs = 0
            var firstPatch: [String]?
            var failure: String?
            /// One evaluation, as the engine publishes it and the app applies it.
            @MainActor func evaluate(at moment: Date, changed: Set<String>, tick: Int?) {
                let t0 = cpuSeconds()
                var next = session.render(data: data, now: moment, changed: changed, tick: tick != nil)
                if verify, let tick {
                    // The tick's model is a whole render's.
                    let whole = RenderSession(model: session.model, view: session.view)
                    whole.timeZone = session.timeZone
                    whole.locale = session.locale
                    let fresh = whole.render(data: data, now: moment)
                    if fresh.root != next.root || fresh.popup != next.popup {
                        failure = "the model at tick \(tick) differs from a whole render"
                    }
                }
                next = dressed(next, tick: tick)
                let before = verify ? handles(store) : [:]
                let (model, patch) = RenderEngine.patch(from: snapshot, to: next)
                let t1 = cpuSeconds()
                LayoutCounters.reset()
                snapshot = model
                if let patch {
                    if !store.apply(patch) {
                        // As the app does: the whole model again.
                        resyncs += 1
                        var whole = session.render(data: data, now: moment)
                        whole.seq = model.seq + 1
                        whole = dressed(whole, tick: tick)
                        store.apply(whole)
                        snapshot = whole
                    }
                }
                let t2 = cpuSeconds()
                if verify {
                    let after = handles(store)
                    if let id = before.first(where: { id, handle in after[id].map { $0 !== handle } ?? false })?.key {
                        failure = "the view of \(id) was made again"
                    }
                }
                Self.flush(window)
                let t3 = cpuSeconds()
                engine += t1 - t0; apply += t2 - t1; layout += t3 - t2
                sizes += LayoutCounters.sizes; places += LayoutCounters.places; alignments += LayoutCounters.alignments
                ops += patch?.ops.count ?? 0
                if tick == 1 {
                    firstPatch = (patch?.ops ?? []).map { op in
                        switch op {
                        case .replace(let id, _): return id
                        case .root: return "(root)"
                        case .popup: return "(popup)"
                        case .theme: return "(theme)"
                        case .diagnostics: return "(diagnostics)"
                        case .unknown: return "(unknown)"
                        }
                    }
                }
            }
            var comparisons = 0, frames = 0
            /// What the patches left on screen against a fresh render: how it differs.
            @MainActor func compare(_ collector: FrameCollector, tick: Int) -> String? {
                let freshStore = RenderStore { _ in }, freshCollector = FrameCollector()
                freshStore.apply(snapshot)
                let freshWindow = host(freshStore, collector: freshCollector, width: width, height: height)
                let screen = CGRect(x: 0, y: 0, width: width, height: height)
                let fresh = freshCollector.frames(of: freshStore, window: screen)
                comparisons += 1
                frames = fresh.count
                // The row animation takes 0.3 s, and longer on a busy machine.
                let limit = CACurrentMediaTime() + 3
                var pause = 0.4
                while true {
                    idle(until: CACurrentMediaTime() + pause)
                    flush(window)
                    let patched = collector.frames(of: store, window: screen)
                    let same = patched == fresh
                    if same, picture(window) == picture(freshWindow) { return nil }
                    pause = 0.1
                    guard CACurrentMediaTime() >= limit else { continue }
                    if same { return "tick \(tick): the frames are the same, the picture is not" }
                    let differ = zip(patched, fresh).filter { $0 != $1 }
                    return "tick \(tick): \(patched.count) frames patched, \(fresh.count) fresh, \(differ.count) differ"
                        + differ.prefix(10).map { "\n  \($0)\n  \($1)" }.joined()
                }
            }
            let start = cpuSeconds(), wallStart = CACurrentMediaTime()
            for tick in 1...seconds {
                if realtime {
                    idle(until: wallStart + Double(tick))
                }
                let moment = prepared.now.addingTimeInterval(Double(tick))
                // Half a second before the tick, a poll of every source.
                let polled = churn > 0 && tick % churn == 0
                if polled {
                    swap(&data, &other)
                    evaluate(at: moment.addingTimeInterval(-0.5), changed: session.sourcesRead, tick: nil)
                }
                evaluate(at: moment, changed: [], tick: tick)
                if failure == nil, let collector, polled || tick == seconds { failure = compare(collector, tick: tick) }
                if let failure {
                    print("verify: FAILED: \(failure)")
                    return 1
                }
            }
            if verify {
                print("verify: \(comparisons) times the same frames and picture as a fresh render, the last with \(frames) frames")
                return 0
            }
            let total = cpuSeconds() - start, wall = CACurrentMediaTime() - wallStart
            let n = Double(seconds)
            func ms(_ seconds: Double) -> String { String(format: "%.3f ms", seconds / n * 1000) }
            print("ticks: \(seconds)\(realtime ? " (realtime)" : "")")
            print("per tick: engine \(ms(engine)), apply \(ms(apply)), swiftui+layout \(ms(layout)), total \(ms(total))")
            print(String(format: "layout calls per tick: sizeThatFits %.1f, placeSubviews %.1f, alignment %.1f",
                         Double(sizes) / n, Double(places) / n, Double(alignments) / n))
            print(String(format: "patch ops per tick: %.2f", Double(ops) / n) + ", whole models resent: \(resyncs)")
            print("first tick replaces: \((firstPatch ?? []).joined(separator: ", "))")
            if realtime { print(String(format: "CPU: %.2f%% of one core", total / wall * 100)) }
            return 0
        }
    }

    @MainActor
    private static func timeSteps(_ snapshot: RenderSnapshot, help: RenderSnapshot, next: RenderSnapshot,
                                  width: Double, height: Double) {
        let store = RenderStore { _ in }
        store.apply(snapshot)
        let window = host(store, collector: nil, width: width, height: height)
        store.pagesLive = true
        guard let popup = RenderEngine.patch(from: snapshot, to: help).1 else { return }
        let changes: [(name: String, apply: () -> Void)] = [
            ("nothing", {}),
            ("whole model", { store.apply(snapshot) }),
            ("popup", { store.apply(popup) }),
            ("popup closed", { store.apply(snapshot) }),
            ("next page", { store.apply(next) }),
            ("page back", { store.apply(snapshot) }),
        ]
        let rounds = 5
        var times = [[Double]](repeating: [], count: changes.count)
        for _ in 1...rounds {
            for (i, change) in changes.enumerated() {
                // The last change's animation is over.
                idle(until: CACurrentMediaTime() + 0.4)
                let start = CACurrentMediaTime()
                change.apply()
                flush(window)
                times[i].append((CACurrentMediaTime() - start) * 1000)
            }
        }
        for (change, ms) in zip(changes, times.map { $0.sorted() }) {
            print(change.name + String(format: ": %.1f ms (%.1f to %.1f)", ms[rounds / 2], ms[0], ms[rounds - 1]))
        }
    }

    /// The store's handles by node id, the first of each.
    @MainActor
    private static func handles(_ store: RenderStore) -> [String: NodeHandle] {
        func all(_ handle: NodeHandle) -> [NodeHandle] { [handle] + handle.children.flatMap { all($0) } }
        return Dictionary([store.root, store.popup?.handle].compactMap { $0 }.flatMap { all($0) }.map { ($0.node.id, $0) },
                          uniquingKeysWith: { first, _ in first })
    }

    /// Runs the run loop, with its timers and animations, until `due`.
    private static func idle(until due: Double) {
        while CACurrentMediaTime() < due {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: due - CACurrentMediaTime()))
        }
    }

    /// The model as the app hosts it, with no background, in a window that is
    /// never shown.
    @MainActor
    private static func host(_ store: RenderStore, collector: FrameCollector?, width: Double, height: Double) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: RenderStageView(store: store)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .environment(\.renderFrames, collector))
        flush(window)
        return window
    }

    /// The transaction SwiftUI schedules for a change, then layout.
    @MainActor
    private static func flush(_ window: NSWindow) {
        CFRunLoopRunInMode(.defaultMode, 0, true)
        window.contentView!.layoutSubtreeIfNeeded()
    }

    @MainActor
    private static func picture(_ window: NSWindow) -> Data? {
        let view = window.contentView!
        let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap.tiffRepresentation
    }

    /// `node` with some texts (not mono ones) longer, and other texts and some
    /// icons in another color, depending on the tick.
    static func reword(_ node: RenderNode, tick: Int) -> RenderNode {
        var node = node
        let turn = (node.id.utf8.reduce(0) { ($0 &* 31 &+ Int($1)) & 0xffff } + tick) % 3
        switch node.content {
        case .text(var text) where turn == 0 && text.font != "mono":
            text.text += String(repeating: "W", count: (tick / 3) % 4)
            node.content = .text(text)
        case .text(var text) where turn == 1:
            text.color = "bad"
            node.content = .text(text)
        case .icon(var icon) where turn == 1:
            icon.color = "bad"
            node.content = .icon(icon)
        default:
            break
        }
        if !node.children.isEmpty { node.children = node.children.map { reword($0, tick: tick) } }
        return node
    }

    static func cpuSeconds() -> Double {
        var u = rusage()
        getrusage(RUSAGE_SELF, &u)
        func s(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return s(u.ru_utime) + s(u.ru_stime)
    }
}
#endif
