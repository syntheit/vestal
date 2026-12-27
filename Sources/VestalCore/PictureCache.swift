import Foundation

// MARK: - Decoded pictures

/// The pictures a UI has decoded, by path with its links followed. One is
/// decoded at the size it is drawn, again only when it is drawn larger or its
/// file's date changes, and the ones drawn least recently make room for
/// others. A file that is no picture is remembered too. Not thread-safe: the
/// UIs draw on one thread.
public final class PictureCache<Picture> {
    private struct Entry {
        var picture: Picture?
        /// The file's own size, when its header gives it.
        var file: PictureSize?
        var decoded = PictureSize(width: 0, height: 0)
        var modified: Date?
        var used = 0
        /// A failure counts a little, so that they don't pile up.
        var bytes: Int { max(decoded.pixels * 4, 1024) }
    }

    private let budget: Int
    private let fileSize: (String) -> PictureSize?
    private let decode: (String, PictureSize?) -> (Picture, PictureSize)?
    private var entries: [String: Entry] = [:]
    private var uses = 0

    /// `fileSize` reads a picture's size from the file's header, when it can.
    /// `decode` gets the size to scale the picture down to, or nil to take it
    /// as it is, and returns the size it came out at. `budget` is in bytes, at
    /// four a pixel; what one screen shows at once fits in the default.
    public init(budget: Int = 64 << 20, fileSize: @escaping (String) -> PictureSize?, decode: @escaping (String, PictureSize?) -> (Picture, PictureSize)?) {
        self.budget = budget
        self.fileSize = fileSize
        self.decode = decode
    }

    var bytes: Int { entries.values.reduce(0) { $0 + $1.bytes } }

    /// The picture at `path` for a box of `width` x `height` pixels, or nil
    /// when it can't be read or is too large.
    public func picture(_ path: String?, width: Double, height: Double, fit: String) -> Picture? {
        guard var path, width > 0, height > 0 else { return nil }
        path = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let modified = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        uses += 1
        if var entry = entries[path], entry.modified == modified,
           entry.picture == nil || (entry.file?.drawn(width: width, height: height, fit: fit).width ?? 0) <= entry.decoded.width {
            entry.used = uses
            entries[path] = entry
            return entry.picture
        }
        var entry = Entry(file: fileSize(path), modified: modified, used: uses)
        let drawn = entry.file?.drawn(width: width, height: height, fit: fit)
        if entry.file?.isTooLarge != true, let (picture, size) = decode(path, drawn == entry.file ? nil : drawn) {
            entry.picture = picture
            entry.decoded = drawn ?? size
        }
        entries[path] = entry
        while bytes > budget, entries.count > 1, let oldest = entries.min(by: { $0.value.used < $1.value.used }) {
            entries[oldest.key] = nil
        }
        return entry.picture
    }
}

/// A picture's size in pixels.
public struct PictureSize: Equatable, Sendable {
    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    var pixels: Int { width * height }

    /// Whether the picture is not to be decoded: a file of a few hundred KB
    /// can hold gigabytes of pixels. The 50-megapixel photos of phones pass.
    public var isTooLarge: Bool { pixels > 52_000_000 }

    /// The size this picture is drawn at in a box of `width` x `height`, never
    /// more than its own.
    func drawn(width boxWidth: Double, height boxHeight: Double, fit: String) -> PictureSize {
        let x = boxWidth / Double(max(width, 1)), y = boxHeight / Double(max(height, 1))
        let scale = fit == "contain" ? min(x, y) : max(x, y)
        guard scale < 1 else { return self }
        return PictureSize(width: max(Int((Double(width) * scale).rounded(.up)), 1),
                           height: max(Int((Double(height) * scale).rounded(.up)), 1))
    }
}
