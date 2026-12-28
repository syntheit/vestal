import Foundation

// MARK: - JSON positions
//
// Where each value of a JSON document starts, by RFC 6901 pointer, so
// `check-config` can give a line and column with every diagnostic.
//
// An object member's position is that of its key (where an editor should put
// the cursor for "unknown key"); an array element's, and the root's, is that
// of the value.

/// A line and a column, from 1. LF, CRLF and a lone CR each end a line;
/// columns count Unicode scalars, and a leading byte order mark takes none.
public struct JSONPosition: Equatable, Sendable {
    public var line: Int
    public var column: Int

    public init(line: Int, column: Int) {
        self.line = line; self.column = column
    }

    /// The position of the byte at `offset`.
    init(of offset: Int, in bytes: [UInt8]) {
        self.init(line: 1, column: 1)
        for (i, byte) in bytes[..<offset].enumerated() {
            if byte == 0x0A || byte == 0x0D && (i + 1 == bytes.count || bytes[i + 1] != 0x0A) {
                line += 1
                column = 1
            } else if byte != 0x0D, byte & 0xC0 != 0x80 {
                column += 1
            }
        }
    }
}

public struct JSONPositions: Sendable {
    /// A key that an object has twice, and the values of both.
    struct Duplicate: Sendable {
        var pointer: String
        /// Of the later one, which counts.
        var position: JSONPosition
        var first: AnyJSON
        var last: AnyJSON
    }

    let duplicates: [Duplicate]
    private let bytes: [UInt8]
    private let offsets: [String: Int]

    /// Parses `data` as `AnyJSON.parse` does and records the positions.
    static func read(_ data: Data) -> Result<(tree: AnyJSON, positions: JSONPositions), JSONParseError> {
        var parser = JSONTextParser<AnyJSON>(data)
        parser.offsets = [:]
        return AnyJSON.parse(&parser).map { ($0, JSONPositions(parser)) }
    }

    private init(_ parser: JSONTextParser<AnyJSON>) {
        bytes = parser.bytes
        offsets = parser.offsets ?? [:]
        duplicates = parser.duplicates.map {
            Duplicate(pointer: $0.pointer, position: JSONPosition(of: $0.offset, in: parser.bytes), first: $0.first, last: $0.last)
        }
    }

    /// The position of `pointer`, or of its nearest ancestor in the document
    /// when it isn't there (a missing key is reported where its object is).
    public func position(of pointer: String) -> JSONPosition? {
        var current = pointer
        while true {
            if let offset = offsets[current] { return JSONPosition(of: offset, in: bytes) }
            guard let slash = current.lastIndex(of: "/") else { return nil }
            current = String(current[..<slash])
        }
    }

    /// `segment` escaped for a pointer: `~` → `~0`, `/` → `~1`.
    public static func escape(_ segment: String) -> String {
        segment.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1")
    }

    /// A pointer built from unescaped segments: ["a", "b/c"] → "/a/b~1c".
    public static func pointer(_ segments: [String]) -> String {
        segments.map { "/" + escape($0) }.joined()
    }
}
