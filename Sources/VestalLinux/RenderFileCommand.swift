#if os(Linux)
import CGtk4
import Foundation
import VestalCore

// MARK: - vestal render-file
//
// The GTK UI's development tool: draws a render-model file on screen, or to
// files, as `vestal screenshot` does with it when no dashboard runs.
//
//   vestal render-file <model.json> [--patch <patch.json>]... [--interval <s>]
//                      [--screenshot <out.png>] [--frames <out.json>]
//                      [--exit-after <s>] [--hidden] [--at <time>]
//                      [--background-time <s>]
//
// The model is a snapshot message or a bare node (drawn with the default
// theme). Each `--patch`, a patch or another snapshot, is applied
// `--interval` seconds (default 1) after the previous step. A patch that
// fails is answered with the next snapshot, as a core would; without one it
// is an error. `--screenshot` draws the model to a PNG and `--frames` writes
// every node's frame, without showing anything (`LinuxDashboard.capture`);
// with patches the dashboard is shown and drawn as it is one interval after
// the last. Then it exits unless `--exit-after` says when. The PNG has the
// background at `--background-time` seconds (14).
//
// Clicks and keys print as the `{"cmd": …}` lines a core would receive.
// Standing in for the core, it hides on `escape`; other input has no effect
// without a core. SIGUSR1 toggles the dashboard, so hidden-state
// CPU can be measured; SIGINT and SIGTERM quit.

public enum RenderFileCommand {
    static let usage = """
    usage: vestal render-file <model.json> [--patch <patch.json>]... [--interval <seconds>]
                              [--screenshot <out.png>] [--frames <out.json>] [--exit-after <seconds>] [--hidden] [--at <time>]
                              [--background-time <seconds>]
    """

    struct Options {
        var model = ""
        var patches: [String] = []
        var interval = 1.0
        var screenshot: String?
        var frames: String?
        var exitAfter: Double?
        var hidden = false
        /// The moment clock faces and the `sky` show (default: now).
        var at: Date?
        var backgroundTime = Backgrounds.Uniforms.stillTime
        /// Draws to files, not on screen.
        var captures: Bool { screenshot != nil || frames != nil }
    }

    static func parse(_ arguments: [String]) -> Options? {
        var o = Options()
        var i = 0
        func value() -> String? {
            i += 1
            return i < arguments.count ? arguments[i] : nil
        }
        while i < arguments.count {
            switch arguments[i] {
            case "--patch": guard let v = value() else { return nil }; o.patches.append(v)
            case "--interval": guard let v = seconds(value()) else { return nil }; o.interval = v
            case "--screenshot": guard let v = value() else { return nil }; o.screenshot = v
            case "--frames": guard let v = value() else { return nil }; o.frames = v
            case "--exit-after": guard let v = seconds(value()) else { return nil }; o.exitAfter = v
            case "--hidden": o.hidden = true
            case "--at": guard let v = value().flatMap(RenderCommands.parseTime) else { return nil }; o.at = v
            case "--background-time":
                guard let v = value().flatMap(ScreenshotCommand.backgroundTime) else { return nil }
                o.backgroundTime = v
            case let arg where arg.hasPrefix("-"): return nil
            case let arg:
                guard o.model.isEmpty else { return nil }
                o.model = arg
            }
            i += 1
        }
        return o.model.isEmpty ? nil : o
    }

    /// A duration option: 0 up to a day.
    static func seconds(_ text: String?) -> Double? {
        guard let v = text.flatMap(Double.init), v.isFinite, v >= 0, v <= 86_400 else { return nil }
        return v
    }

    static func milliseconds(_ seconds: Double) -> UInt32 {
        UInt32(min(max(0, seconds * 1000), Double(UInt32.max)))
    }

    static func fail(_ message: String, status: Int32 = 1) -> Int32 {
        FileHandle.standardError.write(Data("vestal render-file: \(message)\n".utf8))
        return status
    }

    public static func run(_ arguments: [String]) -> Int32 {
        guard let options = parse(arguments) else { return fail("bad arguments\n" + usage, status: 2) }
        // `vestal screenshot` waits for this process. When it is stopped, so is
        // the drawing, even one that hangs on the compositor (so not SIGTERM,
        // which waits for the main loop).
        if options.captures { vestal_end_with_parent() }
        let snapshot: RenderSnapshot
        var updates: [RenderUpdate]
        do {
            snapshot = try RenderFile.loadModel(options.model)
            updates = try options.patches.map {
                if let snapshot = try? RenderFile.load(RenderSnapshot.self, $0) { return .snapshot(snapshot) }
                return .patch(try RenderFile.load(RenderPatch.self, $0))
            }
        } catch {
            return fail("\(error)")
        }
        if !snapshot.root.duplicateIds.isEmpty {
            FileHandle.standardError.write(Data("vestal render-file: duplicate ids \(snapshot.root.duplicateIds)\n".utf8))
        }
        RenderClock.override = options.at ?? (options.captures ? Date() : nil)
        do { try LinuxDashboard.initialize() } catch { return fail("\(error)") }

        var status: Int32 = 0
        var dashboard: LinuxDashboard!
        dashboard = LinuxDashboard { input in
            // What the core would receive.
            if let line = try? RenderJSON.encoder.encode(input) {
                FileHandle.standardOutput.write(line + Data("\n".utf8))
            }
            if input == .key("escape") { dashboard?.setVisible(false) }
        }
        dashboard.apply(snapshot)
        dashboard.setVisible(!options.hidden && (!options.captures || !updates.isEmpty), animated: true)

        // SIGUSR1 toggles; SIGINT and SIGTERM quit.
        let toggle: GSourceFunc = { data in
            let ui = Box<() -> LinuxDashboard?>.from(data)()
            ui?.setVisible(!(ui?.isVisible ?? true))
            return 1
        }
        let weakUI: () -> LinuxDashboard? = { [weak dashboard] in dashboard }
        g_unix_signal_add_full(G_PRIORITY_DEFAULT, SIGUSR1, toggle, Box(weakUI).retained(), releaseBox)
        let quit: GSourceFunc = { _ in MainLoop.quit(); return 0 }
        g_unix_signal_add_full(G_PRIORITY_DEFAULT, SIGINT, quit, nil, nil)
        g_unix_signal_add_full(G_PRIORITY_DEFAULT, SIGTERM, quit, nil, nil)

        func applyNext() {
            guard !updates.isEmpty else { return }
            switch updates.removeFirst() {
            case .snapshot(let snapshot):
                dashboard.apply(snapshot)
            case .patch(let patch) where !dashboard.apply(patch):
                updates = Array(updates.drop { if case .snapshot = $0 { false } else { true } })
                if updates.isEmpty {
                    status = fail("the patch with seq \(patch.seq) and base \(patch.base) does not apply, and no snapshot follows")
                }
                applyNext()
            default:
                break
            }
        }
        var delay = 0.0
        for _ in updates {
            delay += options.interval
            afterMilliseconds(milliseconds(delay), applyNext)
        }
        if !updates.isEmpty { delay += options.interval }
        if options.captures {
            afterMilliseconds(milliseconds(delay)) {
                // No model: what the patches made, not drawn anew.
                dashboard.capture(model: nil, png: options.screenshot, backgroundTime: options.backgroundTime) { result in
                    do {
                        let capture = try result.get()
                        if let path = options.frames { try RenderFile.writeFrames(capture.frames, to: path) }
                    } catch {
                        status = fail("\(error)")
                    }
                    if options.exitAfter == nil { MainLoop.quit() }
                }
            }
        }
        if let seconds = options.exitAfter {
            afterMilliseconds(milliseconds(seconds)) { MainLoop.quit() }
        }
        MainLoop.run()
        withExtendedLifetime(dashboard) {}
        return status
    }
}
#endif
