import Foundation
#if canImport(Glibc)
import Glibc
#endif

// MARK: - vestal screenshot
//
// The render model is built exactly as `vestal render` builds it (same
// config, data modes, `--at` and `--press`), then drawn offscreen by this
// build's own `Renderer`: SwiftUI on macOS (VestalMac's Screenshot.swift),
// GTK on Linux (which needs a running dashboard or a Wayland session;
// without either it exits 5). The desktop blur can't
// be captured: the background is the palette's `bg` (`solid`) or transparent,
// under the aurora or library background as it is at `--background-time`
// seconds (14), `sky` at the hour of `--at`. `--frames` writes every node's
// frame, with `clipped` (cut off by the window or a `clip` ancestor) and
// `truncated` (a text cut by `lines`). It prints the path, or with `--json`
// `{"path", "width", "height", "scale", "clipped", "truncated", …}`. The GTK
// renderer draws the screen as it is: `--size`, `--scale` and
// `--background` are macOS-only (`fixedSize: false` refuses them), and the
// reported size is the PNG's, in pixels at scale 1.
// Exit: 0; 1 the render failed; 2 usage; 3 with `--strict` and diagnostics or
// config errors (the PNG is written all the same); 4 unknown view; 5 no renderer here.

public enum ScreenshotCommand {
    public typealias Output = ConfigCommands.Output

    /// Draws a model offscreen as the options say, and writes `png`.
    /// `run` writes the frames.
    public typealias Renderer = (RenderSnapshot, Options) throws -> Drawing

    public struct Options: Sendable {
        public var render: RenderCommands.Options
        /// Absolute, like `frames`; nil for `-`, no picture.
        public var png: String?
        public var size: (Double, Double)?
        public var scale: Double?
        public var transparent: Bool
        public var backgroundTime: Double
        public var frames: String?
    }

    public struct Drawing: Sendable {
        /// In points, `scale` pixels each. Nil when only a picture would tell.
        var width: Double?, height: Double?
        var scale: Double
        var frames: [RenderedFrame]

        public init(width: Double?, height: Double?, scale: Double, frames: [RenderedFrame]) {
            self.width = width
            self.height = height
            self.scale = scale
            self.frames = frames
        }
    }

    /// Why there is no picture, and the exit status.
    public struct Failure: LocalizedError {
        public var errorDescription: String?
        var status: Int32

        public init(_ message: String, status: Int32 = 1) {
            errorDescription = message
            self.status = status
        }
    }

    static let syntax = CommandSyntax(
        usage: """
            usage: vestal screenshot <out.png|-> [--view <name>] [--config <path>|-] [--cached|--fetch|--data <dir>]
                                     [--at <time>] [--press <key>]... [--size <w>x<h>] [--scale <n>]
                                     [--background solid|transparent] [--background-time <seconds>]
                                     [--frames <file.json>] [--json] [--strict] [--allow-commands] [--no-network]
                                     [--timeout <duration>]
            """,
        operands: 1, flags: RenderCommands.dataFlags.union(["json", "strict"]),
        values: RenderCommands.dataValues.union(["size", "scale", "background", "background-time", "frames"]))

    /// The longest side of a picture, in pixels.
    public static let maxPixels = 16_384.0

    /// `--background-time`'s value: seconds, 0 to a million.
    public static func backgroundTime(_ text: String) -> Double? {
        Double(text).flatMap { $0 >= 0 && $0 < 1_000_000 ? $0 : nil }
    }

    /// `--scale`'s value: above 0, at most 8.
    static func scale(_ text: String) -> Double? {
        Double(text).flatMap { $0 > 0 && $0 <= 8 ? $0 : nil }
    }

    private static func size(_ text: String) -> (Double, Double)? {
        let parts = text.split(separator: "x").compactMap { Double($0) }
        guard parts.count == 2, parts.allSatisfy({ $0 >= 1 && $0 <= 20_000 }) else { return nil }
        return (parts[0], parts[1])
    }

    public static func parse(_ arguments: [String]) throws(CLIError) -> Options {
        let given = try syntax.read(arguments)
        guard let output = given.operands.first else { throw CLIError("give the PNG's path (or - with --frames)") }
        if output == "-", !given.has("frames") { throw CLIError("- (no PNG) needs --frames") }
        return Options(
            render: try RenderCommands.Options(given), png: output == "-" ? nil : absolute(output),
            size: try given.value("size", "<width>x<height> in points, like 1512x982", size),
            scale: try given.value("scale", "a number from 0 to 8", scale),
            transparent: try given.choice("background", ["solid", "transparent"]) == "transparent",
            backgroundTime: try given.value("background-time", "a number of seconds", backgroundTime) ?? Backgrounds.Uniforms.stillTime,
            frames: given["frames"].map(absolute))
    }

    public static func run(
        _ arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = CommandRunner.homeDirectory(),
        platform: SourcePlatform,
        client: RenderCommands.Client,
        renderer: Renderer?,
        fixedSize: Bool = true
    ) -> Output {
        let options: Options
        do { options = try parse(arguments) } catch { return syntax.failure(error, arguments) }
        if !fixedSize, options.size != nil || options.scale != nil || options.transparent {
            return syntax.failure(CLIError("--size, --scale and --background are macOS-only: "
                                               + "on Linux the screenshot is the screen as the GTK UI draws it"), arguments)
        }
        if let size = options.size, max(size.0, size.1) * (options.scale ?? 2) > maxPixels {
            return syntax.failure(CLIError("at most \(Int(maxPixels)) pixels a side (--size times --scale)"), arguments)
        }
        guard let renderer else {
            return Output(status: 5, stderr: "vestal: screenshot is not supported here: this build has no renderer\n")
        }
        let built: RenderCommands.Prepared
        switch RenderCommands.prepare(options.render, environment: environment, home: home, platform: platform, client: client) {
        case .failure(let failure): return failure.output
        case .success(let result): built = result
        }

        let drawing: Drawing
        do {
            drawing = try renderer(built.snapshot, options)
            if let frames = options.frames {
                do { try RenderFile.writeFrames(drawing.frames, to: frames) } catch {
                    throw Failure("could not write \(frames): \(error.localizedDescription)")
                }
            }
        } catch {
            return Output(status: (error as? Failure)?.status ?? 1,
                          stderr: built.notes + "vestal: screenshot: \(error.localizedDescription)\n")
        }

        let clipped = drawing.frames.filter(\.clipped).count, truncated = drawing.frames.filter(\.truncated).count
        let failed = options.render.strict && !(built.snapshot.diagnostics.isEmpty && built.configErrors.isEmpty)
        var notes = built.notes + (failed ? built.configErrors.map { "vestal: config error: \($0)\n" }.joined() : "")
        if !built.snapshot.diagnostics.isEmpty {
            notes += "vestal: \(built.snapshot.diagnostics.count) diagnostics; `vestal render` lists them\n"
        }
        if clipped + truncated > 0 {
            notes += "vestal: \(clipped) clipped and \(truncated) truncated nodes"
                + (options.frames.map { " (see \($0))" } ?? "; --frames lists them") + "\n"
        }
        if options.render.json {
            let report = AnyJSON.object([
                "path": options.png.map(AnyJSON.string) ?? .null,
                "width": drawing.width.map(AnyJSON.double) ?? .null,
                "height": drawing.height.map(AnyJSON.double) ?? .null,
                "scale": .double(drawing.scale),
                "clipped": .int(clipped),
                "truncated": .int(truncated),
                "diagnostics": .int(built.snapshot.diagnostics.count),
                "frames": options.frames.map(AnyJSON.string) ?? .null,
            ])
            return Output(status: failed ? 3 : 0, stdout: report.canonicalText() + "\n", stderr: notes)
        }
        return Output(status: failed ? 3 : 0, stdout: (options.png ?? options.frames ?? "-") + "\n", stderr: notes)
    }

    public static func absolute(_ path: String) -> String {
        path.hasPrefix("/") ? path : FileManager.default.currentDirectoryPath + "/" + path
    }

    static func format(_ number: Double) -> String {
        number == number.rounded() ? String(Int(number)) : String(number)
    }

    /// A PNG's width and height in pixels, from its IHDR chunk.
    static func pngSize(_ path: String) -> (Double, Double)? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        let header = [UInt8](handle.readData(ofLength: 24))
        guard header.count == 24, header[12...15].elementsEqual("IHDR".utf8) else { return nil }
        func int(_ at: Int) -> Double { Double(header[at...at + 3].reduce(0) { $0 << 8 | UInt32($1) }) }
        return (int(16), int(20))
    }
}

// MARK: - Linux

extension ScreenshotCommand {
    /// The `Renderer` on Linux. The running dashboard draws the model file
    /// offscreen, with nothing appearing on screen while it is hidden. When
    /// none can (none runs, a headless one), `vestal render-file` does, which
    /// `renderFile` runs with these arguments.
    public static func drawWithInstance(_ snapshot: RenderSnapshot, _ options: Options,
                                        client: (IPCRequest) throws -> IPCResponse,
                                        renderFile: ([String]) throws -> Void) throws -> Drawing {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("vestal-screenshot-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString.prefix(8))")
        // Private: the model holds whatever the dashboard shows.
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }
        let model = scratch.appendingPathComponent("model.json"), frames = scratch.appendingPathComponent("frames.json").path
        try RenderJSON.encoder.encode(snapshot).write(to: model)

        var request = IPCRequest(.screenshot)
        request.model = model.path
        request.frames = frames
        request.path = options.png
        request.at = options.render.at?.timeIntervalSince1970
        request.backgroundTime = options.backgroundTime
        if let response = try? client(request), response.code != IPCResponse.unsupported {
            guard response.ok else { throw Failure(response.error ?? "screenshot failed") }
            // The dashboard wrote it with its own umask (a service's is often
            // 022); it gets the caller's, as a file it wrote would.
            let mask = umask(0)
            umask(mask)
            if let png = options.png { _ = chmod(png, 0o666 & ~mask) }
        } else {
            var arguments = [model.path, "--frames", frames, "--background-time", String(options.backgroundTime)]
            if let png = options.png { arguments += ["--screenshot", png] }
            if let at = request.at { arguments += ["--at", String(at)] }
            try renderFile(arguments)
        }
        let size = options.png.flatMap(pngSize)
        return Drawing(width: size?.0, height: size?.1, scale: 1, frames: try RenderFile.load([RenderedFrame].self, frames))
    }
}
