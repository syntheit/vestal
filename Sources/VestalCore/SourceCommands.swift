import Dispatch
import Foundation

// MARK: - vestal sources / vestal fetch
//
// Both ask the running instance when there is one (so
// macOS permissions for the calendar and Apple Events belong to the app) and
// otherwise work from the config and the disk cache, or fetch in this
// process. Like check-config, they are functions of their arguments, so they
// are tested directly; main.swift prints `Output` and exits with its status.
//
// Exit codes (11.1): 0 ok, 1 the fetch failed or nothing is cached, 2 usage,
// 4 unknown source (with a did-you-mean on stderr).
//
// A draft (`--config` naming another file than the running instance's) is
// fetched in this process and doesn't run `command` sources or `command`
// secrets unless `--allow-commands` is given (11.1).

public enum SourceCommands {
    public typealias Output = ConfigCommands.Output
    /// Sends a request to the running instance (IPCClient).
    public typealias Client = (IPCRequest) throws -> IPCResponse

    // MARK: sources

    public static func sources(
        _ arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = CommandRunner.homeDirectory(),
        client: Client,
        cache: SnapshotCache = SnapshotCache(),
        now: Date = Date()
    ) -> Output {
        let given: CommandArguments
        do { given = try sourcesSyntax.read(arguments) } catch { return sourcesSyntax.failure(error, arguments) }
        let configPath = given["config"]
        var listing: [IPCSourceInfo]?
        if target(configPath, environment: environment, home: home, client: client).instance {
            if let response = try? client(IPCRequest(.sources)), response.ok { listing = response.sources ?? [] }
        }
        if listing == nil {
            switch load(configPath, environment: environment, home: home) {
            case .failure(let error): return Output(status: 1, stderr: "vestal: \(error)\n")
            case .success(let loaded): listing = SourceListing.cached(config: loaded.config, cache: cache)
            }
        }
        let sources = listing ?? []
        if given.has("json") {
            return Output(status: 0, stdout: SourceListing.jsonText(sources))
        }
        return Output(status: 0, stdout: SourceListing.table(sources, now: now))
    }

    // MARK: fetch

    /// `vestal fetch`. `platform` serves a fetch in this process.
    public static func fetch(
        _ arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = CommandRunner.homeDirectory(),
        platform: SourcePlatform,
        client: Client,
        cache: SnapshotCache = SnapshotCache()
    ) -> Output {
        let given: CommandArguments, timeout: TimeInterval?
        do throws(CLIError) {
            given = try fetchSyntax.read(arguments)
            timeout = try given.value("timeout", "a duration such as 10s", ConfigDuration.seconds)
            if given.operands.isEmpty { throw CLIError("fetch needs a source name") }
        } catch { return fetchSyntax.failure(error, arguments) }
        let name = given.operands[0]
        func failure(_ error: CLIError) -> Output {
            .failure(error, code: "fetch-failed", status: 1, json: given.has("json"))
        }
        func unknown(among names: [String]) -> Output {
            .failure(unknownSource(name, among: names), code: "not-found", status: 4, json: given.has("json"))
        }
        func printData(_ data: Data, _ source: SourceConfig, _ config: Config) -> Output {
            switch SourceData.fetched(data, source, raw: given.has("raw"), .forConfig(config)) {
            case .success(let value): return print(value, given)
            case .failure(let error): return failure(CLIError("\(name): \(error.message)"))
            }
        }
        let target = Self.target(given["config"], environment: environment, home: home, client: client)

        // The running instance, unless told otherwise.
        if !given.has("local") && target.instance {
            let request = IPCRequest(.fetch, source: name, raw: given.has("raw") ? true : nil,
                                     cached: given.has("cached") ? true : nil, timeout: timeout)
            do {
                let response = try client(request)
                if response.ok { return print(response.data ?? .null, given) }
                if response.code == IPCResponse.notFound {
                    return unknown(among: (try? client(IPCRequest(.sources)))?.sources?.map(\.name) ?? [])
                }
                return failure(CLIError(response.error ?? "fetch failed"))
            } catch IPCError.notRunning {
                // Below, in this process.
            } catch {
                return failure(CLIError("\(error)"))
            }
        }

        let config: Config
        switch load(given["config"], environment: environment, home: home) {
        case .failure(let error): return failure(CLIError(error.description))
        case .success(let loaded): config = loaded.config
        }
        guard let source = config.sources[name] else { return unknown(among: Array(config.sources.keys)) }

        if given.has("cached") {
            guard let entry = cache.load(name), let data = entry.snapshot.data else {
                return failure(CLIError("\(name): nothing cached"))
            }
            return printData(data, source, config)
        }

        let allowCommands = !target.draft || given.has("allow-commands")
        let fetcher = LiveFetcher(platform: platform, allowCommands: allowCommands,
                                  allowNetwork: !given.has("no-network"), home: home)
        let secrets = SecretStore(config.secrets, environment: environment, home: home, allowCommands: allowCommands)
        let result = blocking {
            await fetchOnce(source, name: name, fetcher: fetcher, secrets: secrets, timeout: timeout ?? IPC.defaultFetchTimeout)
        }
        switch result {
        case .success(let fetched):
            var output = printData(fetched.data, source, config)
            if let info = fetched.info { output.stderr += "vestal: \(name): \(info)\n" }
            return output
        case .failure(let error):
            return failure(CLIError("\(name): \(error.description)"))
        }
    }

    private static func print(_ value: AnyJSON, _ given: CommandArguments) -> Output {
        if given.has("shape") {
            let lines = SourceShape.outline(value)
            return Output(status: 0, stdout: given.has("json") ? SourceShape.jsonText(lines) : SourceShape.text(lines))
        }
        if given.has("raw"), case .string(let text) = value { return Output(status: 0, stdout: text) }
        return Output(status: 0, stdout: value.canonicalText(indent: 2) + "\n")
    }

    static let sourcesSyntax = CommandSyntax(usage: "usage: vestal sources [--json] [--config <path>]", flags: ["json"], values: ["config"])
    static let fetchSyntax = CommandSyntax(
        usage: """
            usage: vestal fetch <name> [--config <path>] [--raw] [--shape] [--json] [--cached]
                                [--local] [--timeout <duration>] [--allow-commands] [--no-network]
            """,
        operands: 1, flags: ["raw", "shape", "json", "cached", "local", "allow-commands", "no-network"], values: ["config", "timeout"])

    // MARK: Helpers

    /// "no source named "x"; did you mean "y"?" (Damerau-Levenshtein at
    /// most 2 or a shared prefix, best 3).
    static func unknownSource(_ name: String, among names: [String]) -> CLIError {
        CLIError("no source named \"\(name)\"", suggestions: suggestions(name, among: names))
    }

    static func suggestions(_ name: String, among names: [String]) -> [String] {
        let lower = name.lowercased()
        let scored = names.compactMap { candidate -> (String, Int)? in
            let distance = editDistance(lower, candidate.lowercased())
            let prefix = lower.count >= 3 && (candidate.lowercased().hasPrefix(lower) || lower.hasPrefix(candidate.lowercased()))
            guard distance <= 2 || prefix else { return nil }
            return (candidate, prefix ? min(distance, 2) : distance)
        }
        return scored.sorted { ($0.1, $0.0) < ($1.1, $1.0) }.prefix(3).map(\.0)
    }

    /// Damerau-Levenshtein (optimal string alignment) distance.
    static func editDistance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        guard !a.isEmpty else { return b.count }
        guard !b.isEmpty else { return a.count }
        var d = [[Int]](repeating: [Int](repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in 0...a.count { d[i][0] = i }
        for j in 0...b.count { d[0][j] = j }
        for i in 1...a.count {
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                d[i][j] = min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + cost)
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] {
                    d[i][j] = min(d[i][j], d[i - 2][j - 2] + 1)
                }
            }
        }
        return d[a.count][b.count]
    }

    /// The config at `path` (`-`: stdin), or the one vestal loads. Fails, with
    /// the file and the problem, when it can't be read or parsed: a command
    /// must not answer from the defaults that then run in its place.
    static func load(_ path: String?, environment: [String: String], home: String) -> Result<LoadedConfig, SourceError> {
        let loaded: LoadedConfig
        switch path {
        case nil: loaded = ConfigLoader.load(environment: environment, home: home)
        case "-"?: loaded = ConfigLoader.load(data: FileHandle.standardInput.readDataToEndOfFile(), path: "-")
        case let path?: loaded = ConfigLoader.load(path: CommandRunner.expandTilde(path, home: home))
        }
        guard let problem = loaded.warnings.first(where: \.isError) else { return .success(loaded) }
        return .failure(SourceError("\(loaded.path ?? "config"): \(problem)"))
    }

    /// Where a command with this `--config` gets its answer. `instance`: the
    /// running instance may give it, as neither `--config` nor $VESTAL_CONFIG
    /// names another file than the one it loaded. `draft`: `--config` names
    /// another file, whose commands don't run unasked; one that
    /// $VESTAL_CONFIG names is the user's own.
    static func target(_ configPath: String?, environment: [String: String], home: String,
                       client: Client) -> (instance: Bool, draft: Bool) {
        let named = configPath ?? environment["VESTAL_CONFIG"] ?? ""
        if configPath == nil, named.isEmpty { return (true, false) }
        let running = isRunningConfig(named, home: home, client: client)
        return (running, configPath != nil && !running)
    }

    /// Whether `path` is the file the running instance loaded. False when
    /// nothing runs.
    private static func isRunningConfig(_ path: String, home: String, client: Client) -> Bool {
        guard path != "-" else { return false }
        guard let response = try? client(IPCRequest(.status)), let running = response.status?.configPath else {
            return false
        }
        let expanded = CommandRunner.expandTilde(path, home: home)
        let absolute = expanded.hasPrefix("/") ? expanded : FileManager.default.currentDirectoryPath + "/" + expanded
        return URL(fileURLWithPath: absolute).standardizedFileURL.path
            == URL(fileURLWithPath: running).standardizedFileURL.path
    }

    /// Asks the running instance something it answers from the data it has,
    /// has it fetch what the answer lacked, and asks again: at most
    /// `RenderLoader.maxRounds` times, all within `timeout`. With the last
    /// answer, why each source still has no data. Nil when none answers.
    static func ask(_ request: IPCRequest, timeout: TimeInterval, fetching: Bool,
                    client: Client) -> (response: IPCResponse, missing: [String: String])? {
        let deadline = DispatchTime.now() + timeout
        var tried: [String: String] = [:]
        var round = 0
        while true {
            guard let response = try? client(request) else { return nil }
            let missing = response.missing ?? []
            let wanted = missing.filter { tried[$0] == nil }
            let left = RenderLoader.seconds(until: deadline)
            guard fetching, !wanted.isEmpty, left > 0, round < RenderLoader.maxRounds else {
                let reason = fetching ? RenderLoader.untried(left: left, timeout: timeout) : "no data yet"
                return (response, Dictionary(missing.map { ($0, tried[$0] ?? reason) }) { first, _ in first })
            }
            round += 1
            let lock = NSLock()
            nonisolated(unsafe) var errors: [String: String] = [:]
            withoutActuallyEscaping(client) { client in
                nonisolated(unsafe) let client = client
                DispatchQueue.concurrentPerform(iterations: wanted.count) { index in
                    let name = wanted[index], left = RenderLoader.seconds(until: deadline)
                    guard left > 0 else { return }
                    var error = "no data yet"
                    do {
                        let response = try client(IPCRequest(.fetch, source: name, timeout: left))
                        if let message = response.error {
                            error = RenderLoader.reason(message.hasPrefix("\(name): ") ? String(message.dropFirst(name.count + 2)) : message,
                                                        deadline: deadline, timeout: timeout)
                        }
                    } catch let failure {
                        error = RenderLoader.reason("\(failure)", deadline: deadline, timeout: timeout)
                    }
                    lock.withLock { errors[name] = error }
                }
            }
            tried.merge(errors) { _, new in new }
        }
    }

    /// Runs `body` to completion from synchronous code (the CLI's main
    /// thread), on the cooperative pool.
    static func blocking<T>(_ body: @escaping @Sendable () async -> T) -> T {
        let box = ResultBox<T>()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            box.value = await body()
            done.signal()
        }
        done.wait()
        return box.value!
    }

    /// One fetch of `source` for a command, as `name`, failing after
    /// `timeout`.
    static func fetchOnce(_ source: SourceConfig, name: String, fetcher: LiveFetcher, secrets: SecretStore,
                          timeout: TimeInterval) async -> Result<FetchResult, SourceError> {
        do {
            return .success(try await withTimeout(timeout) {
                if source.type == "system" {
                    // Two samples 500 ms apart, so CPU and rates are real
                    _ = try await secrets.fetch(source, name: name, with: fetcher)
                    try await Task.sleep(nanoseconds: 500_000_000)
                }
                return try await secrets.fetch(source, name: name, with: fetcher)
            })
        } catch {
            return .failure(SourceError(AppRuntime.describe(error)))
        }
    }

    private final class ResultBox<T>: @unchecked Sendable {
        var value: T?
    }
}

// MARK: - Listing

public enum SourceListing {
    /// From the running runtime.
    @MainActor
    public static func live(config: Config, runtime: AppRuntime) -> [IPCSourceInfo] {
        runtime.keys.compactMap { name in
            guard let source = runtime.source(name) else { return nil }
            let snapshot = runtime.snapshot(name)
            return info(name, source: source, config: config, usedBy: runtime.readers(name),
                        snapshot: snapshot, status: status(snapshot))
        }
    }

    /// From the disk cache, when no instance runs: every entry marked
    /// `cache` (or idle when nothing is cached).
    public static func cached(config: Config, cache: SnapshotCache) -> [IPCSourceInfo] {
        let readers = TreeReaders(config: config)
        return config.sources.sorted { order($0.key) < order($1.key) }.map { name, source in
            let entry = source.cache ? cache.load(name) : nil
            return info(name, source: source, config: config, usedBy: readers.readers(of: name), snapshot: entry?.snapshot,
                        status: entry == nil ? "idle" : "cache")
        }
    }

    private static func order(_ name: String) -> (Int, String) {
        (name.hasPrefix("host:") ? 1 : 0, name)
    }

    private static func info(
        _ name: String, source: SourceConfig, config: Config, usedBy: [String],
        snapshot: SourceSnapshot?, status: String
    ) -> IPCSourceInfo {
        let origin = config.origin(ofSource: name)
        // Not `command`, which its template runs.
        let foyer = origin == "health" && source.argv?.first == "foyer-api"
        return IPCSourceInfo(
            name: name, type: foyer ? "foyer" : source.type, refresh: source.refresh, when: source.when, origin: origin,
            usedBy: usedBy, fetchedAt: snapshot?.fetchedAt, lastError: snapshot?.lastError,
            info: snapshot?.info, size: snapshot?.data?.count, status: status)
    }

    private static func status(_ snapshot: SourceSnapshot?) -> String {
        if snapshot?.lastError != nil { return "error" }
        return snapshot?.data != nil ? "ok" : "idle"
    }

    /// A `fetch` reply: the data, after `transform` unless `raw`.
    public static func reply(_ name: String, _ snapshot: SourceSnapshot, source: SourceConfig, raw: Bool,
                             environment: ExprEnvironment = .standard) -> IPCResponse {
        guard let data = snapshot.data else { return .failure("\(name): no data yet") }
        switch SourceData.fetched(data, source, raw: raw, environment) {
        case .success(let value):
            return IPCResponse(ok: true, message: snapshot.info, data: value, fetchedAt: snapshot.fetchedAt)
        case .failure(let error): return .failure("\(name): \(error.message)")
        }
    }

    /// The table, then one line per source with an
    /// error or a note.
    public static func table(_ sources: [IPCSourceInfo], now: Date) -> String {
        let header = ["NAME", "TYPE", "REFRESH", "WHEN", "AGE", "STATUS", "USED BY"]
        let rows = sources.map { source -> [String] in
            [source.name, source.type, source.refresh, source.when,
             source.fetchedAt.map { CLI.age(now.timeIntervalSince($0)) } ?? "-",
             source.status, source.usedBy.isEmpty ? "-" : source.usedBy.joined(separator: ", ")]
        }
        let widths = (0..<header.count).map { column in
            ([header] + rows).map { $0[column].count }.max() ?? 0
        }
        func line(_ cells: [String]) -> String {
            cells.enumerated().map { index, cell in
                index == cells.count - 1 ? cell : cell + String(repeating: " ", count: widths[index] - cell.count + 2)
            }.joined()
        }
        var text = ([header] + rows).map(line).joined(separator: "\n") + "\n"
        for source in sources {
            if let error = source.lastError { text += "\(source.name): error: \(error)\n" }
            if let info = source.info { text += "\(source.name): \(info)\n" }
        }
        return text
    }

    /// `--json`: the list, pretty, sorted keys, dates in epoch seconds.
    public static func jsonText(_ sources: [IPCSourceInfo]) -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let data = try? encoder.encode(sources), let tree = AnyJSON.decode(data) else { return "[]\n" }
        return tree.canonicalText(indent: 2) + "\n"
    }
}

// MARK: - Shape

/// `vestal fetch --shape`: every path in the data
/// with its types, arrays merged over all their elements.
public enum SourceShape {
    public struct Line: Codable, Equatable, Sendable {
        /// jq syntax: `.`, `.[]`, `.a.b`, `."odd key"`.
        public var path: String
        /// JSON types seen, in the order first seen: object, array, string,
        /// number, boolean, null.
        public var types: [String]
        /// Null somewhere, or missing from some of the objects around it.
        public var nullable: Bool
        /// How many times the path occurs.
        public var count: Int
        /// The first scalar value seen (null for containers).
        public var sample: AnyJSON?
        /// Arrays: the first one's length.
        public var length: Int?
    }

    public static func outline(_ value: AnyJSON) -> [Line] {
        var builder = Builder()
        builder.visit(value, path: ".", parent: nil)
        return builder.order.map { path in
            let entry = builder.entries[path]!
            let missing = entry.parent.map { (builder.objectCount[$0] ?? 0) > entry.count } ?? false
            return Line(path: path, types: entry.types, nullable: entry.types.contains("null") || missing,
                        count: entry.count, sample: entry.sample, length: entry.length)
        }
    }

    /// One line per path: `.[].title string  "Fix tray icon"`, with a
    /// hint for ISO 8601 strings and `(in N of M)` for optional keys.
    public static func text(_ lines: [Line]) -> String {
        lines.map { line in
            var types = line.types.map { $0 == "array" ? "array[\(line.length ?? 0)]" : $0 }
            if line.nullable, !types.contains("null") { types.append("null") }
            var text = "\(line.path) \(types.joined(separator: "|"))"
            if let sample = line.sample { text += "  " + describe(sample) }
            if case .string(let s)? = line.sample, looksISO8601(s) { text += "   (ISO 8601: use to_epoch)" }
            return text
        }.joined(separator: "\n") + "\n"
    }

    /// `--shape --json`.
    public static func jsonText(_ lines: [Line]) -> String {
        let items: [AnyJSON] = lines.map { line in
            var object: [String: AnyJSON] = [
                "path": .string(line.path), "types": .array(line.types.map { .string($0) }),
                "nullable": .bool(line.nullable), "count": .int(line.count),
                "sample": line.sample ?? .null,
            ]
            if let length = line.length { object["length"] = .int(length) }
            return .object(object)
        }
        return AnyJSON.array(items).canonicalText(indent: 2) + "\n"
    }

    static func describe(_ sample: AnyJSON) -> String {
        switch sample {
        case .string(let s):
            let cut = s.count > 60 ? String(s.prefix(59)) + "…" : s
            return AnyJSON.string(cut.replacingOccurrences(of: "\n", with: " ")).canonicalText()
        default:
            return sample.canonicalText()
        }
    }

    static func looksISO8601(_ s: String) -> Bool {
        let bytes = Array(s.utf8)
        guard bytes.count >= 10, bytes.count <= 40 else { return false }
        let digits: [Int] = [0, 1, 2, 3, 5, 6, 8, 9]
        guard digits.allSatisfy({ bytes[$0] >= 48 && bytes[$0] <= 57 }), bytes[4] == 45, bytes[7] == 45 else { return false }
        return bytes.count == 10 || bytes[10] == UInt8(ascii: "T") || bytes[10] == UInt8(ascii: " ")
    }

    private struct Entry {
        var types: [String] = []
        var count = 0
        var sample: AnyJSON?
        var length: Int?
        var parent: String?
    }

    private struct Builder {
        var entries: [String: Entry] = [:]
        var order: [String] = []
        /// How many objects each path held.
        var objectCount: [String: Int] = [:]

        mutating func visit(_ value: AnyJSON, path: String, parent: String?) {
            if entries[path] == nil {
                entries[path] = Entry(parent: parent)
                order.append(path)
            }
            let type = SourceShape.type(value)
            if !entries[path]!.types.contains(type) { entries[path]!.types.append(type) }
            entries[path]!.count += 1
            switch value {
            case .object(let members):
                objectCount[path, default: 0] += 1
                for key in members.keys.sorted() {
                    visit(members[key]!, path: SourceShape.child(path, key), parent: path)
                }
            case .array(let items):
                if entries[path]!.length == nil { entries[path]!.length = items.count }
                let element = path == "." ? ".[]" : path + "[]"
                for item in items { visit(item, path: element, parent: nil) }
            case .null:
                break
            default:
                if entries[path]!.sample == nil { entries[path]!.sample = value }
            }
        }
    }

    static func type(_ value: AnyJSON) -> String {
        switch value {
        case .object: return "object"
        case .array: return "array"
        case .string: return "string"
        case .int, .double: return "number"
        case .bool: return "boolean"
        case .null: return "null"
        }
    }

    /// `path` + `.key`, quoting keys that aren't identifiers.
    static func child(_ path: String, _ key: String) -> String {
        let identifier = !key.isEmpty && !(key.first?.isNumber ?? true)
            && key.allSatisfy { ($0.isLetter || $0.isNumber || $0 == "_") && $0.isASCII }
        let step = identifier ? key : AnyJSON.string(key).canonicalText()
        return (path == "." ? "." : path + ".") + step
    }
}
