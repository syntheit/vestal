#if os(Linux)
import CGtk4
import Foundation
import VestalCore

// MARK: - Stage
//
// The window's content, bottom to top: the background, the view's root node
// (`min(maxWidth, window width)` wide, centered both ways, and shrunk when
// taller than the window), and while a popup is open, the scrim and the
// popup's card.

/// How a change of page is drawn.
struct PageMotionRequest {
    /// +1: the new page comes in from the right; -1: from the left.
    var direction: Int
    /// A slide; otherwise a crossfade.
    var slides: Bool
    var duration: Double
}

final class StageView: NodeView {
    let background: BackgroundArea
    private(set) var root: NodeView?
    private(set) var scrim: ScrimView?
    private(set) var card: CardView?
    /// The page leaving, while a change of page is drawn.
    private(set) var outgoing: NodeView?
    /// The pages, for the dots.
    var pages: RenderPages? {
        didSet {
            guard pages != oldValue else { return }
            gtk_widget_queue_allocate(widget) // a tall root keeps clear of the dots
            gtk_widget_queue_draw(widget)
        }
    }
    private var showsDots: Bool { pages?.showsDots == true }
    /// How far a swipe has dragged the current page, in points.
    var dragOffset = 0.0 {
        didSet { gtk_widget_queue_draw(widget) }
    }
    private var motion: PageMotionRequest?
    private var motionStart = 0.0
    private var motionProgress = 1.0
    private var animationTick: guint = 0

    init(context: RenderContext, background: BackgroundArea) {
        self.background = background
        super.init(chrome: "stage", context: context)
        gtk_widget_set_parent(background.widget, widget)
        // The window clips anyway; this keeps an overflowing root inside.
        gtk_widget_set_overflow(widget, GTK_OVERFLOW_HIDDEN)
        installClicks()
    }

    // MARK: Clicks

    /// What the button went down on. The stage has the only click gesture
    /// and remembers ids: a patch may replace the widget under the pointer
    /// before the release. (A list without `rowId` numbers its rows, so there
    /// it is the row now in that place.)
    private var pressed: RenderInput?

    private func installClicks() {
        let gesture = gtk_gesture_click_new()!
        let handler: @convention(c) (UnsafeMutableRawPointer?, Int32, Double, Double, gpointer?) -> Void = { _, _, x, y, data in
            Box<(Double, Double) -> Void>.from(data)(x, y)
        }
        let press: (Double, Double) -> Void = { [weak self] x, y in self?.pressed = self?.target(x, y) }
        let release: (Double, Double) -> Void = { [weak self] x, y in
            guard let self, let pressed = self.pressed, pressed == self.target(x, y) else { return }
            self.context.send(pressed)
        }
        connectSignal(UnsafeMutableRawPointer(gesture), "pressed", handler, data: Box(press).retained())
        connectSignal(UnsafeMutableRawPointer(gesture), "released", handler, data: Box(release).retained())
        gtk_widget_add_controller(widget, gesture)
    }

    /// What a click at a point does: the innermost `action` node there, or
    /// Esc on the scrim.
    private func target(_ x: Double, _ y: Double) -> RenderInput? {
        var picked = gtk_widget_pick(widget, x, y, GTK_PICK_DEFAULT)
        while let current = picked, current != widget {
            if let view = NodeWidget.view(of: current) {
                if view === scrim { return .key("escape") }
                if view.node.action { return .invoke(id: view.node.id) }
            }
            picked = gtk_widget_get_parent(current)
        }
        return nil
    }

    /// Replaces the view's tree; with `motion`, the old tree leaves while the
    /// new one comes in. Without one, a page change or drag under way goes on
    /// with the new tree.
    func setRoot(_ node: RenderNode, motion: PageMotionRequest? = nil) {
        if motion != nil { endMotion(keepDrag: true) }
        let old = root
        old?.forget()
        let view = NodeView(node: node, context: context, parent: nil)
        // Above the background, below the scrim.
        gtk_widget_insert_after(view.widget, widget, old?.widget ?? background.widget)
        root = view
        guard let old else { return }
        if let motion {
            outgoing = old
            gtk_widget_set_can_target(old.widget, 0)
            self.motion = motion
            motionStart = dragOffset
            dragOffset = 0
            motionProgress = 0
            animate(duration: motion.duration, step: { [weak self] t in
                self?.motionProgress = 1 - (1 - t) * (1 - t)
            }, done: { [weak self] in
                self?.animationTick = 0
                self?.endMotion(keepDrag: false)
            })
        } else {
            gtk_widget_unparent(old.widget)
        }
    }

    // MARK: Pages

    /// Ends a change of page and any drag at once: the old page goes.
    func endMotion(keepDrag: Bool) {
        stopAnimation()
        if let outgoing { gtk_widget_unparent(outgoing.widget) }
        outgoing = nil
        motion = nil
        motionProgress = 1
        if !keepDrag { dragOffset = 0 }
        gtk_widget_queue_draw(widget)
    }

    /// The dragged page returns to rest.
    func springBack() {
        let from = dragOffset
        animate(duration: 0.22, step: { [weak self] t in
            self?.dragOffset = from * (1 - (1 - (1 - t) * (1 - t)))
        }, done: { [weak self] in self?.animationTick = 0 })
    }

    private final class Animation {
        var start: gint64 = 0
        let duration: Double
        let step: (Double) -> Void
        let done: () -> Void
        init(duration: Double, step: @escaping (Double) -> Void, done: @escaping () -> Void) {
            self.duration = duration; self.step = step; self.done = done
        }
    }

    /// Runs `step` with 0...1 on the frame clock for `duration` seconds
    /// (so it costs nothing once done, and nothing while unmapped).
    private func animate(duration: Double, step: @escaping (Double) -> Void, done: @escaping () -> Void) {
        stopAnimation()
        let state = Animation(duration: duration, step: step, done: done)
        let tick: GtkTickCallback = { widget, clock, data in
            let animation = Unmanaged<Animation>.fromOpaque(data!).takeUnretainedValue()
            let now = gdk_frame_clock_get_frame_time(clock)
            if animation.start == 0 { animation.start = now }
            let t = min(1, Double(now - animation.start) / 1_000_000 / animation.duration)
            animation.step(t)
            gtk_widget_queue_draw(widget)
            guard t >= 1 else { return 1 }
            animation.done()
            return 0 // removed; the destroy notify releases `animation`
        }
        animationTick = gtk_widget_add_tick_callback(widget, tick, Unmanaged.passRetained(state).toOpaque(), releaseBox)
    }

    private func stopAnimation() {
        if animationTick != 0 { gtk_widget_remove_tick_callback(widget, animationTick); animationTick = 0 }
    }

    /// Where a layer is drawn and how opaque: nil at rest.
    private func layerMotion(_ view: WidgetPtr) -> (offset: Double, opacity: Double)? {
        let width = Double(gtk_widget_get_width(widget))
        if let motion, let outgoing, view == outgoing.widget {
            return PageMotion.layer(arriving: false, slides: motion.slides, direction: motion.direction, from: motionStart,
                                    progress: motionProgress, width: width)
        }
        if let motion, let root, view == root.widget {
            return PageMotion.layer(arriving: true, slides: motion.slides, direction: motion.direction,
                                    progress: motionProgress, width: width)
        }
        if let root, view == root.widget, dragOffset != 0 { return (dragOffset, 1) }
        return nil
    }

    private func drawDots(_ snapshot: OpaquePointer) {
        guard let pages, showsDots else { return }
        let size = PageMotion.dotSize, spacing = PageMotion.dotSpacing
        let width = Double(gtk_widget_get_width(widget)), height = Double(gtk_widget_get_height(widget))
        let total = Double(pages.items.count) * size + Double(pages.items.count - 1) * spacing
        var x = ((width - total) / 2).rounded()
        let y = (height - PageMotion.dotMargin - size).rounded()
        for index in pages.items.indices {
            let color = context.theme.color(index == pages.index ? "accent" : "dim")
            fillRounded(snapshot, Rect(x: x, y: y, width: size, height: size), radius: size / 2, color: color)
            x += size + spacing
        }
    }

    /// Opens, replaces or closes the popup.
    func setPopup(_ popup: RenderPopup?) {
        if let card {
            card.forget()
            gtk_widget_unparent(card.widget)
            self.card = nil
        }
        guard let popup else {
            if let scrim { gtk_widget_unparent(scrim.widget); self.scrim = nil }
            return
        }
        if scrim == nil {
            let scrim = ScrimView(context: context)
            gtk_widget_set_parent(scrim.widget, widget)
            self.scrim = scrim
        }
        let card = CardView(popup: popup, context: context)
        gtk_widget_set_parent(card.widget, widget)
        self.card = card
    }

    override func allocate(width: Double, height: Double) {
        place(background.widget, Rect(x: 0, y: 0, width: width, height: height))
        if let outgoing { placeRoot(outgoing, width: width, height: height) }
        if let root { placeRoot(root, width: width, height: height) }
        if let scrim { place(scrim.widget, Rect(x: 0, y: 0, width: width, height: height)) }
        if let card {
            let w = min(card.popupWidth, width)
            let h = min(card.fitHeight(forWidth: w).0, height)
            place(card.widget, Rect(x: (width - w) / 2, y: (height - h) / 2, width: w, height: h))
        }
    }

    /// The view's root: `min(maxWidth, width)` wide, centered. Taller than the
    /// window, its padding above and below gives way first, down to 16 (44
    /// above the page dots, which clears them down to a scale of 0.8); then
    /// all of it is scaled down, to 0.7 at least; what is still too tall is
    /// cut at the bottom (layout rule 8).
    private func placeRoot(_ root: NodeView, width: Double, height: Double) {
        let w: Double
        switch root.node.width {
        case .points(let fixed)?: w = root.clampWidth(fixed)
        default: w = root.clampWidth(width)
        }
        root.padding = root.node.padding
        var h: Double
        switch root.node.height {
        case .points(let fixed)?: h = fixed
        case .fill?: h = max(height, root.fitHeight(forWidth: w).0)
        case nil: h = root.fitHeight(forWidth: w).0
        }
        h = root.clampHeight(h)
        var scale = 1.0
        if h > height {
            let top = max(0, root.padding.top - 16), bottom = max(0, root.padding.bottom - (showsDots ? 44 : 16))
            let cut = min(1, (h - height) / (top + bottom))
            root.padding.top -= top * cut
            root.padding.bottom -= bottom * cut
            h -= (top + bottom) * cut
            scale = min(1, max(0.7, height / h))
        }
        root.setHinting(scale == 1)
        let frame = Rect(x: (width - w * scale) / 2, y: max(0, (height - h * scale) / 2), width: w, height: h)
        place(root.widget, frame, scale: scale)
    }

    override func snapshot(_ snapshot: OpaquePointer) {
        // Bottom to top; the dots sit over the pages and under a popup.
        var dotsDrawn = false
        var child = gtk_widget_get_first_child(widget)
        while let current = child {
            if !dotsDrawn, current == scrim?.widget || current == card?.widget {
                drawDots(snapshot)
                dotsDrawn = true
            }
            if let layer = layerMotion(current) {
                gtk_snapshot_save(snapshot)
                var point = graphene_point_t(x: Float(layer.offset), y: 0)
                gtk_snapshot_translate(snapshot, &point)
                gtk_snapshot_push_opacity(snapshot, layer.opacity)
                gtk_widget_snapshot_child(widget, current, snapshot)
                gtk_snapshot_pop(snapshot)
                gtk_snapshot_restore(snapshot)
            } else {
                gtk_widget_snapshot_child(widget, current, snapshot)
            }
            child = gtk_widget_get_next_sibling(current)
        }
        if !dotsDrawn { drawDots(snapshot) }
    }
}

/// The dimmed backdrop behind a popup. A click on it is Esc.
final class ScrimView: NodeView {
    init(context: RenderContext) {
        super.init(chrome: "scrim", context: context)
    }

    override func allocate(width: Double, height: Double) {}

    override func snapshot(_ snapshot: OpaquePointer) {
        let bounds = Rect(x: 0, y: 0, width: Double(gtk_widget_get_width(widget)), height: Double(gtk_widget_get_height(widget)))
        fillRounded(snapshot, bounds, radius: 0, color: context.theme.color("scrim"))
    }
}

/// The popup's card: a solid `bg` card, radius 14, a stroke of 10% `text`
/// and a soft shadow, holding the popup's node at the popup's width.
final class CardView: NodeView {
    static let radius = 14.0
    let popupWidth: Double
    private let content: NodeView

    init(popup: RenderPopup, context: RenderContext) {
        popupWidth = popup.width
        content = NodeView(node: popup.node, context: context, parent: nil)
        super.init(chrome: popup.id, context: context)
        content.parent = self
        children = [content]
        gtk_widget_set_parent(content.widget, widget)
    }

    override func forget() {
        content.forget()
    }

    override func fitHeight(forWidth width: Double) -> (Double, Double?) {
        content.fitHeight(forWidth: width)
    }

    override func allocate(width: Double, height: Double) {
        place(content.widget, Rect(x: 0, y: 0, width: width, height: height))
    }

    override func snapshot(_ snapshot: OpaquePointer) {
        let bounds = Rect(x: 0, y: 0, width: Double(gtk_widget_get_width(widget)), height: Double(gtk_widget_get_height(widget)))
        var rounded = GskRoundedRect()
        var rect = bounds.graphene
        gsk_rounded_rect_init_from_rect(&rounded, &rect, Float(Self.radius))
        var shadow = RGBA(r: 0, g: 0, b: 0, a: 0.5).gdk
        gtk_snapshot_append_outset_shadow(snapshot, &rounded, &shadow, 0, 12, 0, 24)
        fillRounded(snapshot, bounds, radius: Self.radius, color: context.theme.color("bg"))
        pushRoundedClip(snapshot, bounds, radius: Self.radius)
        snapshotChildren(snapshot)
        gtk_snapshot_pop(snapshot)
        var widths: [Float] = [1, 1, 1, 1]
        let stroke = context.theme.color("text@0.1").gdk
        var colors = [stroke, stroke, stroke, stroke]
        gtk_snapshot_append_border(snapshot, &rounded, &widths, &colors)
    }
}
#endif
