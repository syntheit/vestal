import Dispatch
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Command runner
//
// Runs an external program from an argv array. There is no shell in between,
// so values from the config are never spliced into a command line, and nothing
// assumes a bash at a fixed path (NixOS doesn't have one).
//
// The executable is resolved on $PATH plus the Nix and Homebrew profile dirs
// and ~/.local/bin: a launchd agent starts with a minimal PATH that contains
// none of them. The
// child gets the same augmented PATH so its own lookups work too. A leading
// `~` expands in every element (there is no shell to do it), so a script path
// handed to an interpreter works as well as the program itself.
//
// stdout and stderr are drained while the child runs. Reading only after exit
// deadlocks as soon as the output outgrows the pipe buffer (~64KB): the child
// blocks on write, never exits, and the call times out. On timeout (or task
// cancellation) the child gets SIGTERM, then SIGKILL a second later. A run
// ends when the program itself does, whatever it leaves in the background.
//
// Portable: Foundation + Dispatch only. All the bookkeeping runs on one
// private serial queue per invocation.

public struct CommandResult: Sendable {
    public var status: Int32
    public var stdout: Data
    public var stderr: Data

    public init(status: Int32, stdout: Data, stderr: Data) {
        self.status = status; self.stdout = stdout; self.stderr = stderr
    }

    public var stdoutString: String { String(decoding: stdout, as: UTF8.self) }
    public var stderrString: String { String(decoding: stderr, as: UTF8.self) }

    /// Why `program` failed: its status and the first line of its stderr. Nil
    /// if it didn't. The line may hold a secret, and is whole because
    /// `SecretStore.scrub` doesn't know half of one: shorten it after that.
    func failure(of program: String) -> String? {
        guard status != 0 else { return nil }
        let line = stderrString.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isNewline).first ?? ""
        return "\(program) exited with status \(status)" + (line.isEmpty ? "" : ": \(line)")
    }
}

public enum CommandError: Error, Equatable, CustomStringConvertible {
    case emptyArgv
    case notFound(String)
    case launchFailed(String, String)
    case timedOut(String, TimeInterval)
    /// stdout went past the caller's limit, in bytes; the child was killed.
    case outputTooLarge(String, Int)

    public var description: String {
        switch self {
        case .emptyArgv:
            return "empty argv"
        case .notFound(let name):
            return "\(name): not found on PATH"
        case .launchFailed(let name, let reason):
            return "\(name): failed to launch (\(reason))"
        case .timedOut(let name, let seconds):
            return "\(name): timed out after \(Self.format(seconds))s"
        case .outputTooLarge(let name, let limit):
            return "\(name): output larger than \(limit / 1024 / 1024) MiB"
        }
    }

    private static func format(_ seconds: TimeInterval) -> String {
        seconds == seconds.rounded() ? String(Int(seconds)) : String(seconds)
    }
}

public enum CommandRunner {
    /// Searched after $PATH, in this order.
    public static func extraSearchDirectories(environment: [String: String]) -> [String] {
        let home = homeDirectory(environment: environment)
        let user = environment["USER"] ?? NSUserName()
        return [
            "\(home)/.nix-profile/bin",
            "/etc/profiles/per-user/\(user)/bin",
            "/run/current-system/sw/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            // Per-user installers (Claude Code's native one).
            "\(home)/.local/bin",
        ]
    }

    /// $PATH followed by the extra dirs, without duplicates or empty entries.
    public static func searchPath(environment: [String: String]) -> [String] {
        let path = (environment["PATH"] ?? "")
            .split(separator: ":", omittingEmptySubsequences: true)
            .map(String.init)
        var seen = Set<String>()
        return (path + extraSearchDirectories(environment: environment))
            .filter { seen.insert($0).inserted }
    }

    /// `$HOME` when it is an absolute path, else the account's home: where
    /// `~` and every default path start.
    public static func homeDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let home = environment["HOME"], home.hasPrefix("/") { return home }
        return NSHomeDirectory()
    }

    /// `~` and `~/x` expand to the home directory; anything else is unchanged.
    public static func expandTilde(_ path: String, home: String = homeDirectory()) -> String {
        if path == "~" { return home }
        if path.hasPrefix("~/") { return home + path.dropFirst(1) }
        return path
    }

    /// A name containing "/" is used as a path (after `~` expansion); a bare
    /// name is looked up on `searchPath(environment:)`. Returns nil if no
    /// executable regular file is found.
    public static func resolveExecutable(_ name: String, environment: [String: String]) -> String? {
        let home = homeDirectory(environment: environment)
        let expanded = expandTilde(name, home: home)
        if expanded.contains("/") {
            return isExecutableFile(expanded) ? expanded : nil
        }
        guard !expanded.isEmpty else { return nil }
        for dir in searchPath(environment: environment) {
            let candidate = dir.hasSuffix("/") ? dir + expanded : "\(dir)/\(expanded)"
            if isExecutableFile(candidate) { return candidate }
        }
        return nil
    }

    private static func isExecutableFile(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue
        else { return false }
        return FileManager.default.isExecutableFile(atPath: path)
    }

    /// Run `argv` and collect its output. A leading `~` or `~/` in any
    /// element expands to `homeDirectory` (after `environment`). A non-zero exit
    /// status is not an error here; callers decide what it means. Throws
    /// `CommandError` if the program can't be found or started, or runs
    /// longer than `timeout`, and `CancellationError` if the calling task is
    /// canceled (the child is killed in both cases).
    ///
    /// `input` goes to the child's stdin, which then stays open (a server
    /// that exits at the end of its input, such as `codex app-server`, keeps
    /// running); it must fit in a pipe's buffer (a few KiB are always safe),
    /// or the run fails with `launchFailed`. Without it stdin is /dev/null. `stopWhen` is asked after each piece of stdout: once it
    /// returns true the run ends with what arrived so far (status 0) and the
    /// child is stopped. `currentDirectory` is the child's working directory
    /// (nil: this process's).
    public static func run(
        _ argv: [String],
        timeout: TimeInterval = 10,
        environment overrides: [String: String] = [:],
        maxStdout: Int? = nil,
        maxStderr: Int? = nil,
        input: Data? = nil,
        stopWhen: (@Sendable (Data) -> Bool)? = nil,
        currentDirectory: String? = nil
    ) async throws -> CommandResult {
        let process = try self.process(argv, environment: overrides)
        if let currentDirectory { process.currentDirectoryURL = URL(fileURLWithPath: currentDirectory, isDirectory: true) }
        let execution = CommandExecution(name: argv[0], process: process, timeout: timeout, maxStdout: maxStdout,
                                         maxStderr: maxStderr, input: input, stopWhen: stopWhen)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                execution.start(continuation)
            }
        } onCancel: {
            execution.cancel()
        }
    }

    /// Starts `argv` like `run` does and leaves it alone: its output goes
    /// nowhere, it has no time limit and it outlives vestal. Returns what came
    /// of it if it ends within `watch` seconds, else nil.
    ///
    /// When vestal is a systemd service, systemd ends everything in the
    /// service with it, so `argv` gets a scope of its own.
    public static func launch(_ argv: [String], watch: TimeInterval = 5,
                              environment: [String: String] = [:]) async throws -> CommandResult? {
        // systemd sets it for a service's main process; what that starts
        // inherits it.
        let service = environment["SYSTEMD_EXEC_PID"] ?? ProcessInfo.processInfo.environment["SYSTEMD_EXEC_PID"]
        if service == String(getpid()) {
            // Without the last option, `${NAME}` in a link would become that
            // variable's value.
            let scope = ["systemd-run", "--user", "--scope", "--quiet", "--collect", "--expand-environment=no", "--"]
            do {
                let result = try await start(scope + argv, watch: watch, environment: environment)
                // 1 is also what systemd-run gives when it can't make a scope.
                if result?.status != 1 { return result }
            } catch {}
        }
        return try await start(argv, watch: watch, environment: environment)
    }

    private static func start(_ argv: [String], watch: TimeInterval,
                              environment: [String: String]) async throws -> CommandResult? {
        let process = try self.process(argv, environment: environment)
        return try await withCheckedThrowingContinuation { continuation in
            let queue = DispatchQueue(label: "vestal.launch")
            queue.async {
                let ended = Once<CommandResult?> { continuation.resume(returning: $0) }
                do {
                    try process.start(on: queue) { ended.call(CommandResult(status: $0, stdout: Data(), stderr: Data())) }
                } catch {
                    continuation.resume(throwing: CommandError.launchFailed(argv[0], "\(error)"))
                    return
                }
                queue.asyncAfter(deadline: .now() + watch) { ended.call(nil) }
            }
        }
    }

    /// A process for `argv`, not started: the program resolved, `~` expanded,
    /// `overrides` over this process's environment and stdio on /dev/null.
    static func process(_ argv: [String], environment overrides: [String: String] = [:]) throws -> Process {
        guard let name = argv.first else { throw CommandError.emptyArgv }
        var env = ProcessInfo.processInfo.environment
        for (key, value) in overrides { env[key] = value }
        env["PATH"] = searchPath(environment: env).joined(separator: ":")
        guard let executable = resolveExecutable(name, environment: env) else {
            throw CommandError.notFound(name)
        }
        let home = homeDirectory(environment: env)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = argv.dropFirst().map { expandTilde($0, home: home) }
        process.environment = env
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
    }

    /// The children `run` started that have not exited yet.
    public static var runningProcessIDs: [Int32] { RunningChildren.shared.pids }

    /// Sends SIGKILL to every child `run` started that is still running, at
    /// once, for when the app quits. Canceling a run sends SIGTERM and only
    /// a second later SIGKILL, from a queue that is gone by then if the
    /// process exits. Their runs end as usual, with the status of a killed
    /// process.
    public static func killRunningChildren() {
        for pid in RunningChildren.shared.pids { _ = kill(pid, SIGKILL) }
    }
}

/// Calls `body` the first time only. For one queue.
private final class Once<Value>: @unchecked Sendable {
    private var body: ((Value) -> Void)?

    init(_ body: @escaping (Value) -> Void) { self.body = body }

    func call(_ value: Value) {
        body?(value)
        body = nil
    }
}

extension Process {
    /// Runs it with no signal blocked: a child inherits the mask of the thread
    /// that starts it, and a Dispatch worker's blocks nearly all. `exited`
    /// gets the status on `queue`, once, as soon as the program itself has
    /// ended, even while something it started still runs.
    func start(on queue: DispatchQueue, exited: @escaping (Int32) -> Void) throws {
        let ended = Once(exited)
        // Holds the process until it has been reaped.
        terminationHandler = { _ in
            queue.async {
                ended.call(self.terminationStatus)
                self.terminationHandler = nil
                #if !canImport(Darwin)
                // swift-corelibs-foundation 6.3.3 keeps the Process (and its
                // pipes) alive until waitUntilExit() drops its run loop
                // source. The child is gone already, so it returns at once.
                self.waitUntilExit()
                #endif
            }
        }
        var none = sigset_t(), mask = sigset_t()
        sigemptyset(&none)
        pthread_sigmask(SIG_SETMASK, &none, &mask)
        defer { pthread_sigmask(SIG_SETMASK, &mask, nil) }
        do {
            try run()
        } catch {
            terminationHandler = nil
            throw error
        }
        #if !canImport(Darwin)
        // corelibs notices the exit on a socket that everything the child
        // starts inherits too, so its handler runs only once they are all
        // gone. This sees the exit itself and leaves the reaping to corelibs.
        let pid = processIdentifier
        Thread.detachNewThread {
            var info = siginfo_t()
            while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) != 0 {
                guard errno == EINTR else { return }  // reaped already
            }
            let status = info._sifields._sigchld.si_status
            queue.async { ended.call(status) }
        }
        #endif
    }
}

/// The pids of the children that are running, for `killRunningChildren`.
final class RunningChildren: @unchecked Sendable {
    static let shared = RunningChildren()

    private let lock = NSLock()
    private var running = Set<Int32>()

    var pids: [Int32] {
        lock.lock()
        defer { lock.unlock() }
        return running.sorted()
    }

    func insert(_ pid: Int32) {
        lock.lock()
        running.insert(pid)
        lock.unlock()
    }

    func remove(_ pid: Int32) {
        lock.lock()
        running.remove(pid)
        lock.unlock()
    }
}

// MARK: - One invocation

/// State for a single child process. Every mutable field is touched only on
/// `queue`; Process callbacks and cancellation hop onto it first.
private final class CommandExecution {
    /// Hard cap per stream; a runaway command can't eat all memory.
    private static let maxCapture = 32 * 1024 * 1024
    /// Time between SIGTERM and SIGKILL.
    private static let killGrace: TimeInterval = 1
    /// How long after the child's exit something it started may hold its
    /// output open before the run ends without it.
    private static let pipeGrace: TimeInterval = 0.25

    private let name: String
    private let timeout: TimeInterval
    /// Past this stdout fails the run (nil: `maxCapture`, kept quietly).
    private let maxStdout: Int?
    /// stderr past this is dropped.
    private let maxStderr: Int
    private let queue = DispatchQueue(label: "vestal.command")
    private let process: Process
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    /// With `input`: its write end stays open until the run finishes.
    private let stdinPipe: Pipe?
    private let input: Data?
    private let stopWhen: (@Sendable (Data) -> Bool)?

    private var stdoutData = Data()
    private var stderrData = Data()
    private var stdoutSource: DispatchSourceRead?
    private var stderrSource: DispatchSourceRead?
    private var timer: DispatchSourceTimer?
    private var stdoutOpen = true
    private var stderrOpen = true
    private var exitStatus: Int32?
    /// The child's, once it runs.
    private var pid: Int32 = 0
    private var continuation: CheckedContinuation<CommandResult, Error>?
    private var cancelled = false

    init(name: String, process: Process, timeout: TimeInterval, maxStdout: Int?, maxStderr: Int?,
         input: Data?, stopWhen: (@Sendable (Data) -> Bool)?) {
        self.name = name
        self.process = process
        self.timeout = timeout
        self.maxStdout = maxStdout
        self.maxStderr = min(maxStderr ?? Self.maxCapture, Self.maxCapture)
        self.input = input
        self.stopWhen = stopWhen
        stdinPipe = input == nil ? nil : Pipe()
        if let stdinPipe { process.standardInput = stdinPipe }
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
    }

    func start(_ continuation: CheckedContinuation<CommandResult, Error>) {
        queue.async { self.launch(continuation) }
    }

    func cancel() {
        queue.async {
            self.cancelled = true
            guard self.continuation != nil else { return }
            self.killChild()
            self.finish(.failure(CancellationError()))
        }
    }

    // MARK: Lifecycle (on `queue`)

    private func launch(_ continuation: CheckedContinuation<CommandResult, Error>) {
        if cancelled {
            continuation.resume(throwing: CancellationError())
            return
        }
        self.continuation = continuation

        // Written before the child exists, while this process holds the read
        // end too, so the write can't raise SIGPIPE; non-blocking, so input
        // that doesn't fit in the pipe's buffer fails the run instead of
        // blocking this queue.
        if let input, let stdinPipe, !input.isEmpty, !Self.writeAll(input, to: stdinPipe.fileHandleForWriting) {
            finish(.failure(CommandError.launchFailed(name, "its input (\(input.count) bytes) doesn't fit in a pipe")))
            return
        }
        do {
            // The handler holds `self` until the child exits.
            try process.start(on: queue) { self.childExited($0) }
        } catch {
            finish(.failure(CommandError.launchFailed(name, "\(error)")))
            return
        }
        pid = process.processIdentifier
        RunningChildren.shared.insert(pid)

        stdoutSource = makeReader(stdoutPipe.fileHandleForReading, isStdout: true)
        stderrSource = makeReader(stderrPipe.fileHandleForReading, isStdout: false)

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler { self.timedOut() }
        timer.resume()
        self.timer = timer
    }

    /// Writes all of `data` without blocking; false if the pipe is full.
    private static func writeAll(_ data: Data, to handle: FileHandle) -> Bool {
        let fd = handle.fileDescriptor
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        return data.withUnsafeBytes { buffer -> Bool in
            guard let base = buffer.baseAddress else { return true }
            var offset = 0
            while offset < buffer.count {
                let count = write(fd, base + offset, buffer.count - offset)
                if count > 0 { offset += count; continue }
                if count < 0 && errno == EINTR { continue }
                return false
            }
            return true
        }
    }

    private func makeReader(_ handle: FileHandle, isStdout: Bool) -> DispatchSourceRead {
        let fd = handle.fileDescriptor
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { self.drain(fd, isStdout: isStdout) }
        // The FileHandle owns the descriptor and closes it when released; keep
        // it alive until the source is fully canceled.
        source.setCancelHandler { withExtendedLifetime(handle) {} }
        source.resume()
        return source
    }

    private func drain(_ fd: Int32, isStdout: Bool) {
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                append(buffer[0..<count], isStdout: isStdout)
                continue
            }
            if count < 0 && errno == EINTR { continue }
            if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { return }
            // EOF (0) or a real read error: this stream is done.
            streamClosed(isStdout: isStdout)
            return
        }
    }

    private func append(_ bytes: ArraySlice<UInt8>, isStdout: Bool) {
        guard continuation != nil else { return }
        if isStdout {
            if let maxStdout, stdoutData.count + bytes.count > maxStdout {
                killChild()
                finish(.failure(CommandError.outputTooLarge(name, maxStdout)))
                return
            }
            guard stdoutData.count < Self.maxCapture else { return }
            stdoutData.append(contentsOf: bytes)
            if let stopWhen, stopWhen(stdoutData) {
                killChild()
                finish(.success(CommandResult(status: 0, stdout: stdoutData, stderr: stderrData)))
            }
        } else {
            let room = maxStderr - stderrData.count
            guard room > 0 else { return }
            stderrData.append(contentsOf: bytes.prefix(room))
        }
    }

    private func streamClosed(isStdout: Bool) {
        if isStdout {
            stdoutOpen = false
            stdoutSource?.cancel()
        } else {
            stderrOpen = false
            stderrSource?.cancel()
        }
        completeIfDone()
    }

    private func childExited(_ status: Int32) {
        exitStatus = status
        RunningChildren.shared.remove(pid)
        completeIfDone()
        guard continuation != nil else { return }
        queue.asyncAfter(deadline: .now() + Self.pipeGrace) {
            if self.stdoutOpen { self.drain(self.stdoutPipe.fileHandleForReading.fileDescriptor, isStdout: true) }
            if self.stderrOpen { self.drain(self.stderrPipe.fileHandleForReading.fileDescriptor, isStdout: false) }
            self.finish(.success(CommandResult(status: status, stdout: self.stdoutData, stderr: self.stderrData)))
        }
    }

    /// Success needs the exit status and, for `pipeGrace` after it, EOF on
    /// both pipes, so no trailing output is lost.
    private func completeIfDone() {
        guard let status = exitStatus, !stdoutOpen, !stderrOpen else { return }
        finish(.success(CommandResult(status: status, stdout: stdoutData, stderr: stderrData)))
    }

    private func timedOut() {
        // After the exit the run ends by itself, within `pipeGrace`.
        guard continuation != nil, exitStatus == nil else { return }
        killChild()
        finish(.failure(CommandError.timedOut(name, timeout)))
    }

    /// SIGTERM first, SIGKILL after `killGrace`.
    private func killChild() {
        guard exitStatus == nil, process.isRunning else { return }
        process.terminate()
        let pid = self.pid
        queue.asyncAfter(deadline: .now() + Self.killGrace) {
            if self.exitStatus == nil, self.process.isRunning { _ = kill(pid, SIGKILL) }
        }
    }

    private func finish(_ result: Result<CommandResult, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        timer?.cancel()
        timer = nil
        // Something the program left running may still write: it is read, and
        // dropped, until it ends, or a full pipe would stop it.
        if exitStatus == nil {
            stdoutSource?.cancel()
            stderrSource?.cancel()
        }
        if let stdinPipe { try? stdinPipe.fileHandleForWriting.close() }
        continuation.resume(with: result)
    }
}
