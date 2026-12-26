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
// cancellation) the child gets SIGTERM, then SIGKILL a second later.
//
// Portable: Foundation + Dispatch only. Nothing here blocks a thread; all the
// bookkeeping runs on one private serial queue per invocation.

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
        guard let name = argv.first else { throw CommandError.emptyArgv }
        var env = ProcessInfo.processInfo.environment
        for (key, value) in overrides { env[key] = value }
        env["PATH"] = searchPath(environment: env).joined(separator: ":")
        guard let executable = resolveExecutable(name, environment: env) else {
            throw CommandError.notFound(name)
        }
        let home = homeDirectory(environment: env)

        let execution = CommandExecution(
            name: name,
            executable: executable,
            arguments: argv.dropFirst().map { expandTilde($0, home: home) },
            environment: env,
            timeout: timeout,
            maxStdout: maxStdout,
            maxStderr: maxStderr,
            input: input,
            stopWhen: stopWhen,
            currentDirectory: currentDirectory
        )
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                execution.start(continuation)
            }
        } onCancel: {
            execution.cancel()
        }
    }

    /// The children `run` started that have not exited yet.
    public static var runningProcessIDs: [Int32] { RunningChildren.shared.pids }

    /// Sends SIGKILL to every child `run` started that is still running, at
    /// once, for when the app quits. Canceling a run sends SIGTERM and only
    /// a second later SIGKILL, from a queue that is gone by then if the
    /// process exits; and a child that inherited a blocked SIGTERM (see
    /// `killChild`) would outlive the app. Their runs end as usual, with
    /// the status of a killed process.
    public static func killRunningChildren() {
        for pid in RunningChildren.shared.pids { _ = kill(pid, SIGKILL) }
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

    private let name: String
    private let timeout: TimeInterval
    /// Past this stdout fails the run (nil: `maxCapture`, kept quietly).
    private let maxStdout: Int?
    /// stderr past this is dropped.
    private let maxStderr: Int
    private let queue = DispatchQueue(label: "vestal.command")
    private let process = Process()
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

    init(name: String, executable: String, arguments: [String],
         environment: [String: String], timeout: TimeInterval, maxStdout: Int?, maxStderr: Int?,
         input: Data?, stopWhen: (@Sendable (Data) -> Bool)?, currentDirectory: String?) {
        self.name = name
        self.timeout = timeout
        self.maxStdout = maxStdout
        self.maxStderr = min(maxStderr ?? Self.maxCapture, Self.maxCapture)
        self.input = input
        self.stopWhen = stopWhen
        stdinPipe = input == nil ? nil : Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        if let currentDirectory { process.currentDirectoryURL = URL(fileURLWithPath: currentDirectory, isDirectory: true) }
        if let stdinPipe {
            process.standardInput = stdinPipe
        } else {
            process.standardInput = FileHandle.nullDevice
        }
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

        // The handler holds `self` until the child exits, which also keeps the
        // pipes open for the read sources below.
        process.terminationHandler = { process in
            let status = process.terminationStatus
            self.queue.async { self.childExited(status) }
        }
        // Written before the child exists, while this process holds the read
        // end too, so the write can't raise SIGPIPE; non-blocking, so input
        // that doesn't fit in the pipe's buffer fails the run instead of
        // blocking this queue.
        if let input, let stdinPipe, !input.isEmpty, !Self.writeAll(input, to: stdinPipe.fileHandleForWriting) {
            finish(.failure(CommandError.launchFailed(name, "its input (\(input.count) bytes) doesn't fit in a pipe")))
            return
        }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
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
        if isStdout {
            if let maxStdout, stdoutData.count + bytes.count > maxStdout {
                guard continuation != nil else { return }
                killChild()
                finish(.failure(CommandError.outputTooLarge(name, maxStdout)))
                return
            }
            guard stdoutData.count < Self.maxCapture else { return }
            stdoutData.append(contentsOf: bytes)
            if let stopWhen, continuation != nil, stopWhen(stdoutData) {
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
        process.terminationHandler = nil
        #if !canImport(Darwin)
        // swift-corelibs-foundation 6.3.3 keeps the Process (and with it both
        // pipes) alive until waitUntilExit() drops its run loop source, so
        // skipping this leaks two fds per run. The child is gone already, so
        // it returns at once.
        process.waitUntilExit()
        #endif
        completeIfDone()
    }

    /// Success needs both the exit status and EOF on both pipes, so no
    /// trailing output is lost.
    private func completeIfDone() {
        guard let status = exitStatus, !stdoutOpen, !stderrOpen else { return }
        finish(.success(CommandResult(status: status, stdout: stdoutData, stderr: stderrData)))
    }

    private func timedOut() {
        guard continuation != nil else { return }
        if let status = exitStatus {
            // The child exited but something it spawned still holds the pipes
            // open. Return what we have rather than wait for the grandchild.
            // Darwin only in practice: corelibs Foundation (Linux) notices the
            // exit through a socketpair the child's descendants inherit too,
            // so there the exit status only arrives once they are all gone,
            // and this case ends up as a timeout instead.
            finish(.success(CommandResult(status: status, stdout: stdoutData, stderr: stderrData)))
            return
        }
        killChild()
        finish(.failure(CommandError.timedOut(name, timeout)))
    }

    /// SIGTERM first, SIGKILL after `killGrace`. On Linux the SIGKILL often
    /// does the work: a child spawned from a Dispatch worker thread inherits
    /// that thread's signal mask, which blocks SIGTERM.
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
        stdoutSource?.cancel()
        stderrSource?.cancel()
        if let stdinPipe { try? stdinPipe.fileHandleForWriting.close() }
        continuation.resume(with: result)
    }
}
