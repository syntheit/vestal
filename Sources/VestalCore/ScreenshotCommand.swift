import Foundation
#if canImport(Glibc)
import Glibc
#endif

// MARK: - vestal screenshot
//
// The render model is built exactly as `vestal render` builds it (same
// config, data modes, `--at` and `--press`), then drawn offscreen by this
// build's own renderer: SwiftUI's ImageRenderer on macOS (no window, no
// running instance, no screen-recording permission), GTK on Linux (which
// needs a Wayland session; without one it exits 5). The desktop blur can't
// be captured: the background is the palette's `bg` (`solid`) or transparent,
// under the aurora or library background as it is at `--background-time`
// seconds (14), `sky` at the hour of `--at`. `--frames` writes every node's
// frame, with `clipped` (cut off by the window or a `clip` ancestor) and
// `truncated` (a text cut by `lines`). It prints the path, or with `--json`
// `{"path", "width", "height", "scale", "clipped", "truncated"}`. The GTK
// renderer draws the screen as it is: `--size`, `--scale` and
// `--background` are macOS-only (`fixedSize: false` refuses them), and the
// reported size is the PNG's, in pixels at scale 1.
// Exit: 0; 1 the render failed; 2 usage; 3 with `--strict` and diagnostics or
// config errors (the PNG is written all the same); 4 unknown view; 5 no renderer here.

public enum ScreenshotCommand {
    public typealias Output = ConfigCommands.Output

    /// Draws a snapshot file offscreen: `render-file` arguments in, exit
    /// status out (MacRenderFileCommand, VestalLinux's RenderFileCommand).
    public typealias Renderer = ([String]) -> Int32

    public struct Options: Sendable {
        public var render: RenderCommands.Options
        /// `-` for none.
        public var output: String
        public var size: (Double, Double)?
        public var scale: Double?
        public var transparent = false
        public var backgroundTime: Double?
        public var frames: String?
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
            render: try RenderCommands.Options(given), output: output,
            size: try given.value("size", "<width>x<height> in points, like 1512x982", size),
            scale: try given.value("scale", "a number from 0 to 8", scale),
            transparent: try given.choice("background", ["solid", "transparent"]) == "transparent",
            backgroundTime: try given.value("background-time", "a number of seconds", backgroundTime),
            frames: given["frames"])
    }

    public static func run(
        _ arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = CommandRunner.homeDirectory(),
        platform: SourcePlatform,
        client: RenderCommands.Client,
        renderer: Renderer?,
        unsupported: String? = nil,
        fixedSize: Bool = true
    ) -> Output {
        let options: Options
        do { options = try parse(arguments) } catch { return syntax.failure(error, arguments) }
        if !fixedSize, options.size != nil || options.scale != nil || options.transparent {
            return syntax.failure(CLIError("--size, --scale and --background are macOS-only: "
                                               + "on Linux the screenshot is the screen as the GTK UI draws it"), arguments)
        }
        guard let renderer, unsupported == nil else {
            return Output(status: 5, stderr: "vestal: screenshot is not supported here: \(unsupported ?? "this build has no renderer")\n")
        }
        let built: RenderCommands.Prepared
        switch RenderCommands.prepare(options.render, environment: environment, home: home, platform: platform, client: client) {
        case .failure(let failure): return failure.output
        case .success(let result): built = result
        }

        // The model and the frames go through temporary files.
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("vestal-screenshot-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString.prefix(8))")
        do {
            // Private: the model holds whatever the dashboard shows.
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            return Output(status: 1, stderr: "vestal: \(error.localizedDescription)\n")
        }
        defer { try? FileManager.default.removeItem(at: scratch) }
        let model = scratch.appendingPathComponent("model.json")
        guard let data = try? RenderJSON.encoder.encode(built.snapshot), (try? data.write(to: model)) != nil else {
            return Output(status: 1, stderr: "vestal: could not write the render model to \(model.path)\n")
        }
        let png = options.output == "-" ? nil : absolute(options.output)
        let frames = options.frames.map(absolute) ?? scratch.appendingPathComponent("frames.json").path
        var args = [model.path, "--frames", frames]
        if let png { args += ["--screenshot", png] }
        if let size = options.size { args += ["--size", "\(format(size.0))x\(format(size.1))"] }
        if let scale = options.scale { args += ["--scale", format(scale)] }
        if options.transparent { args += ["--background", "transparent"] }
        if let at = options.render.at { args += ["--at", String(at.timeIntervalSince1970)] }
        if let time = options.backgroundTime { args += ["--background-time", format(time)] }
        let status = renderer(args)
        guard status == 0 else {
            return Output(status: status == 2 ? 1 : status, stderr: "vestal: the renderer failed (status \(status))\n")
        }

        var clipped = 0, truncated = 0
        if let bytes = FileManager.default.contents(atPath: frames), case .success(let json) = AnyJSON.parse(bytes) {
            let list = json.arrayValue ?? json.objectValue?["frames"]?.arrayValue ?? []
            clipped = list.filter { $0.objectValue?["clipped"] == .bool(true) }.count
            truncated = list.filter { $0.objectValue?["truncated"] == .bool(true) }.count
        }
        var width = options.size?.0, height = options.size?.1
        var scale = fixedSize ? options.scale ?? 2 : 1
        if !fixedSize {
            width = png.flatMap(pngSize)?.0
            height = png.flatMap(pngSize)?.1
        } else if let png, let pixels = pngSize(png) {
            // What was drawn: the screen's size on Linux.
            if width == nil || options.scale == nil {
                width = pixels.0 / scale
                height = pixels.1 / scale
            }
            if options.scale == nil, let w = width, w > 0 { scale = pixels.0 / w }
        }
        let failed = options.render.strict && !(built.snapshot.diagnostics.isEmpty && built.configErrors.isEmpty)
        var notes = built.notes + (failed ? built.configErrors.map { "vestal: config error: \($0)\n" }.joined() : "")
        if !built.snapshot.diagnostics.isEmpty {
            notes += "vestal: \(built.snapshot.diagnostics.count) diagnostics; `vestal render` lists them\n"
        }
        if clipped + truncated > 0 {
            notes += "vestal: \(clipped) clipped and \(truncated) truncated nodes"
                + (options.frames == nil ? "; --frames lists them" : " (see \(frames))") + "\n"
        }
        if options.render.json {
            let report = AnyJSON.object([
                "path": png.map(AnyJSON.string) ?? .null,
                "width": width.map(AnyJSON.double) ?? .null,
                "height": height.map(AnyJSON.double) ?? .null,
                "scale": .double(scale),
                "clipped": .int(clipped),
                "truncated": .int(truncated),
                "diagnostics": .int(built.snapshot.diagnostics.count),
                "frames": options.frames.map { .string(absolute($0)) } ?? .null,
            ])
            return Output(status: failed ? 3 : 0, stdout: report.canonicalText() + "\n", stderr: notes)
        }
        return Output(status: failed ? 3 : 0, stdout: (png ?? frames) + "\n", stderr: notes)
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

// MARK: - Drawn by the running dashboard (Linux)

extension ScreenshotCommand {
    /// A `Renderer` step for Linux: asks the running dashboard to draw the
    /// model file in `arguments` (`<model.json> [--frames f] [--screenshot p]
    /// [--at epoch] [--background-time s]`, what `run` hands a renderer) offscreen, with nothing appearing on
    /// screen while it is hidden. Nil when no dashboard can (none runs, a
    /// headless one): the caller draws it another way.
    /// Otherwise the exit status (a failure's message is on stderr).
    public static func drawWithInstance(_ arguments: [String],
                                        client: (IPCRequest) throws -> IPCResponse) -> Int32? {
        guard let model = arguments.first else { return nil }
        var request = IPCRequest(.screenshot)
        request.model = model
        var rest = arguments.dropFirst()
        while let flag = rest.popFirst() {
            switch flag {
            case "--frames": request.frames = rest.popFirst()
            case "--screenshot": request.path = rest.popFirst()
            case "--at": request.at = rest.popFirst().flatMap(Double.init)
            case "--background-time": request.backgroundTime = rest.popFirst().flatMap(Double.init)
            default: return nil // an option only render-file knows
            }
        }
        let response: IPCResponse
        do {
            response = try client(request)
        } catch {
            return nil
        }
        if response.ok {
            // The dashboard wrote them with its own umask (a service's is
            // often 022); they get the caller's, as a file it wrote would.
            let mask = umask(0)
            umask(mask)
            for path in [request.path, request.frames].compactMap({ $0 }) {
                _ = chmod(path, 0o666 & ~mask)
            }
            return 0
        }
        let message = response.error ?? "screenshot failed"
        if response.code == IPCResponse.unsupported { return nil }
        FileHandle.standardError.write(Data("vestal: screenshot: \(message)\n".utf8))
        return 1
    }
}
