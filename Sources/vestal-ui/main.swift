import Foundation
import VestalCore
import VestalLinux

// The GTK program. `vestal` (Sources/vestal/main.swift) replaces itself with
// it for the dashboard and starts it to draw a screenshot, always with
// arguments of its own command line. It is a program apart because GTK's
// libraries take longer to load than a command like `vestal toggle` runs.

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.first == "render-file" {
    exit(RenderFileCommand.run(Array(arguments.dropFirst())))
}
guard case .command(.start(let hidden, _, _)) = CLI.parse(arguments) else {
    CLI.emit(CLI.Output(status: 2, stderr: "vestal-ui: this is the dashboard of `vestal`; run that instead\n"))
}
LinuxApp.run(hidden: hidden, server: ResidentInbox.takeSocket(hidden: hidden))
