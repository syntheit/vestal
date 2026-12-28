import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// `vestal claude-statusline [--then <command...>]`, retired: once a Claude
/// Code statusLine command that showed the `claude` source's usage. It prints
/// a notice, or becomes the `--then` command, so a status line that chains one
/// keeps working. One word after `--then` runs through `/bin/sh -c`; several
/// run as they are.
public enum ClaudeStatusLine {
    static let syntax = CommandSyntax(usage: "usage: vestal claude-statusline [--then <command...>]", lists: ["then"])
    static let notice =
        "vestal claude-statusline is retired; take it out of the statusLine in Claude Code's settings.json (vestal docs ai-usage)\n"

    public static func run(_ arguments: [String]) -> ConfigCommands.Output {
        guard let first = arguments.first else { return .init(status: 0, stdout: notice) }
        guard first == "--then", arguments.count > 1 else {
            return syntax.failure(CLIError(first == "--then" ? "--then needs a value" : "unknown argument '\(first)'"), arguments)
        }
        let command = arguments.count == 2 ? ["/bin/sh", "-c", arguments[1]] : Array(arguments.dropFirst())
        guard let program = CommandRunner.resolveExecutable(command[0], environment: ProcessInfo.processInfo.environment) else {
            return .init(status: 1, stderr: "vestal: claude-statusline: \(command[0]) not found\n")
        }
        FileHandle.standardError.write(Data(notice.utf8))
        var argv = command.map { strdup($0) }
        argv.append(nil)
        execv(program, argv)
        return .init(status: 1, stderr: "vestal: claude-statusline: \(program): \(String(cString: strerror(errno)))\n")
    }
}
