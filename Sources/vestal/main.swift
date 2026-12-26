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

/// `vestal capabilities`: what this build and machine can do.
var capabilitiesHost: CapabilitiesCommand.Host {
    #if os(macOS)
    return CapabilitiesCommand.Host(
        ui: "SwiftUI",
        screenshot: .init(true, "offscreen with the app's renderer (`vestal screenshot`); no window or permission needed"),
        hotkey: .init(true, "`hotkey` in the config (Carbon)"),
        platform: sourcePlatform)
    #elseif os(Linux)
    let wayland = ProcessInfo.processInfo.environment["WAYLAND_DISPLAY"].map { !$0.isEmpty } ?? false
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

/// `vestal screenshot` on Linux: the portable ScreenshotCommand, drawn by
/// the running dashboard (LinuxApp) when one answers: offscreen, and while
/// it is hidden without anything appearing on screen, also from an SSH
/// shell. Otherwise `vestal-ui render-file` draws it the same way, which
/// needs a Wayland session. Both draw the screen as it is (no `--size`,
/// `--scale` or `--background`). macOS has its own (MacScreenshotCommand).
var linuxScreenshotRenderer: (renderer: ScreenshotCommand.Renderer?, unsupported: String?) {
    #if os(Linux)
    let wayland = ProcessInfo.processInfo.environment["WAYLAND_DISPLAY"].map { !$0.isEmpty } ?? false
    return ({ arguments in
        if let status = ScreenshotCommand.drawWithInstance(arguments, client: { try IPCClient.send($0, timeout: $1) }) {
            return status
        }
        guard wayland else {
            FileHandle.standardError.write(Data("vestal: screenshot: no running dashboard draws it, and the GTK renderer needs a Wayland session (WAYLAND_DISPLAY is not set)\n".utf8))
            return 5
        }
        do {
            let ui = try Process.run(uiProgram, arguments: ["render-file"] + arguments)
            ui.waitUntilExit()
            return ui.terminationStatus
        } catch {
            FileHandle.standardError.write(Data("vestal: can't start \(uiProgram.path): \(error)\n".utf8))
            return 1
        }
    }, nil)
    #else
    return (nil, "this build has no renderer")
    #endif
}

// The UIs' development entry point: draws a render-model JSON file, on
// screen with GTK (VestalLinux/RenderFileCommand.swift) or offscreen to a PNG
// on macOS (VestalMac/Render/RenderFileCommand.swift). Not in `CLI`:
// it is a development tool. `vestal screenshot` shares its drawing code.
if CommandLine.arguments.count > 1, CommandLine.arguments[1] == "render-file" {
    #if os(Linux)
    becomeUI()
    #elseif os(macOS)
    exit(MacRenderFileCommand.run(Array(CommandLine.arguments.dropFirst(2))))
    #endif
}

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
case .usageError(let message):
    emit(CLI.Output(status: 2, stderr: "vestal: \(message)\n\(CLI.usage)\n"))

case .command(.version):
    emit(CLI.Output(status: 0, stdout: "vestal \(BuildInfo.build)\n"))

case .command(.help):
    emit(CLI.Output(status: 0, stdout: CLI.usage + "\n"))

case .command(.checkConfig(let arguments)):
    emit(ConfigCommands.checkConfig(arguments))

case .command(.printConfig(let arguments)):
    emit(ConfigCommands.printConfig(arguments))

case .command(.sources(let arguments)):
    emit(SourceCommands.sources(arguments, client: { try IPCClient.send($0, timeout: $1) }))

case .command(.fetch(let arguments)):
    emit(SourceCommands.fetch(arguments, platform: sourcePlatform, client: { try IPCClient.send($0, timeout: $1) }))

case .command(.claudeStatusLine(let arguments)):
    emit(ClaudeStatusLine.run(arguments))

case .command(.eval(let arguments)):
    emit(EvalCommand.run(arguments, platform: sourcePlatform, client: { try IPCClient.send($0, timeout: $1) }))

case .command(.render(let arguments)):
    emit(RenderCommands.render(arguments, platform: sourcePlatform, client: { try IPCClient.send($0, timeout: $1) }))

case .command(.explain(let arguments)):
    emit(RenderCommands.explain(arguments, platform: sourcePlatform, client: { try IPCClient.send($0, timeout: $1) }))

case .command(.press(let arguments)):
    emit(PressCommand.run(arguments, platform: sourcePlatform, client: { try IPCClient.send($0, timeout: $1) },
                          send: { try IPCClient.send($0) }))

case .command(.screenshot(let arguments)):
    #if os(macOS)
    exit(MacScreenshotCommand.run(arguments))
    #else
    // The GTK renderer offscreen (needs Wayland; exit 5 without it).
    let (renderer, unsupported) = linuxScreenshotRenderer
    emit(ScreenshotCommand.run(arguments, platform: sourcePlatform, client: { try IPCClient.send($0, timeout: $1) },
                               renderer: renderer, unsupported: unsupported, fixedSize: false))
    #endif

case .command(.gallery(let arguments)):
    #if os(macOS)
    emit(GalleryCommand.run(arguments, platform: sourcePlatform, shoot: GalleryCommand.selfShooter))
    #else
    // Drawn by this executable's own `screenshot` (exit 5 without Wayland).
    emit(GalleryCommand.run(arguments, platform: sourcePlatform, shoot: GalleryCommand.selfShooter, fixedSize: false))
    #endif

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
    if case .success(let options) = SubscribeCommand.parse(arguments), let view = options.view,
       let failure = CLI.checkView(view) {
        emit(failure)
    }
    emit(SubscribeCommand.run(arguments, write: { FileHandle.standardOutput.write(Data($0.utf8)) }))

case .command(.capabilities(let arguments)):
    emit(CapabilitiesCommand.run(arguments, host: capabilitiesHost, client: { try IPCClient.send($0, timeout: $1) }))

case .command(.send(let request)):
    emit(CLI.send(request, client: { try IPCClient.send($0) }, startService: startService, launch: launchInstance))

case .command(.statusJSON):
    emit(CLI.send(IPCRequest(.status), json: true, client: { try IPCClient.send($0) }, launch: launchInstance))

case .command(.start(let hidden, let headlessFlag)):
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
    if headless { HeadlessApp.run(hidden: hidden, server: server, platform: HeadlessPlatform(sources: VestalApp.sourcePlatform)) }
    VestalApp.run(hidden: hidden, server: server)
    #elseif os(Linux)
    HeadlessApp.run(hidden: hidden, server: server, platform: LinuxPlatform.headless())
    #else
    HeadlessApp.run(hidden: hidden, server: server, platform: HeadlessPlatform())
    #endif
}
