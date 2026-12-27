import Foundation

/// Where a `spark` node's line and dot go in a box of `width` by `height`
/// (y down), for every UI to draw.
public struct SparkGeometry {
    /// The line's points: x evenly spaced, y scaled to min…max (top = max),
    /// inside an inset that leaves room for the stroke and the dot.
    public var points: [(x: Double, y: Double)]
    /// The dot on the last value, or at `dotAt` along the line.
    public var dot: (x: Double, y: Double, radius: Double)?

    /// Nil when there is nothing to draw.
    public init?(_ spark: RenderNode.Spark, width: Double, height: Double) {
        let values = spark.values
        guard values.count >= 2, width > 0, height > 0 else { return nil }
        let lo = spark.min ?? values.min()!, hi = spark.max ?? values.max()!
        let stroke = spark.strokeWidth
        let inset = stroke / 2 + (spark.dotAt != nil ? stroke * 2.5 : spark.dot ? stroke : 0)
        let plotWidth = max(0, width - 2 * inset), plotHeight = max(0, height - 2 * inset)
        points = values.enumerated().map { i, value in
            let t = hi > lo ? (min(max(value, lo), hi) - lo) / (hi - lo) : 0.5
            return (inset + plotWidth * Double(i) / Double(values.count - 1), inset + plotHeight * (1 - t))
        }
        if let at = spark.dotAt {
            // Between two points, at a fraction of the width.
            let position = min(max(at, 0), 1) * Double(values.count - 1)
            let i = min(Int(position), values.count - 2)
            let a = points[i], b = points[i + 1], t = position - Double(i)
            dot = (a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t, stroke * 2.5)
        } else if spark.dot {
            let last = points[values.count - 1]
            dot = (last.x, last.y, stroke * 1.5)
        }
    }
}
