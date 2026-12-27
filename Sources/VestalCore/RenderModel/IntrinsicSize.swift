import Foundation

extension RenderNode {
    /// The natural size of a node's content, without padding.
    public enum IntrinsicSize: Equatable, Sendable {
        /// The type doesn't fix it: ask the content (texts and containers).
        case measured
        case fixed(width: Double, height: Double)
        /// Rings: `width` wide by default, as tall as wide.
        case square(Double)
    }

    /// The content's natural size in every UI. The core usually sets a chart's
    /// width and height; the chart sizes here are for models that leave them
    /// out. A spacer's `min` counts along the axis of the stack it is in.
    public func intrinsicSize(parentAxis: RenderAxis?) -> IntrinsicSize {
        switch content {
        case .stack, .grid, .text, .unknown: return .measured
        case .icon(let icon): return .fixed(width: icon.size, height: icon.size)
        case .bar: return .fixed(width: 48, height: 6) // the original mini bar
        case .ring: return .square(40)
        case .spark: return .fixed(width: 60, height: 20)
        case .divider(let d): return d.axis == .v ? .fixed(width: d.thickness, height: 0) : .fixed(width: 0, height: d.thickness)
        case .spacer(let s): return .fixed(width: parentAxis == .h ? s.min : 0, height: parentAxis == .v ? s.min : 0)
        case .bars: return .fixed(width: 160, height: 48)
        case .stackedBar: return .fixed(width: 60, height: 8)
        case .heatmap(let h):
            let columns = Double(h.columns), rows = Double(h.rows)
            return .fixed(width: columns * h.cell + max(0, columns - 1) * h.gap, height: rows * h.cell + max(0, rows - 1) * h.gap)
        case .timeline: return .fixed(width: 120, height: 36)
        case .image: return .fixed(width: 48, height: 48)
        case .analog(let a): return .fixed(width: a.size, height: a.size)
        case .flip(let f):
            let layout = f.layout
            return .fixed(width: layout.width, height: layout.height)
        case .moon(let m): return .fixed(width: m.size, height: m.size)
        case .matrix(let m):
            let layout = m.layout
            return .fixed(width: layout.width, height: layout.height)
        }
    }
}
