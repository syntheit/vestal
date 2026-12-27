import Dispatch
import Foundation

// MARK: - vestal render / vestal explain
//
//   vestal render [--format tree|json|text] [--view <name>] [--config <path>|-]
//                 [--cached|--fetch|--data <dir>] [--at <time>] [--press <key>]...
//                 [--strict] [--allow-commands] [--no-network] [--timeout <duration>]
//                 [--record <dir>]
//
// Builds the render model and prints it. Data: `--data <dir>` reads
// fixtures; `--cached` reads the disk cache only; `--fetch` fetches every
// source the render reads; the default serves the disk cache when its
// definition matches and fetches the rest (RenderLoader). `--record <dir>`
// fetches, and keeps what it got as fixtures. A draft config (`--config`
// naming another file than the running instance's) runs no `command` sources
// unless `--allow-commands`. A source without data is noted on stderr.
// Exit: 0; 1 for a config or folder that can't be read; 2 usage; 3 with
// --strict and diagnostics; 4 unknown view.

public enum RenderCommands {
    public typealias Output = ConfigCommands.Output
    public typealias Client = SourceCommands.Client

    public enum DataMode: Equatable, Sendable {
        case auto, cached, fetch
        case fixtures(String)

        var isFixtures: Bool {
            if case .fixtures = self { return true }
            return false
        }

        /// Why nothing can be read: the fixtures' folder isn't there.
        var problem: String? {
            var isDirectory: ObjCBool = false
            guard case .fixtures(let path) = self,
                  !FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) || !isDirectory.boolValue else { return nil }
            return "--data: no such folder: \(path)"
        }
    }

    public struct Options: Equatable, Sendable {
        public var format = "tree"
        public var view: String?
        public var configPath: String?
        public var mode = DataMode.auto
        public var at: Date?
        public var press: [String] = []
        public var strict = false
        public var allowCommands = false
        public var noNetwork = false
        public var timeout: TimeInterval = 10
        public var json = false
        public init() {}
    }

    static let usage = """
        usage: vestal render [--format tree|json|text] [--json] [--view <name>] [--config <path>|-]
                             [--cached|--fetch|--data <dir>] [--at <time>] [--press <key>]... [--strict]
                             [--allow-commands] [--no-network] [--timeout <duration>] [--record <dir>]
        """

    public static func parse(_ arguments: [String]) -> Result<Options, SourceError> {
        var options = Options()
        var rest = arguments[...]
        func value(_ flag: String) throws -> String {
            guard let v = rest.popFirst() else { throw SourceError("\(flag) needs a value") }
            return v
        }
        do {
            while let argument = rest.popFirst() {
                switch argument {
                case "--format":
                    let format = try value(argument)
                    guard ["tree", "json", "text"].contains(format) else { throw SourceError("unknown format '\(format)'") }
                    options.format = format
                case "--json": options.format = "json"; options.json = true
                case "--view": options.view = try value(argument)
                case "--config": options.configPath = try value(argument)
                case "--cached": options.mode = .cached
                case "--fetch": options.mode = .fetch
                case "--data": options.mode = .fixtures(try value(argument))
                case "--at":
                    let text = try value(argument)
                    guard let date = parseTime(text) else { throw SourceError("--at: not a time: '\(text)'") }
                    options.at = date
                case "--press": options.press.append(try value(argument))
                case "--strict": options.strict = true
                case "--allow-commands": options.allowCommands = true
                case "--no-network": options.noNetwork = true
                case "--timeout":
                    let text = try value(argument)
                    guard let seconds = ConfigDuration.seconds(text) else { throw SourceError("--timeout: not a duration: '\(text)'") }
                    options.timeout = seconds
                default:
                    if options.configPath == nil, !argument.hasPrefix("-") || argument == "-" {
                        options.configPath = argument
                    } else {
                        throw SourceError("unknown argument '\(argument)'")
                    }
                }
            }
        } catch let error as SourceError {
            return .failure(error)
        } catch {
            return .failure(SourceError("\(error)"))
        }
        return .success(options)
    }

    /// Epoch seconds or ISO 8601 (`2026-09-27T14:03:00Z`, with an offset,
    /// or a date).
    public static func parseTime(_ text: String) -> Date? {
        CivilDate.time(text).map(Date.init(timeIntervalSince1970:))
    }

    // MARK: render

    public static func render(
        _ arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = CommandRunner.homeDirectory(),
        platform: SourcePlatform,
        client: Client,
        cache: SnapshotCache = SnapshotCache()
    ) -> Output {
        func usage(_ message: String) -> Output { Output(status: 2, stderr: "vestal: \(message)\n\(Self.usage)\n") }
        var arguments = arguments
        var recording: String?
        if let flag = arguments.firstIndex(of: "--record") {
            guard flag + 1 < arguments.count else { return usage("--record needs a folder") }
            recording = arguments[flag + 1]
            arguments.removeSubrange(flag...(flag + 1))
        }
        var options: Options
        switch parse(arguments) {
        case .failure(let error): return usage(error.description)
        case .success(let parsed): options = parsed
        }
        if recording != nil {
            guard options.mode == .auto || options.mode == .fetch else {
                return usage("--record fetches the data: leave out --data and --cached")
            }
            options.mode = .fetch
            // The time it prints for `--at`.
            options.at = Date(timeIntervalSince1970: (options.at ?? Date()).timeIntervalSince1970.rounded(.down))
        }
        switch prepare(options, environment: environment, home: home, platform: platform, client: client, cache: cache) {
        case .failure(let failure):
            return failure.output
        case .success(let prepared):
            var result = output(prepared, options: options)
            if let recording, let loader = prepared.loader {
                do {
                    result.stderr += try loader.record(to: ScreenshotCommand.absolute(recording))
                } catch {
                    return Output(status: 1, stderr: result.stderr + "vestal: --record: \(error)\n")
                }
            }
            if options.strict, !prepared.configErrors.isEmpty {
                result.status = 3
                result.stderr += prepared.configErrors.map { "vestal: config error: \($0)\n" }.joined()
            }
            return result
        }
    }

    /// A render ready to print or draw: the snapshot after `--press`, and
    /// (for a local render) the session and data behind it.
    public struct Prepared {
        public var snapshot: RenderSnapshot
        /// Nil when the running instance rendered it.
        public var session: RenderSession?
        public var data: RenderData?
        var loader: RenderLoader?
        /// The widgets left out because their source has no data, and why.
        public var hidden: [HiddenWidget]
        /// A line for stderr for each source it read that has no data.
        public var notes: String
        public var now: Date
        public var loaded: LoadedConfig
        /// Config errors, for `--strict`.
        public var configErrors: [ConfigWarning]
    }

    public struct Failure: Error {
        public var output: Output
    }

    /// Loads the config, renders `options.view`, pressing `options.press`
    /// first, and loads what that read, until nothing it read is missing
    /// (`RenderLoader.settle`). With `local`, never asks the running instance
    /// (a session is needed afterwards). With `runsNothing`, no `command`
    /// source runs whatever the config (`press --dry-run`). `then` does more
    /// with every render and returns the sources that takes.
    public static func prepare(
        _ options: Options,
        local: Bool = false,
        runsNothing: Bool = false,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = CommandRunner.homeDirectory(),
        platform: SourcePlatform,
        client: Client,
        cache: SnapshotCache = SnapshotCache(),
        then: (RenderSession, RenderData, Date) -> Set<String> = { _, _, _ in [] }
    ) -> Result<Prepared, Failure> {
        func failure(_ message: String, status: Int32 = 1) -> Result<Prepared, Failure> {
            .failure(Failure(output: Output(status: status, stderr: "vestal: \(message)\n")))
        }
        func hidden(_ widgets: [HiddenWidget], _ missing: [String: String]) -> [HiddenWidget] {
            widgets.map { HiddenWidget(id: $0.id, source: $0.source, reason: missing[$0.source] ?? $0.reason) }
        }
        let loaded: LoadedConfig
        switch SourceCommands.load(options.configPath, environment: environment, home: home) {
        case .failure(let error): return failure(error.description)
        case .success(let config): loaded = config
        }
        let model = RenderConfigModel(loaded: loaded)
        if let view = options.view, let message = model.unknownView(view) { return failure(message, status: 4) }
        if let problem = options.mode.problem { return failure(problem) }
        let configErrors = loaded.warnings.filter { ConfigDiagnostics.severity(of: $0) == .error }
        let now = options.at ?? Date()
        // Fixture data runs nothing and asks no instance.
        let target = options.mode.isFixtures ? (instance: false, draft: true)
            : SourceCommands.target(options.configPath, environment: environment, home: home, client: client)
        // The running instance's live data, when this is its config. It
        // formats in its own locale.
        if !local, target.instance, options.mode == .auto, environment["VESTAL_LOCALE", default: ""].isEmpty {
            var request = IPCRequest(.render, view: options.view)
            request.press = options.press.isEmpty ? nil : options.press
            request.at = options.at?.timeIntervalSince1970
            if let answer = SourceCommands.ask(request, timeout: options.timeout, fetching: !options.noNetwork, client: client),
               answer.response.ok, let snapshot = answer.response.data?.decoded(as: RenderSnapshot.self) {
                return .success(Prepared(snapshot: snapshot, hidden: hidden(answer.response.hidden ?? [], answer.missing),
                                         notes: RenderLoader.notes(answer.missing, model: model), now: now, loaded: loaded, configErrors: configErrors))
            }
        }
        let loader = RenderLoader(
            model: model, mode: options.mode, platform: platform, cache: cache,
            allowCommands: !runsNothing && (!target.draft || options.allowCommands), allowNetwork: !options.noNetwork,
            timeout: options.timeout, now: now, secrets: loaded.config.secrets, environment: environment, home: home)
        let readers = TreeReaders(model: model, actions: !options.press.isEmpty)
        let locale = SystemLocale.time(environment: environment)
        // A new session each time: what a view's `enabled` or a key did
        // without the data doesn't stay.
        let (session, snapshot) = loader.settle { data in
            let session = RenderSession(model: model, view: options.view)
            session.locale = locale
            let (snapshot, reads) = session.render(data: data, now: now, pressing: options.press, readers: readers)
            return ((session, snapshot), reads.union(then(session, data, now)))
        }
        var missing = loader.missing
        if runsNothing {
            missing = missing.mapValues { $0.replacingOccurrences(of: "draft: pass --allow-commands", with: "a dry run runs no commands") }
        }
        return .success(Prepared(snapshot: snapshot, session: session, data: loader.data, loader: loader,
                                 hidden: hidden(session.hidden, missing),
                                 notes: RenderLoader.notes(missing, model: model), now: now, loaded: loaded,
                                 configErrors: configErrors))
    }

    private static func output(_ prepared: Prepared, options: Options) -> Output {
        let snapshot = prepared.snapshot
        var output = Output(status: options.strict && !snapshot.diagnostics.isEmpty ? 3 : 0, stderr: prepared.notes)
        switch options.format {
        case "json":
            var json = RenderJSON.tree(snapshot)?.objectValue ?? [:]
            json["hidden"] = RenderJSON.tree(prepared.hidden)
            output.stdout = AnyJSON.object(json).canonicalText() + "\n"
        case "text":
            output.stdout = RenderText.picture(snapshot, now: prepared.now)
            output.stderr += RenderText.problems(snapshot, hidden: prepared.hidden)
        default:
            output.stdout = RenderText.tree(snapshot, hidden: prepared.hidden)
        }
        return output
    }

    public static func jsonText(_ snapshot: RenderSnapshot) -> String {
        guard let data = try? RenderJSON.encoder.encode(snapshot) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}
