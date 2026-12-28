import Foundation

// MARK: - JSON path resolver
//
// Walks a path string like `.nearest_area[0].areaName[0].value` or
// `rates.BRL` through a value: fields (`.field`, or `field` at the start) and
// array indexes (`[N]`). An empty path is the value itself.
//
// These are the paths of the older widgets (the weather card's `fields`, a
// keyValueList's `pick`) and of `path_get`.

public enum JSONPath {
    public enum Segment: Equatable, Sendable {
        case field(String)
        case index(Int)
    }

    /// Tokenize a path string into segments. Leading "." is optional.
    /// Examples:
    ///   ".nearest_area[0].areaName[0].value"
    ///     → [.field("nearest_area"), .index(0), .field("areaName"), .index(0), .field("value")]
    ///   "rates.BRL"
    ///     → [.field("rates"), .field("BRL")]
    ///   "items[2].name"
    ///     → [.field("items"), .index(2), .field("name")]
    public static func tokenize(_ path: String) -> [Segment] {
        var segments: [Segment] = []
        var buffer = ""
        var inBracket = false
        let chars = path.hasPrefix(".") ? path.dropFirst() : path[path.startIndex...]
        for ch in chars {
            switch ch {
            case ".":
                if !buffer.isEmpty {
                    segments.append(.field(buffer))
                    buffer = ""
                }
            case "[":
                if !buffer.isEmpty {
                    segments.append(.field(buffer))
                    buffer = ""
                }
                inBracket = true
            case "]":
                if inBracket, let i = Int(buffer) {
                    segments.append(.index(i))
                }
                buffer = ""
                inBracket = false
            default:
                buffer.append(ch)
            }
        }
        if !buffer.isEmpty {
            segments.append(.field(buffer))
        }
        return segments
    }

    /// The value at `path`; nil when a key or an index is missing, or a
    /// segment doesn't fit the value's type.
    public static func resolve(_ path: String, in root: JQValue) -> JQValue? {
        var current = root
        for segment in tokenize(path) {
            switch (segment, current) {
            case (.field(let name), .object(let fields)):
                guard let value = fields[name] else { return nil }
                current = value
            case (.index(let i), .array(let items)):
                guard items.indices.contains(i) else { return nil }
                current = items[i]
            default:
                return nil
            }
        }
        return current
    }
}
