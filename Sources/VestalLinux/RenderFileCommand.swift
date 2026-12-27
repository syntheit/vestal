#if os(Linux)
import CGtk4
import Foundation
import VestalCore

// MARK: - vestal render-file
//
// The GTK UI's development entry point: draws a render-model file on screen.
//
//   vestal render-file <model.json> [--patch <patch.json>]... [--interval <s>]
//                      [--screenshot <out.png>] [--frames <out.json>]
//                      [--exit-after <s>] [--hidden] [--at <time>]
//                      [--background-time <s>]
//
// The model is a snapshot message or a bare node (drawn with the default
// theme). Each `--patch` is applied `--interval` seconds (default 1) after
// the previous step. `--screenshot` draws the model to a PNG and `--frames`
// writes every node's frame, once the patches are in, without showing
// anything (`LinuxDashboard.capture`); then it exits unless `--exit-after`
// says when. The PNG has the background at `--background-time` seconds (14).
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

    static func load<T: Decodable>(_ type: T.Type, _ path: String) throws -> T {
        try RenderJSON.decoder.decode(T.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    }

    /// A snapshot, or a bare node wrapped in one.
    static func loadModel(_ path: String) throws -> RenderSnapshot {
        if let snapshot = try? load(RenderSnapshot.self, path), snapshot.type == "snapshot" { return snapshot }
        return RenderSnapshot(root: try load(RenderNode.self, path))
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
        let patches: [RenderPatch]
        do {
            snapshot = try loadModel(options.model)
            patches = try options.patches.map { try load(RenderPatch.self, $0) }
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
        dashboard.setVisible(!options.hidden && !options.captures, animated: true)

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

        var delay = 0.0
        for (n, patch) in patches.enumerated() {
            delay += options.interval
            afterMilliseconds(milliseconds(delay)) {
                if !dashboard.apply(patch) {
                    FileHandle.standardError.write(Data("vestal render-file: patch \(n + 1) (seq \(patch.seq), base \(patch.base)) does not apply; a core would resend the snapshot\n".utf8))
                    status = 1
                }
            }
        }
        if options.captures {
            afterMilliseconds(milliseconds(delay)) {
                // No model: what the patches made, not drawn anew.
                dashboard.capture(model: nil, png: options.screenshot, backgroundTime: options.backgroundTime) { result in
                    do {
                        let capture = try result.get()
                        if let path = options.frames { try NodeFrame.write(capture.frames, to: path) }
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
