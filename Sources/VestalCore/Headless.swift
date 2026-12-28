import Foundation

// MARK: - Headless resident app
//
// `vestal daemon --headless` (or VESTAL_HEADLESS=1): the same `Resident` the
// macOS and GTK apps run, with a surface that draws nothing.
// It holds the socket, runs the sources on their schedules (and host health
// while "shown"), keeps the disk cache, reloads on `vestal reload`, SIGHUP and
// config file changes, reports stats in `vestal status`, and quits on
// `vestal quit`, SIGTERM or SIGINT.
//
// `show`, `hide` and `toggle` change the visibility it keeps and reports, and
// say in their reply that there is no window.
//
// With `--draft` the config is a draft (web/preview.mjs): no command source or
// secret runs, claude, codex and media are not read, a click or key only
// changes the view or opens a popup, no picture is fetched, nothing is notified,
// and no fetched data or timer is kept on the disk.
//
// The resident's render engine follows that visibility, so UIs in other
// processes can draw the dashboard over the socket (`vestal subscribe`,
// SubscriptionHub); `ResidentInbox.attach` hands
// the engine to the hub. Nothing is evaluated while hidden.

/// A `ResidentSurface` that draws nothing.
@MainActor
public final class HeadlessSurface: ResidentSurface {
    /// Called by `quit()`, after the reply to `vestal quit` is sent.
    public var onQuit: () -> Void

    public init(onQuit: @escaping () -> Void = {}) {
        self.onQuit = onQuit
    }

    public func show() {}
    public func hide() {}
    public func apply(_ loaded: LoadedConfig) {}
    public func quit() { onQuit() }
    public var notice: String? { "no window (running headless)" }
}

/// What `ResidentApp` takes from the platform.
public struct HeadlessPlatform {
    /// What the built-in source types read (calendar, system, media).
    public var sources: SourcePlatform
    /// Watches the config file; nil watches nothing.
    public var watcher: (@MainActor () -> ConfigWatcher)?
    /// This machine's stats for `vestal status`; nil reports none. Called on
    /// the main actor for each status request.
    public var stats: (@MainActor () -> SystemStatsSample)?
    /// The default output, for `audio` actions; nil ignores them.
    public var audio: AudioProvider?
    /// Says that a phase of the timer is over, or that an event starts soon.
    public var notify: Notifier

    public init(
        sources: SourcePlatform = SourcePlatform(),
        watcher: (@MainActor () -> ConfigWatcher)? = nil,
        stats: (@MainActor () -> SystemStatsSample)? = nil,
        audio: AudioProvider? = nil,
        notify: @escaping Notifier = DesktopNotification.send
    ) {
        self.sources = sources
        self.watcher = watcher
        self.stats = stats
        self.audio = audio
        self.notify = notify
    }
}

public enum HeadlessApp {
    /// Runs the resident app without a window until it quits; does not
    /// return. `server` holds the socket already, and hands its commands to
    /// `ResidentInbox.shared` on the main queue.
    public static func run(hidden: Bool, draft: Bool, server: IPCServer, platform: HeadlessPlatform) -> Never {
        let loaded = ResidentApp.loadConfig()
        vestalLog("running headless; pid \(ProcessInfo.processInfo.processIdentifier), socket \(server.path)")

        // Called from main.swift's top-level code, on the main thread.
        MainActor.assumeIsolated {
            // The render engine runs too, with no UI observing: `vestal show
            // <view>`, `vestal press` and actions work.
            let surface = HeadlessSurface()
            let app = ResidentApp(loaded: loaded, server: server, platform: platform, surface: surface, draft: draft)
            surface.onQuit = app.quit
            // No UI in this process takes a `copy`: without a subscribed UI
            // that can, the engine's action runner does (wl-copy).
            SubscriptionHub.shared.copyFallback = { [weak app] text in
                guard let engine = app?.resident.engine else { return }
                engine.actions?.perform(.copy(text), engine: engine)
            }
            app.start(hidden: hidden)
        }
        // The main run loop, not dispatchMain(): on Linux dispatchMain() ends
        // the main thread and drains the main queue on another one, where
        // MainActor.assumeIsolated traps. The run loop drains it right here
        // (the main queue counts as a source, so it never runs out of work).
        while true {
            _ = RunLoop.main.run(mode: .default, before: .distantFuture)
        }
    }
}
