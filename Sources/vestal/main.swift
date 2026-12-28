import Foundation
import VestalCore
#if os(macOS)
import VestalMac
#endif

// MARK: - Entry
//
// `vestal` with a command is the CLI (VestalCore's `CLI` decides, this file
// carries it out); with none, or with `daemon`, it becomes the resident app:
// the dashboard (SwiftUI on macOS, GTK on Linux), or with `--headless` (or
// VESTAL_HEADLESS=1) the headless app, which runs the sources without a UI.
// On Linux the dashboard is a program of its own beside this one, `vestal-ui`
// (Sources/vestal-ui), so that commands don't load GTK.
// A running instance is found through its unix socket (VestalCore's IPC),
// which also keeps it single: no pid files.

func emit(_ output: CLI.Output) -> Never { CLI.emit(output) }

#if os(Linux)
let uiProgram = URL(fileURLWithPath: CLI.executablePath).deletingLastPathComponent().appendingPathComponent("vestal-ui")

/// Goes on as `vestal-ui`, with the same arguments and process id.
func becomeUI() -> Never {
    execv(uiProgram.path, CommandLine.unsafeArgv)
    emit(CLI.Output(status: 1, stderr: "vestal: can't start \(uiProgram.path): \(String(cString: strerror(errno)))\n"))
}
#endif

/// `show`/`toggle` with nothing running: start `vestal daemon`. On Linux, with
/// no display to connect to it would exit at once, so this says so instead.
func launchInstance() throws {
    #if os(macOS)
    try VestalApp.launchInstance()
    #else
    let environment = ProcessInfo.processInfo.environment
    guard !(environment["WAYLAND_DISPLAY"] ?? "").isEmpty || !(environment["DISPLAY"] ?? "").isEmpty else {
        throw LaunchError.noDisplay
    }
    try CLI.spawnDaemon(executable: CLI.executablePath)
    #endif
}

func startService() -> Bool {
    #if os(Linux)
    return CLI.startService()
    #else
    return false
    #endif
}

enum LaunchError: Error, CustomStringConvertible {
    case noDisplay
    var description: String {
        "no display here (WAYLAND_DISPLAY and DISPLAY are unset); start it in the graphical session, or run `vestal daemon --headless`"
    }
}

/// What `vestal fetch --local` (or with no instance) reads the built-in
/// source types with.
var sourcePlatform: SourcePlatform {
    #if os(macOS)
    return VestalApp.sourcePlatform
    #elseif os(Linux)
    return LinuxPlatform.sources
    #else
    return SourcePlatform()
    #endif
}

#if os(Linux)
var hasWayland: Bool { ProcessInfo.processInfo.environment["WAYLAND_DISPLAY"].map { !$0.isEmpty } ?? false }
#endif

/// `vestal capabilities`: what this build and machine can do.
var capabilitiesHost: CapabilitiesCommand.Host {
    #if os(macOS)
    return CapabilitiesCommand.Host(
        ui: "SwiftUI",
        screenshot: .init(true, "offscreen with the app's renderer (`vestal screenshot`); no window or permission needed"),
        hotkey: .init(true, "`hotkey` in the config (Carbon)"),
        platform: sourcePlatform)
    #elseif os(Linux)
    let wayland = hasWayland
    let dashboard = IPCClient.isRunning()
    return CapabilitiesCommand.Host(
        ui: "GTK 4 (layer shell)",
        screenshot: dashboard
            ? .init(true, "offscreen by the running vestal (`vestal screenshot`; nothing appears while it is hidden), "
                    + "unless it runs --headless" + (wayland ? "" : ", which needs a Wayland session here instead"))
            : wayland
            ? .init(true, "offscreen with the GTK renderer (`vestal screenshot`)")
            : .init(false, "needs a running dashboard or a Wayland session (WAYLAND_DISPLAY is not set); `vestal render` works anywhere"),
        hotkey: .init(false, "not grabbed on Wayland: bind `vestal toggle` in the compositor (Hyprland: bind = , Home, exec, vestal toggle)"),
        platform: sourcePlatform)
    #else
    return CapabilitiesCommand.Host(ui: nil, screenshot: .init(false, "no renderer in this build"),
                                    hotkey: .init(false, "not supported"), platform: sourcePlatform)
    #endif
}

/// What draws `vestal screenshot`: SwiftUI on macOS; on Linux the running
/// dashboard, also from an SSH shell, or else `vestal-ui render-file`, which
/// needs a Wayland session.
#if os(macOS)
let screenshotRenderer: ScreenshotCommand.Renderer? = MacScreenshot.draw
#elseif os(Linux)
let screenshotRenderer: ScreenshotCommand.Renderer? = { snapshot, options in
    try ScreenshotCommand.drawWithInstance(snapshot, options, client: { try IPCClient.send($0) }) { arguments in
        guard hasWayland else {
            throw ScreenshotCommand.Failure("no running dashboard draws it, and the GTK renderer needs a Wayland session (WAYLAND_DISPLAY is not set)", status: 5)
        }
        let ui: Process
        do { ui = try Process.run(uiProgram, arguments: ["render-file"] + arguments) } catch {
            throw ScreenshotCommand.Failure("can't start \(uiProgram.path): \(error.localizedDescription)")
        }
        ui.waitUntilExit()
        if ui.terminationStatus != 0 { throw ScreenshotCommand.Failure("the renderer failed (status \(ui.terminationStatus))") }
    }
}
#else
let screenshotRenderer: ScreenshotCommand.Renderer? = nil
#endif

/// SwiftUI draws a screenshot at any size and scale, GTK the screen as it is.
#if os(macOS)
let fixedSize = true
#else
let fixedSize = false
#endif

#if os(Linux)
// The GTK UI's development tool (VestalLinux/RenderFileCommand.swift), not in `CLI`.
if CommandLine.arguments.count > 1, CommandLine.arguments[1] == "render-file" { becomeUI() }
#endif

// Hidden: CPU time of the render engine, on both systems (VestalCore/Render/BenchCommand.swift).
if CommandLine.arguments.count > 1, CommandLine.arguments[1] == "bench-tick" {
    emit(BenchCommand.run(Array(CommandLine.arguments.dropFirst(2)), platform: sourcePlatform))
}

#if os(macOS)
// Hidden: headless CPU benchmark of the backgrounds (VestalMac/BackgroundBench.swift).
if CommandLine.arguments.count > 1, CommandLine.arguments[1] == "bench-background" {
    exit(BackgroundBench.run(Array(CommandLine.arguments.dropFirst(2))))
}
// Hidden: headless CPU benchmark of a shown dashboard's second
// (VestalMac/Render/RenderBench.swift).
if CommandLine.arguments.count > 1, CommandLine.arguments[1] == "bench-render" {
    exit(RenderBench.run(Array(CommandLine.arguments.dropFirst(2))))
}
#endif

switch CLI.parse(Array(CommandLine.arguments.dropFirst())) {
case .failure(let output):
    emit(output)

case .command(.version):
    emit(CLI.Output(status: 0, stdout: "vestal \(BuildInfo.build)\n"))

case .command(.help(let text)):
    emit(CLI.Output(status: 0, stdout: text + "\n"))

case .command(.checkConfig(let arguments)):
    emit(ConfigCommands.checkConfig(arguments))

case .command(.printConfig(let arguments)):
    emit(ConfigCommands.printConfig(arguments))

case .command(.sources(let arguments)):
    emit(SourceCommands.sources(arguments, client: { try IPCClient.send($0) }))

case .command(.fetch(let arguments)):
    emit(SourceCommands.fetch(arguments, platform: sourcePlatform, client: { try IPCClient.send($0) }))

case .command(.claudeStatusLine(let arguments)):
    emit(ClaudeStatusLine.run(arguments))

case .command(.eval(let arguments)):
    emit(EvalCommand.run(arguments, platform: sourcePlatform, client: { try IPCClient.send($0) }))

case .command(.render(let arguments)):
    emit(RenderCommands.render(arguments, platform: sourcePlatform, client: { try IPCClient.send($0) }))

case .command(.explain(let arguments)):
    emit(RenderCommands.explain(arguments, platform: sourcePlatform, client: { try IPCClient.send($0) }))

case .command(.press(let arguments)):
    emit(PressCommand.run(arguments, platform: sourcePlatform, client: { try IPCClient.send($0) }))

case .command(.screenshot(let arguments)):
    emit(ScreenshotCommand.run(arguments, platform: sourcePlatform, client: { try IPCClient.send($0) },
                               renderer: screenshotRenderer, fixedSize: fixedSize))

case .command(.gallery(let arguments)):
    // Drawn by this executable's own `screenshot`.
    emit(GalleryCommand.run(arguments, platform: sourcePlatform, shoot: GalleryCommand.selfShooter, fixedSize: fixedSize))

case .command(.initConfig(let arguments)):
    emit(InitCommand.run(arguments, reload: { _ = try? IPCClient.send(.reload) }))

case .command(.loginItem(let action)):
    #if os(macOS)
    emit(MacLoginItem.run(action))
    #else
    emit(CLI.Output(status: 1, stderr: "vestal: login-item is macOS only; on Linux the systemd user service starts vestal (see `vestal docs install`)\n"))
    #endif

case .command(.schema(let arguments)):
    emit(ConfigCommands.schema(arguments))

case .command(.docs(let arguments)):
    emit(DocsCommand.run(arguments))

case .command(.icons(let arguments)):
    emit(IconsCommand.run(arguments))

case .command(.subscribe(let arguments)):
    if let view = try? SubscribeCommand.parse(arguments).view, let failure = CLI.checkView(view) {
        emit(failure)
    }
    emit(SubscribeCommand.run(arguments, write: { FileHandle.standardOutput.write(Data($0.utf8)) }))

case .command(.capabilities(let arguments)):
    emit(CapabilitiesCommand.run(arguments, host: capabilitiesHost, client: { try IPCClient.send($0) }))

case .command(.send(let request, let json)):
    emit(CLI.send(request, json: json, client: { try IPCClient.send($0) }, startService: startService, launch: launchInstance))

case .command(.start(let hidden, let headlessFlag, let draft)):
    let headless = headlessFlag || ["1", "true", "yes"].contains(ProcessInfo.processInfo.environment["VESTAL_HEADLESS"]?.lowercased() ?? "")
    #if os(Linux)
    if !headless {
        // Bare `vestal` shows the instance that runs.
        if !hidden {
            do {
                let reply = try IPCClient.send(.show)
                emit(reply.ok
                    ? CLI.Output(status: 0)
                    : CLI.Output(status: 1, stderr: "vestal: \(reply.error ?? "show failed")\n"))
            } catch let error as IPCError {
                // It hangs: vestal-ui would only wait for it again.
                if case .timedOut = error {
                    emit(CLI.Output(status: 1, stderr: "vestal: another instance is running but did not answer: \(error)\n"))
                }
            } catch {}
        }
        becomeUI()
    }
    #endif
    let server = ResidentInbox.takeSocket(hidden: hidden)
    #if os(macOS)
    if headless { HeadlessApp.run(hidden: hidden, draft: draft, server: server, platform: HeadlessPlatform(sources: VestalApp.sourcePlatform)) }
    VestalApp.run(hidden: hidden, server: server)
    #elseif os(Linux)
    HeadlessApp.run(hidden: hidden, draft: draft, server: server, platform: LinuxPlatform.headless())
    #else
    HeadlessApp.run(hidden: hidden, draft: draft, server: server, platform: HeadlessPlatform())
    #endif
}
