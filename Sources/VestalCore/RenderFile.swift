import Foundation

/// Render models and node frames in files.
public enum RenderFile {
    public static func load<T: Decodable>(_ type: T.Type, _ path: String) throws -> T {
        try RenderJSON.decoder.decode(T.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    }

    /// A snapshot, or a bare node wrapped in one (with the default theme).
    public static func loadModel(_ path: String) throws -> RenderSnapshot {
        if let snapshot = try? load(RenderSnapshot.self, path), snapshot.type == "snapshot" { return snapshot }
        return RenderSnapshot(root: try load(RenderNode.self, path))
    }

    public static func writeFrames(_ frames: [RenderedFrame], to path: String) throws {
        let encoder = RenderJSON.encoder
        encoder.outputFormatting.insert(.prettyPrinted)
        try encoder.encode(frames).write(to: URL(fileURLWithPath: path))
    }
}

/// One node's frame, for `--frames`.
public struct RenderedFrame: Codable, Equatable, Sendable {
    public var id: String
    public var x: Double, y: Double, width: Double, height: Double
    /// Cut off by the window, the popup's card or a `clip` ancestor.
    public var clipped: Bool
    /// A text cut by `lines`.
    public var truncated: Bool

    public init(id: String, x: Double, y: Double, width: Double, height: Double, clipped: Bool, truncated: Bool) {
        self.id = id
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.clipped = clipped
        self.truncated = truncated
    }
}
