import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - Fetching sources
//
// One fetch of one source, for AppRuntime. `LiveFetcher` does the real work:
// HTTP through URLSession, commands through CommandRunner (an argv, never a
// shell), files, ICS calendars, and the platform's providers for `calendar`
// (EventKit), `system` and `media` (SourcePlatform), and `claude` and
// `codex` (ClaudeUsage, AIUsage). Tests pass their own fetcher.
//
// A fetch either returns the bytes to keep or throws; the runtime keeps the
// previous data on an error. `json` results must parse, HTTP must answer 2xx
// and a command must exit 0, so an error page or a failed run never replaces
// good data. The bytes kept are the parsed data before `transform`: JSON,
// the text for `raw`, and canonical JSON for `lines`, `feed`, `exists` and
// the built-in types.
//
// Limits: an HTTP body, a command's stdout or a file
// above 10 MiB fails the fetch; a command's stderr is kept to its first
// 4 KiB, for the error message; a feed keeps its first 500 items.

public protocol SourceFetcher: Sendable {
    /// Why `source` can never be fetched here (a missing url or argv, or a
    /// type this platform has no backend for); nil if it can. AppRuntime gives
    /// such a source an error snapshot and never schedules it.
    func problem(with source: SourceConfig) -> String?
    /// Fetches once. Runs off the main actor.
    func fetch(_ source: SourceConfig) async throws -> Data
    /// Fetches once, with a note for `vestal sources` and status (an info
    /// diagnostic, such as ICS events left out). By default `fetch` with no
    /// note. `name` is the source's: a `system` source's rates are since the
    /// previous fetch under the same name.
    func fetchResult(_ source: SourceConfig, name: String) async throws -> FetchResult
    /// Follows what `sources` read, where something tells of changes
    /// (`MediaBackend.follow`, `CalendarProvider.follow`, `PathWatcher`):
    /// `changed` runs with the sources it concerns, on any thread, after a
    /// change. Each call replaces the last; `[]` stops. Nothing by default.
    func follow(_ sources: [SourceConfig], changed: @escaping @Sendable ([SourceConfig]) -> Void)
}

extension SourceFetcher {
    public func problem(with source: SourceConfig) -> String? { nil }

    public func fetchResult(_ source: SourceConfig, name: String) async throws -> FetchResult {
        FetchResult(data: try await fetch(source))
    }

    public func follow(_ sources: [SourceConfig], changed: @escaping @Sendable ([SourceConfig]) -> Void) {}
}

/// A successful fetch.
public struct FetchResult: Equatable, Sendable {
    public var data: Data
    /// Something worth saying although it worked; nil usually.
    public var info: String?
    /// A part that `info` names is missing because the server wants other
    /// credentials (`SourceError.refused`).
    var refused = false
}

/// A failed fetch, worded for logs and `vestal status`.
public struct SourceError: Error, Equatable, CustomStringConvertible {
    public var description: String
    /// The server wants other credentials (HTTP 401 or 403).
    var refused = false
    /// The seconds a server asked to wait (HTTP 429 or 503).
    var retryAfter: TimeInterval?
    /// The server was reached and answered with an error.
    var answered = false

    public init(_ description: String) {
        self.description = description
    }

    /// `response` is the HTTP answer that made the fetch fail.
    init(_ description: String, response: HTTPURLResponse) {
        self.description = description
        answered = true
        refused = [401, 403].contains(response.statusCode)
        if [429, 503].contains(response.statusCode) { retryAfter = response.retryAfter }
    }
}

extension HTTPURLResponse {
    /// The seconds from now that a Retry-After header names, as a number or a
    /// date, at most a day.
    var retryAfter: TimeInterval? {
        guard let text = value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces) else { return nil }
        let seconds = TimeInterval(text) ?? FeedParser.FeedDate.rfc822(text).map { TimeInterval($0) - Date().timeIntervalSince1970 }
        return seconds.flatMap { $0.isFinite ? min(max($0, 0), 86_400) : nil }
    }

    var isSuccess: Bool { (200..<300).contains(statusCode) }
}

extension SourceConfig {
    /// The program a fetch runs: `argv`, or the type's own. Nil for a type
    /// that runs none, and for `claude` when only the API is asked.
    var program: [String]? {
        switch type {
        case "command": return argv
        case "claude": return backend == "api" ? nil : argv ?? ClaudeUsage.defaultArgv
        case "codex": return argv ?? CodexRateLimits.defaultArgv
        case "flake": return (argv ?? FlakeInputs.defaultArgv) + [path ?? ""]
        default: return nil
        }
    }

    /// What a built-in type starts besides: the volume and the players on Linux
    /// (LinuxCommandProviders; `playerctl`'s arguments vary), the keychain
    /// that may hold Claude Code's login on macOS (ClaudeOAuthUsage), and the
    /// notifications of a timer and of a calendar's `remind`.
    func helper(on platform: ConfigPlatform) -> [String]? {
        switch (platform, type) {
        case (.linux, "system"): return ["wpctl", "get-volume", "@DEFAULT_AUDIO_SINK@"]
        case (.linux, "media"): return ["playerctl"]
        case (.macos, "claude") where backend != "cli": return ClaudeOAuthUsage.keychainArgv
        case (_, "timer") where notify != false, (_, "calendar") where remind != nil: return DesktopNotification.argv(on: platform)
        default: return nil
        }
    }
}

/// What the platform gives the built-in source types. Missing pieces make
/// their sources report unknown values rather than fail.
public struct SourcePlatform: Sendable {
    /// EventKit on macOS; nil where only ICS works (Linux).
    public var calendar: CalendarProvider?
    /// The `system` source's reader; nil: `system` fails ("not supported").
    public var system: SystemSampler?
    /// The `media` source's backend; nil: every player is off.
    public var media: MediaBackend?

    public init(calendar: CalendarProvider? = nil, system: SystemSampler? = nil, media: MediaBackend? = nil) {
        self.calendar = calendar
        self.system = system
        self.media = media
    }
}

public struct LiveFetcher: SourceFetcher {
    /// An HTTP body, command stdout or file above this fails the fetch.
    public static let maxBytes = 10 * 1024 * 1024
    /// A command's stderr kept for the error message.
    public static let maxStderr = 4 * 1024

    public var platform: SourcePlatform
    /// Serves `calendar` sources without `ics`; nil where the platform has
    /// no calendar.
    public var calendar: CalendarProvider? {
        get { platform.calendar }
        set { platform.calendar = newValue }
    }
    /// Where a calendar source's range starts, and `claude`'s windows end.
    public var now: @Sendable () -> Date = { Date() }
    /// False for a draft config: `command` sources
    /// fail with "not loaded (draft: pass --allow-commands)".
    public var allowCommands: Bool = true
    /// False: `claude` and `codex` fail the same way.
    var allowUsage = true
    /// False skips HTTP (`--no-network`).
    public var allowNetwork: Bool = true
    public var home: String = CommandRunner.homeDirectory()
    private let watcher = PathWatcher()

    /// The info note of a calendar source without `ics` where there is no
    /// calendar backend (Linux): it yields `[]`.
    public static let noCalendarBackend = "no calendar backend: set \"ics\" (.ics files, directories or URLs)"

    public func problem(with source: SourceConfig) -> String? {
        switch source.type {
        case "http":
            // A url with `{{ }}` holes is checked once they are filled.
            if let url = source.url, LoadTimeText.hasHoles(url) { return nil }
            return Self.httpURL(source.url) == nil ? "needs an http(s) \"url\"" : nil
        case "command":
            return (source.argv ?? []).isEmpty ? "needs a non-empty \"argv\"" : nil
        case "file":
            return (source.path ?? "").isEmpty ? "needs a \"path\"" : nil
        case "system":
            return platform.system == nil ? "system stats are not supported on this platform" : nil
        case "calendar", "media", "timer":
            return nil
        case "claude", "codex":
            return source.argv?.isEmpty == true ? "\"argv\" must not be empty" : nil
        case "astro":
            guard let latitude = source.latitude, let longitude = source.longitude else {
                return "needs \"latitude\" and \"longitude\""
            }
            return abs(latitude) <= 90 && abs(longitude) <= 180 ? nil : "\"latitude\" is -90 to 90 and \"longitude\" -180 to 180"
        case "flake":
            if (source.path ?? "").isEmpty { return "needs a \"path\" (the flake's directory or reference)" }
            return source.argv?.isEmpty == true ? "\"argv\" must not be empty" : nil
        default:
            return "unknown source type \"\(source.type)\""
        }
    }

    public func fetch(_ source: SourceConfig) async throws -> Data {
        try await fetchResult(source).data
    }

    public func fetchResult(_ source: SourceConfig, name: String = "") async throws -> FetchResult {
        if let problem = problem(with: source) { throw SourceError(problem) }
        if !allowUsage, ["claude", "codex"].contains(source.type) { throw SourceError("not loaded (draft: pass --allow-commands)") }
        switch source.type {
        case "http": return FetchResult(data: try await fetchHTTP(source))
        case "command": return FetchResult(data: try await runCommand(source))
        case "file":
            let path = CommandRunner.expandTilde(source.path ?? "", home: home)
            return FetchResult(data: try await BlockingRead.run(path, timeout: source.timeoutSeconds) {
                try Self.readFile(path, parse: source.parse)
            })
        case "flake": return try await readFlake(source)
        case "system":
            guard let system = platform.system else { throw SourceError("system stats are not supported on this platform") }
            return FetchResult(data: try await system.read(source, name: name).canonicalData())
        case "timer":
            return FetchResult(data: TimerStore.shared.data(settings: TimerSettings(source), at: now()).canonicalData())
        case "media":
            let reading = await platform.media?.read(source.player ?? [SourceConfig.defaultPlayer])
                ?? MediaReading(player: nil, playing: .off, players: [])
            return FetchResult(data: MediaSource.shape(reading).canonicalData())
        case "claude":
            // A draft may not pick the program; plain `claude -p /usage` is
            // fine, and so is any argv when only the API is used.
            if source.argv != nil, source.backend != "api", !allowCommands {
                throw SourceError("not loaded (draft: pass --allow-commands)")
            }
            let argv = source.program ?? []
            let directory = SnapshotCache.platformDirectory(home: home)
            let moment = now()
            let data = try await ClaudeOAuthUsage.fetch(
                backend: source.backend, env: .live(home: home, now: moment), network: allowNetwork,
                cli: { try await ClaudeUsage.fetch(argv: argv, directory: directory, now: moment) })
            return FetchResult(data: data.canonicalData())
        case "codex":
            // A draft may not pick the program; plain `codex app-server` is fine.
            if source.argv != nil, !allowCommands { throw SourceError("not loaded (draft: pass --allow-commands)") }
            return FetchResult(data: try await CodexRateLimits.fetch(argv: source.program ?? [],
                                                                     now: now()).canonicalData())
        case "astro":
            // Computed here, offline; "today" is the local calendar day.
            let data = Astro.data(latitude: source.latitude ?? 0, longitude: source.longitude ?? 0, now: now(), calendar: .current)
            return FetchResult(data: data.canonicalData())
        default:
            return try await readCalendar(source)
        }
    }

    public func follow(_ sources: [SourceConfig], changed: @escaping @Sendable ([SourceConfig]) -> Void) {
        let media = sources.filter { $0.type == "media" }
        platform.media?.follow(media.map { $0.player ?? [SourceConfig.defaultPlayer] }, changed: { changed(media) })
        let calendars = sources.filter(\.readsSystemCalendar)
        let calendarChanged: @Sendable () -> Void = { changed(calendars) }
        platform.calendar?.follow(calendars.isEmpty ? nil : calendarChanged)
        var files: [String: [SourceConfig]] = [:]
        for source in sources where source.isWatched {
            // As the fetch gets it (`SecretStore.fill`), except that one that
            // reads `$secrets` is left to `refresh`.
            guard let path = try? LoadTimeText.evaluate(
                source.path ?? "", secrets: [:], environment: ProcessInfo.processInfo.environment) else { continue }
            files[CommandRunner.expandTilde(path, home: home), default: []].append(source)
        }
        watcher.watch(Set(files.keys)) { [files] paths in changed(paths.flatMap { files[$0] ?? [] }) }
    }

    // MARK: HTTP

    private func fetchHTTP(_ source: SourceConfig) async throws -> Data {
        guard allowNetwork else { throw SourceError("not loaded (--no-network)") }
        guard let url = Self.httpURL(source.url) else { throw SourceError("needs an http(s) \"url\"") }
        guard let also = source.also, !also.isEmpty else {
            let (data, response) = try await Self.download(url, source: source)
            if let response, !response.isSuccess { throw SourceError("HTTP \(response.statusCode)", response: response) }
            return try Self.parsed(data, parse: source.parse)
        }
        // `also`: every URL at once; the data is the list of the answers.
        var urls = [url]
        for (i, text) in also.enumerated() {
            guard let extra = Self.httpURL(text) else { throw SourceError("also[\(i)] needs an http(s) URL") }
            urls.append(extra)
        }
        var answers = [Data?](repeating: nil, count: urls.count)
        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            for (index, target) in urls.enumerated() {
                group.addTask {
                    let (data, response) = try await Self.download(target, source: source)
                    if let response, !response.isSuccess {
                        let status = response.statusCode
                        throw SourceError(index == 0 ? "HTTP \(status)" : "HTTP \(status) from also[\(index - 1)]", response: response)
                    }
                    return (index, data)
                }
            }
            for try await (index, data) in group { answers[index] = data }
        }
        var values: [AnyJSON] = []
        for answer in answers {
            let parsed = try Self.parsed(answer ?? Data(), parse: source.parse)
            if source.parse == "raw" {
                values.append(.string(String(decoding: parsed, as: UTF8.self)))
            } else if case .success(let value) = AnyJSON.parse(parsed) {
                values.append(value)
            } else {
                throw SourceError("not valid JSON")
            }
        }
        return AnyJSON.array(values).canonicalData()
    }

    /// One HTTP request with `source`'s method, headers, body and timeout.
    /// Returns the body (at most `maxBytes`) and the response.
    /// `authorization`, when given, is sent as the Authorization header
    /// before the source's own `headers`, which can override it. `refusing` is
    /// `URLSession.vestalData`'s.
    static func download(_ url: URL, source: SourceConfig, authorization: String? = nil,
                         refusing: (@Sendable (URL) async -> Bool)? = nil) async throws -> (Data, HTTPURLResponse?) {
        var request = URLRequest(url: url, timeoutInterval: source.timeoutSeconds)
        // wttr.in rejects an empty User-Agent. A stable one also helps with
        // upstream rate limits.
        request.setValue("vestal/\(BuildInfo.version)", forHTTPHeaderField: "User-Agent")
        request.httpMethod = source.method
        if source.method != "GET", let body = source.body {
            if case .string(let text) = body {
                request.httpBody = Data(text.utf8)
            } else {
                request.httpBody = body.canonicalData()
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
        }
        if let authorization { request.setValue(authorization, forHTTPHeaderField: "Authorization") }
        for (name, value) in source.headers ?? [:] { request.setValue(value, forHTTPHeaderField: name) }
        let (data, response) = try await URLSession.vestalData(for: request, limit: maxBytes, refusing: refusing)
        return (data, response as? HTTPURLResponse)
    }

    static func httpURL(_ text: String?) -> URL? {
        guard let text, ConfigValidator.isHTTPURL(text) else { return nil }
        // Foundation on Linux doesn't fetch from "HTTP://".
        let scheme = text.prefix { $0 != ":" }
        return URL(string: scheme.lowercased() + text.dropFirst(scheme.count))
    }

    // MARK: Command

    private func runCommand(_ source: SourceConfig) async throws -> Data {
        guard allowCommands else { throw SourceError("not loaded (draft: pass --allow-commands)") }
        let argv = source.argv ?? []
        let result = try await CommandRunner.run(argv, timeout: source.timeoutSeconds, environment: source.env ?? [:],
                                                 maxStdout: Self.maxBytes, maxStderr: Self.maxStderr)
        if let failure = result.failure(of: argv[0]) { throw SourceError(failure) }
        return try Self.parsed(result.stdout, parse: source.parse)
    }

    // MARK: Flake

    /// The locked inputs of the flake at `path`, and with `behind` how far
    /// GitHub says each one's branch has moved on (FlakeInputs). Lock ages
    /// come from `nix` alone; a failed GitHub request leaves `behind` null
    /// and says why in the source's note.
    private func readFlake(_ source: SourceConfig) async throws -> FetchResult {
        guard allowCommands else { throw SourceError("not loaded (draft: pass --allow-commands)") }
        let path = source.path ?? ""
        let argv = source.program ?? []
        let result = try await CommandRunner.run(argv, timeout: source.timeoutSeconds,
                                                 maxStdout: Self.maxBytes, maxStderr: Self.maxStderr)
        if let failure = result.failure(of: argv[0]) { throw SourceError(failure) }
        guard case .success(let metadata) = AnyJSON.parse(result.stdout) else {
            throw SourceError("\(argv[0]) did not print JSON")
        }
        var inputs = FlakeInputs.parse(metadata)
        var note: String?
        var refused = false
        if source.behind == true, let body = FlakeInputs.behindRequest(inputs) {
            do {
                inputs = try await behind(inputs, body: body, source: source)
            } catch {
                note = "behind: \((error as? SourceError)?.description ?? error.localizedDescription)"
                refused = (error as? SourceError)?.refused ?? false
            }
        }
        var fetched = FetchResult(data: FlakeInputs.shape(path: path, inputs: inputs).canonicalData(), info: note)
        fetched.refused = refused
        return fetched
    }

    private func behind(_ inputs: [FlakeInputs.Input], body: Data, source: SourceConfig) async throws -> [FlakeInputs.Input] {
        guard allowNetwork else { throw SourceError("not loaded (--no-network)") }
        guard let url = URL(string: FlakeInputs.graphQLURL) else { throw SourceError("bad URL") }
        var request = source
        request.method = "POST"
        request.body = .string(String(decoding: body, as: UTF8.self))
        var headers = source.headers ?? [:]
        if !headers.keys.contains(where: { $0.lowercased() == "content-type" }) { headers["Content-Type"] = "application/json" }
        request.headers = headers
        let (data, response) = try await Self.download(url, source: request)
        if let response, !response.isSuccess {
            throw SourceError(response.statusCode == 401 ? "HTTP 401: GitHub needs a token (set headers.Authorization)"
                                  : "HTTP \(response.statusCode)", response: response)
        }
        guard case .success(let answer) = AnyJSON.parse(data) else { throw SourceError("GitHub did not answer with JSON") }
        let updated = FlakeInputs.applyBehind(answer, to: inputs)
        if updated.allSatisfy({ $0.behind == nil }), let message = FlakeInputs.firstError(answer) { throw SourceError(message) }
        return updated
    }

    // MARK: File

    /// `exists` never fails; the other modes fail when the file is missing,
    /// unreadable or above 10 MiB.
    static func readFile(_ path: String, parse: String) throws -> Data {
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        if parse == "exists" {
            let modified = (attributes?[.modificationDate] as? Date).map { AnyJSON.int(Int($0.timeIntervalSince1970)) }
            return AnyJSON.object(["exists": .bool(attributes != nil), "modified": modified ?? .null]).canonicalData()
        }
        guard let attributes else { throw SourceError("no such file: \(path)") }
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue {
            guard parse == "json" else { throw SourceError("\(path) is a directory: only parse \"json\" reads one") }
            return try readJSONDirectory(path)
        }
        if let size = (attributes[.size] as? NSNumber)?.intValue, size > maxBytes {
            throw SourceError("\(path) is larger than 10 MiB")
        }
        if parse == "checklist" {
            return TodoChecklist.shape(try readLimited(path), path: path,
                                       modified: attributes[.modificationDate] as? Date).canonicalData()
        }
        return try parsed(try readLimited(path), parse: parse)
    }

    /// At most this many files of a directory are read.
    static let maxDirectoryFiles = 500

    /// A directory of JSON files as a list, sorted by file name: each file's
    /// value, in which an object gains `_file` (the name without `.json`)
    /// and `_modified` (epoch seconds) unless it has them. Files that are not
    /// valid JSON (half written, say) are skipped; the total is limited like
    /// any file.
    static func readJSONDirectory(_ path: String) throws -> Data {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { throw SourceError("can't read \(path)") }
        let files = names.filter { $0.lowercased().hasSuffix(".json") && !$0.hasPrefix(".") }
            .sorted()
            .prefix(maxDirectoryFiles)
        var values: [AnyJSON] = []
        var total = 0
        for file in files {
            let full = path.hasSuffix("/") ? path + file : path + "/" + file
            guard let data = try? readLimited(full), case .success(var value) = AnyJSON.parse(data) else { continue }
            total += data.count
            if total > maxBytes { throw SourceError("\(path) holds more than 10 MiB of JSON") }
            if case .object(var members) = value {
                let stem = String(file.dropLast(".json".count))
                if members["_file"] == nil { members["_file"] = .string(stem) }
                if members["_modified"] == nil,
                   let date = (try? FileManager.default.attributesOfItem(atPath: full))?[.modificationDate] as? Date {
                    members["_modified"] = .int(Int(date.timeIntervalSince1970))
                }
                value = .object(members)
            }
            values.append(value)
        }
        return AnyJSON.array(values).canonicalData()
    }

    /// The file's bytes, failing past `maxBytes` as they are read: the size
    /// checked beforehand can be stale or missing (a growing file, a device).
    static func readLimited(_ path: String) throws -> Data {
        guard let handle = FileHandle(forReadingAtPath: path) else { throw SourceError("can't read \(path)") }
        defer { try? handle.close() }
        let data: Data
        do { data = try handle.read(upToCount: maxBytes + 1) ?? Data() } catch { throw SourceError("can't read \(path)") }
        if data.count > maxBytes { throw SourceError("\(path) is larger than 10 MiB") }
        return data
    }

    // MARK: Calendar

    private func readCalendar(_ source: SourceConfig) async throws -> FetchResult {
        var range = Self.calendarRange(days: source.days, now: now())
        if source.includePast == true { range.start = Calendar.current.startOfDay(for: range.start) }
        guard source.readsSystemCalendar else {
            return try await readCalendars(servers: source.caldav ?? [], files: source.ics ?? [], source: source, range: range)
        }
        guard let calendar = platform.calendar else {
            return FetchResult(data: try CalendarEntry.encodeList([]), info: Self.noCalendarBackend)
        }
        guard await calendar.requestAccess() else { throw SourceError("no access to the calendar") }
        let entries = try await calendar.events(from: range.start, to: range.end, calendars: source.calendars)
        return FetchResult(data: try CalendarEntry.encodeList(Self.sorted(entries)))
    }

    /// Every calendar the source names, together. Any of them replaces the
    /// platform's calendar. One that fails becomes a note, unless all do.
    private func readCalendars(servers: [String], files: [String], source: SourceConfig,
                               range: (start: Date, end: Date)) async throws -> FetchResult {
        var result = ICSCalendar.Result()
        var anyRead = false
        func add(_ read: () async throws -> ICSCalendar.Result) async throws {
            do {
                result += try await read()
                anyRead = true
            } catch {
                if error is CancellationError || Task.isCancelled { throw error }
                result.failures.append(error as? SourceError ?? SourceError(AppRuntime.describe(error)))
            }
        }
        for location in servers { try await add { try await readCalDAV(location, source: source, range: range) } }
        for location in files { try await add { try await readICS(location, source: source, range: range) } }
        if let profile = source.thunderbird {
            try await add {
                try await ThunderbirdCalendar.events(profile: profile, home: home, from: range.start, to: range.end,
                                                     timeout: source.timeoutSeconds)
            }
        }
        let refused = result.failures.contains(where: \.refused)
        let failures = Self.examples(result.failures.map(\.description))
        guard anyRead else {
            var error = SourceError(failures)
            error.refused = refused
            error.retryAfter = result.failures.compactMap(\.retryAfter).max()
            throw error
        }
        if let names = source.calendars { result.entries.removeAll { !names.contains($0.calendar) } }
        var notes: [String] = []
        if !result.failures.isEmpty {
            notes.append("\(result.failures.count) calendar\(result.failures.count == 1 ? "" : "s") not read: " + failures)
        }
        if !result.skipped.isEmpty {
            notes.append("\(result.skipped.count) event\(result.skipped.count == 1 ? "" : "s") left out: " + Self.examples(result.skipped))
        }
        if !result.unknownZones.isEmpty {
            notes.append("unknown time zone \(Self.examples(result.unknownZones.sorted().map { "\"\($0)\"" }, ", ")): read as local time")
        }
        var fetched = FetchResult(data: try CalendarEntry.encodeList(Self.sorted(result.entries)),
                                  info: notes.isEmpty ? nil : notes.joined(separator: "; "))
        fetched.refused = refused
        return fetched
    }

    private static func examples(_ all: [String], _ separator: String = "; ") -> String {
        (all.prefix(3) + (all.count > 3 ? ["…"] : [])).joined(separator: separator)
    }

    /// One `caldav` entry.
    private func readCalDAV(_ location: String, source: SourceConfig,
                            range: (start: Date, end: Date)) async throws -> ICSCalendar.Result {
        guard allowNetwork else { throw SourceError("not loaded (--no-network)") }
        // Not a usable URL; it may still hold a password, so say no more.
        guard let remote = ICSLocation(location) else { throw SourceError("caldav URL is not valid") }
        let client = CalDAVClient(location: remote, timeout: source.timeoutSeconds, headers: source.headers ?? [:])
        return try await client.events(calendars: source.calendars, from: range.start, to: range.end)
    }

    /// One `ics` entry: an `.ics` file, a directory of them or a URL. A file
    /// in a directory takes the directory's name as its default calendar
    /// name (vdirsyncer keeps one file per event); a file or URL its own
    /// name. X-WR-CALNAME wins over both.
    private func readICS(_ location: String, source: SourceConfig,
                         range: (start: Date, end: Date)) async throws -> ICSCalendar.Result {
        var documents: [(data: Data, name: String)] = []
        if let remote = ICSLocation(location) {
            guard allowNetwork else { throw SourceError("not loaded (--no-network)") }
            let data: Data, response: HTTPURLResponse?
            do {
                (data, response) = try await Self.download(remote.url, source: source, authorization: remote.authorization)
            } catch where !(error is CancellationError || Task.isCancelled) {
                throw SourceError("ics URL \(remote.display) : \(AppRuntime.describe(error))")
            }
            if let response, !response.isSuccess {
                throw SourceError(remote.failure(status: response.statusCode), response: response)
            }
            documents.append((data, Self.baseName(remote.url.lastPathComponent)))
        } else if location.lowercased().hasPrefix("http://") || location.lowercased().hasPrefix("https://") {
            // Not a usable URL; it may still hold a password, so say no more.
            throw SourceError("ics URL is not valid")
        } else {
            let path = CommandRunner.expandTilde(location, home: home)
            documents = try await BlockingRead.run(path, timeout: source.timeoutSeconds) { try Self.readCalendarFiles(path) }
        }
        var result = ICSCalendar.Result()
        for document in documents {
            result += ICSCalendar.events(in: [UInt8](document.data), defaultCalendar: document.name,
                                         from: range.start, to: range.end)
        }
        return result
    }

    /// The bytes of the `.ics` file at `path`, or of each one in that
    /// directory, with its default calendar name.
    private static func readCalendarFiles(_ path: String) throws -> [(data: Data, name: String)] {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
            throw SourceError("no such file or directory: \(path)")
        }
        let name = (path as NSString).lastPathComponent
        guard isDirectory.boolValue else { return [(try readLimited(path), baseName(name))] }
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [])
            .filter { $0.lowercased().hasSuffix(".ics") }.sorted()
        return files.compactMap { file in (try? readLimited("\(path)/\(file)")).map { ($0, name) } }
    }

    private static func baseName(_ file: String) -> String {
        file.lowercased().hasSuffix(".ics") ? String(file.dropLast(4)) : file
    }

    /// Sorted, so an unchanged calendar gives the same bytes.
    static func sorted(_ entries: [CalendarEntry]) -> [CalendarEntry] {
        entries.sorted { ($0.start, $0.title) < ($1.start, $1.title) }
    }

    /// From `now` to the end (23:59:59) of the `days`-th day, today being
    /// the first.
    public static func calendarRange(days: Int, now: Date, calendar: Calendar = .current) -> (start: Date, end: Date) {
        let lastDay = calendar.date(byAdding: .day, value: max(days, 1) - 1, to: now) ?? now
        let end = calendar.date(bySettingHour: 23, minute: 59, second: 59, of: lastDay) ?? lastDay
        return (now, end)
    }

    // MARK: Parsing

    /// `raw` keeps the bytes as they are; `json` must be JSON; `lines` is a
    /// list of strings (the final newline dropped, CRLF counted as one
    /// line end); `feed` is RSS, Atom or JSON Feed (FeedParser).
    static func parsed(_ data: Data, parse: String) throws -> Data {
        switch parse {
        case "raw":
            return data
        case "lines":
            // By bytes: "\r\n" is one Character in Swift, so a String split
            // on "\n" would miss it.
            var bytes = [UInt8](data)
            if bytes.last == 0x0A { bytes.removeLast() }
            let lines = bytes.isEmpty ? [] : bytes.split(separator: 0x0A, omittingEmptySubsequences: false).map { line in
                String(decoding: line.last == 0x0D ? line.dropLast() : line, as: UTF8.self)
            }
            return AnyJSON.array(lines.map { .string($0) }).canonicalData()
        case "feed":
            return try FeedParser.parse(data).canonicalData()
        default:
            guard AnyJSON.decode(data) != nil else { throw SourceError("not valid JSON") }
            return data
        }
    }
}

extension LiveFetcher {
    public init(calendar: CalendarProvider? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        self.init(platform: SourcePlatform(calendar: calendar), now: now)
    }
}

// MARK: - ICS URLs

/// An `http(s)` entry of a calendar source's `ics`. Userinfo
/// (`https://user:password@host/path/`) is taken out of the URL and sent as
/// a preemptive Basic Authorization header, since URLSession's challenge
/// handling is unreliable on Linux; the password then exists only in that
/// header. `display` is the form for messages: the password is `***`.
public struct ICSLocation: Equatable, Sendable {
    public var url: URL
    public var authorization: String?
    public var display: String

    public init?(_ text: String) {
        guard let schemeEnd = text.range(of: "://") else { return nil }
        let scheme = text[..<schemeEnd.lowerBound].lowercased()
        guard scheme == "http" || scheme == "https" else { return nil }
        let prefix = String(text[..<schemeEnd.upperBound])
        let rest = text[schemeEnd.upperBound...]
        // The authority ends at the first / ? or #; the userinfo at its last @,
        // so an @ in a password that was not percent-encoded still parses.
        let authorityEnd = rest.firstIndex { "/?#".contains($0) } ?? rest.endIndex
        let authority = rest[..<authorityEnd]
        var remainder = String(rest)
        var credentials: (user: String, password: String)?
        if let at = authority.lastIndex(of: "@") {
            let userinfo = authority[..<at]
            let split = userinfo.firstIndex(of: ":")
            let rawUser = split.map { String(userinfo[..<$0]) } ?? String(userinfo)
            let rawPassword = split.map { String(userinfo[userinfo.index(after: $0)...]) } ?? ""
            credentials = (rawUser.removingPercentEncoding ?? rawUser, rawPassword.removingPercentEncoding ?? rawPassword)
            remainder = String(rest[rest.index(after: at)...])
        }
        guard ConfigValidator.isHTTPURL(prefix + remainder), let url = URL(string: prefix + remainder) else { return nil }
        self.url = url
        if let credentials {
            authorization = "Basic " + Data("\(credentials.user):\(credentials.password)".utf8).base64EncodedString()
            let user = credentials.user.addingPercentEncoding(withAllowedCharacters: .urlUserAllowed) ?? credentials.user
            display = "\(prefix)\(user):***@\(remainder)"
        } else {
            authorization = nil
            display = prefix + remainder
        }
    }

    /// The error for a response that is not 2xx.
    public func failure(status: Int) -> String {
        let hint = status == 401 || status == 403 ? ", check the credentials" : ""
        return "ics URL \(display) : HTTP \(status)\(hint)"
    }
}

// MARK: - URLSession

extension URLSession {
    /// One request whose body may be at most `limit` bytes: a longer one
    /// (by its Content-Length, or as it arrives) fails at once with
    /// "response larger than …" instead of being buffered whole. A session
    /// of its own per request, ephemeral (nothing on disk), invalidated when
    /// done. Canceling the calling task cancels the request. The request's
    /// `timeoutInterval` bounds the whole request, not only the time between
    /// two packets, so a server that trickles its answer can't hold it open.
    /// `refusing` is asked about each redirect's target; a redirect it
    /// answers true for is not followed (the 3xx answer is the result).
    static func vestalData(for request: URLRequest, limit: Int,
                           refusing: (@Sendable (URL) async -> Bool)? = nil) async throws -> (Data, URLResponse) {
        let receiver = LimitedReceiver(limit: limit, refusing: refusing)
        let session = URLSession(configuration: .ephemeral, delegate: receiver, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let pending = PendingDataTask()
        // Weak: a cancelled item stays in the queue until its time, and would
        // keep the body and the session until then.
        let deadline = DispatchWorkItem { [weak receiver, weak pending] in receiver?.expire(); pending?.cancel() }
        DispatchQueue.global().asyncAfter(deadline: .now() + max(request.timeoutInterval, 0.001), execute: deadline)
        defer { deadline.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                receiver.start(continuation)
                pending.start(session.dataTask(with: request))
            }
        } onCancel: {
            pending.cancel()
        }
    }
}

/// What a redirect may carry. Pure, so tests call it directly.
public enum RedirectPolicy {
    /// The request to send for a redirect from `old` to `new`, or nil to
    /// refuse it: only `http` and `https` targets, never `https` to `http`.
    /// When the scheme, host or port changes, every header `old` carried
    /// (credentials, tokens, cookies) is removed from `new`, and a `new` that
    /// isn't a GET is refused: its body may hold a token too.
    public static func follow(from old: URLRequest, to new: URLRequest) -> URLRequest? {
        guard let a = old.url, let b = new.url, let to = b.scheme?.lowercased(),
              to == "http" || to == "https", b.host != nil else { return nil }
        if a.scheme?.lowercased() == "https" && to == "http" { return nil }
        if isSameOrigin(a, b) { return new }
        guard (new.httpMethod ?? "GET") == "GET" else { return nil }
        var stripped = new
        let carried = Set((old.allHTTPHeaderFields ?? [:]).keys.map { $0.lowercased() } + ["authorization", "cookie", "proxy-authorization"])
        for name in (new.allHTTPHeaderFields ?? [:]).keys where carried.contains(name.lowercased()) {
            stripped.setValue(nil, forHTTPHeaderField: name)
        }
        return stripped
    }

    /// Whether two web addresses have the same scheme, host and port.
    static func isSameOrigin(_ a: URL, _ b: URL) -> Bool {
        func port(_ url: URL) -> Int { url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80) }
        return a.scheme?.lowercased() == b.scheme?.lowercased() && a.host?.lowercased() == b.host?.lowercased() && port(a) == port(b)
    }
}

/// Collects one response for `URLSession.vestalData(for:limit:)`.
private final class LimitedReceiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let limit: Int
    private let lock = NSLock()
    private var data = Data()
    private var response: URLResponse?
    private var tooLarge = false
    private var expired = false
    private var challenged = false
    private var continuation: CheckedContinuation<(Data, URLResponse), Error>?

    private let refusing: (@Sendable (URL) async -> Bool)?

    init(limit: Int, refusing: (@Sendable (URL) async -> Bool)? = nil) {
        self.limit = limit
        self.refusing = refusing
    }

    func start(_ continuation: CheckedContinuation<(Data, URLResponse), Error>) {
        lock.withLock { self.continuation = continuation }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock()
        self.response = response
        let over = response.expectedContentLength > Int64(limit)
        if over { tooLarge = true }
        lock.unlock()
        completionHandler(over ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        self.data.append(data)
        let over = self.data.count > limit
        if over {
            tooLarge = true
            self.data = Data()
        }
        lock.unlock()
        if over { dataTask.cancel() }
    }

    /// Credentials are sent preemptively, so a Basic or Digest challenge means
    /// they were wrong or missing: end the request at once with a 401 (see
    /// `didCompleteWithError`) instead of leaving it waiting for an answer
    /// (Linux). TLS checks keep the default handling.
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let method = challenge.protectionSpace.authenticationMethod
        if !challenge.protectionSpace.isProxy(),
           method == NSURLAuthenticationMethodHTTPBasic || method == NSURLAuthenticationMethodHTTPDigest {
            lock.withLock { challenged = true }
            completionHandler(.cancelAuthenticationChallenge, nil)
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    /// Redirects follow `RedirectPolicy`: a downgrade or a non-web target ends
    /// the request (the 3xx response is the result), and so does a POST to a
    /// new host; a GET to one loses the headers the request carried. With
    /// `refusing`, a target it refuses (a private host for a data-derived
    /// picture) ends the request too.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        let from = task.currentRequest ?? task.originalRequest
        #if !canImport(Darwin)
        var request = request
        // corelibs loses the last slash and the directory of a relative one.
        if let location = response.value(forHTTPHeaderField: "Location"), let url = response.url,
           let target = URL(string: location, relativeTo: url)?.absoluteURL {
            request.url = target
        }
        #endif
        guard let next = from.flatMap({ RedirectPolicy.follow(from: $0, to: request) }) else {
            completionHandler(nil)
            return
        }
        guard let refusing else { completionHandler(next); return }
        guard let target = next.url else { completionHandler(nil); return }
        Task.detached(priority: .utility) {
            completionHandler(await refusing(target) ? nil : next)
        }
    }

    /// The whole request's time is up; the caller cancels the task next.
    func expire() {
        lock.withLock { expired = true }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        let result: Result<(Data, URLResponse), Error>
        if tooLarge {
            result = .failure(SourceError("response larger than \(limit / 1024 / 1024) MiB"))
        } else if expired, error != nil {
            result = .failure(URLError(.timedOut))
        } else if challenged, error != nil,
                  let unauthorized = response ?? task.originalRequest?.url.flatMap({
                      HTTPURLResponse(url: $0, statusCode: 401, httpVersion: nil, headerFields: nil) }) {
            // The challenge was canceled, which URLSession reports as an error.
            result = .success((data, unauthorized))
        } else if let error {
            result = .failure(error)
        } else if let response = response ?? task.response {
            result = .success((data, response))
        } else {
            result = .failure(URLError(.badServerResponse))
        }
        lock.unlock()
        continuation?.resume(with: result)
    }
}

/// Hands a data task to the cancellation handler, which can run before the
/// task exists or concurrently with starting it.
private final class PendingDataTask: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var cancelled = false

    func start(_ task: URLSessionDataTask) {
        let cancelled = lock.withLock {
            self.task = task
            return self.cancelled
        }
        task.resume()
        if cancelled { task.cancel() }
    }

    func cancel() {
        let task = lock.withLock {
            cancelled = true
            return self.task
        }
        task?.cancel()
    }
}
