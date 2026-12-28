import Foundation

// MARK: - vestal gallery
//
// Renders every sample (Samples.swift) the way `vestal screenshot` does:
// offscreen, from the sample's config and data at its time, at its size, in
// UTC with a 24-hour locale so the images do not depend on the machine. Writes
// `<dir>/<name>.png`, `<dir>/index.json` (each sample's metadata, image, and how
// many config errors, render diagnostics, clipped and truncated nodes it has)
// and `<dir>/README.md` (the gallery, by kind and first tag, with each preset's
// parameters). `--out` defaults to `vestal-gallery`. Where no screenshot can be
// drawn (Linux without Wayland), nothing is drawn but the samples are still
// checked and index.json is written with `"image": null`; exit 0.
// Exit: 0; 1 a sample has config errors, diagnostics or failed to draw;
// 2 usage; 4 unknown sample or no samples directory.

public enum GalleryCommand {
    public typealias Output = ConfigCommands.Output

    /// Draws one screenshot: `vestal screenshot` arguments and environment in,
    /// the exit status and output out.
    public typealias Shooter = (_ arguments: [String], _ environment: [String: String]) -> (status: Int32, stdout: String, stderr: String)

    static let syntax = CommandSyntax(
        usage: "usage: vestal gallery [--out <dir>] [--only <name>...] [--scale <n>] [--samples <dir>] [--json]",
        flags: ["json"], values: ["out", "scale", "samples"], lists: ["only"])

    /// One sample's row of index.json.
    struct Entry {
        var sample: Sample
        var report: SampleLibrary.Report
        var image: String?
        var clipped: Int?
        var truncated: Int?
        var error: String?

        var json: AnyJSON {
            var object: [String: AnyJSON] = [
                "name": .string(sample.name), "kind": .string(sample.kind), "title": .string(sample.title),
                "description": .string(sample.description),
                "size": .array([.double(sample.size.width), .double(sample.size.height)]),
                "at": .string(sample.at), "tags": .array(sample.tags.map(AnyJSON.string)),
                "image": image.map(AnyJSON.string) ?? .null,
                "configErrors": .int(report.configErrors.count),
                "diagnostics": .int(report.diagnostics.count),
                "clipped": clipped.map(AnyJSON.int) ?? .null,
                "truncated": truncated.map(AnyJSON.int) ?? .null,
            ]
            if let preset = sample.preset { object["preset"] = .string(preset) }
            if let error { object["error"] = .string(error) }
            return .object(object)
        }

        var problems: [String] {
            var found = report.configErrors.map { "\(sample.name): config error: \($0)" }
            if let failure = report.failure { found.append("\(sample.name): \(failure)") }
            found += report.diagnostics.map { "\(sample.name): diagnostic \($0.code): \($0.message)" }
            if let error { found.append("\(sample.name): \(error)") }
            return found
        }
    }

    /// `shoot` is nil where this build cannot draw (no renderer). `fixedSize`
    /// is false for the GTK renderer, which draws the screen as it is and
    /// takes no `--size` or `--scale`.
    public static func run(
        _ arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        platform: SourcePlatform,
        shoot: Shooter?,
        fixedSize: Bool = true
    ) -> Output {
        let given: CommandArguments, scale: Double?
        do throws(CLIError) {
            given = try syntax.read(arguments)
            scale = try given.value("scale", "a number from 0 to 8", ScreenshotCommand.scale)
            if !fixedSize, scale != nil {
                throw CLIError("--scale is macOS-only: on Linux a sample is drawn as the GTK UI draws it on the screen")
            }
        } catch { return syntax.failure(error, arguments) }
        func notFound(_ error: CLIError) -> Output { .failure(error, code: "not-found", status: 4, json: given.has("json")) }
        guard let directory = given["samples"] ?? SampleLibrary.locate(environment: environment) else {
            return notFound(CLIError("no samples directory found; set VESTAL_SAMPLES_DIR or pass --samples"))
        }
        let loaded = SampleLibrary.load(directory)
        var samples = loaded.samples
        let only = given.all("only"), names = samples.map(\.name)
        if let name = only.first(where: { !names.contains($0) }) {
            return notFound(CLIError("no sample named \"\(name)\"", suggestions: DidYouMean.suggestions(for: name, among: names),
                                     more: "\n`vestal docs samples` lists them."))
        }
        if !only.isEmpty { samples = samples.filter { only.contains($0.name) } }
        if samples.isEmpty { return notFound(CLIError("no samples in \(directory)")) }

        let out = ScreenshotCommand.absolute(given["out"] ?? "vestal-gallery")
        do {
            try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
        } catch {
            return Output(status: 1, stderr: "vestal: can't create \(out): \(error.localizedDescription)\n")
        }

        var shootEnvironment = environment
        shootEnvironment["TZ"] = "UTC"
        if shootEnvironment["VESTAL_LOCALE"] == nil { shootEnvironment["VESTAL_LOCALE"] = "en_US@hours=h23" }
        var canDraw = shoot != nil
        var notes: [String] = []
        if shoot == nil { notes.append("screenshots are not available in this build") }
        var entries: [Entry] = []
        for sample in samples {
            var entry = Entry(sample: sample, report: SampleLibrary.check(sample, platform: platform))
            if canDraw, let shoot {
                let png = out + "/" + sample.name + ".png"
                var args = ["screenshot", png, "--config", sample.configPath, "--data", sample.dataPath, "--at", sample.at, "--json"]
                if fixedSize {
                    args += ["--size", "\(ScreenshotCommand.format(sample.size.width))x\(ScreenshotCommand.format(sample.size.height))"]
                    args += ["--scale", ScreenshotCommand.format(scale ?? 2)]
                }
                let result = shoot(args, shootEnvironment)
                if result.status == 0 {
                    entry.image = sample.name + ".png"
                    if case .success(let json) = AnyJSON.parse(Data(result.stdout.utf8)), let object = json.objectValue {
                        entry.clipped = object["clipped"]?.intValue
                        entry.truncated = object["truncated"]?.intValue
                    }
                } else if result.status == 5 {
                    canDraw = false
                    let why = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    notes.append("screenshots are not available here" + (why.isEmpty ? "" : ": \(why)"))
                } else {
                    let why = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    entry.error = "screenshot failed (status \(result.status))" + (why.isEmpty ? "" : ": \(why)")
                }
            }
            entries.append(entry)
        }

        let drawn = entries.filter { $0.image != nil }.count
        let index = AnyJSON.object([
            "samples": .array(entries.map(\.json)),
            "count": .int(entries.count),
            "images": .int(drawn),
            "screenshots": .bool(canDraw),
            "scale": .double(fixedSize ? scale ?? 2 : 1),
        ])
        do {
            try Data((index.canonicalText(indent: 2) + "\n").utf8).write(to: URL(fileURLWithPath: out + "/index.json"))
            try Data(readme(entries).utf8).write(to: URL(fileURLWithPath: out + "/README.md"))
        } catch {
            return Output(status: 1, stderr: "vestal: can't write to \(out): \(error.localizedDescription)\n")
        }

        let problems = loaded.problems.map { "vestal: invalid sample \($0)\n" }.joined()
            + entries.flatMap(\.problems).map { "vestal: \($0)\n" }.joined()
        let status: Int32 = problems.isEmpty ? 0 : 1
        var stderr = ""
        for note in Set(notes).sorted() {
            stderr += "vestal: \(note); checked \(entries.count) samples, index.json has \"image\": null\n"
        }
        stderr += problems
        if given.has("json") {
            return Output(status: status, stdout: index.canonicalText() + "\n", stderr: stderr)
        }
        var summary = "\(entries.count) samples, \(drawn) images in \(out)\n"
        if drawn == 0 { summary = "\(entries.count) samples checked, no images (index.json and README.md in \(out))\n" }
        return Output(status: status, stdout: summary, stderr: stderr)
    }

    // MARK: README

    /// The gallery as Markdown: by kind, then by each sample's first tag.
    static func readme(_ entries: [Entry]) -> String {
        var out = "# Vestal gallery\n\nEvery sample renders from its own data, with no live source. "
            + "Regenerate with `vestal gallery`; the format is in `vestal docs samples`.\n"
        let titles = ["dashboard": "Dashboards", "page": "Pages", "widget": "Widgets"]
        for kind in ["dashboard", "page", "widget"] {
            let ofKind = entries.filter { $0.sample.kind == kind }
            guard !ofKind.isEmpty else { continue }
            out += "\n## \(titles[kind] ?? kind)\n"
            let tags = Array(Set(ofKind.map { $0.sample.tags.first ?? "other" })).sorted()
            for tag in tags {
                out += "\n### \(tag)\n"
                for entry in ofKind where (entry.sample.tags.first ?? "other") == tag {
                    let sample = entry.sample
                    out += "\n#### \(sample.title)\n\n"
                    if let image = entry.image { out += "![\(sample.title)](\(image))\n\n" }
                    out += sample.description + "\n\n"
                    out += "Sample `\(sample.name)`, tags \(sample.tags.map { "`\($0)`" }.joined(separator: ", ")); "
                        + "render it with `vestal gallery --only \(sample.name)`.\n"
                    if let preset = sample.preset, let template = TemplateRegistry.standard.builtins[preset] {
                        out += "\nPreset `\(preset)`"
                        if SampleLibrary.hasCompactBody(preset) { out += " (also drawn compact with `theme.density`)" }
                        out += ", parameters:\n\n" + DocsCommand.keyTable(SchemaRegistry.templateKeys(template))
                    }
                }
            }
        }
        return out
    }
}

// MARK: - Drawing by running this executable

extension GalleryCommand {
    /// A `Shooter` that runs this very executable (`vestal screenshot ...`).
    public static let selfShooter: Shooter = { arguments, environment in
        SourceCommands.blocking {
            do {
                let result = try await CommandRunner.run([CLI.executablePath] + arguments, timeout: 60, environment: environment)
                return (result.status, result.stdoutString, result.stderrString)
            } catch {
                return (1, "", "\(error)")
            }
        }
    }
}
