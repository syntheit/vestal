#if os(Linux)
import CGtk4
import Foundation
import VestalCore

// MARK: - LinuxDashboard
//
// The GTK 4 dashboard, driven by render-model values in-process.
// The core (or `vestal render-file`) calls:
//
//   LinuxDashboard.initialize()           once, on the main thread
//   let ui = LinuxDashboard { input in … } clicks and keys come back here
//   ui.apply(snapshot)                    a whole model
//   ui.apply(patch)                       ops in order; false: send a snapshot
//   ui.setVisible(true / false)           the core owns visibility
//   ui.perform(.copy(text))               effects
//   MainLoop.run()                        GLib's loop, with Dispatch's main queue
//
// The window is a wlr-layer-shell surface (gtk4-layer-shell) on the overlay
// layer, anchored to every edge, exclusive zone -1, namespace `vestal`, with
// the keyboard while shown until the user turns to another monitor, and
// none while hidden (see `setKeyboard`). Hidden means unmapped: no surface,
// no frames, no timers. The compositor chooses the output each time it is
// mapped (no output is set), which on Hyprland and Sway is the focused one; gtk4-layer-shell can't ask where the
// pointer is. With a self-blurred backdrop (`theme.backdrop: "self"`, the
// default, SelfBlur.swift) a show first captures the compositor's focused
// output, then pins the window there. Without layer-shell (GNOME), it is an
// undecorated fullscreen window instead.

public final class LinuxDashboard {
    public enum InitError: Error, CustomStringConvertible {
        case noDisplay
        public var description: String { "cannot open a display (is WAYLAND_DISPLAY set?)" }
    }

    /// Registers the bundled fonts, picks the GL renderer and starts GTK.
    /// Call once, on the main thread, before creating a dashboard.
    public static func initialize() throws {
        BundledFonts.register()
        // GTK's Vulkan renderer (its default on Wayland) falls back to an
        // opaque swapchain when the driver's Wayland surface lacks
        // premultiplied alpha, which would hide the desktop and the blur
        // behind the translucent `bg`. The GL renderer's EGL surface keeps
        // the alpha, and the background is GL already (no GL-to-Vulkan texture
        // import each frame). A GSK_RENDERER the user set wins.
        setenv("GSK_RENDERER", "gl", 0)
        FontRendering.prepare()
        guard gtk_init_check() != 0 else { throw InitError.noDisplay }
        FontRendering.apply()
        // gtk_init ran setlocale(LC_ALL, ""). Numbers stay American ('.'
        // decimals) whatever LC_NUMERIC says: with es_AR the window's CSS
        // alpha became "0,620", GTK dropped the rule, and the GTK theme's
        // opaque window background showed instead (mantle's first run).
        setlocale(LC_NUMERIC, "C")
        MainLoop.bridgeDispatch()
    }

    /// Loads the graphics driver when the main loop is first idle, which the
    /// first show would otherwise wait for. It takes 0.1 to 0.4 s of the main
    /// thread and the memory the first show would take.
    static func prepareGL() {
        // A renderer the user chose may not need it.
        guard ProcessInfo.processInfo.environment["GSK_RENDERER"] == "gl" else { return }
        g_idle_add({ _ in
            if let display = gdk_display_get_default() { gdk_display_prepare_gl(display, nil) }
            return gboolean(0) // G_SOURCE_REMOVE
        }, nil)
    }

    /// The last model applied, with patches.
    public private(set) var snapshot: RenderSnapshot?
    public private(set) var isVisible = false
    /// Whether the window is a layer-shell surface (false: fullscreen).
    public let usesLayerShell: Bool

    private let window: WidgetPtr
    private var gtkWindow: UnsafeMutablePointer<GtkWindow> { cast(window) }
    private let context: RenderContext
    private let stage: StageView
    private let background = BackgroundArea()
    private let css = gtk_css_provider_new()!
    /// Bumped by every show and hide, so a stale fade's completion does
    /// nothing (as the macOS app does).
    private var fadeGeneration = 0
    private var fadeTick: guint = 0
    /// A two-finger swipe in progress.
    private var swipe: PageSwipe?
    /// The keycode of the last key pressed, until it is released: its next
    /// press is the keyboard's repeat.
    private var heldKey: guint?
    /// A screenshot is being taken (see `capture`).
    private var capturing = false
    /// The last `setKeyboard`: the keyboard while shown, and on demand
    /// rather than exclusive.
    private var keyboardInteractive = false
    private var keyboardRelaxed = false
    /// The compositor focuses an on-demand layer surface when it maps and
    /// keeps it focused (Hyprland; see `setKeyboard`).
    private let focusedOnMap: Bool
    /// This show draws its own blurred capture of the output (the window's
    /// CSS is then clear; the GL area is the whole background).
    private var selfBackdrop = false
    /// The compositor can't capture the screen: `self` is `compositor` for
    /// the rest of the process.
    private var captureUnsupported = false
    private var loggedCaptureFailure = false
    /// The capture's half of the log line the blur completes.
    private var backdropLog: String?
    private var loggedBackdrop = false

    /// `send` receives every click (`invoke`) and key (`key`) the UI doesn't
    /// consume itself, and `hide` when the window goes away on its own.
    public init(send: @escaping (RenderInput) -> Void) {
        context = RenderContext(theme: ThemeState(RenderTheme()), send: send)
        stage = StageView(context: context, background: background)
        window = gtk_window_new()
        usesLayerShell = gtk_layer_is_supported() != 0
        // Hyprland advertises hyprland_surface_manager_v1 to every client.
        // Asked of this connection, not HYPRLAND_INSTANCE_SIGNATURE, which a
        // user manager's environment can keep from an earlier session.
        focusedOnMap = usesLayerShell
            && gdk_wayland_display_query_registry(gdk_display_get_default(), "hyprland_surface_manager_v1") != 0

        gtk_window_set_title(gtkWindow, "vestal")
        gtk_window_set_decorated(gtkWindow, 0)
        gtk_widget_add_css_class(window, "vestal")
        gtk_window_set_child(gtkWindow, stage.widget)
        gtk_style_context_add_provider_for_display(gdk_display_get_default(), OpaquePointer(css),
                                                   guint(GTK_STYLE_PROVIDER_PRIORITY_APPLICATION))
        if usesLayerShell {
            gtk_layer_init_for_window(gtkWindow)
            gtk_layer_set_layer(gtkWindow, GTK_LAYER_SHELL_LAYER_OVERLAY)
            gtk_layer_set_namespace(gtkWindow, "vestal")
            for edge in [GTK_LAYER_SHELL_EDGE_LEFT, GTK_LAYER_SHELL_EDGE_RIGHT, GTK_LAYER_SHELL_EDGE_TOP, GTK_LAYER_SHELL_EDGE_BOTTOM] {
                gtk_layer_set_anchor(gtkWindow, edge, 1)
            }
            // -1: over panels and bars, reserving nothing.
            gtk_layer_set_exclusive_zone(gtkWindow, -1)
            setKeyboard(interactive: false)
            // The compositor's `closed` (its output went away) becomes a
            // close-request, which hides and tells the core; the next show
            // maps a new surface.
            gtk_layer_set_respect_close(gtkWindow, 1)
        } else {
            uiLog("linux ui: the compositor has no wlr-layer-shell; using a fullscreen window")
            gtk_window_fullscreen(gtkWindow)
        }
        gtk_widget_set_opacity(stage.widget, 0)
        installKeys()
        installSwipe()
        installPointerLeave()
        installCloseRequest()
        background.tint = context.theme.backdropTint
        background.cap = context.theme.theme.backdropCap
        background.onFailure = { [weak self] in self?.backdropUnavailable() }
        background.onBackdropBlurred = { [weak self] milliseconds in self?.logBackdrop(blurred: milliseconds) }
        applyThemeCSS()
    }

    deinit {
        background.stop()
        if fadeTick != 0 { gtk_widget_remove_tick_callback(stage.widget, fadeTick) }
        gtk_style_context_remove_provider_for_display(gdk_display_get_default(), OpaquePointer(css))
        g_object_unref(UnsafeMutableRawPointer(css))
        // GTK owns toplevels until they are destroyed; this drops the whole
        // widget tree and with it every NodeView and signal closure.
        gtk_window_destroy(gtkWindow)
    }

    // MARK: Model

    /// Draws a whole model: what differs from the last one when it is the
    /// same view, else the theme, the view's tree and the popup.
    public func apply(_ snapshot: RenderSnapshot) {
        let previous = self.snapshot
        if var model = previous, model.view == snapshot.view,
           apply(RenderEngine.patchOps(from: model, to: snapshot), to: &model) {
            stage.pages = snapshot.pages
            self.snapshot = snapshot
            return
        }
        let themeChanged = previous?.theme != snapshot.theme
        self.snapshot = snapshot
        if themeChanged { setTheme(snapshot.theme) }
        context.nodes = [:]
        stage.pages = snapshot.pages
        let motion = pageMotion(from: previous, to: snapshot)
        if motion == nil, previous?.view != snapshot.view { stage.endMotion(keepDrag: false) }
        stage.setRoot(snapshot.root, motion: motion)
        stage.setPopup(snapshot.popup)
    }

    /// How the move to `snapshot`'s view is drawn: nil for no motion (the
    /// same view, a show, or `transition: "none"`).
    private func pageMotion(from previous: RenderSnapshot?, to snapshot: RenderSnapshot) -> PageMotionRequest? {
        guard let previous, previous.view != snapshot.view, isVisible, let pages = snapshot.pages else { return nil }
        let kind = PageMotion.kind(transition: pages.transition, direction: pages.direction, reduceMotion: Self.reducedMotion)
        guard kind != "none" else { return nil }
        return PageMotionRequest(direction: pages.direction ?? 0, slides: kind == "slide",
                                 duration: kind == "slide" ? PageMotion.slideDuration : PageMotion.fadeDuration)
    }

    /// GTK's `gtk-enable-animations` is off.
    static var reducedMotion: Bool {
        guard let settings = gtk_settings_get_default() else { return false }
        var value = GValue()
        g_value_init(&value, GType(5 << 2)) // G_TYPE_BOOLEAN
        defer { g_value_unset(&value) }
        g_object_get_property(cast(UnsafeMutableRawPointer(settings)), "gtk-enable-animations", &value)
        return g_value_get_boolean(&value) == 0
    }

    /// Applies a patch's ops in order, replacing only the named subtrees.
    /// Returns false when the patch doesn't follow the last applied `seq` (or
    /// names an unknown node): the caller should send `{"cmd": "snapshot"}`
    /// and apply the fresh snapshot.
    @discardableResult
    public func apply(_ patch: RenderPatch) -> Bool {
        guard var model = snapshot, patch.base == model.seq else { return false }
        snapshot = nil // until every op is in: half a patch leaves nothing to compare the next snapshot with
        guard apply(patch.ops, to: &model) else { return false }
        model.seq = patch.seq
        snapshot = model
        return true
    }

    /// Applies `ops` to `model`, which is what is drawn, and to the widgets.
    /// False: one doesn't apply, and the widgets are part way.
    private func apply(_ ops: [RenderPatchOp], to model: inout RenderSnapshot) -> Bool {
        for op in ops {
            do { try model.apply(op) } catch { return false }
            switch op {
            case .replace(let id, let node):
                guard replaceNode(id: id, with: node, popup: model.popup) else { return false }
            case .root(let node, _):
                stage.setRoot(node)
            case .popup(let popup):
                stage.setPopup(popup)
            case .theme(let theme):
                // A background that follows data (the load, the weather):
                // only the background changes, not the look of the nodes.
                if backgroundOnly(context.theme.theme, theme) {
                    background.settings = BackgroundSettings(theme, still: Self.reducedMotion)
                    continue
                }
                setTheme(theme)
                stage.setRoot(model.root)
                stage.setPopup(model.popup)
            case .diagnostics, .unknown:
                break
            }
        }
        return true
    }

    /// `popup` is the popup with `node` in it.
    private func replaceNode(id: String, with node: RenderNode, popup: RenderPopup?) -> Bool {
        guard let old = context.nodes[id] else { return false }
        if old === stage.root {
            stage.setRoot(node)
        } else if let card = stage.card, card.children.first === old {
            stage.setPopup(popup)
        } else if let parent = old.parent {
            parent.replaceChild(old, with: node)
        } else {
            return false
        }
        return true
    }

    /// Whether `new` differs from `old` only in what the background reads.
    private func backgroundOnly(_ old: RenderTheme, _ new: RenderTheme) -> Bool {
        var same = old
        same.backgroundParams = new.backgroundParams
        return same == new
    }

    private func setTheme(_ theme: RenderTheme) {
        context.theme = ThemeState(theme)
        background.settings = BackgroundSettings(theme, still: Self.reducedMotion)
        background.tint = context.theme.backdropTint
        background.cap = context.theme.theme.backdropCap
        // A reload away from `self` while shown drops the backdrop now; one
        // to `self` (or a new `blur`) takes effect at the next show, which
        // captures before it maps.
        if selfBackdrop, theme.linuxBackdrop != "self" {
            selfBackdrop = false
            background.clearBackdrop()
        }
        applyThemeCSS()
        updateBackgroundVisibility()
        if isVisible { background.start() }
    }

    private func applyThemeCSS() {
        // The window's background shows at once on show; the content fades
        // (with a self backdrop, which is part of the content, from the
        // desktop to the frosted glass).
        gtk_css_provider_load_from_string(css, context.theme.theme.linuxWindowCSS(selfBackdrop: selfBackdrop))
    }

    /// The GL area draws the background, the self backdrop, or both.
    private func updateBackgroundVisibility() {
        let wanted = (background.settings != nil || selfBackdrop) && !background.failed
        gtk_widget_set_visible(background.widget, wanted ? 1 : 0)
    }

    // MARK: Visibility

    /// Shows (map, focus, fade in over 0.2 s) or hides (fade out over
    /// 0.15 s, then unmap). Idempotent; a show during a hide's fade wins.
    public func setVisible(_ visible: Bool, animated: Bool = true) {
        visible ? show(animated: animated) : hide(animated: animated)
    }

    private func show(animated: Bool) {
        stage.endMotion(keepDrag: false)
        // `theme.backdrop: "self"`: capture the output first, while nothing
        // of vestal is on it, then map. Not while the window is still mapped
        // (a hide's fade, a hidden screenshot): that show keeps what it has.
        if wantsSelfBackdrop, gtk_widget_get_visible(window) == 0 {
            fadeGeneration += 1
            let generation = fadeGeneration
            isVisible = true
            ScreenCapture.captureFocusedOutput { [weak self] result in
                // Hidden (or shown again) meanwhile: this capture is stale.
                guard let self, generation == self.fadeGeneration, self.isVisible else { return }
                // A reload meanwhile may have left `self`: show without it.
                self.present(animated: animated, backdrop: self.wantsSelfBackdrop ? result : nil)
            }
            return
        }
        present(animated: animated, backdrop: nil)
    }

    private var wantsSelfBackdrop: Bool {
        usesLayerShell && !captureUnsupported && !background.failed && context.theme.theme.linuxBackdrop == "self"
    }

    /// Maps (or keeps) the window and fades the content in, over `backdrop`
    /// when the show captured one.
    private func present(animated: Bool, backdrop: Result<OutputCapture, CaptureFailure>?) {
        fadeGeneration += 1
        isVisible = true
        if let backdrop {
            useBackdrop(backdrop)
        } else if gtk_widget_get_visible(window) == 0 {
            // No capture: the compositor's blur, on the output it chooses.
            selfBackdrop = false
            background.clearBackdrop()
            if usesLayerShell { gtk_layer_set_monitor(gtkWindow, nil) }
            applyThemeCSS()
        }
        updateBackgroundVisibility()
        // A screenshot taken while hidden may have the window mapped
        // invisibly and without input; showing ends that.
        gtk_widget_set_opacity(window, 1)
        setInputRegion(empty: false)
        if usesLayerShell {
            // Mapped already without the keyboard (a hidden screenshot is
            // being taken): unmap it, so this show maps it again and gets
            // the focus a map gives.
            if gtk_widget_get_visible(window) != 0, !keyboardInteractive { gtk_widget_set_visible(window, 0) }
            setKeyboard(interactive: true)
        }
        gtk_widget_set_visible(window, 1)
        gtk_window_present(gtkWindow)
        background.settings?.still = Self.reducedMotion
        background.start()
        fade(to: 1, duration: animated ? 0.2 : 0, easeOut: true, then: nil)
    }

    // MARK: Self backdrop

    /// Pins the window to the captured output and hands the capture to the
    /// GL area; on any failure, this show uses the compositor's blur.
    private func useBackdrop(_ result: Result<OutputCapture, CaptureFailure>) {
        selfBackdrop = false
        background.clearBackdrop()
        defer { applyThemeCSS() }
        let capture: OutputCapture
        switch result {
        case .failure(let failure):
            if failure.permanent { captureUnsupported = true }
            return backdropFallback(failure.description, permanent: failure.permanent)
        case .success(let success):
            capture = success
        }
        guard let monitor = Monitors.named(capture.output) else {
            return backdropFallback("GTK has no monitor \(capture.output.isEmpty ? "(unnamed)" : capture.output)")
        }
        let (width, height) = Monitors.size(monitor)
        // Rotated or flipped outputs: the capture's rows aren't the
        // window's; rare enough to leave to the compositor.
        guard capture.transform == 0, width > 0, height > 0,
              abs(Double(capture.width) / Double(capture.height) - width / height) < 0.02 else {
            return backdropFallback("\(capture.output) is rotated (\(capture.width)x\(capture.height) for \(Int(width))x\(Int(height)))")
        }
        let scale = Double(capture.width) / width
        let radius = context.theme.theme.blur ?? RenderTheme.linuxBlur
        gtk_layer_set_monitor(gtkWindow, monitor)
        background.setBackdrop(capture, radius: radius * scale)
        selfBackdrop = true
        backdropLog = "\(capture.output) \(capture.width)x\(capture.height) over \(capture.protocolName), "
            + "captured in \(Format.printf("%.1f", capture.milliseconds)) ms, blur radius \(Format.printf("%g", radius)) pt"
    }

    private func backdropFallback(_ why: String, permanent: Bool = false) {
        if usesLayerShell { gtk_layer_set_monitor(gtkWindow, nil) }
        guard !loggedCaptureFailure || BackdropBlur.traced else { return }
        loggedCaptureFailure = true
        uiLog("linux ui: no self-blurred backdrop (\(why)); the window is translucent over whatever blur the compositor adds"
              + (permanent ? " from now on" : " for this show"))
    }

    private func logBackdrop(blurred milliseconds: Double?) {
        guard let line = backdropLog, !loggedBackdrop || BackdropBlur.traced else { return }
        loggedBackdrop = true
        backdropLog = nil
        uiLog("linux ui: self backdrop: \(line)"
              + (milliseconds.map { ", blurred in \(Format.printf("%.1f", $0)) ms" } ?? ""))
    }

    /// GL failed (at realize, or blurring): back to the translucent window
    /// over the compositor's blur.
    private func backdropUnavailable() {
        guard selfBackdrop else { return }
        selfBackdrop = false
        applyThemeCSS()
        updateBackgroundVisibility()
    }

    private func hide(animated: Bool) {
        guard isVisible else { return }
        stage.endMotion(keepDrag: false)
        swipe = nil
        heldKey = nil
        fadeGeneration += 1
        let generation = fadeGeneration
        isVisible = false
        fade(to: 0, duration: animated ? 0.15 : 0, easeOut: false) { [weak self] in
            guard let self, generation == self.fadeGeneration else { return }
            self.background.stop()
            gtk_widget_set_visible(self.window, 0)
            self.setKeyboard(interactive: false)
            // The capture's texture goes; the next show captures again.
            if self.selfBackdrop {
                self.selfBackdrop = false
                self.background.clearBackdrop()
                self.applyThemeCSS()
                self.updateBackgroundVisibility()
            }
        }
    }

    /// Animates the content's opacity on the frame clock (so it costs
    /// nothing once done, and nothing while unmapped).
    private func fade(to target: Double, duration: Double, easeOut: Bool, then done: (() -> Void)?) {
        if fadeTick != 0 { gtk_widget_remove_tick_callback(stage.widget, fadeTick); fadeTick = 0 }
        let from = gtk_widget_get_opacity(stage.widget)
        guard duration > 0, gtk_widget_get_mapped(stage.widget) != 0 || target > 0 else {
            gtk_widget_set_opacity(stage.widget, target)
            done?()
            return
        }
        final class Fade {
            var start: gint64 = 0
            let from: Double, to: Double, duration: Double, easeOut: Bool
            let done: (() -> Void)?
            let finished: () -> Void
            init(from: Double, to: Double, duration: Double, easeOut: Bool, done: (() -> Void)?, finished: @escaping () -> Void) {
                self.from = from; self.to = to; self.duration = duration; self.easeOut = easeOut
                self.done = done; self.finished = finished
            }
        }
        let state = Fade(from: from, to: target, duration: duration, easeOut: easeOut, done: done) { [weak self] in
            self?.fadeTick = 0
        }
        let tick: GtkTickCallback = { widget, clock, data in
            let fade = Unmanaged<Fade>.fromOpaque(data!).takeUnretainedValue()
            let now = gdk_frame_clock_get_frame_time(clock)
            if fade.start == 0 { fade.start = now }
            let t = min(1, Double(now - fade.start) / 1_000_000 / fade.duration)
            let eased = fade.easeOut ? 1 - (1 - t) * (1 - t) : t * t
            gtk_widget_set_opacity(widget, fade.from + (fade.to - fade.from) * eased)
            guard t >= 1 else { return 1 }
            fade.finished()
            fade.done?()
            return 0 // removed; the destroy notify releases `fade`
        }
        fadeTick = gtk_widget_add_tick_callback(stage.widget, tick, Unmanaged.passRetained(state).toOpaque(), releaseBox)
    }

    // MARK: Effects

    public func perform(_ effect: RenderEffect) {
        switch effect {
        case .copy(let text):
            gdk_clipboard_set_text(gdk_display_get_clipboard(gdk_display_get_default()), text)
        case .notify(let level, let text):
            uiLog("linux ui: \(level): \(text)")
        }
    }

    // MARK: Input

    /// Two-finger horizontal swipes between pages (the touchpad's smooth
    /// scrolling). `PageSwipe` decides what a gesture is.
    private func installSwipe() {
        let controller = gtk_event_controller_scroll_new(GTK_EVENT_CONTROLLER_SCROLL_BOTH_AXES)!
        let begin: @convention(c) (UnsafeMutableRawPointer?, gpointer?) -> Void = { _, data in
            _ = Box<(Double, Double, PageSwipe.Phase) -> Bool>.from(data)(0, 0, .began)
        }
        let scroll: @convention(c) (UnsafeMutableRawPointer?, Double, Double, gpointer?) -> gboolean = { _, dx, dy, data in
            Box<(Double, Double, PageSwipe.Phase) -> Bool>.from(data)(dx, dy, .changed) ? 1 : 0
        }
        let end: @convention(c) (UnsafeMutableRawPointer?, gpointer?) -> Void = { _, data in
            _ = Box<(Double, Double, PageSwipe.Phase) -> Bool>.from(data)(0, 0, .ended)
        }
        let body: (Double, Double, PageSwipe.Phase) -> Bool = { [weak self] dx, dy, phase in
            self?.swipeEvent(dx: dx, dy: dy, phase: phase) ?? false
        }
        connectSignal(UnsafeMutableRawPointer(controller), "scroll-begin", begin, data: Box(body).retained())
        connectSignal(UnsafeMutableRawPointer(controller), "scroll", scroll, data: Box(body).retained())
        connectSignal(UnsafeMutableRawPointer(controller), "scroll-end", end, data: Box(body).retained())
        gtk_widget_add_controller(window, controller)
    }

    /// One scroll event. GTK's deltas follow the content with natural
    /// scrolling (fingers moving left give a positive dx), so the finger
    /// movement is the negation. True: the event was a page swipe's.
    private func swipeEvent(dx: Double, dy: Double, phase: PageSwipe.Phase) -> Bool {
        if phase == .began {
            swipe = nil
            guard isVisible, let pages = snapshot?.pages, pages.swipe, pages.index != nil else { return false }
            let width = Double(gtk_widget_get_width(window))
            guard width > 0 else { return false }
            swipe = PageSwipe(width: width, canGoPrevious: pages.neighbor(-1) != nil, canGoNext: pages.neighbor(1) != nil)
        }
        guard var current = swipe else { return false }
        let output = current.handle(dx: -dx, dy: -dy, phase: phase, time: Double(g_get_monotonic_time()) / 1_000_000)
        swipe = phase == .ended || phase == .cancelled ? nil : current
        switch output {
        case .passThrough:
            return false
        case .drag(let offset):
            stage.dragOffset = offset
            return true
        case .commit(let direction):
            context.send(.page(step: direction))
            // Should the core not move (a stale model), the page returns.
            afterMilliseconds(500) { [weak self] in
                guard let stage = self?.stage, stage.outgoing == nil, stage.dragOffset != 0 else { return }
                stage.springBack()
            }
            return true
        case .cancel:
            stage.springBack()
            return true
        }
    }

    private func installKeys() {
        let controller = gtk_event_controller_key_new()!
        let pressed: @convention(c) (UnsafeMutableRawPointer?, guint, guint, GdkModifierType, gpointer?) -> gboolean = { _, keyval, keycode, state, data in
            guard let name = KeyNames.name(keyval: keyval, state: state) else { return 0 }
            Box<(String, guint) -> Void>.from(data)(name, keycode)
            return 1
        }
        let released: @convention(c) (UnsafeMutableRawPointer?, guint, guint, GdkModifierType, gpointer?) -> Void = { _, _, keycode, _, data in
            Box<(guint) -> Void>.from(data)(keycode)
        }
        let unfocused: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, gpointer?) -> Void = { _, _, data in
            Box<VoidHandler>.from(data)()
        }
        let press: (String, guint) -> Void = { [weak self] name, keycode in
            guard let self else { return }
            let isRepeat = keycode == self.heldKey
            self.heldKey = keycode
            self.context.send(.key(name, isRepeat: isRepeat))
        }
        let release: (guint) -> Void = { [weak self] keycode in if keycode == self?.heldKey { self?.heldKey = nil } }
        // Without the focus there is no release to hear of.
        let forget: VoidHandler = { [weak self] in self?.heldKey = nil }
        connectSignal(UnsafeMutableRawPointer(controller), "key-pressed", pressed, data: Box(press).retained())
        connectSignal(UnsafeMutableRawPointer(controller), "key-released", released, data: Box(release).retained())
        connectSignal(window, "notify::is-active", unfocused, data: Box(forget).retained())
        gtk_widget_add_controller(window, controller)
    }

    private func installCloseRequest() {
        // The compositor or window manager closing the window: hide, and
        // tell the core, which owns visibility.
        let close: @convention(c) (UnsafeMutableRawPointer?, gpointer?) -> gboolean = { _, data in
            Box<() -> Void>.from(data)()
            return 1 // keep the window
        }
        let handler: () -> Void = { [weak self] in
            guard let self else { return }
            self.setVisible(false, animated: false)
            self.context.send(.hide)
        }
        connectSignal(window, "close-request", close, data: Box(handler).retained())
    }

    // MARK: Screenshot and frames

    /// The mapped window's scale, 1.5 for example (the widget's own is rounded up).
    private var scale: Double { gdk_surface_get_scale(gtk_native_get_surface(OpaquePointer(window))) }

    private enum Picture { case saved, noBackground, failed }

    /// Renders the window's content offscreen to a PNG at the window's scale,
    /// over the palette's `bg` (the desktop and its blur can't be captured),
    /// with the background as it is at `backgroundTime` seconds. The window
    /// must be mapped and laid out.
    private func screenshot(to path: String, backgroundTime: Double) -> Picture {
        let width = Double(gtk_widget_get_width(window)), height = Double(gtk_widget_get_height(window))
        guard width > 0, height > 0, let renderer = gtk_native_get_renderer(OpaquePointer(window)) else { return .failed }
        let scale = self.scale
        let snap = gtk_snapshot_new()
        gtk_snapshot_scale(snap, Float(scale), Float(scale))
        fillRounded(snap!, Rect(x: 0, y: 0, width: width, height: height), radius: 0,
                    color: context.theme.color("bg").withAlpha(1))
        // The content only, drawn now: unlike a GtkWidgetPaintable of the
        // window (which reuses the node of the last frame), this works while
        // the window itself draws nothing (opacity 0, see `capture`).
        let complete = background.freeze(at: backgroundTime) { gtk_widget_snapshot_child(window, stage.widget, snap) }
        guard let node = gtk_snapshot_free_to_node(snap) else { return .failed }
        defer { gsk_render_node_unref(node) }
        guard complete else { return .noBackground }
        var viewport = Rect(x: 0, y: 0, width: (width * scale).rounded(), height: (height * scale).rounded()).graphene
        guard let texture = gsk_renderer_render_texture(renderer, node, &viewport) else { return .failed }
        defer { g_object_unref(UnsafeMutableRawPointer(texture)) }
        return gdk_texture_save_to_png(texture, path) != 0 ? .saved : .failed
    }

    /// What `capture` drew.
    public struct Capture {
        /// The window's size in points, and its scale.
        public var width: Double, height: Double, scale: Double
        public var frames: [RenderedFrame]
    }

    public struct CaptureError: Error, CustomStringConvertible {
        public var description: String
        /// The dashboard was hidden while a capture of it on screen waited
        /// (for a fade); the caller can capture it hidden instead.
        public var hiddenMeanwhile = false
    }

    /// `vestal screenshot`: writes the dashboard to `png` (nil: no image) and
    /// hands back its frames. Shown, it is what is on screen without the
    /// blurred desktop, once a fade is over; with a `model`, that model is
    /// drawn in place first (the caller resyncs afterwards; it is normally
    /// what is on screen already, from the same data). Hidden, `model` (nil:
    /// what was applied last) is drawn in the window mapped with opacity 0 and an empty input region (the compositor
    /// shows nothing and every click goes through; keyboard focus is never
    /// taken), laid out, captured and unmapped again, about 0.3 s. A show
    /// meanwhile keeps the window mapped afterwards (the capture may still
    /// be of `model`). Shown but hidden before the capture could be taken
    /// (during a fade): fails with `hiddenMeanwhile`. Clock faces and the
    /// `sky` stand still at `at` (nil: now), a moving background at
    /// `backgroundTime`.
    public func capture(model: RenderSnapshot?, png: String?, at: Date? = nil,
                        backgroundTime: Double = Backgrounds.Uniforms.stillTime,
                        completion: @escaping (Result<Capture, CaptureError>) -> Void) {
        guard !capturing else { return completion(.failure(CaptureError(description: "a screenshot is being taken already"))) }
        let offscreen = !isVisible
        if offscreen, model == nil, snapshot == nil {
            return completion(.failure(CaptureError(description: "nothing to draw")))
        }
        let settle = offscreen || model != nil
        let clock = RenderClock.override
        if settle { setClock(at ?? clock ?? Date()) }
        if let model { apply(model) }
        if offscreen {
            // A hide's fade may still be running: its end would unmap the
            // window mid-capture. The capture unmaps instead.
            fadeGeneration += 1
            if fadeTick != 0 { gtk_widget_remove_tick_callback(stage.widget, fadeTick); fadeTick = 0 }
            background.stop()
            // The canceled fade would have given the keyboard back.
            setKeyboard(interactive: false)
            gtk_widget_set_opacity(window, 0)
            gtk_widget_set_opacity(stage.widget, 1)
            gtk_widget_set_visible(window, 1)
            setInputRegion(empty: true)
        }
        capturing = true
        captureStep(attempt: 1, offscreen: offscreen, settle: settle, png: png, backgroundTime: backgroundTime) { [weak self] in
            self?.setClock(clock)
            completion($0)
        }
    }

    /// Stops the clock faces at `date`; nil: they show the time again.
    private func setClock(_ date: Date?) {
        RenderClock.override = date
        for view in context.nodes.values where view.faceState != nil { gtk_widget_queue_draw(view.widget) }
    }

    /// Waits (100 ms steps, up to 8 s) until the window is mapped, laid out
    /// and not fading or changing pages, and its background can be drawn; an offscreen capture
    /// waits at least 3 steps, so the compositor has configured the surface
    /// and GTK has laid it out.
    /// `settle`: a model was just applied, so wait for a layout pass.
    private func captureStep(attempt: Int, offscreen: Bool, settle: Bool, png: String?, backgroundTime: Double,
                             completion: @escaping (Result<Capture, CaptureError>) -> Void) {
        // Shown as it is: at once when nothing is fading, so a hide right
        // after the request can't get in between.
        afterMilliseconds(attempt == 1 && !settle ? 0 : 100) { [weak self] in
            guard let self else { return }
            if !offscreen, !self.isVisible {
                self.capturing = false
                return completion(.failure(CaptureError(description: "the dashboard was hidden during the screenshot",
                                                        hiddenMeanwhile: true)))
            }
            let ready = gtk_widget_get_mapped(self.stage.widget) != 0 && gtk_widget_get_width(self.window) > 0
                && self.fadeTick == 0 && self.stage.outgoing == nil && (!offscreen || self.isVisible || attempt >= 3) && (!settle || attempt >= 2)
            let picture = !ready ? nil : png.map { self.screenshot(to: $0, backgroundTime: backgroundTime) } ?? .saved
            if picture == nil || picture == .noBackground, attempt < 80 {
                return self.captureStep(attempt: attempt + 1, offscreen: offscreen, settle: settle, png: png,
                                        backgroundTime: backgroundTime, completion: completion)
            }
            let result: Result<Capture, CaptureError>
            switch picture {
            case nil: result = .failure(CaptureError(description: "the window was not mapped and laid out within 8 s"))
            case .noBackground: result = .failure(CaptureError(description: "the background was not drawn within 8 s"))
            case .failed: result = .failure(CaptureError(description: "could not render or write \(png ?? "")"))
            case .saved:
                result = .success(Capture(width: Double(gtk_widget_get_width(self.window)),
                                          height: Double(gtk_widget_get_height(self.window)),
                                          scale: self.scale,
                                          frames: self.frames()))
            }
            if offscreen, !self.isVisible {
                self.background.stop()
                gtk_widget_set_visible(self.window, 0)
                gtk_widget_set_opacity(self.stage.widget, 0)
                gtk_widget_set_opacity(self.window, 1)
                self.setInputRegion(empty: false)
                self.setKeyboard(interactive: false)
            }
            self.capturing = false
            completion(result)
        }
    }

    /// Empty: clicks go through the window (offscreen captures). Otherwise
    /// the whole window takes input, GTK's default. Only while realized.
    private func setInputRegion(empty: Bool) {
        guard let surface = gtk_native_get_surface(OpaquePointer(window)) else { return }
        if empty {
            let region = cairo_region_create()
            gdk_surface_set_input_region(surface, region)
            cairo_region_destroy(region)
        } else {
            gdk_surface_set_input_region(surface, nil)
        }
    }

    /// The layer surface's keyboard interactivity: none while hidden (and
    /// for a hidden screenshot's invisible map); while shown, the keyboard
    /// on show, but only until the user turns to another monitor.
    ///
    /// Exclusive for the whole show kept the keyboard whatever the user did
    /// elsewhere, and on Hyprland every pointer event too (it sends them to
    /// an exclusive overlay while the pointer is over no exclusive surface),
    /// so nothing on another monitor could be clicked or typed into. On
    /// demand, the compositor's usual rules move the focus: a click, and
    /// with focus-follows-mouse the pointer entering a window (or the
    /// dashboard again). What differs is the first focus:
    ///
    /// - Hyprland focuses an on-demand layer surface when it maps
    ///   (`CLayerSurface::onMap`, 0.56), so it is on demand from the start.
    /// - Sway 1.11 focuses it on map too, but its `arrange_layers` right
    ///   after gives the keyboard back to the focused window. So on every
    ///   other compositor it is exclusive on show (which they all focus)
    ///   and on demand once the pointer leaves the dashboard
    ///   (`installPointerLeave`).
    ///
    /// Before layer-shell v4 there is no on-demand mode: exclusive then.
    private func setKeyboard(interactive: Bool, relaxed: Bool = false) {
        guard usesLayerShell else { return }
        keyboardInteractive = interactive
        keyboardRelaxed = interactive && (relaxed || focusedOnMap)
        let mode: GtkLayerShellKeyboardMode
        if !interactive {
            mode = GTK_LAYER_SHELL_KEYBOARD_MODE_NONE
        } else if keyboardRelaxed, gtk_layer_get_protocol_version() >= 4 {
            mode = GTK_LAYER_SHELL_KEYBOARD_MODE_ON_DEMAND
        } else {
            mode = GTK_LAYER_SHELL_KEYBOARD_MODE_EXCLUSIVE
        }
        gtk_layer_set_keyboard_mode(gtkWindow, mode)
    }

    /// The pointer left the dashboard (for another monitor): exclusive
    /// becomes on demand, and the compositor gives the keyboard to what
    /// the user turns to.
    private func installPointerLeave() {
        let controller = gtk_event_controller_motion_new()!
        let leave: @convention(c) (UnsafeMutableRawPointer?, gpointer?) -> Void = { _, data in
            Box<() -> Void>.from(data)()
        }
        let relax: () -> Void = { [weak self] in
            guard let self, self.isVisible, self.keyboardInteractive, !self.keyboardRelaxed else { return }
            self.setKeyboard(interactive: true, relaxed: true)
        }
        connectSignal(UnsafeMutableRawPointer(controller), "leave", leave, data: Box(relax).retained())
        gtk_widget_add_controller(window, controller)
    }

    /// Every node's final frame in window coordinates, in tree order, with
    /// `clipped` (cut by the window, the popup's card or a `clip` ancestor) and `truncated`
    /// (a text cut by `lines`), for `--frames`.
    public func frames() -> [RenderedFrame] {
        var result: [RenderedFrame] = []
        let windowBounds = Rect(x: 0, y: 0, width: Double(gtk_widget_get_width(window)), height: Double(gtk_widget_get_height(window)))
        func frame(of view: NodeView) -> Rect? {
            var bounds = graphene_rect_t()
            guard gtk_widget_compute_bounds(view.widget, window, &bounds) != 0 else { return nil }
            return Rect(x: Double(bounds.origin.x), y: Double(bounds.origin.y),
                        width: Double(bounds.size.width), height: Double(bounds.size.height))
        }
        func visit(_ view: NodeView, clipRect: Rect) {
            guard let frame = frame(of: view) else { return }
            let clipped = !clipRect.contains(frame)
            var truncated = false
            if let label = view.label, view.truncates {
                truncated = pango_layout_is_ellipsized(gtk_label_get_layout(OpaquePointer(label))) != 0
            }
            result.append(RenderedFrame(id: view.node.id, x: frame.x, y: frame.y, width: frame.width, height: frame.height,
                                    clipped: clipped, truncated: truncated))
            let inner = view.node.clip ? clipRect.intersection(frame) : clipRect
            for child in view.children { visit(child, clipRect: inner) }
        }
        if let root = stage.root { visit(root, clipRect: windowBounds) }
        if let card = stage.card, let bounds = frame(of: card) {
            for content in card.children { visit(content, clipRect: windowBounds.intersection(bounds)) }
        }
        return result
    }
}

extension Rect {
    /// With half a point of slack for rounding.
    func contains(_ r: Rect) -> Bool {
        r.x >= x - 0.5 && r.y >= y - 0.5 && r.x + r.width <= x + width + 0.5 && r.y + r.height <= y + height + 0.5
    }

    func intersection(_ r: Rect) -> Rect {
        let x0 = max(x, r.x), y0 = max(y, r.y)
        let x1 = min(x + width, r.x + r.width), y1 = min(y + height, r.y + r.height)
        return Rect(x: x0, y: y0, width: max(0, x1 - x0), height: max(0, y1 - y0))
    }
}

// MARK: - Key names

/// GDK key events in the hotkey grammar: `h`, `2`, `tab`,
/// `shift+tab`, `space`, `enter`, `left`, `escape`, `f5`, with modifiers
/// `cmd` (Super), `ctrl`, `alt` and `shift` in that order.
enum KeyNames {
    private static let named: [UInt32: String] = [
        UInt32(GDK_KEY_Escape): "escape", UInt32(GDK_KEY_Tab): "tab", UInt32(GDK_KEY_ISO_Left_Tab): "tab",
        UInt32(GDK_KEY_Return): "enter", UInt32(GDK_KEY_KP_Enter): "enter", UInt32(GDK_KEY_space): "space",
        UInt32(GDK_KEY_Left): "left", UInt32(GDK_KEY_Right): "right", UInt32(GDK_KEY_Up): "up", UInt32(GDK_KEY_Down): "down",
        UInt32(GDK_KEY_Home): "home", UInt32(GDK_KEY_End): "end", UInt32(GDK_KEY_Page_Up): "pageup",
        UInt32(GDK_KEY_Page_Down): "pagedown", UInt32(GDK_KEY_BackSpace): "backspace", UInt32(GDK_KEY_Delete): "delete",
    ]

    private static let modifierKeys: Set<UInt32> = [
        UInt32(GDK_KEY_Shift_L), UInt32(GDK_KEY_Shift_R), UInt32(GDK_KEY_Control_L), UInt32(GDK_KEY_Control_R),
        UInt32(GDK_KEY_Alt_L), UInt32(GDK_KEY_Alt_R), UInt32(GDK_KEY_Super_L), UInt32(GDK_KEY_Super_R),
        UInt32(GDK_KEY_Meta_L), UInt32(GDK_KEY_Meta_R), UInt32(GDK_KEY_Caps_Lock), UInt32(GDK_KEY_ISO_Level3_Shift),
        UInt32(GDK_KEY_Num_Lock), UInt32(GDK_KEY_Hyper_L), UInt32(GDK_KEY_Hyper_R),
    ]

    static func name(keyval: guint, state: GdkModifierType) -> String? {
        if modifierKeys.contains(keyval) { return nil }
        let has: (GdkModifierType) -> Bool = { state.rawValue & $0.rawValue != 0 }
        var shift = has(GDK_SHIFT_MASK)
        let key: String
        if let name = named[keyval] {
            key = name
            if keyval == UInt32(GDK_KEY_ISO_Left_Tab) { shift = true }
        } else if keyval >= UInt32(GDK_KEY_F1), keyval <= UInt32(GDK_KEY_F20) {
            key = "f\(keyval - UInt32(GDK_KEY_F1) + 1)"
        } else {
            let lower = gdk_keyval_to_lower(keyval)
            let code = gdk_keyval_to_unicode(lower)
            guard code >= 0x21, let scalar = Unicode.Scalar(code) else { return nil }
            key = String(Character(scalar))
            // Shift is part of a symbol ("!"), not a modifier of it; it
            // stays a modifier of letters ("shift+h").
            if lower == keyval, !Character(scalar).isLetter { shift = false }
        }
        var parts: [String] = []
        if has(GDK_SUPER_MASK) || has(GDK_META_MASK) { parts.append("cmd") }
        if has(GDK_CONTROL_MASK) { parts.append("ctrl") }
        if has(GDK_ALT_MASK) { parts.append("alt") }
        if shift { parts.append("shift") }
        parts.append(key)
        return parts.joined(separator: "+")
    }
}
#endif
