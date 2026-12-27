import Foundation

// MARK: - AnyJSON
//
// A JSON value. The config file is parsed into this tree, merged layer by
// layer and only then decoded into `Config` (see ConfigLoader). Encoding
// round-trips losslessly.

public enum AnyJSON: Codable, Hashable, Sendable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case null
    case array([AnyJSON])
    case object([String: AnyJSON])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null; return }
        // Bool first: JSONDecoder never reads a number as a Bool. Int before
        // Double, so whole numbers stay integers.
        if let v = try? c.decode(Bool.self)   { self = .bool(v);   return }
        if let v = try? c.decode(Int.self)    { self = .int(v);    return }
        if let v = try? c.decode(Double.self) { self = .double(v); return }
        if let v = try? c.decode(String.self) { self = .string(v); return }
        if let v = try? c.decode([AnyJSON].self) { self = .array(v); return }
        if let v = try? c.decode([String: AnyJSON].self) { self = .object(v); return }
        throw DecodingError.dataCorruptedError(
            in: c, debugDescription: "AnyJSON: unsupported value type")
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let v): try c.encode(v)
        case .int(let v):    try c.encode(v)
        case .double(let v): try c.encode(v)
        case .bool(let v):   try c.encode(v)
        case .null:          try c.encodeNil()
        case .array(let v):  try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }
}

// MARK: - Numbers

/// `Int(_: Double)` ends the process on NaN and on a number an Int can't hold.
/// Numbers from a config, fetched data or an expression go through these.
extension Int {
    /// `number` toward zero, kept within `range`; NaN counts as 0.
    init(clamping number: Double, to range: ClosedRange<Int>) {
        if number >= Double(range.upperBound) {
            self = range.upperBound
        } else if number <= Double(range.lowerBound) {
            self = range.lowerBound
        } else {
            self = number.isNaN ? Swift.min(Swift.max(0, range.lowerBound), range.upperBound) : Int(number)
        }
    }

    /// `number` toward zero; nil for NaN and for one an Int can't hold.
    init?(fitting number: Double) {
        self.init(exactly: number.rounded(.towardZero))
    }
}

// MARK: - Accessors

extension AnyJSON {
    public var objectValue: [String: AnyJSON]? {
        if case .object(let v) = self { return v }
        return nil
    }

    public var arrayValue: [AnyJSON]? {
        if case .array(let v) = self { return v }
        return nil
    }

    public var stringValue: String? {
        if case .string(let v) = self { return v }
        return nil
    }

    /// An object without `key`, and what that held.
    func removing(_ key: String) -> (rest: AnyJSON, value: AnyJSON?) {
        guard case .object(var members) = self, let value = members.removeValue(forKey: key) else { return (self, nil) }
        return (.object(members), value)
    }

    /// This value with `change` applied to every string in it, keys aside.
    func mapStrings(_ change: (String) throws -> String) rethrows -> AnyJSON {
        switch self {
        case .string(let text): return .string(try change(text))
        case .array(let items): return .array(try items.map { try $0.mapStrings(change) })
        case .object(let members): return .object(try members.mapValues { try $0.mapStrings(change) })
        default: return self
        }
    }

    /// The JSON Schema name of this value's type: "string", "integer",
    /// "number", "boolean", "null", "array" or "object".
    public var jsonTypeName: String {
        switch self {
        case .string: return "string"
        case .int: return "integer"
        case .double: return "number"
        case .bool: return "boolean"
        case .null: return "null"
        case .array: return "array"
        case .object: return "object"
        }
    }

    /// What kind of JSON value this is, for messages: "a string", "an object".
    public var kindDescription: String {
        switch self {
        case .string: return "a string"
        case .int, .double: return "a number"
        case .bool: return "a boolean"
        case .null: return "null"
        case .array: return "a list"
        case .object: return "an object"
        }
    }
}

// MARK: - Parsing

/// Why a document isn't valid JSON, and where (JSONPosition).
public struct JSONParseError: Error, Equatable, Sendable {
    public var message: String
    public var line: Int
    public var column: Int
}

extension AnyJSON {
    /// Parses a JSON document. Of members with the same key, the last counts.
    public static func parse(_ data: Data) -> Result<AnyJSON, JSONParseError> {
        var parser = JSONTextParser<AnyJSON>(data)
        return parse(&parser)
    }

    static func parse(_ parser: inout JSONTextParser<AnyJSON>) -> Result<AnyJSON, JSONParseError> {
        Result { try parser.parseDocument() }.mapError { $0 as! JSONParseError }
    }
}

extension AnyJSON: ParsedJSON {
    static var isStrict: Bool { true }

    /// Whole numbers become an `int` when it can hold them, `1.0` and `1e3` too.
    static func parsedNumber(_ text: String) -> AnyJSON? {
        if let int = Int(text) { return .int(int) }
        guard let double = Double(text), double.isFinite else { return nil }
        return Int(exactly: double).map(AnyJSON.int) ?? .double(double)
    }
}

// MARK: - Printing

extension AnyJSON {
    /// Pretty-printed JSON with sorted keys and two-space indentation. Built
    /// here rather than with JSONEncoder so the layout is the same on every
    /// platform (corelibs prints empty containers across two lines).
    public func prettyPrinted() -> String {
        var out = ""
        write(to: &out, indent: "")
        return out
    }

    /// Compact JSON on one line, keys sorted: `{"a":[1,2],"b":"x"}`.
    public func compactPrinted() -> String {
        switch self {
        case .array(let items):
            return "[" + items.map { $0.compactPrinted() }.joined(separator: ",") + "]"
        case .object(let members):
            return "{" + members.keys.sorted().map { Self.quoted($0) + ":" + members[$0]!.compactPrinted() }
                .joined(separator: ",") + "}"
        default:
            var out = ""
            write(to: &out, indent: "")
            return out
        }
    }

    private func write(to out: inout String, indent: String) {
        switch self {
        case .string(let s):
            out += Self.quoted(s)
        case .int(let i):
            out += String(i)
        case .double(let d):
            out += Self.encodedScalar(d) ?? String(d)
        case .bool(let b):
            out += b ? "true" : "false"
        case .null:
            out += "null"
        case .array(let items):
            if items.isEmpty { out += "[]"; return }
            let inner = indent + "  "
            out += "[\n"
            for (i, item) in items.enumerated() {
                out += inner
                item.write(to: &out, indent: inner)
                out += i == items.count - 1 ? "\n" : ",\n"
            }
            out += indent + "]"
        case .object(let members):
            if members.isEmpty { out += "{}"; return }
            let inner = indent + "  "
            let keys = members.keys.sorted()
            out += "{\n"
            for (i, key) in keys.enumerated() {
                out += inner + Self.quoted(key) + ": "
                members[key]!.write(to: &out, indent: inner)
                out += i == keys.count - 1 ? "\n" : ",\n"
            }
            out += indent + "}"
        }
    }

    private static func quoted(_ s: String) -> String {
        encodedScalar(s) ?? "\"\(s)\""
    }

    /// One scalar as JSON text, escaped by JSONEncoder.
    private static func encodedScalar<T: Encodable>(_ value: T) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
