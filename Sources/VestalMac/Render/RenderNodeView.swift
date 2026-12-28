#if os(macOS)
import AppKit
import SwiftUI
import VestalCore

// MARK: - Node views
//
// One SwiftUI view per render-model node: the box (`NodeBoxLayout`
// with background, border, radius, clip, opacity and the click target)
// around the type's content. Containers lay out their children with the
// layouts in RenderLayout.swift; texts, icons, bars, rings, sparklines and
// dividers draw themselves. The drawing follows the GTK UI's, and the
// legacy SwiftUI widgets where they set the look (RoundedRectangle bars, the
// system font, SF Symbols for icons).

struct RenderNodeView: View {
    @ObservedObject var handle: NodeHandle
    /// The parent stack's axis, for a spacer's `min`.
    var parentAxis: RenderAxis?
    /// Of a view's root (`NodeBoxLayout`).
    var window: (height: Double, bottomPadding: Double)?

    @Environment(\.renderStyle) private var style
    @Environment(\.renderStore) private var store
    @Environment(\.renderFrames) private var frames

    var body: some View {
        let node = handle.node
        let _ = (LayoutCounters.bodies += 1)
        NodeBoxLayout(spec: handle.spec, intrinsic: intrinsic(node), window: window) {
            content(node).accessibilityHidden(node.isDrawing)
        }
        .background {
            if let frames { FrameProbe(handle: handle, collector: frames) }
        }
        .modifier(NodeChrome(node: node, holdsAction: handle.holdsAction, style: style, store: store))
        .layoutValue(key: NodeSpecKey.self, value: handle.spec)
    }

    // MARK: Content

    @ViewBuilder
    private func content(_ node: RenderNode) -> some View {
        switch node.content {
        case .stack(let s):
            StackLayout(stack: s) {
                ForEach(handle.children) { RenderNodeView(handle: $0, parentAxis: s.axis) }
            }
        case .grid(let g):
            GridLayout(grid: g) {
                ForEach(handle.children) { RenderNodeView(handle: $0, parentAxis: nil) }
            }
        case .text(let t):
            RenderText(text: t, style: style)
        case .unknown:
            // A newer node type: its plain-text rendition.
            RenderText(text: node.altText, style: style)
        case .icon(let icon):
            RenderIcon(icon: icon, style: style)
        case .bar(let bar):
            BarDrawing(bar: bar, style: style)
        case .ring(let ring):
            RingLayout {
                RingDrawing(ring: ring, style: style).accessibilityHidden(true)
                ForEach(handle.children) { RenderNodeView(handle: $0, parentAxis: nil) }
            }
        case .spark(let spark):
            SparkDrawing(spark: spark, style: style)
        case .divider(let divider):
            DividerDrawing(divider: divider, style: style)
        case .spacer:
            Color.clear
        case .bars(let bars):
            BarsDrawing(bars: bars, style: style)
        case .stackedBar(let bar):
            StackedBarDrawing(bar: bar, style: style)
        case .heatmap(let heatmap):
            HeatmapDrawing(heatmap: heatmap, style: style)
        case .timeline(let timeline):
            TimelineDrawing(timeline: timeline, style: style)
        case .image(let image):
            ImageDrawing(image: image, style: style)
        case .analog(let analog):
            AnalogDrawing(analog: analog, name: node.alt ?? "clock", style: style)
        case .flip(let flip):
            FlipDrawing(flip: flip, style: style)
        case .moon(let moon):
            MoonDrawing(moon: moon, style: style)
        case .matrix(let matrix):
            MatrixDrawing(matrix: matrix, style: style)
        }
    }

    /// An SF Symbol keeps its own width, as the original did; a font glyph is
    /// centered in a size×size box.
    private func intrinsic(_ node: RenderNode) -> RenderNode.IntrinsicSize {
        if case .icon(let icon) = node.content, RenderIcon.drawsSymbol(icon, style: style) { return .measured }
        return node.intrinsicSize(parentAxis: parentAxis)
    }
}

// MARK: - Screen readers

private extension RenderNode {
    /// Drawn, with nothing in it for VoiceOver to read: its name is `alt`.
    var isDrawing: Bool {
        switch content {
        case .stack, .grid, .ring, .text, .unknown, .analog: return false
        default: return true
        }
    }
}

/// A node with an `alt` is one element of that name instead of its children,
/// or a group of that name when something in it can be clicked. An analog face
/// names itself, with the time it shows.
private struct NodeName: ViewModifier {
    let node: RenderNode
    let holdsAction: Bool

    func body(content: Content) -> some View {
        if let alt = node.alt, node.type != "analog" {
            content.accessibilityElement(children: node.isDrawing ? .ignore : holdsAction && !node.action ? .contain : .combine)
                .accessibilityLabel(alt)
        } else if node.action {
            content.accessibilityElement(children: .combine)
        } else {
            content
        }
    }
}

// MARK: - Box chrome

/// Background, border and radius paint the padded frame (rule 4); `clip`
/// clips the subtree to it; `opacity` multiplies the subtree as one layer;
/// `action` makes the whole frame a click target that sends `invoke`, with a
/// hand for a pointer.
private struct NodeChrome: ViewModifier {
    let node: RenderNode
    let holdsAction: Bool
    let style: RenderStyle
    let store: RenderStore?

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: CGFloat(node.radius))
        let boxed = content.background {
            if node.background != nil || node.border != nil {
                ZStack {
                    if let background = node.background { shape.fill(style.color(background)) }
                    if let border = node.border, border.width > 0 {
                        shape.strokeBorder(style.color(border.color), lineWidth: CGFloat(border.width))
                    }
                }
            }
        }
        let clipped = boxed.modifier(ClipToBox(shape: node.clip ? shape : nil))
        let named = clipped.modifier(SubtreeOpacity(opacity: node.opacity)).modifier(NodeName(node: node, holdsAction: holdsAction))
        if node.action {
            let id = node.id
            named.contentShape(Rectangle())
                .onTapGesture { store?.send(.invoke(id: id)) }
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { store?.send(.invoke(id: id)) }
                // Set, never pushed: a click often removes the node before the pointer leaves it.
                .onContinuousHover { phase in
                    if case .active = phase { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
                }
                .onDisappear { NSCursor.arrow.set() }
        } else {
            named
        }
    }
}

/// `clip`: the subtree is cut at the (rounded) frame.
private struct ClipToBox: ViewModifier {
    let shape: RoundedRectangle?

    func body(content: Content) -> some View {
        if let shape {
            content.clipShape(shape)
        } else {
            content
        }
    }
}

/// `opacity` below 1 fades the subtree as one layer, as GTK does.
private struct SubtreeOpacity: ViewModifier {
    let opacity: Double

    func body(content: Content) -> some View {
        if opacity < 1 {
            content.compositingGroup().opacity(max(0, opacity))
        } else {
            content
        }
    }
}

// MARK: - Text

/// One run of text: font role, size and weight, color, tracking, a line
/// limit truncating at the tail, and its alignment in the node's box
/// (vertically centered, like a GtkLabel).
///
/// In a fixed-pitch font (a clock's `mono` digits) the text's size doesn't
/// depend on which digits it shows, so the layout measures a stand-in with
/// every digit a zero and the text is drawn over it: a clock's tick changes
/// only the drawing, and SwiftUI lays nothing out again.
struct RenderText: View {
    let text: RenderNode.Text
    let style: RenderStyle

    var body: some View {
        let font = style.font(role: text.font, size: text.size, weight: text.weight)
        let color = style.color(text.color)
        if style.isFixedPitch(role: text.font, weight: text.weight) {
            TextRun(text: text, string: Self.zeroingDigits(text.text), font: font, color: .clear)
                .equatable()
                .hidden()
                .overlay { TextRun(text: text, string: text.text, font: font, color: color) }
        } else {
            TextRun(text: text, string: text.text, font: font, color: color)
        }
    }

    /// `string` with each ASCII digit a zero.
    static func zeroingDigits(_ string: String) -> String {
        guard string.utf8.contains(where: { $0 >= 0x31 && $0 <= 0x39 }) else { return string }
        return String(String.UnicodeScalarView(string.unicodeScalars.map { $0.value >= 0x31 && $0.value <= 0x39 ? "0" : $0 }))
    }
}

/// The text view itself. Equatable, so the layout's stand-in is compared by
/// value and an unchanged one is left alone.
private struct TextRun: View, Equatable {
    let text: RenderNode.Text
    let string: String
    let font: Font
    let color: Color

    var body: some View {
        let lines = text.lines.map { max(1, $0) }
        Text(string)
            .font(font)
            .tracking(CGFloat(text.tracking))
            .foregroundStyle(color)
            .lineLimit(lines)
            .truncationMode(.tail)
            // One line is placed by the frame's alignment, which SwiftUI
            // snaps to the pixel grid as the original `.frame(width:alignment:)`
            // did; a multiline alignment would place it unsnapped.
            .multilineTextAlignment(lines == 1 ? .leading : multiline)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: frameAlignment)
    }

    static func == (a: TextRun, b: TextRun) -> Bool {
        a.string == b.string && a.font == b.font && a.color == b.color && a.text.tracking == b.text.tracking
            && a.text.lines == b.text.lines && a.text.textAlign == b.text.textAlign
    }

    private var multiline: TextAlignment {
        switch text.textAlign {
        case .start: return .leading
        case .center: return .center
        case .end: return .trailing
        }
    }

    private var frameAlignment: Alignment {
        switch text.textAlign {
        case .start: return .leading
        case .center: return .center
        case .end: return .trailing
        }
    }
}

// MARK: - Icon

/// An icon: an SF Symbol where the native mapping (or an `sf:` name) gives
/// one, else the glyph in the Phosphor font, centered in a size×size box.
/// `circle` filled is the original offline dot, a circle of the icon's size.
struct RenderIcon: View {
    let icon: RenderNode.Icon
    let style: RenderStyle

    /// Whether the icon draws as an SF Symbol (and so sizes itself).
    static func drawsSymbol(_ icon: RenderNode.Icon, style: RenderStyle) -> Bool {
        if isDot(icon, style: style) { return false }
        return MainActor.assumeIsolated { NativeIcons.symbol(for: icon, mode: style.iconMode) != nil }
    }

    private static func isDot(_ icon: RenderNode.Icon, style: RenderStyle) -> Bool {
        style.iconMode == .native && icon.name == "circle" && icon.weight == "fill"
    }

    var body: some View {
        let color = style.color(icon.color)
        let size = CGFloat(icon.size)
        if Self.isDot(icon, style: style) {
            Circle().fill(color).frame(width: size, height: size)
        } else if let symbol = NativeIcons.symbol(for: icon, mode: style.iconMode) {
            Image(systemName: symbol)
                .font(.system(size: size))
                .foregroundStyle(color)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let glyph = icon.glyph, !glyph.isEmpty {
            Text(glyph)
                .font(.custom(style.theme.icons.fonts[icon.weight] ?? (icon.weight == "fill" ? "Phosphor-Fill" : "Phosphor"),
                              fixedSize: size))
                .foregroundStyle(color)
                .fixedSize()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            // An `sf:` name this macOS lacks: nothing, as off macOS.
            Color.clear
        }
    }
}

// MARK: - Bar

/// A rounded track, then the fill from the leading edge, with the overlay
/// above or below it. Tracks default to the color at 15%, the overlay to
/// white at 20% (the original MiniBar).
struct BarDrawing: View {
    let bar: RenderNode.Bar
    let style: RenderStyle
    /// Segment widths snap to device pixels, as the original `.frame(width:)`
    /// did (SwiftUI rounds frames to the pixel grid).
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let color = style.color(bar.color, default: "accent")
        let track = bar.trackColor.map { style.color($0) } ?? style.rgba(bar.color, default: "accent").withAlpha(0.15).color
        let overlay = bar.overlayColor.map { style.color($0) } ?? Color(white: 1, opacity: 0.2)
        // The tick overhangs the bar above and below: the canvas grows by that
        // much on both sides (negative padding keeps the layout box), and the
        // bar is drawn between.
        let overhang = CGFloat(max(bar.tickOverhang, 0))
        Canvas { context, canvas in
            let size = CGSize(width: canvas.width, height: canvas.height - 2 * overhang)
            let radius = min(CGFloat(bar.radius), size.height / 2)
            func segment(_ fraction: Double, _ c: Color, from: Double = 0, gradient: [Color]? = nil) {
                let f = min(max(fraction, 0), 1)
                guard f > from else { return }
                let scale = max(displayScale, 1)
                let x = from > 0 ? (size.width * CGFloat(from) * scale).rounded() / scale : 0
                let rect = CGRect(x: x, y: overhang, width: (size.width * CGFloat(f) * scale).rounded() / scale - x, height: size.height)
                let path = RoundedRectangle(cornerRadius: radius).path(in: rect)
                if let gradient, gradient.count >= 2 {
                    context.fill(path, with: .linearGradient(Gradient(colors: gradient),
                                                             startPoint: CGPoint(x: rect.minX, y: rect.midY),
                                                             endPoint: CGPoint(x: rect.maxX, y: rect.midY)))
                } else {
                    context.fill(path, with: .color(c))
                }
            }
            segment(1, track)
            if let o = bar.overlay, bar.overlayPosition == "below" { segment(o, overlay) }
            segment(bar.value, color, from: bar.start, gradient: bar.gradient?.map { style.color($0) })
            if let o = bar.overlay, bar.overlayPosition != "below" { segment(o, overlay) }
            if let tick = bar.tick {
                let x = size.width * CGFloat(min(max(tick, 0), 1))
                let width: CGFloat = 1.5
                let rect = CGRect(x: min(max(x - width / 2, 0), size.width - width), y: 0, width: width, height: canvas.height)
                context.fill(Path(rect), with: .color(bar.tickColor.map { style.color($0) } ?? Color(white: 1, opacity: 0.55)))
            }
        }
        .padding(.vertical, -overhang)
    }
}

// MARK: - Ring

/// An arc track of `sweep` degrees with its gap centered at the bottom, and
/// the fill arc with round caps.
struct RingDrawing: View {
    let ring: RenderNode.Ring
    let style: RenderStyle

    var body: some View {
        let color = style.color(ring.color, default: "accent")
        let track = ring.trackColor.map { style.color($0) } ?? style.rgba(ring.color, default: "accent").withAlpha(0.15).color
        Canvas { context, size in
            let side = min(size.width, size.height)
            guard side > 0 else { return }
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let geometry = RingGeometry(side: Double(side), ring: ring)
            let radius = CGFloat(geometry.radius)
            let sweep = geometry.sweep
            // Angles grow clockwise on screen (y down); 90° points straight
            // down, so the gap is centered at the bottom (a full circle
            // starts at the top).
            let start = geometry.start
            let stroke = StrokeStyle(lineWidth: CGFloat(ring.thickness), lineCap: .round)
            func arc(_ fraction: Double) -> Path {
                var path = Path()
                path.addArc(center: center, radius: radius, startAngle: .radians(start),
                            endAngle: .radians(start + sweep * fraction), clockwise: false)
                return path
            }
            context.stroke(arc(1), with: .color(track), style: stroke)
            let value = min(max(ring.value, 0), 1)
            if value > 0 { context.stroke(arc(value), with: .color(color), style: stroke) }
            if ring.ticks > 0 || ring.dot || !ring.labels.isEmpty {
                var marks = context
                RingMarks.draw(&marks, ring: ring, geometry: geometry, center: center, style: style)
            }
        }
    }
}

// MARK: - Spark

/// A polyline, x evenly spaced, y scaled to min…max (top = max), with an
/// optional fill to the bottom and a dot on the last value.
struct SparkDrawing: View {
    let spark: RenderNode.Spark
    let style: RenderStyle

    var body: some View {
        let color = style.color(spark.color, default: "accent")
        let fill = spark.fill.map { style.color($0) }
        Canvas { context, size in
            guard let g = SparkGeometry(spark, width: size.width, height: size.height) else { return }
            var line = Path()
            line.addLines(g.points.map { CGPoint(x: $0.x, y: $0.y) })
            if let fill, let first = g.points.first, let last = g.points.last {
                var area = line
                area.addLine(to: CGPoint(x: last.x, y: size.height))
                area.addLine(to: CGPoint(x: first.x, y: size.height))
                area.closeSubpath()
                context.fill(area, with: .color(fill))
            }
            context.stroke(line, with: .color(color),
                           style: StrokeStyle(lineWidth: CGFloat(spark.strokeWidth), lineCap: .round, lineJoin: .round))
            if let dot = g.dot {
                context.fill(Path(ellipseIn: CGRect(x: dot.x - dot.radius, y: dot.y - dot.radius, width: 2 * dot.radius, height: 2 * dot.radius)),
                             with: .color(spark.dotAt == nil ? color : spark.dotColor.map { style.color($0) } ?? color))
            }
        }
    }
}

// MARK: - Divider

/// A rule `thickness` thick, centered across its box: `h` fills the width,
/// `v` the height.
struct DividerDrawing: View {
    let divider: RenderNode.Divider
    let style: RenderStyle

    var body: some View {
        let color = style.color(divider.color)
        Canvas { context, size in
            let t = CGFloat(divider.thickness)
            let rect = divider.axis == .h
                ? CGRect(x: 0, y: (size.height - t) / 2, width: size.width, height: t)
                : CGRect(x: (size.width - t) / 2, y: 0, width: t, height: size.height)
            context.fill(Path(rect), with: .color(color))
        }
    }
}
#endif
