import Foundation

// MARK: - Canonical JSON
//
// One text for one JSON value, the same on every platform and in every run:
// compact, object keys sorted by their UTF-8 bytes, strings escaped the same
// way, whole numbers without a fraction. Inline sources are named after the
// SHA-256 of their definition in this form, and the snapshot cache records
// it, so macOS and Linux must agree on it byte for byte (JSONEncoder's
// number and escape formatting differ between Darwin and corelibs).
//
// It is also the compact form the built-in sources (`system`, `media`,
// `claude`, `feed` parsing) store as their data.

extension AnyJSON {
    /// The canonical text (see above). With an `indent`, the form for people:
    /// a line for each member and element.
    public func canonicalText(indent: Int = 0) -> String {
        var out = ""
        write(to: &out, line: indent == 0 ? "" : "\n", indent: String(repeating: " ", count: indent))
        return out
    }

    /// `text` as a JSON string, quotes included.
    static func quoted(_ text: String) -> String {
        AnyJSON.string(text).canonicalText()
    }

    /// `canonicalText()` as UTF-8.
    public func canonicalData() -> Data {
        Data(canonicalText().utf8)
    }

    /// Parses JSON data (any top-level value); nil if it isn't JSON.
    public static func decode(_ data: Data) -> AnyJSON? {
        guard case .success(let value) = parse(data) else { return nil }
        return value
    }

    /// `line` is the line end and indentation around this value, empty for
    /// compact text.
    private func write(to out: inout String, line: String, indent: String) {
        let inner = line + indent
        switch self {
        case .string(let s):
            Self.writeString(s, to: &out)
        case .int(let i):
            out += String(i)
        case .double(let d):
            out += Self.number(d)
        case .bool(let b):
            out += b ? "true" : "false"
        case .null:
            out += "null"
        case .array(let items):
            if items.isEmpty { out += "[]"; return }
            for (i, item) in items.enumerated() {
                out += (i == 0 ? "[" : ",") + inner
                item.write(to: &out, line: inner, indent: indent)
            }
            out += line + "]"
        case .object(let members):
            if members.isEmpty { out += "{}"; return }
            for (i, key) in members.keys.sorted(by: jqStringLess).enumerated() {
                out += (i == 0 ? "{" : ",") + inner
                Self.writeString(key, to: &out)
                out += line.isEmpty ? ":" : ": "
                members[key]!.write(to: &out, line: inner, indent: indent)
            }
            out += line + "}"
        }
    }

    /// Whole numbers as integers; others in Swift's shortest round-trip
    /// form, which the standard library (not Foundation) produces, so it is
    /// the same everywhere. Not-a-number and infinities are not JSON: null.
    static func number(_ d: Double) -> String {
        guard d.isFinite else { return "null" }
        if d == d.rounded(), abs(d) < 1e15 { return String(Int64(d)) }
        return "\(d)"
    }

    /// RFC 8259 escaping: quote, backslash and control characters (U+007F
    /// too with `escapeDelete`); the rest as UTF-8.
    static func writeString(_ s: String, to out: inout String, escapeDelete: Bool = false) {
        out += "\""
        // Most strings need no escapes.
        if s.utf8.allSatisfy({ $0 >= 0x20 && $0 != UInt8(ascii: "\"") && $0 != UInt8(ascii: "\\") && $0 != 0x7F }) {
            out += s
            out += "\""
            return
        }
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if scalar.value < 0x20 || escapeDelete && scalar.value == 0x7F {
                    let hex = String(scalar.value, radix: 16)
                    out += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
    }
}
