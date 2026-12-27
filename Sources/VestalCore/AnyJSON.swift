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

    /// A finite number.
    var numberValue: Double? {
        switch self {
        case .int(let v): return Double(v)
        case .double(let v): return v.isFinite ? v : nil
        default: return nil
        }
    }

    /// A whole number that an Int can hold.
    var intValue: Int? {
        numberValue.flatMap { if case .int(let v) = self { v } else { Int(exactly: $0) } }
    }

    /// This value read as a `T`; nil if it isn't one.
    func decoded<T: Decodable>(as type: T.Type) -> T? {
        try? JSONDecoder().decode(type, from: canonicalData())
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
