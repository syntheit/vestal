// The bundled icon set's names and code points (`data`, generated). A name is
// Phosphor's kebab-case name without the weight suffix; the render model sends
// it with the glyph of the requested weight, which a UI draws in the matching
// font (`Phosphor` for regular, `Phosphor-Fill` for fill).

public enum IconMap {
    /// vestal's names for glyphs the set shares between two meanings: the
    /// same glyph here, told apart by native renderers (macOS draws
    /// `sunrise.fill` and `sunset.fill`). Not in `names`, which is the set's.
    public static let aliases = ["sunrise": "sun-horizon", "sunset": "sun-horizon"]

    /// Every icon name of the set, sorted.
    public static let names: [String] = table.keys.sorted()

    /// The glyph (a one-character string in the icon font) of `name` in
    /// `weight` (`regular` or `fill`); nil for an unknown name or weight,
    /// and for `sf:` names, which have no glyph.
    public static func glyph(_ name: String, weight: String) -> String? {
        codePoint(name, weight: weight).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
    }

    /// The code point of `name` in `weight`; nil when there is none.
    public static func codePoint(_ name: String, weight: String) -> UInt32? { entry(name)?[weight] }

    /// The weights `name` exists in (`regular`, `fill`); empty when unknown.
    public static func weights(_ name: String) -> [String] {
        ["regular", "fill"].filter { codePoint(name, weight: $0) != nil }
    }

    /// Whether the bundled set has an icon called `name`.
    public static func contains(_ name: String) -> Bool { entry(name) != nil }

    private struct Entry {
        var regular: UInt32?
        var fill: UInt32?

        subscript(weight: String) -> UInt32? {
            switch weight {
            case "regular": return regular
            case "fill": return fill
            default: return nil
            }
        }
    }

    private static func entry(_ name: String) -> Entry? {
        table[name] ?? aliases[name].flatMap { table[$0] }
    }

    // Split by bytes, which is several times faster than by characters.
    private static let table: [String: Entry] = {
        var table: [String: Entry] = [:]
        for line in data.utf8.split(separator: UInt8(ascii: "\n")) {
            let parts = line.split(separator: UInt8(ascii: " ")).map { Substring($0) }
            table[String(parts[0])] = Entry(regular: UInt32(parts[1], radix: 16), fill: UInt32(parts[2], radix: 16))
        }
        return table
    }()
}
