// Compares what two builds drew, for scripts/compare-macos.sh.
//
//   swiftc -O -o compare-pictures scripts/compare-pictures.swift
//   compare-pictures before/ after/ changes/
//
// The folders hold a <name>.png and a <name>.json (`vestal screenshot
// --frames`) per picture. A node differs when its position or size changed by
// more than 0.01 points, or when it is clipped or truncated in only one of
// them. A pixel differs when a channel is off by more than 2 of 255.
//
// Prints a line per picture that differs, writes the nodes to
// changes/<name>.txt and before, after and the changed pixels (red), side by
// side, to changes/<name>.png, and exits 1.
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let frameTolerance = 0.01
let channelTolerance = 2

struct Frame: Decodable {
    var id: String
    var x, y, width, height: Double
    var clipped, truncated: Bool

    var text: String {
        ([x, y, width, height].map { String(format: "%g", $0) } + (clipped ? ["clipped"] : []) + (truncated ? ["truncated"] : []))
            .joined(separator: " ")
    }

    func matches(_ other: Frame) -> Bool {
        clipped == other.clipped && truncated == other.truncated
            && zip([x, y, width, height], [other.x, other.y, other.width, other.height]).allSatisfy { abs($0 - $1) <= frameTolerance }
    }
}

/// A picture's pixels as RGBA, the top row first.
final class Bitmap {
    let context: CGContext
    var width: Int { context.width }
    var height: Int { context.height }
    var bytes: UnsafeMutablePointer<UInt8> { context.data!.assumingMemoryBound(to: UInt8.self) }

    init(width: Int, height: Int) {
        context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    }

    convenience init(_ url: URL) throws {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path]) }
        self.init(width: image.width, height: image.height)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }

    func write(_ url: URL) {
        let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        guard CGImageDestinationFinalize(destination) else { fatalError("can't write \(url.path)") }
    }
}

func sideBySide(_ pictures: [Bitmap]) -> Bitmap {
    let gap = 16
    let all = Bitmap(width: pictures.map(\.width).reduce(0, +) + gap * (pictures.count - 1), height: pictures.map(\.height).max()!)
    var x = 0
    for picture in pictures {
        all.context.draw(picture.context.makeImage()!, in: CGRect(x: x, y: all.height - picture.height, width: picture.width, height: picture.height))
        x += picture.width + gap
    }
    return all
}

let folders = CommandLine.arguments.dropFirst().map { URL(fileURLWithPath: $0, isDirectory: true) }
guard folders.count == 3 else {
    FileHandle.standardError.write(Data("usage: compare-pictures before/ after/ changes/\n".utf8))
    exit(2)
}
let (before, after, changes) = (folders[0], folders[1], folders[2])
let files = FileManager.default
try files.createDirectory(at: changes, withIntermediateDirectories: true)
let names = Set(try [before, after].flatMap { try files.contentsOfDirectory(atPath: $0.path) }
    .filter { $0.hasSuffix(".png") }.map { String($0.dropLast(4)) }).sorted()

var differing = 0
for name in names {
    func has(_ folder: URL) -> Bool { files.fileExists(atPath: folder.appendingPathComponent(name + ".png").path) }
    guard has(before), has(after) else {
        print("- `\(name)`: drawn only \(has(before) ? "before" : "after")")
        differing += 1
        continue
    }
    var notes: [String] = []

    func frames(_ folder: URL) throws -> [Frame] {
        try JSONDecoder().decode([Frame].self, from: Data(contentsOf: folder.appendingPathComponent(name + ".json")))
    }
    let old = try frames(before), new = try frames(after)
    let oldById = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    let newIds = Set(new.map(\.id))
    let moved = old.filter { !newIds.contains($0.id) }.map { "\($0.id): \($0.text) -> gone" } + new.compactMap { frame in
        guard let was = oldById[frame.id] else { return "\(frame.id): new -> \(frame.text)" }
        return was.matches(frame) ? nil : "\(frame.id): \(was.text) -> \(frame.text)"
    }
    if !moved.isEmpty {
        notes.append("\(moved.count) of \(new.count) nodes moved or changed size")
        try Data((moved.joined(separator: "\n") + "\n").utf8).write(to: changes.appendingPathComponent(name + ".txt"))
    }

    let a = try Bitmap(before.appendingPathComponent(name + ".png")), b = try Bitmap(after.appendingPathComponent(name + ".png"))
    if a.width != b.width || a.height != b.height {
        notes.append("\(a.width)x\(a.height) pixels -> \(b.width)x\(b.height)")
        sideBySide([a, b]).write(changes.appendingPathComponent(name + ".png"))
    } else {
        let marked = Bitmap(width: a.width, height: a.height)
        var count = 0, most = 0
        for pixel in 0..<(a.width * a.height) {
            let i = pixel * 4
            let off = (0..<4).reduce(0) { max($0, abs(Int(a.bytes[i + $1]) - Int(b.bytes[i + $1]))) }
            most = max(most, off)
            let changed = off > channelTolerance
            if changed { count += 1 }
            for channel in 0..<3 { marked.bytes[i + channel] = changed ? (channel == 0 ? 255 : 0) : b.bytes[i + channel] / 4 }
            marked.bytes[i + 3] = 255
        }
        if count > 0 {
            notes.append("\(count) pixels differ, by up to \(most) of 255")
            sideBySide([a, b, marked]).write(changes.appendingPathComponent(name + ".png"))
        }
    }
    guard !notes.isEmpty else { continue }
    print("- `\(name)`: \(notes.joined(separator: "; "))")
    differing += 1
}
print(differing == 0 ? "No differences in \(names.count) pictures." : "\(differing) of \(names.count) pictures differ.")
exit(differing == 0 ? 0 : 1)
