import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// What the headless, GTK and macOS apps start and end alike: the runtime,
/// the `Resident` that drives `surface`, and the signals.
@MainActor
public final class ResidentApp {
    public let runtime: AppRuntime
    public let resident: Resident
    private let server: IPCServer
    /// The resident keeps its surface weakly.
    private let surface: ResidentSurface
    private let reminder: CalendarReminder?
    private var signals: [SignalWatch] = []

    /// The config, with what `vestal check-config` says about it in the log.
    public nonisolated static func loadConfig() -> LoadedConfig {
        let loaded = ConfigLoader.load()
        func count(_ key: String) -> Int { loaded.expanded.top[key]?.objectValue?.count ?? 0 }
        vestalLog("config \(loaded.path ?? "(built-in defaults)"): \(loaded.config.sources.count) sources, \(count("widgets")) widgets, \(count("views")) views, \(loaded.warnings.count) warnings")
        for warning in loaded.runtimeWarnings { vestalLog("config warning: \(warning)") }
        return loaded
    }

    /// `server` holds the socket already, and hands its commands to
    /// `ResidentInbox.shared` on the main queue.
    public init(loaded: LoadedConfig, server: IPCServer, platform: HeadlessPlatform, surface: ResidentSurface,
                hotkeys: HotkeyRegistrar? = nil, gestures: GestureRegistrar? = nil, draft: Bool = false) {
        self.server = server
        self.surface = surface
        var sources = platform.sources
        if draft { sources.media = nil }
        let cache = draft ? nil : SnapshotCache()
        runtime = AppRuntime(config: loaded.config, fetcher: LiveFetcher(platform: sources, allowCommands: !draft, allowUsage: !draft),
                             cache: cache, secrets: { SecretStore($0.secrets, allowCommands: !draft) })
        if let cache {
            cache.removeLeftovers(of: loaded)
            TimerStore.shared.keep(in: cache.directory + "/state/timer.json", notify: platform.notify)
            reminder = CalendarReminder(runtime: runtime, file: cache.directory + "/state/reminders.json", notify: platform.notify)
        } else {
            reminder = nil
        }
        resident = Resident(loaded: loaded, runtime: runtime, surface: surface,
                            hotkeys: hotkeys, gestures: gestures, watcher: platform.watcher?(), stats: platform.stats,
                            actions: draft ? DraftActions() : RenderActionRunner(media: platform.sources.media, audio: platform.audio))
        // The engine turned it on. A picture's URL can hold what a source read.
        if draft { ImageCache.shared.fetchesRemote = false }
    }

    /// Runs the resident and answers commands. From here on this object lives
    /// as long as the process: the signal handlers hold it.
    public func start(hidden: Bool) {
        let quit: () -> Void = { MainActor.assumeIsolated { self.surface.quit() } }
        signals = [
            SignalWatch(SIGTERM, handler: quit),
            SignalWatch(SIGINT, handler: quit),
            SignalWatch(SIGHUP) { MainActor.assumeIsolated { self.resident.scheduleReload() } },
        ]
        // Another instance took the socket over (its files were deleted and a
        // second vestal started): this one can't be reached any more.
        server.onLostOwnership = quit
        resident.start(hidden: hidden)
        ResidentInbox.shared.attach(resident)
    }

    /// The socket goes first, so a new instance can start at once; running
    /// fetches are canceled and running commands killed.
    public func shutdown() {
        server.stop()
        resident.shutdown()
    }

    public func quit() {
        shutdown()
        vestalLog("quit")
        exit(0)
    }
}

/// A draft's actions reach nothing outside its dashboard.
@MainActor
private final class DraftActions: RenderActionHandler {
    func perform(_ effect: RenderActionEffect, engine: RenderEngine) {
        engine.actionFinished(effect, click: engine.click, error: "not done: in a draft, clicks and keys only change views and open popups")
    }
}
