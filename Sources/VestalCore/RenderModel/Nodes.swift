import Foundation

// MARK: - Render model: nodes
//
// The resolved tree a UI draws. Every text is a
// string, every size a number, every icon a name plus a glyph; colors are
// `#rrggbbaa` or a key of the snapshot's `theme.colors`.
//
// Decoding is lenient: unknown fields are ignored and an unknown node
// type decodes as `.unknown`, which a UI draws as its `alt` text. Encoding is
// deterministic: defaults are omitted and the encoder is expected to sort
// keys (`RenderJSON.encoder`), so output is golden-testable.
//

/// A size on one axis: an exact number of points, or `fill`.
/// Absent (nil where it's used) means fit.
public enum RenderLength: Equatable, Sendable, Codable {
    case points(Double)
    case fill

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let v = try? c.decode(Double.self) { self = .points(v); return }
        let s = try c.decode(String.self)
        guard s == "fill" else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "expected a number or \"fill\", got \"\(s)\"")
        }
        self = .fill
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .points(let v): try c.encode(v)
        case .fill: try c.encode("fill")
        }
    }
}

/// `[top, right, bottom, left]`.
public struct RenderInsets: Equatable, Sendable, Codable {
    public var top: Double
    public var right: Double
    public var bottom: Double
    public var left: Double

    public static let zero = RenderInsets(top: 0, right: 0, bottom: 0, left: 0)

    public init(top: Double, right: Double, bottom: Double, left: Double) {
        self.top = top
        self.right = right
        self.bottom = bottom
        self.left = left
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        let v = try c.decode([Double].self)
        guard v.count == 4 else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "padding needs 4 numbers [t, r, b, l]")
        }
        self.init(top: v[0], right: v[1], bottom: v[2], left: v[3])
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode([top, right, bottom, left])
    }

    public var horizontal: Double { left + right }
    public var vertical: Double { top + bottom }
}

public struct RenderBorder: Equatable, Sendable, Codable {
    public var color: String
    public var width: Double

    public init(color: String, width: Double) {
        self.color = color
        self.width = width
    }
}

/// Cross-axis alignment in a stack (`baseline` only for `h`), and `alignSelf`.
public enum RenderAlign: String, Equatable, Sendable, Codable {
    case start, center, end, stretch, baseline
}

/// Main-axis distribution of leftover space in a stack without fill children.
public enum RenderJustify: String, Equatable, Sendable, Codable {
    case start, center, end, between
}

public enum RenderAxis: String, Equatable, Sendable, Codable {
    case v, h
}

/// A text or grid column alignment.
public enum RenderTextAlign: String, Equatable, Sendable, Codable {
    case start, center, end
}

/// One node of the tree: the common fields and the
/// type's own fields in `content`.
public struct RenderNode: Equatable, Sendable, Codable {
    public var id: String
    public var width: RenderLength?
    public var height: RenderLength?
    public var minWidth: Double?
    public var maxWidth: Double?
    public var minHeight: Double?
    public var maxHeight: Double?
    public var padding: RenderInsets = .zero
    public var background: String?
    public var radius: Double = 0
    public var border: RenderBorder?
    public var opacity: Double = 1
    public var clip: Bool = false
    /// Replaces the parent stack's `gap` before this node.
    public var spaceBefore: Double?
    public var alignSelf: RenderAlign?
    /// Grid columns this cell takes.
    public var span: Int = 1
    /// Clickable: a click sends `invoke` with this id.
    public var action: Bool = false
    /// Plain-text rendition.
    public var alt: String?
    public var content: Content

    public indirect enum Content: Equatable, Sendable {
        case stack(Stack)
        case grid(Grid)
        case text(Text)
        case icon(Icon)
        case bar(Bar)
        case ring(Ring)
        case spark(Spark)
        case divider(Divider)
        case spacer(Spacer)
        case bars(Bars)
        case stackedBar(StackedBar)
        case heatmap(Heatmap)
        case timeline(Timeline)
        case image(Image)
        case analog(Analog)
        case flip(Flip)
        case moon(Moon)
        case matrix(Matrix)
        /// A type this build doesn't know (a newer `minor`); drawn as `alt`.
        case unknown(type: String)
    }

    public init(id: String, _ content: Content) {
        self.id = id
        self.content = content
    }

    /// The `type` field.
    public var type: String {
        switch content {
        case .stack: return "stack"
        case .grid: return "grid"
        case .text: return "text"
        case .icon: return "icon"
        case .bar: return "bar"
        case .ring: return "ring"
        case .spark: return "spark"
        case .divider: return "divider"
        case .spacer: return "spacer"
        case .bars: return "bars"
        case .stackedBar: return "stackedBar"
        case .heatmap: return "heatmap"
        case .timeline: return "timeline"
        case .image: return "image"
        case .analog: return "analog"
        case .flip: return "flip"
        case .moon: return "moon"
        case .matrix: return "matrix"
        case .unknown(let type): return type
        }
    }

    /// The node's child nodes in order: a container's children, or a ring's
    /// `center`.
    public var children: [RenderNode] {
        get {
            switch content {
            case .stack(let s): return s.children
            case .grid(let g): return g.children
            case .ring(let r): return r.center.map { [$0] } ?? []
            default: return []
            }
        }
        set {
            switch content {
            case .stack(var s): s.children = newValue; content = .stack(s)
            case .grid(var g): g.children = newValue; content = .grid(g)
            case .ring(var r): r.center = newValue.first; content = .ring(r)
            default: break
            }
        }
    }

    /// What a UI draws for a type it doesn't know.
    public var altText: Text { Text(text: alt ?? "", color: "subtle") }

    // MARK: Node types

    public struct Stack: Equatable, Sendable {
        public var axis: RenderAxis = .v
        public var gap: Double = 0
        public var align: RenderAlign = .start
        public var justify: RenderJustify = .start
        public var children: [RenderNode] = []
    }

    public struct Grid: Equatable, Sendable {
        public struct Column: Equatable, Sendable, Codable {
            public enum Width: Equatable, Sendable, Codable {
                case points(Double), fill, fit

                public init(from decoder: Decoder) throws {
                    let c = try decoder.singleValueContainer()
                    if let v = try? c.decode(Double.self) { self = .points(v); return }
                    switch try c.decode(String.self) {
                    case "fill": self = .fill
                    default: self = .fit
                    }
                }

                public func encode(to encoder: Encoder) throws {
                    var c = encoder.singleValueContainer()
                    switch self {
                    case .points(let v): try c.encode(v)
                    case .fill: try c.encode("fill")
                    case .fit: try c.encode("fit")
                    }
                }
            }

            public var width: Width
            public var align: RenderTextAlign

            public init(width: Width = .fit, align: RenderTextAlign = .start) {
                self.width = width
                self.align = align
            }

            private enum Keys: String, CodingKey { case width, align }

            public init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: Keys.self)
                width = try c.decodeIfPresent(Width.self, forKey: .width) ?? .fit
                align = (try? c.decodeIfPresent(RenderTextAlign.self, forKey: .align)) ?? .start
            }

            public func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: Keys.self)
                try c.encode(width, forKey: .width)
                if align != .start { try c.encode(align, forKey: .align) }
            }
        }

        public var columns: [Column] = []
        public var gap: Double = 0
        public var rowGap: Double = 0
        public var children: [RenderNode] = []
    }

    public struct Text: Equatable, Sendable {
        public var text: String = ""
        public var size: Double = 13
        public var weight: Int = 400
        /// `sans`, `mono` or `rounded`.
        public var font: String = "sans"
        public var color: String = "text"
        public var tracking: Double = 0
        /// Nil: unlimited (wraps).
        public var lines: Int?
        public var textAlign: RenderTextAlign = .start
    }

    public struct Icon: Equatable, Sendable {
        public var name: String = ""
        /// One character in the icon font; nil for `sf:` names (drawn as
        /// nothing outside macOS).
        public var glyph: String?
        /// `regular` or `fill`.
        public var weight: String = "regular"
        public var size: Double = 13
        public var color: String = "text"
    }

    public struct Bar: Equatable, Sendable {
        /// 0…1.
        public var value: Double = 0
        public var overlay: Double?
        /// `above` or `below` the fill.
        public var overlayPosition: String = "above"
        public var color: String?
        public var trackColor: String?
        public var overlayColor: String?
        public var radius: Double = 2
        /// Where the fill begins, 0…1: a range bar fills `start`…`value`.
        public var start: Double = 0
        /// A thin vertical mark at this position, 0…1.
        public var tick: Double?
        public var tickColor: String?
        /// How far the mark reaches above and below the bar, in points.
        public var tickOverhang: Double = 0
        /// Two or more colors the fill runs through, left to right across the
        /// fill itself; nil: `color`.
        public var gradient: [String]?
    }

    public struct Ring: Equatable, Sendable {
        public var value: Double = 0
        /// Degrees of arc; the gap is centered at the bottom. A full 360 starts
        /// at the top instead and runs clockwise.
        public var sweep: Double = 270
        public var thickness: Double = 6
        public var color: String?
        public var trackColor: String?
        public var center: RenderNode?
        /// A dot on the arc's end, `dotColor` (default `text`).
        public var dot: Bool = false
        public var dotColor: String?
        /// Marks around the outside, evenly spaced over the sweep; every
        /// fourth is longer and brighter. 0: none. The arc moves inwards to
        /// leave room for them.
        public var ticks: Int = 0
        /// Labels inside the arc at the quarters of the sweep, starting at
        /// the arc's start (up to four).
        public var labels: [String] = []
    }

    public struct Spark: Equatable, Sendable {
        public var values: [Double] = []
        public var min: Double?
        public var max: Double?
        public var color: String?
        public var fill: String?
        public var strokeWidth: Double = 1.5
        public var dot: Bool = false
        /// A dot on the line at this fraction of its width, 0…1 (instead of
        /// the last point); nil: none.
        public var dotAt: Double?
        public var dotColor: String?
    }

    public struct Divider: Equatable, Sendable {
        public var axis: RenderAxis = .h
        public var thickness: Double = 0.5
        public var color: String = "dim"
    }

    public struct Spacer: Equatable, Sendable {
        /// Minimum length along the parent stack's axis.
        public var min: Double = 0
    }

    /// Vertical columns from the left edge, bottom-aligned.
    public struct Bars: Equatable, Sendable {
        /// One per column; the column is `value / max` tall, clamped.
        public var values: [Double] = []
        /// The value of a full-height column.
        public var max: Double = 1
        /// One per column.
        public var colors: [String] = []
        /// A column's width; nil: the columns share the width.
        public var barWidth: Double?
        /// Between columns.
        public var gap: Double = 3
    }

    /// One horizontal bar split into segments, left to right; what the
    /// segments leave is the track.
    public struct StackedBar: Equatable, Sendable {
        public struct Segment: Equatable, Sendable, Codable {
            /// The segment's share of the whole bar, 0...1.
            public var value: Double
            public var color: String
        }

        public var segments: [Segment] = []
        public var trackColor: String = "track"
        /// The bar's corner radius.
        public var radius: Double = 4
    }

    /// A grid of square cells.
    public struct Heatmap: Equatable, Sendable {
        /// One entry per cell in fill order, resolved to a color; nil is an
        /// empty cell, drawn in `trackColor`.
        public var cells: [String?] = []
        public var rows: Int = 7
        /// `columns`: cell `i` is at column `i / rows`, row `i % rows`.
        /// `rows`: row-major with `ceil(count / rows)` columns.
        public var direction: String = "columns"
        public var cell: Double = 8
        public var gap: Double = 2
        public var radius: Double = 2
        public var trackColor: String = "track"

        /// The number of columns the cells fill.
        public var columns: Int {
            let rows = Swift.max(self.rows, 1)
            return cells.isEmpty ? 0 : (cells.count + rows - 1) / rows
        }

        /// Where cell `index` is: its column and row.
        public func position(of index: Int) -> (column: Int, row: Int) {
            let rows = Swift.max(self.rows, 1)
            if direction == "rows" {
                let columns = Swift.max(self.columns, 1)
                return (index % columns, index / columns)
            }
            return (index / rows, index % rows)
        }
    }

    /// A time axis from the node's left edge (`from`) to its right (`to`),
    /// everything as fractions 0...1 of its width.
    public struct Timeline: Equatable, Sendable {
        public struct Item: Equatable, Sendable, Codable {
            public var start: Double
            /// Nil: a point marker.
            public var end: Double?
            public var label: String?
            public var color: String
            /// Overlapping items go on separate lanes, from 0 (the top).
            public var lane: Int = 0
        }

        public struct Tick: Equatable, Sendable, Codable {
            public var at: Double
            public var label: String
        }

        public var items: [Item] = []
        public var ticks: [Tick] = []
        public var lanes: Int = 1
        /// The current time; nil outside the range or when `now` is off.
        public var now: Double?
        public var nowColor: String = "accent"
    }

    /// A picture from a file on this machine.
    public struct Image: Equatable, Sendable {
        /// The local file to draw: the `src` path, or for a URL its copy in
        /// vestal's cache. Nil: nothing to draw (an empty `track` rectangle).
        public var path: String?
        /// `cover` fills the frame and crops; `contain` shows the whole picture.
        public var fit: String = "cover"
        /// The picture's corner radius.
        public var radius: Double = 6
    }

    /// A round clock the UI draws and keeps running itself, from the time in
    /// `zone`: the core sends it once and never again for a tick. The UI moves
    /// the hands only while the dashboard is shown.
    public struct Analog: Equatable, Sendable {
        /// The face's diameter.
        public var size: Double = 236
        /// `none`, `hours` (twelve marks), `minutes` (sixty) or `dots` (twelve dots, for a small dial).
        public var ticks: String = "hours"
        /// `none`, `step` (once a second) or `sweep` (every frame).
        public var seconds: String = "none"
        /// A window with the day of the month at three o'clock.
        public var dateWindow: Bool = false
        /// The numerals 1 to 12.
        public var numerals: Bool = false
        /// An IANA zone; nil: the system's.
        public var zone: String?
        /// The hands, ticks and numerals.
        public var color: String = "text"
        public var faceColor: String?
        /// The face's fill while it is night in `zone` (19:00 to 07:00); nil:
        /// `faceColor` always. The UI picks it from the zone's time of day.
        public var nightFaceColor: String?
        public var secondsColor: String = "bad"
        public var pivotColor: String = "accent"

        public var geometry: AnalogGeometry {
            AnalogGeometry(size: size, ticks: ticks, seconds: seconds, dateWindow: dateWindow, numerals: numerals)
        }
    }

    /// Split-flap tiles: one per character, drawn by the UI, which folds the
    /// tiles that change between two models.
    public struct Flip: Equatable, Sendable {
        /// The big tiles: digits, with `:` drawn as a colon and a space as a gap.
        public var text: String = ""
        /// The small tiles after them (seconds).
        public var small: String = ""
        /// The big tiles' font size (the tile is 0.89 by 1.27 of it); the
        /// small tiles' font size.
        public var size: Double = 90
        public var smallSize: Double = 40
        /// The characters.
        public var color: String = "text"
        /// A tile's top half and its bottom half.
        public var tile: String = "#2a2c35ff"
        public var tileBottom: String = "#1f212aff"
        /// Fold changing tiles over; false: swap them.
        public var animate: Bool = true

        public var layout: FlipLayout.Result {
            FlipLayout.layout(text: text, small: small, size: size, smallSize: smallSize)
        }
    }

    /// The moon's phase: a dark disc with the lit part drawn on the side the
    /// phase says (MoonGeometry).
    public struct Moon: Equatable, Sendable {
        /// 0 (new) through 0.5 (full) to 1: waxing is the right side lit.
        public var phase: Double = 0
        /// The square's side.
        public var size: Double = 22
        /// The lit part, and the rest of the disc.
        public var color: String = "#e8e4d4ff"
        public var trackColor: String?
    }

    /// A dot matrix or seven-segment display of `text`, drawn by the UI from
    /// MatrixGeometry: every cell of the panel is there, the unlit ones faint.
    public struct Matrix: Equatable, Sendable {
        /// Digits and `:`; anything else is a blank digit.
        public var text: String = ""
        /// `dots` (5 by 7 per digit) or `segments` (seven-segment).
        public var cells: String = "dots"
        /// The height of a dot matrix; a segment digit is 86/84 of it.
        public var size: Double = 84
        /// Lit cells, and unlit ones.
        public var color: String = "cyan"
        public var offColor: String?

        public var layout: MatrixGeometry.Result {
            MatrixGeometry.layout(text: text, segments: cells == "segments", size: size)
        }
    }

    // MARK: Coding

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: FieldKey.self)
        let type = try c.decode(String.self, forKey: "type")
        self.init(id: try c.decode(String.self, forKey: "id"), Self.contents[type] ?? .unknown(type: type))
        var fields = FieldReader(container: c)
        try code(&fields)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: FieldKey.self)
        try c.encode(id, forKey: "id")
        try c.encode(type, forKey: "type")
        var fields = FieldWriter(container: c), copy = self
        try copy.code(&fields)
    }

    /// Each node type with every field at its default.
    private static let contents = Dictionary(uniqueKeysWithValues: [
        Content.stack(.init()), .grid(.init()), .text(.init()), .icon(.init()), .bar(.init()), .ring(.init()), .spark(.init()),
        .divider(.init()), .spacer(.init()), .bars(.init()), .stackedBar(.init()), .heatmap(.init()), .timeline(.init()),
        .image(.init()), .analog(.init()), .flip(.init()), .moon(.init()), .matrix(.init()),
    ].map { (RenderNode(id: "", $0).type, $0) })

    /// Whether `radius` is the corner of what the node draws; the box then has
    /// none of its own.
    var drawsRadius: Bool {
        switch content {
        case .bar, .stackedBar, .heatmap, .image: return true
        default: return false
        }
    }

    /// Reads or writes every field but `id` and `type`.
    private mutating func code<F: FieldCoder>(_ f: inout F) throws {
        try f.field("width", &width)
        try f.field("height", &height)
        try f.field("minWidth", &minWidth)
        try f.field("maxWidth", &maxWidth)
        try f.field("minHeight", &minHeight)
        try f.field("maxHeight", &maxHeight)
        try f.field("padding", &padding, .zero)
        try f.field("background", &background)
        if !drawsRadius { try f.field("radius", &radius, 0) }
        try f.field("border", &border)
        try f.field("opacity", &opacity, 1)
        try f.field("clip", &clip, false)
        try f.field("spaceBefore", &spaceBefore)
        try f.lenient("alignSelf", &alignSelf, nil)
        // `baseline` is only a stack's `align`.
        if alignSelf == .baseline { alignSelf = nil }
        try f.field("span", &span, 1)
        try f.field("action", &action, false)
        try f.field("alt", &alt)

        switch content {
        case .stack(var s):
            let d = Stack()
            try f.lenient("axis", &s.axis, d.axis)
            try f.field("gap", &s.gap, d.gap)
            try f.lenient("align", &s.align, d.align)
            try f.lenient("justify", &s.justify, d.justify)
            try f.field("children", &s.children, d.children)
            content = .stack(s)
        case .grid(var g):
            let d = Grid()
            try f.field("columns", &g.columns, d.columns)
            try f.field("gap", &g.gap, d.gap)
            try f.field("rowGap", &g.rowGap, d.rowGap)
            try f.field("children", &g.children, d.children)
            content = .grid(g)
        case .text(var t):
            let d = Text()
            try f.required("text", &t.text, d.text)
            try f.field("size", &t.size, d.size)
            var weight = Double(t.weight)
            try f.field("weight", &weight, Double(d.weight))
            t.weight = Int(clamping: weight.rounded(), to: 1...1000)
            try f.field("font", &t.font, d.font)
            try f.field("color", &t.color, d.color)
            try f.field("tracking", &t.tracking, d.tracking)
            try f.field("lines", &t.lines)
            try f.lenient("textAlign", &t.textAlign, d.textAlign)
            content = .text(t)
        case .icon(var i):
            let d = Icon()
            try f.required("name", &i.name, d.name)
            try f.field("glyph", &i.glyph)
            try f.field("weight", &i.weight, d.weight)
            try f.field("size", &i.size, d.size)
            try f.field("color", &i.color, d.color)
            content = .icon(i)
        case .bar(var b):
            let d = Bar()
            try f.field("value", &b.value, d.value)
            try f.field("overlay", &b.overlay)
            try f.field("overlayPosition", &b.overlayPosition, d.overlayPosition)
            try f.field("color", &b.color)
            try f.field("trackColor", &b.trackColor)
            try f.field("overlayColor", &b.overlayColor)
            try f.field("radius", &b.radius, d.radius)
            try f.field("start", &b.start, d.start)
            try f.field("tick", &b.tick)
            try f.field("tickColor", &b.tickColor)
            try f.field("tickOverhang", &b.tickOverhang, d.tickOverhang)
            try f.field("gradient", &b.gradient)
            content = .bar(b)
        case .ring(var r):
            let d = Ring()
            try f.field("value", &r.value, d.value)
            try f.field("sweep", &r.sweep, d.sweep)
            try f.field("thickness", &r.thickness, d.thickness)
            try f.field("color", &r.color)
            try f.field("trackColor", &r.trackColor)
            try f.field("center", &r.center)
            try f.field("dot", &r.dot, d.dot)
            try f.field("dotColor", &r.dotColor)
            try f.field("ticks", &r.ticks, d.ticks)
            try f.field("labels", &r.labels, d.labels)
            content = .ring(r)
        case .spark(var s):
            let d = Spark()
            try f.field("values", &s.values, d.values)
            try f.field("min", &s.min)
            try f.field("max", &s.max)
            try f.field("color", &s.color)
            try f.field("fill", &s.fill)
            try f.field("strokeWidth", &s.strokeWidth, d.strokeWidth)
            try f.field("dot", &s.dot, d.dot)
            try f.field("dotAt", &s.dotAt)
            try f.field("dotColor", &s.dotColor)
            content = .spark(s)
        case .divider(var v):
            let d = Divider()
            try f.lenient("axis", &v.axis, d.axis)
            try f.field("thickness", &v.thickness, d.thickness)
            try f.field("color", &v.color, d.color)
            content = .divider(v)
        case .spacer(var s):
            try f.field("min", &s.min, Spacer().min)
            content = .spacer(s)
        case .bars(var b):
            let d = Bars()
            try f.field("values", &b.values, d.values)
            try f.field("max", &b.max, d.max)
            try f.field("colors", &b.colors, d.colors)
            try f.field("barWidth", &b.barWidth)
            try f.field("gap", &b.gap, d.gap)
            content = .bars(b)
        case .stackedBar(var b):
            let d = StackedBar()
            try f.field("segments", &b.segments, d.segments)
            try f.field("trackColor", &b.trackColor, d.trackColor)
            try f.field("radius", &b.radius, d.radius)
            content = .stackedBar(b)
        case .heatmap(var h):
            let d = Heatmap()
            try f.field("cells", &h.cells, d.cells)
            try f.field("rows", &h.rows, d.rows)
            h.rows = Swift.max(1, h.rows)
            try f.lenient("direction", &h.direction, d.direction)
            if h.direction != "rows" { h.direction = d.direction }
            try f.field("cell", &h.cell, d.cell)
            try f.field("gap", &h.gap, d.gap)
            try f.field("radius", &h.radius, d.radius)
            try f.field("trackColor", &h.trackColor, d.trackColor)
            content = .heatmap(h)
        case .timeline(var t):
            let d = Timeline()
            try f.field("items", &t.items, d.items)
            try f.field("ticks", &t.ticks, d.ticks)
            try f.field("lanes", &t.lanes, d.lanes)
            t.lanes = Swift.max(1, t.lanes)
            try f.field("now", &t.now)
            try f.field("nowColor", &t.nowColor, d.nowColor)
            content = .timeline(t)
        case .image(var i):
            let d = Image()
            try f.field("path", &i.path)
            try f.lenient("fit", &i.fit, d.fit)
            if i.fit != "contain" { i.fit = d.fit }
            try f.field("radius", &i.radius, d.radius)
            content = .image(i)
        case .analog(var a):
            let d = Analog()
            try f.field("size", &a.size, d.size)
            try f.lenient("ticks", &a.ticks, d.ticks)
            try f.lenient("seconds", &a.seconds, d.seconds)
            try f.field("dateWindow", &a.dateWindow, d.dateWindow)
            try f.field("numerals", &a.numerals, d.numerals)
            try f.field("zone", &a.zone)
            try f.field("color", &a.color, d.color)
            try f.field("faceColor", &a.faceColor)
            try f.field("nightFaceColor", &a.nightFaceColor)
            try f.field("secondsColor", &a.secondsColor, d.secondsColor)
            try f.field("pivotColor", &a.pivotColor, d.pivotColor)
            content = .analog(a)
        case .flip(var p):
            let d = Flip()
            try f.field("text", &p.text, d.text)
            try f.field("small", &p.small, d.small)
            try f.field("size", &p.size, d.size)
            try f.field("smallSize", &p.smallSize, d.smallSize)
            try f.field("color", &p.color, d.color)
            try f.field("tile", &p.tile, d.tile)
            try f.field("tileBottom", &p.tileBottom, d.tileBottom)
            try f.field("animate", &p.animate, d.animate)
            content = .flip(p)
        case .moon(var m):
            let d = Moon()
            try f.field("phase", &m.phase, d.phase)
            try f.field("size", &m.size, d.size)
            try f.field("color", &m.color, d.color)
            try f.field("trackColor", &m.trackColor)
            content = .moon(m)
        case .matrix(var m):
            let d = Matrix()
            try f.field("text", &m.text, d.text)
            try f.lenient("cells", &m.cells, d.cells)
            try f.field("size", &m.size, d.size)
            try f.field("color", &m.color, d.color)
            try f.field("offColor", &m.offColor)
            content = .matrix(m)
        case .unknown:
            break
        }
    }
}

/// Reads a node's fields or writes them, so that each field and its default
/// stand in the code once.
private protocol FieldCoder {
    mutating func field<T: Codable>(_ key: FieldKey, _ value: inout T?) throws
    /// Not written when it is the default.
    mutating func field<T: Codable & Equatable>(_ key: FieldKey, _ value: inout T, _ fallback: T) throws
    /// Always written.
    mutating func required<T: Codable>(_ key: FieldKey, _ value: inout T, _ fallback: T) throws
    /// Reads a value it doesn't know, a newer server's, as the default.
    mutating func lenient<T: Codable & Equatable>(_ key: FieldKey, _ value: inout T, _ fallback: T) throws
}

private struct FieldKey: CodingKey, ExpressibleByStringLiteral {
    var stringValue: String
    var intValue: Int? { nil }
    init(stringLiteral value: String) { stringValue = value }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

private struct FieldReader: FieldCoder {
    let container: KeyedDecodingContainer<FieldKey>

    func field<T: Codable>(_ key: FieldKey, _ value: inout T?) throws {
        value = try container.decodeIfPresent(T.self, forKey: key)
    }

    func field<T: Codable & Equatable>(_ key: FieldKey, _ value: inout T, _ fallback: T) throws {
        value = try container.decodeIfPresent(T.self, forKey: key) ?? fallback
    }

    func required<T: Codable>(_ key: FieldKey, _ value: inout T, _ fallback: T) throws {
        value = try container.decodeIfPresent(T.self, forKey: key) ?? fallback
    }

    func lenient<T: Codable & Equatable>(_ key: FieldKey, _ value: inout T, _ fallback: T) {
        value = (try? container.decodeIfPresent(T.self, forKey: key)) ?? fallback
    }
}

private struct FieldWriter: FieldCoder {
    var container: KeyedEncodingContainer<FieldKey>

    mutating func field<T: Codable>(_ key: FieldKey, _ value: inout T?) throws {
        if let value { try container.encode(value, forKey: key) }
    }

    mutating func field<T: Codable & Equatable>(_ key: FieldKey, _ value: inout T, _ fallback: T) throws {
        if value != fallback { try container.encode(value, forKey: key) }
    }

    mutating func required<T: Codable>(_ key: FieldKey, _ value: inout T, _ fallback: T) throws {
        try container.encode(value, forKey: key)
    }

    mutating func lenient<T: Codable & Equatable>(_ key: FieldKey, _ value: inout T, _ fallback: T) throws {
        try field(key, &value, fallback)
    }
}

// MARK: - Tree helpers

extension RenderNode {
    /// This node and every node under it, depth first, parents first.
    public func walk(_ visit: (RenderNode) -> Void) {
        visit(self)
        for child in children { child.walk(visit) }
    }

    /// The node with `id` in this subtree.
    public func node(withId target: String) -> RenderNode? {
        if id == target { return self }
        for child in children {
            if let found = child.node(withId: target) { return found }
        }
        return nil
    }

    /// Replaces the subtree whose root has `id`; false when there is none.
    @discardableResult
    public mutating func replace(id target: String, with node: RenderNode) -> Bool {
        if id == target { self = node; return true }
        var kids = children
        for i in kids.indices where kids[i].replace(id: target, with: node) {
            children = kids
            return true
        }
        return false
    }

    /// Ids that occur more than once in this subtree (ids must be unique).
    public var duplicateIds: [String] {
        var seen = Set<String>(), dupes: [String] = []
        walk { if !seen.insert($0.id).inserted { dupes.append($0.id) } }
        return dupes
    }
}
