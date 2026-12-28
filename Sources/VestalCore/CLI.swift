import Foundation

// MARK: - Command line
//
// What `vestal` does with its arguments. main.swift reads them, calls in here
// and carries out the result; everything that decides lives here, so it is
// tested on Linux.
//
// Exit codes: 0 ok, 1 error or not running,
// 2 usage, 3 the config has errors, 4 not found (a view, a docs topic, a
// source).

public enum CLI {
    public typealias Output = ConfigCommands.Output

    public enum Command: Equatable, Sendable {
        /// Start the resident app: shown (bare `vestal`) or hidden (`daemon`);
        /// `headless` (`--headless`) without a UI even where there is one,
        /// and `draft` (`--draft`) without what a draft may not do.
        case start(hidden: Bool, headless: Bool = false, draft: Bool = false)
        /// A request for the running instance; `json` prints a status as JSON.
        case send(IPCRequest, json: Bool = false)
        case version
        /// `vestal help`, or with a command `vestal help <command>` and
        /// `vestal <command> --help`: the text to print.
        case help(String = CLI.usage)
        case checkConfig([String])
        case printConfig([String])
        /// `vestal sources ...` (SourceCommands).
        case sources([String])
        /// `vestal fetch ...` (SourceCommands).
        case fetch([String])
        /// `vestal claude-statusline ...` (ClaudeStatusLine).
        case claudeStatusLine([String])
        case schema([String])
        case docs([String])
        /// `vestal icons ...` (IconsCommand).
        case icons([String])
        /// `vestal eval ...` (EvalCommand).
        case eval([String])
        /// `vestal render ...` (RenderCommands).
        case render([String])
        /// `vestal explain ...` (RenderCommands).
        case explain([String])
        /// `vestal subscribe ...` (SubscribeCommand).
        case subscribe([String])
        /// `vestal capabilities ...` (CapabilitiesCommand).
        case capabilities([String])
        /// `vestal press ...` (PressCommand).
        case press([String])
        /// `vestal screenshot ...` (ScreenshotCommand).
        case screenshot([String])
        /// `vestal gallery ...` (GalleryCommand).
        case gallery([String])
        /// `vestal init ...` (InitCommand).
        case initConfig([String])
        /// `vestal login-item on|off|status`: the action is parsed here, carried
        /// out by the macOS app (SMAppService).
        case loginItem(LoginItemCommand.Action)
    }

    public enum Parsed: Equatable, Sendable {
        case command(Command)
        /// Bad arguments: print this and exit 2.
        case failure(Output)
    }

    /// Every command with the arguments it takes.
    static let commands: [String: CommandSyntax] = [
        "daemon": CommandSyntax(usage: "usage: vestal daemon [--headless] [--draft]", flags: ["headless", "draft"]),
        "toggle": CommandSyntax(usage: "usage: vestal toggle [view]", operands: 1),
        "show": CommandSyntax(usage: "usage: vestal show [view]", operands: 1),
        "hide": CommandSyntax(usage: "usage: vestal hide"),
        "reload": CommandSyntax(usage: "usage: vestal reload"),
        "status": CommandSyntax(usage: "usage: vestal status [--json]", flags: ["json"]),
        "quit": CommandSyntax(usage: "usage: vestal quit"),
        "press": PressCommand.syntax,
        "check-config": ConfigCommands.checkSyntax,
        "print-config": ConfigCommands.printSyntax,
        "schema": ConfigCommands.schemaSyntax,
        "eval": EvalCommand.syntax,
        "render": RenderCommands.syntax,
        "explain": RenderCommands.explainSyntax,
        "screenshot": ScreenshotCommand.syntax,
        "gallery": GalleryCommand.syntax,
        "sources": SourceCommands.sourcesSyntax,
        "fetch": SourceCommands.fetchSyntax,
        "capabilities": CapabilitiesCommand.syntax,
        "subscribe": SubscribeCommand.syntax,
        "init": InitCommand.syntax,
        "docs": DocsCommand.syntax,
        "icons": IconsCommand.syntax,
        "login-item": CommandSyntax(usage: "usage: vestal login-item on|off|status", operands: 1),
        "claude-statusline": ClaudeStatusLine.syntax,
        "version": CommandSyntax(usage: "usage: vestal version"),
        "help": CommandSyntax(usage: "usage: vestal help [command]", operands: 1),
    ]

    /// `arguments` without the program name. A `-psn_…` argument, which
    /// LaunchServices adds to some launches, is ignored.
    public static func parse(_ arguments: [String]) -> Parsed {
        var rest = arguments.filter { !$0.hasPrefix("-psn_") }
        let first = rest.first ?? "-"
        let name = ["-v": "version", "--version": "version", "-h": "help", "--help": "help"][first] ?? first
        let bare = name.hasPrefix("-")
        if !bare { rest.removeFirst() }
        func unknown(_ name: String) -> Parsed {
            .failure(.failure(CLIError("unknown command '\(name)'",
                                       suggestions: DidYouMean.suggestions(for: name, among: Array(commands.keys)),
                                       more: "\n`vestal help` lists the commands."), json: rest.contains("--json")))
        }
        guard let syntax = bare ? CommandSyntax(usage: "usage: vestal [--headless]", flags: ["headless"]) : commands[name] else {
            return unknown(name)
        }
        // What follows `claude-statusline --then` is another program's.
        let own = name == "claude-statusline" ? rest.prefix(1) : rest.prefix { $0 != "--" }
        if own.contains("--help") || own.contains("-h") { return .command(.help(syntax.help)) }
        switch name {
        case "check-config": return .command(.checkConfig(rest))
        case "print-config": return .command(.printConfig(rest))
        case "sources": return .command(.sources(rest))
        case "fetch": return .command(.fetch(rest))
        case "claude-statusline": return .command(.claudeStatusLine(rest))
        case "schema": return .command(.schema(rest))
        case "docs": return .command(.docs(rest))
        case "icons": return .command(.icons(rest))
        case "eval": return .command(.eval(rest))
        case "render": return .command(.render(rest))
        case "explain": return .command(.explain(rest))
        case "subscribe": return .command(.subscribe(rest))
        case "capabilities": return .command(.capabilities(rest))
        case "press": return .command(.press(rest))
        case "screenshot": return .command(.screenshot(rest))
        case "gallery": return .command(.gallery(rest))
        case "init": return .command(.initConfig(rest))
        default: break
        }
        do throws(CLIError) {
            let given = try syntax.read(rest), operand = given.operands.first
            switch name {
            case "daemon": return .command(.start(hidden: true, headless: given.has("headless") || given.has("draft"), draft: given.has("draft")))
            case "version": return .command(.version)
            case "help":
                guard let operand else { return .command(.help()) }
                return commands[operand].map { .command(.help($0.help)) } ?? unknown(operand)
            case "login-item":
                guard let action = operand.flatMap(LoginItemCommand.Action.init) else {
                    throw CLIError("'login-item' takes one of: on, off, status")
                }
                return .command(.loginItem(action))
            default:
                guard let command = IPCCommand(rawValue: name) else {
                    return .command(.start(hidden: false, headless: given.has("headless")))
                }
                return .command(.send(IPCRequest(command, view: operand), json: given.has("json")))
            }
        } catch { return .failure(syntax.failure(error, rest)) }
    }

    public static let usage = """
        Usage: vestal [command]

        With no command, vestal starts the dashboard and shows it, or shows the
        instance that is already running. It stays running while hidden.
        `vestal --headless` runs without a UI.

        `vestal help <command>` or `vestal <command> --help` lists the options of a
        command; `vestal docs cli` explains them all.

        The running instance:
          toggle [view]        Show or hide the dashboard; starts vestal if needed
          show [view]          Show the dashboard; starts vestal if needed
          hide                 Hide the dashboard
          press <key>          Send a key to the dashboard; --dry-run only says what
                               the key does
          status               The config file, warnings, sources and machine stats
          reload               Read the config file again (it is also watched)
          quit                 Quit the running instance
          daemon               Start hidden (the launch agent runs this)
          subscribe            Print the live render-model stream
          login-item on|off|status
                               Start vestal at login (macOS app bundle)

        Writing a config:
          init                 Write a starter config; --list shows the starters
          check-config [path]  Check a config; --commands lists what it runs, reads
                               and contacts
          print-config [path]  The effective config, defaults merged in
          schema               The JSON Schema of the config
          eval <expr>          Evaluate a jq expression as a widget would
          docs [topic]         The documentation; start with `docs agents`
          icons [query]        Search the icon names

        Looking at the data and the result:
          capabilities         What works on this machine
          sources              Every source: age, status and what reads it
          fetch <name>         Fetch a source now and print its data; --shape
                               outlines it
          render               Print a view as an outline, JSON or text
          explain <widget>     Everything about one widget: why it shows or doesn't
          screenshot <out.png> Draw a view to a PNG
          gallery              Draw every sample to a PNG

        Other:
          claude-statusline    Retired (`vestal docs ai-usage`)
          version              Print the version and build
          help [command]       Show this message, or a command's options

        Exit codes: 0 ok, 1 error or not running, 2 usage, 3 the config or an
        expression has errors, 4 not found, 5 not supported here. The config is
        $VESTAL_CONFIG, else $XDG_CONFIG_HOME/vestal/config.json (default
        ~/.config/vestal/config.json).
        """

    // MARK: Commands for the running instance

    /// Sends `request` with `client`. With no instance running, `show` and
    /// `toggle` start one, hidden, and tell it to show the view: with
    /// `startService`, or with `launch` if that is false or the service
    /// doesn't answer; the others fail. `json` prints a status as JSON
    /// (`status --json`). A reply's message goes to stderr; it doesn't change
    /// the exit status.
    public static func send(
        _ request: IPCRequest,
        json: Bool = false,
        client: (IPCRequest) throws -> IPCResponse,
        checkView: (String) -> Output? = { CLI.checkView($0) },
        startService: () -> Bool = { false },
        launch: () throws -> Void,
        startTimeout: TimeInterval = 10,
        uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        pause: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
        now: Date = Date()
    ) -> Output {
        let command = request.command
        do {
            let response: IPCResponse
            do {
                response = try client(request)
            } catch IPCError.notRunning, IPCError.closed {
                guard command == .show || command == .toggle else {
                    return Output(status: 1, stderr: "vestal: not running\n")
                }
                if let view = request.view, let failure = checkView(view) { return failure }
                let show = IPCRequest(.show, view: request.view)
                var reply: IPCResponse?
                if startService() {
                    reply = try firstReply(to: show, client: client, timeout: serviceTimeout, uptime: uptime, pause: pause)
                }
                if reply == nil {
                    do {
                        try launch()
                    } catch {
                        return Output(status: 1, stderr: "vestal: not running, and it could not be started: \(error)\n")
                    }
                    reply = try firstReply(to: show, client: client, timeout: startTimeout, uptime: uptime, pause: pause)
                }
                guard let reply else {
                    return Output(status: 1, stderr: "vestal: started, but nothing answers after \(Int(startTimeout))s\n")
                }
                response = reply
            }
            guard response.ok else {
                return Output(status: response.code == IPCResponse.notFound ? 4 : 1,
                              stderr: "vestal: \(response.error ?? "\(command.rawValue) failed")\n")
            }
            let notes = response.message.map { "vestal: \($0)\n" } ?? ""
            guard command == .status else { return Output(status: 0, stderr: notes) }
            guard let status = response.status else {
                return Output(status: 1, stderr: "vestal: the reply to status has no status in it\n")
            }
            if json {
                return Output(status: 0, stdout: jsonText(status), stderr: notes)
            }
            return Output(status: 0, stdout: format(status, now: now), stderr: notes)
        } catch {
            return Output(status: 1, stderr: "vestal: \(error)\n")
        }
    }

    /// How long the service has to answer before `launch` is used: its daemon
    /// exits when the display systemd knows of is an old one, or when the
    /// compositor takes no clients yet.
    private static let serviceTimeout: TimeInterval = 3

    /// Sends `request` to an instance that is starting until it answers; nil
    /// when it doesn't within `timeout`.
    private static func firstReply(
        to request: IPCRequest, client: (IPCRequest) throws -> IPCResponse,
        timeout: TimeInterval, uptime: () -> TimeInterval, pause: (TimeInterval) -> Void
    ) throws -> IPCResponse? {
        let deadline = uptime() + timeout
        repeat {
            do {
                let response = try client(request)
                if response.code != IPCResponse.timedOut { return response }
            } catch IPCError.notRunning, IPCError.closed, IPCError.timedOut {}
            pause(0.02)
        } while uptime() < deadline
        return nil
    }

    /// Nil when the config vestal loads has a view named `view`; otherwise
    /// exit 4 with a did-you-mean. Nil too when the file can't be read: the
    /// instance checks the name itself.
    public static func checkView(
        _ view: String,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = CommandRunner.homeDirectory()
    ) -> Output? {
        guard case .success(let loaded) = SourceCommands.load(nil, environment: environment, home: home) else { return nil }
        return RenderConfigModel(loaded: loaded).unknownView(view)
            .map { .failure($0, code: "not-found", status: 4, json: false) }
    }

    /// Prints `output` and exits with its status.
    public static func emit(_ output: Output) -> Never {
        write(output)
        exit(output.status)
    }

    public static func write(_ output: Output) {
        FileHandle.standardOutput.write(Data(output.stdout.utf8))
        FileHandle.standardError.write(Data(output.stderr.utf8))
    }

    // MARK: Starting

    public enum Startup: Equatable, Sendable {
        /// This process holds the socket: run the app.
        case run
        /// Print this and exit with its status.
        case exit(Output)
    }

    /// Takes the socket with `start` (`IPCServer.start`), or decides what to
    /// do about the instance that holds it. Bare `vestal` shows that one.
    /// `vestal daemon` leaves one of the same `build` alone (launchd must not
    /// restart the agent, so that is a success) and asks one of another
    /// build to quit, then takes over once it has let go: after a rebuild,
    /// the new launch agent replaces an old instance that `vestal toggle`
    /// started outside launchd.
    public static func claim(
        hidden: Bool,
        build: String = BuildInfo.build,
        start: () throws -> Void,
        client: (IPCCommand) throws -> IPCResponse,
        takeOverTimeout: TimeInterval = 5,
        pause: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    ) -> Startup {
        // Taken, yet nothing answers: an instance is starting (it holds the
        // lock before it listens) or quitting. Look again for about a second;
        // this path never starts one.
        for attempt in 0..<20 {
            if attempt > 0 { pause(0.05) }
            do {
                try start()
                return .run
            } catch IPCError.alreadyRunning {
                // Below.
            } catch {
                return .exit(Output(status: 1, stderr: "vestal: \(error)\n"))
            }

            if !hidden {
                do {
                    let response = try client(.show)
                    return response.ok
                        ? .exit(Output(status: 0))
                        : .exit(Output(status: 1, stderr: "vestal: \(response.error ?? "show failed")\n"))
                } catch IPCError.notRunning, IPCError.closed {
                    continue
                } catch {
                    return .exit(Output(status: 1, stderr: "vestal: another instance is running but did not answer: \(error)\n"))
                }
            }

            // Nil: a status this build can't read, so another build's.
            let running: IPCStatus?
            do {
                let response = try client(.status)
                guard response.ok else {
                    return .exit(Output(status: 1, stderr: "vestal: another instance is running but did not report its status\n"))
                }
                running = response.status
            } catch IPCError.notRunning, IPCError.closed {
                continue
            } catch IPCError.badResponse {
                running = nil
            } catch {
                return .exit(Output(status: 1, stderr: "vestal: another instance is running but did not answer: \(error)\n"))
            }
            if let running, running.version == build {
                return .exit(Output(status: 0, stderr: "vestal: already running (pid \(running.pid))\n"))
            }
            return takeOver(from: running, build: build, start: start, client: client,
                            timeout: takeOverTimeout, pause: pause)
        }
        return .exit(Output(status: 1, stderr: "vestal: another instance holds the socket but does not answer\n"))
    }

    private static func takeOver(
        from running: IPCStatus?, build: String,
        start: () throws -> Void, client: (IPCCommand) throws -> IPCResponse,
        timeout: TimeInterval, pause: (TimeInterval) -> Void
    ) -> Startup {
        let other = running.map { "pid \($0.pid), \($0.version.isEmpty ? "another build" : $0.version)" } ?? "another build"
        var notes = "vestal: replacing the running instance (\(other)) with \(build)\n"
        do {
            let response = try client(.quit)
            if !response.ok { notes += "vestal: it answered: \(response.error ?? "quit failed")\n" }
        } catch IPCError.notRunning {
            // Gone already.
        } catch {
            notes += "vestal: asking it to quit failed: \(error)\n"
        }
        let step: TimeInterval = 0.05
        var waited: TimeInterval = 0
        while true {
            do {
                try start()
                return .run
            } catch IPCError.alreadyRunning {
                guard waited < timeout else {
                    return .exit(Output(status: 1, stderr: notes + "vestal: the running instance (\(other)) did not quit\n"))
                }
            } catch {
                return .exit(Output(status: 1, stderr: notes + "vestal: \(error)\n"))
            }
            pause(step)
            waited += step
        }
    }

    // MARK: Status

    /// `vestal status`, as printed.
    public static func format(_ status: IPCStatus, now: Date = Date()) -> String {
        var lines = [
            "running: pid \(status.pid), \(status.visible ? "shown" : "hidden")",
            "build: \(status.version.isEmpty ? "unknown" : status.version)",
            "config: \(status.configPath ?? "none (built-in defaults)")",
            "hotkey: \(status.hotkey ?? "none")",
        ]
        if let view = status.view { lines.append("view: \(view)") }
        if status.warnings.isEmpty {
            lines.append("warnings: none")
        } else {
            lines.append("warnings: \(status.warnings.count)")
            lines += status.warnings.map { "  \($0)" }
        }
        if status.sources.isEmpty {
            lines.append("sources: none")
        } else {
            lines.append("sources:")
            let nameWidth = status.sources.map(\.name.count).max() ?? 0
            let typeWidth = status.sources.map(\.type.count).max() ?? 0
            for source in status.sources {
                var line = "  " + padRight(source.name, nameWidth) + "  " + padRight(source.type, typeWidth) + "  "
                line += source.age(at: now).map { "fetched \(age($0)) ago" } ?? "not fetched yet"
                if let error = source.lastError { line += ", failed: \(error)" }
                lines.append(line)
            }
        }
        if let stats = status.stats { lines += format(stats) }
        return lines.joined(separator: "\n") + "\n"
    }

    /// The stats block of `vestal status`. Rates (CPU, network) are since
    /// the instance's previous reading: its start or the previous status.
    public static func format(_ stats: SystemStatsSample) -> [String] {
        var lines = ["stats:"]
        lines.append("  cpu: \(stats.cpuPercent)%")
        lines.append("  memory: \(stats.memory.ramPercent)% used, \(stats.memory.pressurePercent)% compressed")
        lines.append("  temperature: " + (stats.temperature > 0 ? "\(stats.temperature)°C" : "unknown"))
        if stats.mounts.isEmpty {
            lines.append("  disks: " + (stats.disk.map { "/ \(usedPercent($0.totalBytes, $0.freeBytes))% used of \(Format.bytes($0.totalBytes))" } ?? "unknown"))
        } else {
            lines.append("  disks:")
            let width = stats.mounts.map(\.mountpoint.count).max() ?? 0
            for mount in stats.mounts {
                lines.append("    \(padRight(mount.mountpoint, width))  \(usedPercent(mount.totalBytes, mount.freeBytes))% used of \(Format.bytes(mount.totalBytes))")
            }
        }
        if let battery = stats.battery {
            var line = "  battery: \(battery.percent)%"
            if battery.charging { line += ", charging" }
            line += battery.acPower ? ", on AC" : ", on battery"
            if let minutes = battery.timeRemaining { line += ", \(Format.batteryRemaining(minutes: minutes)) left" }
            lines.append(line)
        } else {
            lines.append("  battery: none")
        }
        lines.append("  volume: " + (stats.volume?.level.map { "\($0)%" } ?? "unknown") + (stats.volume?.muted == true ? " (muted)" : ""))
        lines.append("  uptime: \(Format.uptimeLong(Int(stats.uptime)))")
        lines.append("  network: in \(Format.rate(stats.network.bytesIn))/s, out \(Format.rate(stats.network.bytesOut))/s")
        return lines
    }

    private static func usedPercent(_ total: Int64, _ free: Int64) -> Int {
        total > 0 ? Int(Double(total - free) * 100 / Double(total)) : 0
    }

    /// `vestal status --json`: the status object, pretty-printed with sorted
    /// keys, dates in seconds since 1970 (as on the socket).
    public static func jsonText(_ status: IPCStatus) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let data = try? encoder.encode(status) else { return "{}\n" }
        return String(decoding: data, as: UTF8.self) + "\n"
    }

    /// "42s", "5m", "3h 12m", "2d 4h".
    public static func age(_ seconds: TimeInterval) -> String {
        let s = seconds.isFinite ? Int(clamping: seconds, to: 0...1_000_000_000_000) : 0
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m" }
        if s < 86400 { return "\(s / 3600)h \(s % 3600 / 60)m" }
        return "\(s / 86400)d \(s % 86400 / 3600)h"
    }

    // MARK: Starting an instance

    /// Linux: starts vestal's systemd service, so that vestal has the
    /// service's environment and is started again after a crash. False when
    /// the service isn't there or can't run now, and with $VESTAL_CONFIG,
    /// which the service would not see.
    public static func startService(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard (environment["VESTAL_CONFIG"] ?? "").isEmpty else { return false }
        func systemctl(_ arguments: String...) -> Bool {
            guard let process = try? CommandRunner.process(["systemctl", "--user"] + arguments, environment: environment),
                  (try? process.run()) != nil else { return false }
            process.waitUntilExit()
            return process.terminationStatus == 0
        }
        // After many crashes in a row systemd refuses to start it without this.
        _ = systemctl("reset-failed", "vestal.service")
        // `start` also succeeds when a condition of the unit keeps it from running.
        return systemctl("start", "vestal.service") && systemctl("is-active", "--quiet", "vestal.service")
    }

    /// Starts `executable daemon`, detached from this process (stdio to
    /// /dev/null), and returns at once. It inherits the environment, so
    /// $VESTAL_CONFIG carries over.
    public static func spawnDaemon(executable: String) throws {
        try CommandRunner.process([executable, "daemon"]).run()
    }

    /// This program's own file, whatever path or name it was run by.
    public static var executablePath: String {
        Bundle.main.executablePath ?? CommandLine.arguments[0]
    }
}
