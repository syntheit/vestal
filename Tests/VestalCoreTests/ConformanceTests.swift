import XCTest
@testable import VestalCore

/// What the JavaScript renderer (web/renderer) has a copy of, as the core has
/// it: the defaults of every node type and the arithmetic the UIs draw with.
/// Written to Fixtures/render/conformance.json, which
/// web/renderer/conformance.test.mjs compares its own results with.
final class ConformanceTests: XCTestCase {
    func testTheFixtureForTheWebRendererIsCurrent() throws {
        let sections: [(String, [Any])] = [
            ("defaults", try defaults()),
            ("sizes", try sizes()),
            ("time", times()),
            ("day", (0..<24).map(AnalogMath.isDay)),
            ("analog", analog()),
            ("flip", flips()),
            ("flipChanges", flipChanges()),
            ("ring", rings()),
            ("matrix", matrices()),
            ("moon", [0, 0.1, 0.25, 0.38, 0.5, 0.62, 0.9].map { phase in
                ["phase": phase, "size": 28, "segments": 8,
                 "points": MoonGeometry.litOutline(phase: phase, size: 28, segments: 8)] as [String: Any]
            }),
            ("spark", sparks()),
            ("neighbor", neighbors()),
            ("motion", motions()),
            ("milliseconds", [["slide": PageMotion.slideDuration * 1000, "fade": PageMotion.fadeDuration * 1000,
                               "flipHalf": FlipTiming.halfMilliseconds]]),
            ("swipe", swipes()),
            ("sky", [0, 2, 5.5, 6.25, 7.5, 13, 18, 19.75, 24].map { ["hour": $0, "sky": Backgrounds.sky(hour: $0)] as [String: Any] }),
            ("uniforms", uniforms()),
            ("patched", try patched()),
        ]
        // A case a line, so a diff names what changed.
        let text = sections.map { name, cases in
            "\"\(name)\": [\n" + cases.map(json).joined(separator: ",\n") + "\n]"
        }
        try assertGolden("{\n" + text.joined(separator: ",\n") + "\n}\n", "render/conformance.json")
    }

    // MARK: Cases

    /// The fields each type decodes to when the model leaves them out; null: none.
    private func defaults() throws -> [Any] {
        try RenderDowngrade.nodeTypeMinor.keys.sorted().map { type in
            let node = try RenderJSON.decoder.decode(RenderNode.self, from: Data(#"{"id":"x","type":"\#(type)"}"#.utf8))
            var fields: [String: Any] = [:]
            for case let (name?, value) in Mirror(reflecting: node).children where name != "id" && name != "content" { fields[name] = value }
            let content = try XCTUnwrap(Mirror(reflecting: node.content).children.first).value
            for case let (name?, value) in Mirror(reflecting: content).children { fields[name] = value }
            return ["type": type, "fields": fields]
        }
    }

    /// The content sizes the layout doesn't measure: every type as it is by
    /// default, then what their fields change.
    private func sizes() throws -> [Any] {
        let cells = Array(repeating: "accent", count: 10)
        let set: [(axis: RenderAxis, node: [String: Any])] = [
            (.v, ["type": "icon", "size": 20]), (.v, ["type": "divider", "axis": "v", "thickness": 3]),
            (.h, ["type": "spacer", "min": 6]), (.v, ["type": "spacer", "min": 6]),
            (.v, ["type": "heatmap", "cells": cells, "rows": 4, "cell": 9, "gap": 2]),
            (.v, ["type": "heatmap", "cells": cells, "rows": 4, "cell": 9, "gap": 2, "direction": "rows"]),
            (.v, ["type": "analog", "size": 64]), (.v, ["type": "moon", "size": 30]),
            (.v, ["type": "flip", "text": "10:42", "small": "07", "size": 60, "smallSize": 27]),
            (.v, ["type": "matrix", "text": "12:30", "size": 50]), (.v, ["type": "matrix", "text": "12:30", "size": 50, "cells": "segments"]),
        ]
        return try (RenderDowngrade.nodeTypeMinor.keys.sorted().map { (.v, ["type": $0]) } + set).compactMap { axis, node -> Any? in
            let decoded = try RenderJSON.decoder.decode(RenderNode.self, from: Data(json(node.merging(["id": "x"]) { $1 }).utf8))
            switch decoded.intrinsicSize(parentAxis: axis) {
            case .measured: return nil
            case .fixed(let width, let height): return ["axis": axis, "node": node, "width": width, "height": height]
            case .square(let side): return ["axis": axis, "node": node, "width": side, "height": side]
            }
        }
    }

    /// dashboard.json after dashboard-patch.json: its nodes, parents first.
    private func patched() throws -> [Any] {
        let base = try RenderJSON.decoder.decode(RenderSnapshot.self, from: Fixture.data("render/dashboard.json"))
        let patch = try RenderJSON.decoder.decode(RenderPatch.self, from: Fixture.data("render/dashboard-patch.json"))
        var nodes: [Any] = []
        try base.applying(patch).root.walk { node in
            var fields: [String: Any] = ["id": node.id, "type": node.type]
            if case .text(let text) = node.content { fields["text"] = text.text }
            nodes.append(fields)
        }
        return nodes
    }

    private func times() -> [Any] {
        let date = utc("2026-09-27T17:03:22Z").addingTimeInterval(0.5)
        return ["UTC", "Asia/Tokyo", "America/New_York", "Asia/Kathmandu"].map { zone in
            let time = AnalogMath.time(date, zone: zone)
            var angles: [String: Any] = [:]
            for mode in ["none", "step", "sweep"] { angles[mode] = AnalogMath.angles(time, mode: mode) }
            return ["at": date.timeIntervalSince1970 * 1000, "zone": zone, "time": time, "angles": angles]
        }
    }

    private func analog() -> [Any] {
        let faces: [(Double, String, String, Bool, Bool)] = [
            (236, "none", "none", false, false), (236, "hours", "none", false, true), (260, "minutes", "sweep", true, false),
            (130, "minutes", "step", true, true), (64, "dots", "none", false, false), (100, "none", "step", false, true),
        ]
        return faces.map { size, ticks, seconds, dateWindow, numerals in
            let g = AnalogGeometry(size: size, ticks: ticks, seconds: seconds, dateWindow: dateWindow, numerals: numerals)
            return ["size": size, "ticks": ticks, "seconds": seconds, "dateWindow": dateWindow, "numerals": numerals,
                    "geometry": g, "marks": g.ticks, "dots": g.dotMarks]
        }
    }

    private func flips() -> [Any] {
        [("10:42", "07", 90.0, 40.0), ("9 5", "", 45, 20), ("", "12:30", 60, 27), ("1", "2", 30, 60), ("", "", 90, 40)].map { text, small, size, smallSize in
            let layout = FlipLayout.layout(text: text, small: small, size: size, smallSize: smallSize)
            return ["text": text, "small": small, "size": size, "smallSize": smallSize, "layout": layout,
                    "colon": FlipLayout.colonSquares(height: layout.height, scale: size / 90)]
        }
    }

    private func flipChanges() -> [Any] {
        [("1703", "1704"), ("1709", "1810"), ("17", "17"), ("", "12"), ("12", "123")].map { old, new in
            let old = old.map(String.init), new = new.map(String.init)
            return ["old": old, "new": new, "changed": FlipLayout.changedTiles(old: old, new: new).sorted()]
        }
    }

    private func rings() -> [Any] {
        let rings: [(Double, RenderNode.Ring)] = [
            (64, .init()), (272, .init(sweep: 360, thickness: 5, ticks: 24, labels: ["12", "3", "6", "9"])),
            (100, .init(sweep: 180, ticks: 5, labels: ["0", "50", "100"])), (40, .init(sweep: 400, thickness: 4, ticks: 3)), (4, .init(thickness: 6)),
        ]
        return rings.map { side, ring in
            let g = RingGeometry(side: side, ring: ring)
            let marks = (0..<ring.ticks).map { i in
                ["angle": g.angle(at: g.tickFraction(i)), "major": g.isMajor(i), "radii": [g.tickRadii(major: g.isMajor(i)).inner, g.tickRadii(major: g.isMajor(i)).outer]] as [String: Any]
            }
            return ["side": side, "node": ring, "geometry": g, "full": g.isFull, "marks": marks,
                    "labels": ring.labels.indices.map { g.angle(at: g.labelFraction($0, of: ring.labels.count)) }]
        }
    }

    private func matrices() -> [Any] {
        [("0123456789: ", false, 84.0), ("0123456789: ", true, 84), ("1:", false, 42), ("1:", true, 42), ("", false, 84)].map { text, segments, size in
            let layout = MatrixGeometry.layout(text: text, segments: segments, size: size)
            let cells = layout.cells.map { cell -> [String: Any] in
                var fields: [String: Any] = ["kind": cell.kind, "lit": cell.lit]
                if cell.kind == .polygon { fields["points"] = cell.points; return fields }
                fields.merge(["x": cell.x, "y": cell.y, "radius": cell.radius]) { $1 }
                if cell.kind == .rect { fields.merge(["width": cell.width, "height": cell.height]) { $1 } }
                return fields
            }
            return ["text": text, "segments": segments, "size": size, "width": layout.width, "height": layout.height, "cells": cells]
        }
    }

    private func sparks() -> [Any] {
        let line: [Double] = [1, 4, 2, 8, 5]
        let sparks: [RenderNode.Spark] = [
            .init(values: line), .init(values: line, strokeWidth: 2, dot: true), .init(values: line, min: 0, max: 6, dot: true, dotAt: 0.4),
            .init(values: line, dotAt: 1, dotColor: "warn"), .init(values: line, dotAt: -1), .init(values: [3, 3]), .init(values: [3]),
        ]
        return sparks.map { spark in
            let g = SparkGeometry(spark, width: 102, height: 22)
            return ["node": spark, "width": 102, "height": 22, "geometry": g as Any]
        }
    }

    private func neighbors() -> [Any] {
        let items = ["a", "b", "c"].map { RenderViewInfo(name: $0) }
        var out: [Any] = []
        for wrap in [false, true] {
            for index in [0, 1, 2, nil] {
                let pages = RenderPages(items: items, index: index, wrap: wrap)
                out.append(["index": index as Any, "wrap": wrap, "previous": pages.neighbor(-1) as Any, "next": pages.neighbor(1) as Any])
            }
        }
        return out
    }

    private func motions() -> [Any] {
        var out: [Any] = []
        for transition in ["slide", "fade", "none"] {
            for direction in [1, -1, nil] {
                for reduceMotion in [false, true] {
                    out.append(["transition": transition, "direction": direction as Any, "reduceMotion": reduceMotion,
                                "kind": PageMotion.kind(transition: transition, direction: direction, reduceMotion: reduceMotion)])
                }
            }
        }
        return out
    }

    private func swipes() -> [Any] {
        typealias Event = (dx: Double, dy: Double, phase: PageSwipe.Phase, time: Double)
        let gestures: [(previous: Bool, next: Bool, events: [Event])] = [
            // A long pull, then the momentum after it.
            (true, true, [(-3, 0, .began, 0), (-10, 1, .changed, 0.01), (-200, 0, .changed, 1), (0, 0, .ended, 1.1), (-50, 0, .changed, 1.2)]),
            // Short and slow, short and fast, and pulled back at the end.
            (true, true, [(20, 0, .began, 0), (30, 0, .changed, 1), (0, 0, .ended, 1.5)]),
            (true, true, [(10, 0, .began, 0), (20, 0, .changed, 0.03), (20, 0, .changed, 0.06), (0, 0, .ended, 0.07)]),
            (true, true, [(60, 0, .began, 0), (30, 0, .changed, 0.02), (-50, 0, .changed, 0.04), (0, 0, .ended, 0.05)]),
            // No page that way.
            (false, true, [(60, 0, .began, 0), (300, 0, .changed, 0.5), (0, 0, .ended, 0.6)]),
            // Vertical, not horizontal enough, and canceled.
            (true, true, [(2, 20, .began, 0), (200, 0, .changed, 0.1), (0, 0, .ended, 0.2)]),
            (true, true, [(10, 8, .began, 0), (0, 0, .ended, 0.1)]),
            (true, true, [(-40, 0, .began, 0), (0, 0, .cancelled, 0.1)]),
            // Ten moves: the velocity is the last eight's.
            (true, true, [(8, 0, .began, 0)] + (1...10).map { (3, 0, .changed, Double($0) * 0.005) } + [(0, 0, .ended, 0.06)]),
        ]
        return gestures.map { gesture in
            var swipe = PageSwipe(width: 1000, canGoPrevious: gesture.previous, canGoNext: gesture.next)
            let events = gesture.events.map { event -> [String: Any] in
                var fields: [String: Any] = ["dx": event.dx, "dy": event.dy, "phase": event.phase, "time": event.time]
                switch swipe.handle(dx: event.dx, dy: event.dy, phase: event.phase, time: event.time) {
                case .passThrough: fields["output"] = ["type": "passThrough"]
                case .cancel: fields["output"] = ["type": "cancel"]
                case .drag(let offset): fields["output"] = ["type": "drag", "offset": offset] as [String: Any]
                case .commit(let direction): fields["output"] = ["type": "commit", "direction": direction] as [String: Any]
                }
                return fields
            }
            return ["width": 1000, "previous": gesture.previous, "next": gesture.next, "events": events]
        }
    }

    private func uniforms() -> [Any] {
        let two = RenderBackground(colors: ["#ff0000ff", "#ba99f7ff"])
        var cases: [(String, RenderBackground?)] = [("mesh", nil), ("mesh", two), ("artmesh", nil), ("artmesh", two), ("sky", nil), ("rain", nil)]
        cases += [0, 0.4, 1.5].map { ("load", RenderBackground(load: $0)) }
        cases += Backgrounds.conditions.map { ("weather", RenderBackground(condition: $0)) }
        return cases.map { name, params in
            ["name": name, "params": params as Any, "hour": 9, "uniforms": Backgrounds.uniforms(name, params: params, hour: 9)]
        }
    }
}

/// `value` as JSON on one line: a struct or a labeled tuple is an object of its
/// stored fields, an enum its raw value or its name, a number has at most six
/// decimals, and keys are sorted.
private func json(_ value: Any) -> String {
    let mirror = Mirror(reflecting: value)
    switch value {
    case let bool as Bool: return "\(bool)"
    case let int as Int: return "\(int)"
    case let float as Float: return json(Double(float))
    case let double as Double:
        let rounded = (double * 1e6).rounded() / 1e6
        return rounded == rounded.rounded() ? "\(Int(rounded))" : "\(rounded)"
    case let string as String: return "\"\(string)\""
    case let insets as RenderInsets: return json([insets.top, insets.right, insets.bottom, insets.left])
    case let raw as any RawRepresentable: return json(raw.rawValue)
    case let object as [String: Any]:
        return "{" + object.sorted { $0.key < $1.key }.map { "\"\($0.key)\": \(json($0.value))" }.joined(separator: ", ") + "}"
    default: break
    }
    switch mirror.displayStyle {
    case .optional: return mirror.children.first.map { json($0.value) } ?? "null"
    case .collection: return "[" + mirror.children.map { json($0.value) }.joined(separator: ", ") + "]"
    case .enum: return "\"\(value)\""
    default: return json(Dictionary(uniqueKeysWithValues: mirror.children.map { ($0.label!, $0.value) }))
    }
}
