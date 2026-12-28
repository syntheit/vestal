import Foundation
@testable import VestalCore
import XCTest
#if canImport(Glibc)
import Glibc
private let streamSocket = Int32(SOCK_STREAM.rawValue)
private let noSignal = Int32(MSG_NOSIGNAL)
#else
import Darwin
private let streamSocket = SOCK_STREAM
private let noSignal: Int32 = 0  // SO_NOSIGPIPE is set on the socket
#endif

// What several test files share: a clock that moves only when told, a fetcher
// that answers from a script, a recorder, a local HTTP server, socket paths,
// and short ways to parse and check JSON. Fixture.swift has the files.

/// A value shared between threads.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        lock.lock(); defer { lock.unlock() }
        return stored
    }

    func mutate(_ body: (inout Value) -> Void) {
        lock.lock(); defer { lock.unlock() }
        body(&stored)
    }
}

extension Locked where Value: RangeReplaceableCollection {
    func append(_ element: Value.Element) { mutate { $0.append(element) } }
}

final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date = Date(timeIntervalSinceReferenceDate: 800_000_000.25)) {
        current = start
    }

    var now: Date {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        current += seconds
    }
}

/// Answers each fetch by key: an http source's url, a command's argv joined
/// by spaces, or "calendar". Unscripted keys answer `{"n": <call number>}`.
final class FakeFetcher: SourceFetcher, @unchecked Sendable {
    enum Reply {
        case data(String)
        case error(String)
        case failure(SourceError)
        /// Waits for `release`, or for cancellation.
        case hold
    }

    private let lock = NSLock()
    private var replies: [String: Reply] = [:]
    private var released: Set<String> = []
    private var fetched: [SourceConfig] = []
    private var cancelled: [String] = []

    static func key(_ source: SourceConfig) -> String {
        if let url = source.url { return url }
        if let argv = source.argv { return argv.joined(separator: " ") }
        return source.type
    }

    func reply(_ key: String, _ reply: Reply) {
        lock.lock(); defer { lock.unlock() }
        replies[key] = reply
        released.remove(key)
    }

    func release(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        released.insert(key)
    }

    /// Every fetch so far, in order.
    var sources: [SourceConfig] {
        lock.lock(); defer { lock.unlock() }
        return fetched
    }

    var calls: [String] { sources.map(Self.key) }

    func count(_ key: String) -> Int { calls.filter { $0 == key }.count }

    var cancelledKeys: [String] {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    func fetch(_ source: SourceConfig) async throws -> Data {
        let key = Self.key(source)
        let reply: Reply = lock.withLock {
            fetched.append(source)
            return replies[key] ?? .data("{\"n\": \(fetched.count)}")
        }
        switch reply {
        case .data(let text):
            return Data(text.utf8)
        case .error(let message):
            throw SourceError(message)
        case .failure(let error):
            throw error
        case .hold:
            do {
                while !isReleased(key) { try await Task.sleep(nanoseconds: 2_000_000) }
            } catch {
                lock.withLock { cancelled.append(key) }
                throw error
            }
            // Set to an error while held: the held fetch fails with it.
            if case .error(let message)? = lock.withLock({ replies[key] }) { throw SourceError(message) }
            return Data("{\"released\": true}".utf8)
        }
    }

    private func isReleased(_ key: String) -> Bool {
        lock.withLock { released.contains(key) }
    }
}

/// Answers as a `flake` whose `behind` request sent another token than
/// `accepted`: with data, but refused.
struct RefusingFetcher: SourceFetcher {
    let accepted: String
    let sent = Locked<[String]>([])

    func fetch(_ source: SourceConfig) async throws -> Data { try await fetchResult(source, name: "").data }

    func fetchResult(_ source: SourceConfig, name: String) async throws -> FetchResult {
        let token = source.headers?["Authorization"] ?? ""
        sent.mutate { $0.append(token) }
        var result = FetchResult(data: Data("{}".utf8))
        result.refused = token != accepted
        return result
    }
}

extension SecretStore {
    /// `source` as a fetch gets it, with its load-time text evaluated.
    func sent(_ source: SourceConfig) async throws -> SourceConfig {
        struct Recorder: SourceFetcher {
            let source = Locked<SourceConfig?>(nil)
            func fetch(_ source: SourceConfig) async throws -> Data {
                self.source.mutate { $0 = source }
                return Data()
            }
        }
        let recorder = Recorder()
        _ = try await fetch(source, with: recorder)
        return try XCTUnwrap(recorder.source.value)
    }
}

/// Collects runtime events.
@MainActor
final class EventLog {
    private(set) var events: [String] = []

    init(_ runtime: AppRuntime) {
        runtime.observe { [weak self] event in self?.events.append(event) }
    }

    func count(_ key: String) -> Int { events.filter { $0 == key }.count }
}

extension XCTestCase {
    /// Polls `condition` on the main actor, letting the runtime's tasks run.
    @MainActor
    func waitUntil(_ what: String = "the condition", timeout: TimeInterval = 5,
                   file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("timed out waiting for \(what)", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    /// Gives anything that shouldn't start a chance to, before asserting it didn't.
    @MainActor
    func settle() async {
        try? await Task.sleep(nanoseconds: 50_000_000)
    }

    /// A fresh, short directory for sockets, removed when the test ends:
    /// sun_path is only 104 bytes on macOS, and the temporary directory
    /// there is already about 50.
    func makeSocketDirectory() throws -> String {
        let tmp = NSTemporaryDirectory()
        let directory = (tmp.hasSuffix("/") ? tmp : tmp + "/") + "vst-" + UUID().uuidString.prefix(8)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: directory) }
        return directory
    }

    func makeSocketPath() throws -> String {
        try makeSocketDirectory() + "/s.sock"
    }
}

/// `text` as JSON; fails the test (and is null) if it isn't.
func json(_ text: String, file: StaticString = #filePath, line: UInt = #line) -> AnyJSON {
    guard case .success(let tree) = AnyJSON.parse(Data(text.utf8)) else {
        XCTFail("bad JSON: \(text)", file: file, line: line)
        return .null
    }
    return tree
}

/// What check-config finds in the config `text`.
func diagnose(_ text: String, platform: ConfigPlatform = .linux, otherPlatforms: Bool = true) -> [ConfigDiagnostic] {
    let data = Data(text.utf8), read = try? JSONPositions.read(data).get()
    let loaded = ConfigLoader.load(data: data, platform: platform, otherPlatforms: otherPlatforms)
    return ConfigDiagnostics.make(loaded, user: read?.tree.objectValue, platform: platform, positions: read?.positions)
}

/// The config file `text` as ConfigLoader hands it over, without the
/// defaults, and with `sources` added.
func loadConfig(_ text: String = "{}", sources: [String: SourceConfig] = [:]) -> Config {
    var top = json(text).objectValue ?? [:]
    let added = (try? JSONEncoder().encode(sources)).flatMap(AnyJSON.decode)?.objectValue ?? [:]
    top["sources"] = .object((top["sources"]?.objectValue ?? [:]).merging(added) { $1 })
    return ConfigLoader.decode(.object(top))
}

/// A config with `sources`, and a main view showing one systemHealth widget
/// with `hosts` (a JSON list).
func runtimeConfig(sources: [String: SourceConfig] = [:], hosts: String = "[]", provider: String = "foyer") -> Config {
    loadConfig("""
        {"widgets": {"systems": {"type": "systemHealth", "hosts": \(hosts), "provider": "\(provider)"}},
         "views": {"main": {"children": ["systems"]}}}
        """, sources: sources)
}

func http(_ url: String, refresh: String = "30m") -> SourceConfig {
    SourceConfig(type: "http", url: url, refresh: refresh)
}

#if os(Linux)
/// This process's open pipes and sockets. The run loops corelibs creates on
/// dispatch worker threads (eventpoll, eventfd, timerfd) don't count: they
/// live as long as their thread, and more threads appear under load.
func openPipesAndSockets() throws -> Int {
    try FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd").filter { fd in
        let target = (try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/fd/\(fd)")) ?? ""
        return target.hasPrefix("pipe:") || target.hasPrefix("socket:")
    }.count
}
#endif

/// An HTTP server on 127.0.0.1. `answer` runs on a thread of its own for each
/// request and writes the whole response; writing returns false once the
/// client has hung up.
final class LocalHTTPServer: @unchecked Sendable {
    struct Request { var method: String; var path: String; var contentType: String?; var headers: [String: String]; var body: String }
    typealias Answer = @Sendable (Request, _ write: (String) -> Bool) -> Void

    let port: UInt16
    private let fd: Int32
    private let answer: Answer
    private let log = Locked<[Request]>([])

    var requests: [Request] { log.value }

    init(_ answer: @escaping Answer) throws {
        self.answer = answer
        let listener = socket(AF_INET, streamSocket, 0)
        guard listener >= 0 else { throw SourceError("socket failed") }
        var on: Int32 = 1
        setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        #if os(macOS)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(listener, 8) == 0 else { close(listener); throw SourceError("bind or listen failed") }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) }
        }
        fd = listener
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [self] in
            while true {
                let client = accept(listener, nil, nil)
                guard client >= 0 else { return }
                Thread.detachNewThread { [self] in serve(client) }
            }
        }
    }

    func stop() {
        close(fd)
    }

    private func serve(_ client: Int32) {
        defer { close(client) }
        #if os(macOS)
        var on: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #endif
        var received = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        var headEnd: Range<Data.Index>?
        while headEnd == nil {
            let count = read(client, &buffer, buffer.count)
            guard count > 0 else { return }
            received.append(contentsOf: buffer[0..<count])
            headEnd = received.range(of: Data("\r\n\r\n".utf8))
        }
        guard let headEnd else { return }
        let head = String(decoding: received[..<headEnd.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        let start = lines[0].split(separator: " ").map(String.init)
        guard start.count >= 2 else { return }
        var length = 0
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2 else { continue }
            headers[parts[0].lowercased()] = parts[1]
            if parts[0].lowercased() == "content-length" { length = Int(parts[1]) ?? 0 }
        }
        var body = Data(received[headEnd.upperBound...])
        while body.count < length {
            let count = read(client, &buffer, buffer.count)
            guard count > 0 else { break }
            body.append(contentsOf: buffer[0..<count])
        }
        let request = Request(method: start[0], path: start[1], contentType: headers["content-type"], headers: headers,
                              body: String(decoding: body, as: UTF8.self))
        log.append(request)
        answer(request) { text in
            let bytes = Array(text.utf8)
            return bytes.withUnsafeBytes { send(client, $0.baseAddress, $0.count, noSignal) } == bytes.count
        }
    }
}

/// A screenshot renderer that draws no picture and no nodes.
let drawsNothing: ScreenshotCommand.Renderer = { _, _ in ScreenshotCommand.Drawing(width: nil, height: nil, scale: 1, frames: []) }

/// Runs `vestal <arguments>`, for the commands that don't need an instance,
/// as main.swift does.
func runVestal(_ arguments: [String], environment: [String: String] = [:], home: URL,
               client: @escaping SourceCommands.Client = { _ in throw IPCError.notRunning(path: "/nowhere") }) -> CLI.Output {
    let platform = SourcePlatform(), cache = SnapshotCache(directory: home.path + "/cache"), home = home.path
    guard case .command(let command) = CLI.parse(arguments) else {
        guard case .failure(let output) = CLI.parse(arguments) else { fatalError() }
        return output
    }
    switch command {
    case .help(let text): return .init(status: 0, stdout: text + "\n")
    case .sources(let rest): return SourceCommands.sources(rest, environment: environment, home: home, client: client, cache: cache)
    case .fetch(let rest):
        return SourceCommands.fetch(rest, environment: environment, home: home, platform: platform, client: client, cache: cache)
    case .eval(let rest):
        return EvalCommand.run(rest, environment: environment, home: home, platform: platform, client: client, cache: cache)
    case .render(let rest):
        return RenderCommands.render(rest, environment: environment, home: home, platform: platform, client: client, cache: cache)
    case .explain(let rest):
        return RenderCommands.explain(rest, environment: environment, home: home, platform: platform, client: client, cache: cache)
    case .press(let rest): return PressCommand.run(rest, environment: environment, home: home, platform: platform, client: client)
    case .screenshot(let rest):
        return ScreenshotCommand.run(rest, environment: environment, home: home, platform: platform, client: client, renderer: drawsNothing)
    case .capabilities(let rest):
        let host = CapabilitiesCommand.Host(os: "linux", ui: nil, screenshot: .init(false, ""), hotkey: .init(false, ""), platform: platform)
        return CapabilitiesCommand.run(rest, host: host, environment: environment, home: home, client: client)
    case .schema(let rest): return ConfigCommands.schema(rest, home: home)
    case .printConfig(let rest): return ConfigCommands.printConfig(rest, environment: environment, home: home)
    case .checkConfig(let rest): return ConfigCommands.checkConfig(rest, environment: environment, home: home)
    case .docs(let rest): return DocsCommand.run(rest)
    case .icons(let rest): return IconsCommand.run(rest)
    case .gallery(let rest): return GalleryCommand.run(rest, environment: environment, platform: platform, shoot: nil)
    case .initConfig(let rest): return InitCommand.run(rest, environment: environment, home: home)
    case .subscribe(let rest): return SubscribeCommand.run(rest, paths: [], write: { _ in })
    case .claudeStatusLine(let rest): return ClaudeStatusLine.run(rest)
    case .send(let request, let json): return CLI.send(request, json: json, client: client, launch: { throw SourceError("no launch") })
    case .version, .start, .loginItem: fatalError("\(arguments)")
    }
}
