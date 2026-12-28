import Foundation

/// A color in sRGB, each channel 0...1.
public struct RGBA: Equatable, Sendable {
    public var r, g, b, a: Double

    public static let clear = RGBA(r: 0, g: 0, b: 0, a: 0)
    public static let white = RGBA(r: 1, g: 1, b: 1, a: 1)

    public init(r: Double, g: Double, b: Double, a: Double) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }

    /// `#rgb`, `#rgba`, `#rrggbb` or `#rrggbbaa`.
    public init?(hex: String) {
        guard hex.hasPrefix("#") else { return nil }
        var digits = hex.dropFirst().compactMap(\.hexDigitValue)
        guard digits.count == hex.count - 1 else { return nil }
        if digits.count == 3 || digits.count == 4 { digits = digits.flatMap { [$0, $0] } }
        guard digits.count == 6 || digits.count == 8 else { return nil }
        func channel(_ i: Int) -> Double { Double(digits[i] * 16 + digits[i + 1]) / 255 }
        self.init(r: channel(0), g: channel(2), b: channel(4), a: digits.count == 8 ? channel(6) : 1)
    }

    /// A name in `palette` (whose colors may name others), hex, or either
    /// with `@alpha`.
    public init?(_ spec: String, palette: [String: String]) {
        self.init(spec, palette: palette, depth: 0)
    }

    private init?(_ spec: String, palette: [String: String], depth: Int) {
        guard depth < 16 else { return nil }
        if let named = palette[spec] {
            self.init(named, palette: palette, depth: depth + 1)
        } else if let at = spec.lastIndex(of: "@") {
            guard let alpha = Double(spec[spec.index(after: at)...]), alpha.isFinite,
                  let base = RGBA(String(spec[..<at]), palette: palette, depth: depth + 1) else { return nil }
            self = base.withAlpha(alpha)
        } else {
            self.init(hex: spec)
        }
    }

    /// The alpha multiplied by `factor`, itself held within 0...1.
    public func withAlpha(_ factor: Double) -> RGBA {
        RGBA(r: r, g: g, b: b, a: a * min(max(factor, 0), 1))
    }

    public func mixed(with other: RGBA, t: Double) -> RGBA {
        RGBA(r: r + (other.r - r) * t, g: g + (other.g - g) * t, b: b + (other.b - b) * t, a: a + (other.a - a) * t)
    }

    /// `#rrggbbaa`, lower case.
    public var hex: String {
        "#" + [r, g, b, a].map { channel in
            let byte = Int(clamping: (channel * 255).rounded(), to: 0...255)
            return (byte < 16 ? "0" : "") + String(byte, radix: 16)
        }.joined()
    }
}
