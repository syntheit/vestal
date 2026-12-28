#if os(Linux)
import CGtk4
import Foundation
import VestalCore

// MARK: - Background area
//
// The GtkGLArea behind the dashboard. It draws the shader of
// `theme.background` (BackgroundPass, BackgroundLibrary.swift) at
// `theme.backgroundFPS` over the self-blurred desktop when there is one
// (`theme.backdrop: "self"`, SelfBlur.swift; blurred once per show by
// BackdropBlur). GTK composites the area as premultiplied, over the window's
// translucent `bg` and the compositor's blur; with the self-blurred desktop
// it is one opaque layer, the whole background, and with `blur` that alone,
// drawn once per show.
//
// It renders only while the dashboard is shown: a timer queues the frames,
// and `stop()` removes it. Without GL (no EGL, or a context that fails) the
// area hides itself and the background is the plain blur.

final class BackgroundArea {
    let widget: WidgetPtr
    private var area: UnsafeMutablePointer<GtkGLArea> { cast(widget) }
    private var vao: GLuint = 0
    private var header = ""
    private var timerId: guint = 0
    private(set) var failed = false
    private var running = false
    /// Called once when GL fails (at realize, or blurring a backdrop), so
    /// the window can fall back to the compositor's blur.
    var onFailure: (() -> Void)?

    private let pass = BackgroundPass()
    /// The shader to draw; nil for `blur` and `none`, and when it can't be.
    var settings: BackgroundSettings? {
        didSet {
            guard settings != oldValue else { return }
            if running, settings?.movingFPS != oldValue?.movingFPS { stop(); start() }
            gtk_gl_area_queue_render(area)
        }
    }
    /// The palette's `bg`, and how much of it covers the backdrop.
    var tint = RGBA.clear {
        didSet { if tint != oldValue { gtk_gl_area_queue_render(area) } }
    }
    /// `RenderTheme.backdropCap`.
    var cap = 1.0 {
        didSet { if cap != oldValue { gtk_gl_area_queue_render(area) } }
    }

    /// A screenshot's moment, in seconds (`freeze`); nil: the clock's.
    private var frozenTime: Double?
    private var drewFrozen = false

    // The backdrop: a capture waiting for the next frame to blur it, then
    // the blurred texture.
    private let blur = BackdropBlur()
    private var pendingCapture: OutputCapture?
    private var pendingRadius = 0.0
    /// Whether a backdrop is set (waiting to be blurred, or drawn).
    private var hasBackdrop = false
    /// Called after each blur, for the log, with the milliseconds it took
    /// when traced.
    var onBackdropBlurred: ((Double?) -> Void)?

    init() {
        widget = gtk_gl_area_new()
        gtk_gl_area_set_has_depth_buffer(area, 0)
        gtk_gl_area_set_has_stencil_buffer(area, 0)
        // Frames come from the frame timer only.
        gtk_gl_area_set_auto_render(area, 0)
        gtk_widget_set_can_target(widget, 0)
        g_object_ref_sink(UnsafeMutableRawPointer(widget))

        let weakSelf: () -> BackgroundArea? = { [weak self] in self }
        onWidgetSignal(widget, "realize") { weakSelf()?.realize() }
        onWidgetSignal(widget, "unrealize") { weakSelf()?.unrealize() }
        let render: @convention(c) (UnsafeMutableRawPointer?, OpaquePointer?, gpointer?) -> gboolean = { _, _, data in
            Box<() -> BackgroundArea?>.from(data)()?.render()
            return 1
        }
        connectSignal(widget, "render", render, data: Box(weakSelf).retained())
    }

    deinit {
        stop()
        g_object_unref(UnsafeMutableRawPointer(widget))
    }

    /// Draw while mapped: frame after frame when the background moves, else
    /// one now.
    func start() {
        running = true
        guard !failed else { return }
        guard let fps = settings?.movingFPS else { return gtk_gl_area_queue_render(area) }
        guard timerId == 0 else { return }
        // A timer at the background's rate queues each frame, so the frame
        // clock wakes only when one is due. The shader is time-based, so a
        // late timer drops no motion.
        let due: VoidHandler = { [weak self] in
            guard let self, gtk_widget_get_mapped(self.widget) != 0 else { return }
            gtk_gl_area_queue_render(self.area)
        }
        let thunk: GSourceFunc = { data in
            Box<VoidHandler>.from(data)()
            return 1 // G_SOURCE_CONTINUE
        }
        timerId = g_timeout_add_full(G_PRIORITY_DEFAULT, guint(1000 / fps), thunk, Box<VoidHandler>(due).retained(), releaseBox)
    }

    /// Stop drawing (the dashboard is hidden).
    func stop() {
        running = false
        pass.pause()
        if timerId != 0 {
            g_source_remove(timerId)
            timerId = 0
        }
    }

    /// Runs `snapshot`, which draws the area into a picture, with the
    /// background as it is at `seconds`. False: the area is shown but has
    /// no GL yet, so the picture is without it.
    func freeze(at seconds: Double, during snapshot: () -> Void) -> Bool {
        frozenTime = seconds
        drewFrozen = false
        gtk_gl_area_queue_render(area)
        snapshot()
        frozenTime = nil
        gtk_gl_area_queue_render(area)
        return drewFrozen || gtk_widget_get_visible(widget) == 0
    }

    // MARK: Backdrop

    /// Draws `capture` blurred by `radius` (in the capture's pixels) under
    /// the background from the next frame on. The blur runs in that frame,
    /// once.
    func setBackdrop(_ capture: OutputCapture, radius: Double) {
        pendingCapture = capture
        pendingRadius = radius
        hasBackdrop = true
        gtk_gl_area_queue_render(area)
    }

    /// Drops the backdrop and frees its texture (and a capture not yet
    /// blurred).
    func clearBackdrop() {
        pendingCapture = nil
        hasBackdrop = false
        guard gtk_widget_get_realized(widget) != 0 else { return }
        gtk_gl_area_make_current(area)
        guard gtk_gl_area_get_error(area) == nil else { return }
        blur.releaseResult()
    }

    // MARK: GL

    private func realize() {
        gtk_gl_area_make_current(area)
        if let error = gtk_gl_area_get_error(area) {
            fail(String(cString: error.pointee.message))
            return
        }
        let es = gtk_gl_area_get_api(area) == GDK_GL_API_GLES
        header = es ? "#version 300 es\nprecision highp float;\n" : "#version 150\n"
        if let error = pass.prepare(header: header) { return fail(error.description) }
        // Core profiles need a vertex array bound, even with no buffers. The
        // context is the area's own, so it stays bound.
        epoxy_glGenVertexArrays!(1, &vao)
        epoxy_glBindVertexArray!(vao)
        // The other programs now too, not in a show's first frame. A failure
        // here is reported when a frame needs them (it tries again).
        if let settings { _ = pass.prepare(header: header, name: settings.name) }
        _ = blur.prepare(header: header)
        if running { start() }
    }

    private func unrealize() {
        gtk_gl_area_make_current(area)
        guard gtk_gl_area_get_error(area) == nil else { return }
        blur.destroy()
        pass.destroy()
        if vao != 0 { epoxy_glDeleteVertexArrays!(1, &vao); vao = 0 }
        // A backdrop set while realized is gone with its texture; the next
        // show captures again.
        if pendingCapture == nil { hasBackdrop = false }
    }

    private func render() {
        let scale = Int(gtk_widget_get_scale_factor(widget))
        let width = Int(gtk_widget_get_width(widget)) * scale, height = Int(gtk_widget_get_height(widget)) * scale
        guard vao != 0, width > 0, height > 0 else { return }
        if frozenTime != nil { drewFrozen = true }
        if let capture = pendingCapture {
            pendingCapture = nil
            blurBackdrop(capture)
        }
        if let settings, let error = pass.draw(settings, header: header, width: width, height: height, frozenTime: frozenTime) {
            uiLog("linux ui: can't draw the \(settings.name) background (\(error.description)); drawing the plain background")
            self.settings = nil
        }
        // Both leave framebuffers of their own bound.
        gtk_gl_area_attach_buffers(area)
        epoxy_glViewport!(0, 0, GLsizei(width), GLsizei(height))
        // A screenshot never shows the desktop.
        pass.composite(background: settings != nil, over: hasBackdrop && frozenTime == nil ? blur.texture : 0,
                       tint: tint, cap: cap)
    }

    /// Runs the blur, inside `render`, with the context current.
    private func blurBackdrop(_ capture: OutputCapture) {
        if let error = blur.prepare(header: header) {
            return backdropFailed(error.description)
        }
        switch blur.run(capture, radius: pendingRadius) {
        case .success(let milliseconds): onBackdropBlurred?(milliseconds)
        case .failure(let error): backdropFailed(error.description)
        }
    }

    private func backdropFailed(_ why: String) {
        uiLog("linux ui: can't blur the backdrop (\(why)); the window is translucent over whatever blur the compositor adds")
        hasBackdrop = false
        blur.releaseResult()
        // The window goes back to its translucent tint (the dashboard
        // decides; this frame draws the background alone).
        onFailure?()
    }

    private func fail(_ why: String) {
        uiLog("linux ui: no animated background (\(why)); drawing the plain background")
        failed = true
        hasBackdrop = false
        pendingCapture = nil
        stop()
        gtk_widget_set_visible(widget, 0)
        onFailure?()
    }
}
#endif
