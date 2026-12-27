#if os(macOS)
import AppKit
import Foundation
import SwiftUI
import VestalCore

// MARK: - App entry
//
// The `vestal` executable handles CLI subcommands itself. For bare `vestal`
// and `vestal daemon` it takes the socket and calls `VestalApp.run`.

public enum VestalApp {
    /// Runs the resident app until it quits: builds the dashboard window,
    /// shows it unless `hidden`, and serves the CLI's commands from `server`,
    /// which holds the socket already. Does not return; the app ends through
    /// `NSApp.terminate` (Escape only hides it).
    public static func run(hidden: Bool, server: IPCServer) -> Never {
        let loaded = ResidentApp.loadConfig()
        // Called from main.swift's top-level code, which Swift 5 mode treats as
        // nonisolated; it does run on the main thread, so claim the main actor.
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let delegate = AppDelegate(loaded: loaded, hidden: hidden, server: server)
            app.delegate = delegate
            // `delegate` is weak on NSApplication; this local is the only
            // strong reference, so it has to outlive the event loop.
            withExtendedLifetime(delegate) {
                app.run()
            }
        }
        exit(0)
    }

    /// What the built-in source types read on macOS, for `vestal fetch` in
    /// the CLI's own process (`--local`, or no instance running).
    public static var sourcePlatform: SourcePlatform { MacPlatform.sources }

    /// Starts `vestal daemon` for `vestal show` or `toggle` when none runs.
    /// From an app bundle this goes through LaunchServices, so macOS treats
    /// the new process as Vestal itself: the calendar prompt names Vestal, not
    /// skhd or the terminal that ran the command. Outside a bundle (`swift
    /// build`) the binary runs itself again. Either way the environment
    /// carries over ($VESTAL_CONFIG, PATH).
    public static func launchInstance() throws {
        let bundle = Bundle.main.bundleURL
        guard bundle.pathExtension == "app" else {
            try CLI.spawnDaemon(executable: CLI.executablePath)
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = ["daemon"]
        configuration.environment = ProcessInfo.processInfo.environment
        configuration.activates = true
        configuration.addsToRecentItems = false
        let finished = DispatchSemaphore(value: 0)
        let outcome = LaunchOutcome()
        NSWorkspace.shared.openApplication(at: bundle, configuration: configuration) { _, error in
            outcome.error = error
            finished.signal()
        }
        // LaunchServices answers on a queue of its own. The launch goes on
        // if we stop waiting.
        guard finished.wait(timeout: .now() + 10) == .success else {
            NSLog("%@", "[vestal] openApplication: no answer within 10s; treating as started, not as failed")
            return
        }
        if let error = outcome.error { throw error }
    }
}

/// What `openApplication` reported; written before the semaphore is
/// signaled, read after the wait.
private final class LaunchOutcome: @unchecked Sendable {
    var error: Error?
}

// MARK: - App delegate

/// The window and everything AppKit, driven by `Resident` (VestalCore): the
/// CLI's commands, the hotkey and Escape all go through it.
///
/// The dashboard is the render engine's model (`resident.engine`)
/// drawn by the generic renderer (Render/): `RenderStore` observes the
/// engine, clicks and every key go back to it, and the core decides what
/// they do (Escape, popups, host letters, `p`, views). The window, the blur,
/// the aurora, the fades and the hotkey are as before.
final class AppDelegate: NSObject, NSApplicationDelegate, ResidentSurface {
    private let loaded: LoadedConfig
    private let startHidden: Bool
    private let server: IPCServer

    private var window: NSWindow?
    /// The desktop's blur behind the dashboard.
    private let blur = NSVisualEffectView()
    /// The dashboard, faded in and out over the blur (or the solid color).
    private var hosting: NSView?
    /// The render model as the views observe it.
    private var store: RenderStore?
    /// Two-finger swipes between pages.
    private var swipes: PageSwipeController?
    /// A show waits for the engine's first snapshot before it fades in, so
    /// the first frame is complete (no rows appearing a moment later).
    private var fadeInPending = false
    private var app: ResidentApp?
    private var resident: Resident? { app?.resident }
    /// Bumped by every show and hide, so the end of an older fade-out
    /// doesn't take away a dashboard that was shown again meanwhile.
    private var fade = 0
    /// True while a hide's fade-out is in flight, until its completion runs
    /// (or a `show()` cancels it).
    private var isHiding = false

    init(loaded: LoadedConfig, hidden: Bool, server: IPCServer) {
        self.loaded = loaded
        startHidden = hidden
        self.server = server
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // `vestal status` reports stats from a provider of its own: CPU and
        // network are rates since the previous reading, and the `system`
        // source keeps its own. Read once now, so the first status has rates
        // since the start.
        let statusStats = MacSystemStats()
        _ = statusStats.cpuPercent()
        _ = statusStats.networkRate()
        // The runtime serves its disk cache at once, so the model's first
        // values, and with them the first frame, already have data.
        let app = ResidentApp(
            loaded: loaded, server: server,
            platform: HeadlessPlatform(
                sources: MacPlatform.sources, watcher: { DispatchConfigWatcher() },
                stats: { SystemStatsSample.read(statusStats, volume: SystemBridge.readVolume()) },
                audio: MacPlatform.audio),
            surface: self, hotkeys: CarbonHotkeys(), gestures: MultitouchGestures())
        self.app = app

        let window = NSWindow(
            contentRect: Self.screenWithMouse()?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.level = .floating
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.ignoresMouseEvents = false
        window.isReleasedWhenClosed = false
        self.window = window

        // Temp cleaners may run while the Mac sleeps, and the sources' timer
        // may stand still.
        let server = self.server
        _ = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self, weak runtime = app.runtime] _ in
            server.checkSocket()
            MainActor.assumeIsolated {
                runtime?.startDueJobs()
                self?.registerGesture(after: 10)
            }
        }
        watchTrackpads { [weak self] in self?.registerGesture(after: 2) }
        for (name, asleep) in [(NSWorkspace.screensDidSleepNotification, true), (NSWorkspace.screensDidWakeNotification, false)] {
            _ = NSWorkspace.shared.notificationCenter.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak resident = app.resident] _ in
                MainActor.assumeIsolated { resident?.setPaused(asleep) }
            }
        }

        let store = attach(app.resident.engine)
        buildDashboard(in: window, store: store)
        apply(loaded)
        installKeyMonitor()
        app.start(hidden: startHidden)
    }

    /// Every way out (SIGTERM, `vestal quit`) ends here.
    func applicationWillTerminate(_ notification: Notification) {
        app?.shutdown()
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    // MARK: ResidentSurface

    /// On the screen with the mouse, in front, with the keyboard focus. The
    /// blur (or color) shows at once and the dashboard fades in.
    func show() {
        guard let window, let hosting else { return }
        // Shown already (`vestal show <view>` switching views): no new fade.
        let onScreen = window.isVisible && !isHiding && !fadeInPending
        fade += 1
        isHiding = false
        if let screen = Self.screenWithMouse(), window.frame != screen.frame {
            window.setFrame(screen.frame, display: false)
        }
        NSApp.unhide(nil)
        window.alphaValue = 1
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        setAuroraPaused(false)
        guard !onScreen else { return fadeIn(hosting) }
        // The engine's snapshot for this show arrives in a moment (it
        // evaluates off the main actor); fade in when it has been drawn,
        // or after 0.25 s whatever happens.
        fadeInPending = true
        hosting.alphaValue = 0
        let fade = self.fade
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, fade == self.fade, self.fadeInPending else { return }
            self.fadeInPending = false
            if let hosting = self.hosting { self.fadeIn(hosting) }
        }
    }

    /// A pinch that opens has begun: the window goes in front with the focus
    /// like `show`, but transparent, and the fingers set the opacity. `show`
    /// then fades up from there; `hide` fades down and orders out.
    func beginInteractiveShow() {
        guard let window, let hosting else { return }
        fade += 1
        isHiding = false
        fadeInPending = false
        if let screen = Self.screenWithMouse(), window.frame != screen.frame {
            window.setFrame(screen.frame, display: false)
        }
        NSApp.unhide(nil)
        window.alphaValue = 1
        hosting.layer?.removeAllAnimations()
        hosting.alphaValue = 0
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        setAuroraPaused(false)
    }

    func setInteractiveAlpha(_ alpha: Double) {
        guard let hosting, window?.isVisible == true, !isHiding else { return }
        hosting.alphaValue = CGFloat(min(max(alpha, 0), 1))
    }

    private func fadeIn(_ hosting: NSView) {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            hosting.animator().alphaValue = 1
        }
    }

    /// Popups close, the dashboard fades out, the window goes and the app
    /// hides, which gives the focus back to the app that had it before.
    /// Nothing draws while hidden (the runtime stops visible-only fetches; the
    /// aurora pauses).
    func hide() {
        fadeInPending = false
        store?.pagesLive = false
        store?.stopPageAnimations()
        guard let window, let hosting, window.isVisible else { return }
        fade += 1
        isHiding = true
        let fade = self.fade
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.15
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            hosting.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            // AppKit calls this on the main thread; newer compilers import
            // the handler as @Sendable, so say so.
            MainActor.assumeIsolated {
                guard let self, fade == self.fade else { return }
                self.isHiding = false
                window.orderOut(nil)
                self.setAuroraPaused(true)
                NSApp.hide(nil)
            }
        })
    }

    /// The start and every reload: the blur, or for `theme.background:
    /// "none"` the palette's `bg`. The rest of a config comes with the
    /// engine's model.
    func apply(_ loaded: LoadedConfig) {
        let solid = loaded.config.theme.background == "none"
        blur.isHidden = solid
        let palette = RenderPalette(theme: loaded.expanded.top["theme"])
        window?.backgroundColor = solid ? NSColor(RenderStyle(RenderTheme(colors: palette.colors)).color("bg")) : .clear
    }

    func quit() {
        NSApp.terminate(nil)
    }

    // MARK: Building

    /// The window's content, made once: the dashboard over the blur, hidden
    /// until `show` fades it in.
    private func buildDashboard(in window: NSWindow, store: RenderStore) {
        blur.material = .hudWindow
        blur.blendingMode = .behindWindow
        blur.state = .active
        let hosting = NSHostingView(rootView: RenderDashboardView(store: store))
        hosting.alphaValue = 0
        let content = NSView(frame: NSRect(origin: .zero, size: window.frame.size))
        content.appearance = NSAppearance(named: .darkAqua)
        for view in [blur, hosting] as [NSView] {
            view.frame = content.bounds
            view.autoresizingMask = [.width, .height]
            content.addSubview(view)
        }
        window.contentView = content
        self.hosting = hosting
    }

    // MARK: Render engine

    /// Draws the engine's model: snapshots and patches into the store,
    /// clipboard effects onto the pasteboard. The window's visibility stays
    /// the resident's (it calls `show`/`hide`); the engine's `visibility`
    /// message only tells a pending show that its first frame is ready.
    private func attach(_ engine: RenderEngine) -> RenderStore {
        let store = RenderStore { [weak engine] input in engine?.handle(input) }
        self.store = store
        let swipes = PageSwipeController(store: store)
        self.swipes = swipes
        NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            return MainActor.assumeIsolated { swipes.handle(event) } ? nil : event
        }
        engine.observe { [weak self, weak engine] update in
            guard let self else { return }
            switch update {
            case .snapshot(let snapshot):
                store.apply(snapshot)
            case .patch(let patch):
                // The original eased rows in and out (hosts, list entries, a
                // section) after the first frame; other changes are instant.
                let applied: Bool
                if store.changesRows(patch) {
                    applied = withAnimation(.easeInOut(duration: 0.3)) { store.apply(patch) }
                } else {
                    applied = store.apply(patch)
                }
                if !applied { engine?.handle(.snapshot) }
            case .visibility(let visible, _):
                // From the first frame on, a change of page is animated.
                store.pagesLive = visible
                if visible, self.fadeInPending, let hosting = self.hosting {
                    self.fadeInPending = false
                    // One turn later, so SwiftUI has drawn the snapshot.
                    DispatchQueue.main.async { self.fadeIn(hosting) }
                }
            case .effect(.copy(let text)):
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            case .effect(.notify(let level, let text)):
                NSLog("%@", "[vestal] \(level): \(text)")
            }
        }
        return store
    }

    // MARK: Keys

    /// Every key press goes to the engine, in the hotkey grammar; the core
    /// decides what it means (Escape, popups, host letters, views). Keys
    /// with Cmd are passed on as well, as the original left them to the system.
    private func installKeyMonitor() {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let engine = self?.resident?.engine, let name = RenderKeys.name(for: event) else { return event }
            engine.key(name, isRepeat: event.isARepeat)
            return event.modifierFlags.contains(.command) ? event : nil
        }
    }

    // MARK: Helpers

    /// Watches the trackpads again, `seconds` from now: right after a wake or
    /// a connection they may not be ready.
    private func registerGesture(after seconds: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            self?.resident?.registerGesture()
        }
    }

    /// The Metal aurora and the library backgrounds draw only while the
    /// window is on screen. A view made later (a reload names another one)
    /// starts in the right state by itself (`PacedMTKView.viewDidMoveToWindow`).
    private func setAuroraPaused(_ paused: Bool) {
        // Drawn clock faces run their hands and folds only while shown.
        RenderPulse.shared.running = !paused
        func visit(_ view: NSView) {
            if let background = view as? PacedMTKView { background.running = !paused }
            view.subviews.forEach(visit)
        }
        if let content = window?.contentView { visit(content) }
    }

    /// The screen the mouse is on; the main screen if none says so.
    private static func screenWithMouse() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
    }
}
#endif
