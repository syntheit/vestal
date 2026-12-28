#if os(Linux)
import CGtk4
import Foundation
import VestalCore

// MARK: - Clock faces
//
// The drawing of `analog` and `flip` nodes and the marks of a `ring`, from
// the numbers in VestalCore's ClockGeometry.swift (angles, geometry, the tiles
// that change), line for line the macOS UI's (VestalMac/Render/RenderClockFaces.swift).
// All but `analog` is drawn with cairo, text with Pango through cairo.
//
// Nothing runs while the dashboard is hidden: a fold uses the widget's
// frame clock (it stops with the window), and a hand's timer exists only
// between the widget's `map` and `unmap`.

/// What a clock face keeps: its animation sources, and a fold in progress.
final class FaceState {
    /// The frames a second of a sweeping hand.
    static let sweepFPS = 30
    var tick: guint = 0
    var timer: guint = 0
    /// A fold: when it started (monotonic microseconds) and the characters the
    /// changed tiles showed before.
    var foldStart: gint64 = 0
    var before: [Int: String] = [:]
    /// How an analog face's seconds move (`none`, `step`, `sweep`), chosen
    /// when it is mapped.
    private(set) var mode = "none"
    /// An analog face without its hands, drawn once, and what it was drawn for.
    private var face: OpaquePointer?
    private var faceTime: (day: Int, isDay: Bool)?

    deinit { dropFace() }

    func dropFace() {
        if let face { gsk_render_node_unref(face) }
        face = nil
    }

    /// The face as `draw` drew it for that day of the month, by day or by night.
    func face(day: Int, isDay: Bool, draw: (OpaquePointer) -> Void) -> OpaquePointer? {
        if let face, let faceTime, faceTime == (day, isDay) { return face }
        dropFace()
        let snapshot = gtk_snapshot_new()!
        draw(snapshot)
        face = gtk_snapshot_free_to_node(snapshot)
        faceTime = (day, isDay)
        return face
    }

    /// Redraws an analog face from now on: a sweeping hand at `sweepFPS`, a
    /// stepping one on the wall clock's seconds, as the digital clocks change,
    /// and the others every 5 seconds. A timer, not the frame clock: a smooth
    /// hand needs no more, and the clock stays asleep between frames.
    func run(_ widget: WidgetPtr, mode: String) {
        self.mode = mode
        let step = mode == "step" ? 1.0 : 5
        let passed = Date().timeIntervalSince1970.truncatingRemainder(dividingBy: step)
        let wait = mode == "sweep" ? 1000 / Self.sweepFPS : Int((step - passed) * 1000) + 1
        timer = afterMilliseconds(UInt32(wait)) { [weak self] in
            gtk_widget_queue_draw(widget)
            self?.run(widget, mode: mode)
        }
    }

    func stop(_ widget: WidgetPtr?) {
        if tick != 0, let widget { gtk_widget_remove_tick_callback(widget, tick) }
        tick = 0
        if timer != 0 { g_source_remove(timer) }
        timer = 0
    }
}

extension NodeView {
    // MARK: Starting

    /// An analog face redraws itself: 30 times a second for a sweeping hand,
    /// every second (or five) otherwise, only while mapped.
    func startAnalog(_ analog: RenderNode.Analog) {
        let state = FaceState()
        faceState = state
        onSignal(widget, "map") { [weak self, weak state] in
            guard let self, let state else { return }
            state.stop(self.widget)
            state.run(self.widget, mode: LinuxDashboard.reducedMotion && analog.seconds == "sweep" ? "step" : analog.seconds)
        }
        onSignal(widget, "unmap") { [weak self, weak state] in
            guard let self, let state else { return }
            state.stop(self.widget)
        }
    }

    /// A flip face folds the tiles that changed since the node of the same id
    /// was last built (the context remembers them: a patch builds a new view).
    func startFlip(_ flip: RenderNode.Flip) {
        let state = FaceState()
        faceState = state
        let characters = FlipLayout.characters(flip.layout)
        let previous = context.flipMemory[node.id]
        context.flipMemory[node.id] = characters
        guard let previous, flip.animate, !LinuxDashboard.reducedMotion, RenderClock.override == nil else { return }
        let changed = FlipLayout.changedTiles(old: previous, new: characters)
        guard !changed.isEmpty else { return }
        for index in changed { state.before[index] = previous[index] }
        state.foldStart = g_get_monotonic_time()
        // The frame clock runs only while the widget is mapped; a fold begun
        // hidden is simply over when it is shown.
        let tick: GtkTickCallback = { widget, _, data in
            let state = Unmanaged<FaceState>.fromOpaque(data!).takeUnretainedValue()
            gtk_widget_queue_draw(widget)
            let elapsed = Double(g_get_monotonic_time() - state.foldStart) / 1000
            if elapsed >= FlipTiming.halfMilliseconds * 2 {
                state.before = [:]
                state.tick = 0
                return 0 // removed; the destroy notify releases `state`
            }
            return 1
        }
        state.tick = gtk_widget_add_tick_callback(widget, tick, Unmanaged.passRetained(state).toOpaque(), releaseBox)
    }

    // MARK: Matrix

    func drawMatrix(_ snapshot: OpaquePointer, _ matrix: RenderNode.Matrix, _ box: Rect) {
        guard box.width > 0, box.height > 0 else { return }
        let theme = context.theme
        let layout = matrix.layout
        let lit = theme.color(matrix.color)
        let off = matrix.offColor.map { theme.color($0) } ?? RGBA(r: 1, g: 1, b: 1, a: 0.065)
        var rect = box.graphene
        let cr = gtk_snapshot_append_cairo(snapshot, &rect)
        defer { cairo_destroy(cr) }
        cairo_translate(cr, box.x + (box.width - layout.width) / 2, box.y + (box.height - layout.height) / 2)
        for cell in layout.cells {
            switch cell.kind {
            case .dot:
                cairo_arc(cr, cell.x, cell.y, cell.radius, 0, 2 * .pi)
            case .rect:
                roundedPath(cr, Rect(x: cell.x, y: cell.y, width: cell.width, height: cell.height), radius: cell.radius)
            case .polygon:
                var i = 0
                while i + 1 < cell.points.count {
                    if i == 0 { cairo_move_to(cr, cell.points[i], cell.points[i + 1]) } else { cairo_line_to(cr, cell.points[i], cell.points[i + 1]) }
                    i += 2
                }
                cairo_close_path(cr)
            }
            setSource(cr, cell.lit ? lit : off)
            cairo_fill(cr)
        }
    }

    // MARK: Moon

    func drawMoon(_ snapshot: OpaquePointer, _ moon: RenderNode.Moon, _ box: Rect) {
        let side = min(box.width, box.height)
        guard side > 0 else { return }
        let theme = context.theme
        var rect = box.graphene
        let cr = gtk_snapshot_append_cairo(snapshot, &rect)
        defer { cairo_destroy(cr) }
        let x = box.x + (box.width - side) / 2, y = box.y + (box.height - side) / 2
        let r = MoonGeometry.radius(size: side)
        cairo_arc(cr, x + side / 2, y + side / 2, r, 0, 2 * .pi)
        setSource(cr, moon.trackColor.map { theme.color($0) } ?? RGBA(r: 1, g: 1, b: 1, a: 0.08))
        cairo_fill(cr)
        let points = MoonGeometry.litOutline(phase: moon.phase, size: side)
        guard let first = points.first else { return }
        cairo_move_to(cr, x + first.x, y + first.y)
        for p in points.dropFirst() { cairo_line_to(cr, x + p.x, y + p.y) }
        cairo_close_path(cr)
        setSource(cr, theme.color(moon.color))
        cairo_fill(cr)
    }

    // MARK: Analog

    func drawAnalog(_ snapshot: OpaquePointer, _ analog: RenderNode.Analog, _ box: Rect) {
        guard box.width > 0, box.height > 0 else { return }
        let theme = context.theme
        let g = analog.geometry
        let time = AnalogMath.time(RenderClock.now(), zone: analog.zone)
        let angles = AnalogMath.angles(time, mode: faceState?.mode ?? analog.seconds)
        let ink = theme.color(analog.color)
        gtk_snapshot_save(snapshot)
        defer { gtk_snapshot_restore(snapshot) }
        var origin = graphene_point_t(x: Float(box.x + (box.width - g.size) / 2), y: Float(box.y + (box.height - g.size) / 2))
        gtk_snapshot_translate(snapshot, &origin)
        let face = faceState?.face(day: time.day, isDay: AnalogMath.isDay(hour: time.hour)) { drawFace($0, analog, g, time, ink) }
        if let face { gtk_snapshot_append_node(snapshot, face) }

        func hand(_ hand: AnalogGeometry.Hand, _ degrees: Double, _ color: RGBA) {
            drawSpoke(snapshot, center: g.center, degrees: degrees, from: -hand.tail, to: hand.length, width: hand.width, color: color)
        }
        hand(g.hour, angles.hour, ink)
        hand(g.minute, angles.minute, ink)
        if let second = g.second {
            let color = theme.color(analog.secondsColor)
            hand(second, angles.second, color)
            let weight = AnalogMath.point(center: g.center, radius: -g.secondDotOffset, degrees: angles.second)
            fillCircle(snapshot, weight, radius: g.secondDotRadius, color: color)
        }
        fillCircle(snapshot, (g.center, g.center), radius: g.pivotRadius, color: theme.color(analog.pivotColor))
        fillCircle(snapshot, (g.center, g.center), radius: g.pivotHole, color: theme.color("bg"))
    }

    /// Everything under the hands.
    private func drawFace(_ snapshot: OpaquePointer, _ analog: RenderNode.Analog, _ g: AnalogGeometry, _ time: AnalogMath.Time, _ ink: RGBA) {
        let theme = context.theme
        let c = g.center
        let dayFace = theme.color(analog.faceColor, default: "text@0.035")
        fillCircle(snapshot, (c, c), radius: g.faceRadius,
                   color: AnalogMath.isDay(hour: time.hour) ? dayFace : (analog.nightFaceColor.map { theme.color($0) } ?? dayFace))
        // Borders are inside their edge, and these lie on it. At a fractional
        // scale GTK draws the joint of two half circles twice, so the corners
        // stop a point short of meeting.
        let edge = g.faceRadius + 0.5
        strokeRounded(snapshot, Rect(x: c - edge, y: c - edge, width: 2 * edge, height: 2 * edge), radius: edge - 1, width: 1,
                      color: theme.color(analog.color + (analog.ticks == "none" ? "@0.18" : "@0.2")))
        fillCircle(snapshot, (c, g.dotY), radius: g.dotRadius, color: ink.withAlpha(0.75))
        for mark in g.dotMarks {
            fillCircle(snapshot, AnalogMath.point(center: c, radius: g.tickDotOrbit, degrees: mark.degrees),
                       radius: mark.major ? g.tickDotMajorRadius : g.tickDotRadius, color: ink.withAlpha(0.6))
        }
        for tick in g.ticks {
            drawSpoke(snapshot, center: c, degrees: tick.degrees, from: g.tickOuter - (tick.major ? g.hourTickLength : g.minuteTickLength),
                      to: g.tickOuter, width: tick.major ? g.hourTickWidth : g.minuteTickWidth, color: ink.withAlpha(tick.major ? 0.85 : 0.32))
        }
        func text(_ text: String, role: String, size: Double, weight: Int, x: Double, y: Double) {
            let layout = chartLayout(text, role: role, size: size, weight: weight)
            drawChartLayout(snapshot, layout, x: x - chartLayoutSize(layout).width / 2, centerY: y, color: ink)
        }
        if g.numeralSize > 0 {
            for hour in 1...12 {
                let p = AnalogMath.point(center: c, radius: g.numeralRadius, degrees: Double(hour) * 30)
                text("\(hour)", role: "sans", size: g.numeralSize, weight: 300, x: p.x, y: p.y)
            }
        }
        if let window = g.window {
            fillRounded(snapshot, Rect(x: window.x, y: window.y, width: window.width, height: window.height), radius: 3,
                        color: RGBA(r: 0, g: 0, b: 0, a: 0.35))
            strokeRounded(snapshot, Rect(x: window.x - 0.5, y: window.y - 0.5, width: window.width + 1, height: window.height + 1),
                          radius: 3.5, width: 1, color: ink.withAlpha(0.22))
            text("\(time.day)", role: "mono", size: window.fontSize, weight: 500,
                 x: window.x + window.width / 2, y: window.y + window.height / 2)
        }
    }

    /// A line with round ends, `from` to `to` points off the center, at
    /// `degrees` clockwise from twelve.
    private func drawSpoke(_ snapshot: OpaquePointer, center: Double, degrees: Double, from: Double, to: Double, width: Double, color: RGBA) {
        gtk_snapshot_save(snapshot)
        var point = graphene_point_t(x: Float(center), y: Float(center))
        gtk_snapshot_translate(snapshot, &point)
        gtk_snapshot_rotate(snapshot, Float(degrees))
        fillRounded(snapshot, Rect(x: -width / 2, y: -to - width / 2, width: width, height: to - from + width), radius: width / 2, color: color)
        gtk_snapshot_restore(snapshot)
    }

    private func fillCircle(_ snapshot: OpaquePointer, _ center: (x: Double, y: Double), radius: Double, color: RGBA) {
        fillRounded(snapshot, Rect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius), radius: radius, color: color)
    }

    // MARK: Flip

    func drawFlip(_ snapshot: OpaquePointer, _ flip: RenderNode.Flip, _ box: Rect) {
        guard box.width > 0, box.height > 0 else { return }
        let theme = context.theme
        let layout = flip.layout
        let scale = flip.size / 90
        let top = theme.color(flip.tile), bottom = theme.color(flip.tileBottom), ink = theme.color(flip.color)
        let squares = FlipLayout.colonSquares(height: layout.height, scale: scale)
        let state = faceState
        let elapsed: Double? = (state?.before.isEmpty ?? true) || RenderClock.override != nil ? nil : Double(g_get_monotonic_time() - (state?.foldStart ?? 0)) / 1000
        var rect = box.graphene
        let cr = gtk_snapshot_append_cairo(snapshot, &rect)
        defer { cairo_destroy(cr) }
        cairo_translate(cr, box.x + (box.width - layout.width) / 2, box.y + (box.height - layout.height) / 2)
        for item in layout.items {
            switch item.kind {
            case .space:
                break
            case .colon:
                for y in squares.y {
                    roundedPath(cr, Rect(x: item.x + (item.width - squares.side) / 2, y: y, width: squares.side, height: squares.side),
                                radius: 2 * scale)
                    setSource(cr, ink.withAlpha(0.75))
                    cairo_fill(cr)
                }
            case .tile:
                let frame = Rect(x: item.x, y: item.y, width: item.width, height: item.height)
                let fontSize = item.big ? flip.size : flip.smallSize
                let radius = (item.big ? 8 : 5) * scale
                let old = elapsed == nil ? nil : state?.before[item.index]
                let angles = elapsed.flatMap { FlipTiming.angles(elapsed: $0) }
                // Under the flaps: the new top half, and the old bottom half
                // until the fold ends.
                drawHalf(cr, frame, radius, upper: true, character: item.character, size: fontSize, color: top, ink: ink, scale: 1)
                drawHalf(cr, frame, radius, upper: false, character: (angles != nil ? old : nil) ?? item.character,
                         size: fontSize, color: bottom, ink: ink, scale: 1)
                if let angles, let old {
                    if angles.top < 90 {
                        drawHalf(cr, frame, radius, upper: true, character: old, size: fontSize, color: top, ink: ink,
                                 scale: cos(angles.top * .pi / 180))
                    } else {
                        drawHalf(cr, frame, radius, upper: false, character: item.character, size: fontSize, color: bottom, ink: ink,
                                 scale: cos(angles.bottom * .pi / 180))
                    }
                }
                // The seam and the notches at its ends.
                setSource(cr, RGBA(r: 0, g: 0, b: 0, a: 0.6))
                cairo_rectangle(cr, frame.x, frame.y + frame.height / 2 - 0.5, frame.width, 1)
                cairo_fill(cr)
                let notchWidth = (item.big ? 3.0 : 2.0) * scale, notchHeight = (item.big ? 8.0 : 5.0) * scale
                for x in [frame.x, frame.x + frame.width - notchWidth] {
                    roundedPath(cr, Rect(x: x, y: frame.y + frame.height / 2 - notchHeight / 2, width: notchWidth, height: notchHeight), radius: 1)
                    setSource(cr, RGBA(r: 0, g: 0, b: 0, a: 0.55))
                    cairo_fill(cr)
                }
            }
        }
    }

    /// One half of a tile showing `character`, squashed towards the seam by
    /// `scale` (1: flat on, 0: edge on).
    private func drawHalf(_ cr: OpaquePointer?, _ frame: Rect, _ radius: Double, upper: Bool, character: String, size: Double,
                          color: RGBA, ink: RGBA, scale: Double) {
        guard scale > 0.001 else { return }
        let seam = frame.y + frame.height / 2
        cairo_save(cr)
        cairo_translate(cr, 0, seam)
        cairo_scale(cr, 1, scale)
        cairo_translate(cr, 0, -seam)
        if upper {
            cairo_rectangle(cr, frame.x, frame.y, frame.width, frame.height / 2)
        } else {
            cairo_rectangle(cr, frame.x, seam, frame.width, frame.height / 2)
        }
        cairo_clip(cr)
        roundedPath(cr, frame, radius: radius)
        setSource(cr, color)
        cairo_fill(cr)
        faceText(cr, character, role: "sans", size: size, weight: 600, color: ink, x: frame.x + frame.width / 2, y: seam)
        cairo_restore(cr)
    }

    // MARK: Ring marks

    /// The marks, labels and end dot of a ring, over its arc.
    func drawRingMarks(_ cr: OpaquePointer?, _ ring: RenderNode.Ring, _ g: RingGeometry, cx: Double, cy: Double) {
        let theme = context.theme
        let ink = theme.color("text")
        if ring.ticks > 0 {
            cairo_set_line_cap(cr, CAIRO_LINE_CAP_BUTT)
            for index in 0..<ring.ticks {
                let major = g.isMajor(index)
                let radii = g.tickRadii(major: major)
                let angle = g.angle(at: g.tickFraction(index))
                let a = RingGeometry.offset(radius: radii.inner, angle: angle), b = RingGeometry.offset(radius: radii.outer, angle: angle)
                cairo_move_to(cr, cx + a.x, cy + a.y)
                cairo_line_to(cr, cx + b.x, cy + b.y)
                setSource(cr, ink.withAlpha(major ? 0.5 : 0.2))
                cairo_set_line_width(cr, major ? 1.5 : 1)
                cairo_stroke(cr)
            }
        }
        for (index, label) in ring.labels.enumerated() where !label.isEmpty {
            let p = RingGeometry.offset(radius: g.labelRadius, angle: g.angle(at: g.labelFraction(index, of: ring.labels.count)))
            faceText(cr, label, role: "mono", size: 10, weight: 400, color: theme.color("dim"), x: cx + p.x, y: cy + p.y)
        }
        if ring.dot {
            let p = RingGeometry.offset(radius: g.radius, angle: g.angle(at: min(max(ring.value, 0), 1)))
            cairo_arc(cr, cx + p.x, cy + p.y, max(ring.thickness, 2) * 1.1, 0, 2 * .pi)
            setSource(cr, theme.color(ring.dotColor, default: "text"))
            cairo_fill(cr)
        }
    }

    // MARK: Helpers

    /// `text` centered on (x, y), in a font role, through Pango on cairo.
    private func faceText(_ cr: OpaquePointer?, _ text: String, role: String, size: Double, weight: Int, color: RGBA, x: Double, y: Double) {
        guard let layout = pango_cairo_create_layout(cr) else { return }
        let desc = context.theme.fontDescription(role: role, size: size, weight: weight)
        pango_layout_set_font_description(layout, desc)
        pango_font_description_free(desc)
        pango_layout_set_text(layout, text, -1)
        var width: Int32 = 0, height: Int32 = 0
        pango_layout_get_pixel_size(layout, &width, &height)
        cairo_move_to(cr, x - Double(width) / 2, y - Double(height) / 2)
        setSource(cr, color)
        pango_cairo_show_layout(cr, layout)
        g_object_unref(UnsafeMutableRawPointer(layout))
    }

    /// A rounded rectangle as the current path.
    private func roundedPath(_ cr: OpaquePointer?, _ r: Rect, radius: Double) {
        let rad = max(0, min(radius, r.width / 2, r.height / 2))
        cairo_new_sub_path(cr)
        cairo_arc(cr, r.x + r.width - rad, r.y + rad, rad, -.pi / 2, 0)
        cairo_arc(cr, r.x + r.width - rad, r.y + r.height - rad, rad, 0, .pi / 2)
        cairo_arc(cr, r.x + rad, r.y + r.height - rad, rad, .pi / 2, .pi)
        cairo_arc(cr, r.x + rad, r.y + rad, rad, .pi, 3 * .pi / 2)
        cairo_close_path(cr)
    }
}
#endif
