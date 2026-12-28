import Dispatch
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - IPC server
//
// The socket keeps the app single-instance: a second server finds the first
// one answering and fails with `.alreadyRunning`, and a socket file left
// behind by a crash accepts no connections, so it is removed and bound again.
// To make removing safe, a server holds an advisory lock on <socket>.lock
// from start() to stop(); only the holder may clear the path and bind, so two
// instances starting together can't both win, and a live but unresponsive one
// is never mistaken for a crashed one. The kernel drops the lock when the
// process dies, so it can't go stale. No pid files. The server also rebinds
// its socket if the file disappears (a temp cleaner, a stray rm) and touches
// both files now and then so age-based cleaners leave them alone.
//
// Only the owner's processes get in: the socket file is 0600, and both ends
// check the peer's uid (SO_PEERCRED on Linux, getpeereid on Darwin), which
// matters for the fallback in a shared temporary directory.
//
// The server never waits on a client. The listening socket and every
// connection are non-blocking and driven by Dispatch sources on one private
// serial queue, and every connection has a deadline, so a client that stops
// talking only holds its own descriptor until it times out. Only the handler
// runs on the caller's queue (default: main).
//
// `subscribe` is the one long-lived request:
// the connection stays open, has no deadline, and becomes a two-way stream
// of JSON lines handed to `subscriptionHandler` as an `IPCSubscription`.
// Its output is queued per connection and written as the client reads; a
// client that falls more than `streamBacklogLimit` bytes (4 MiB) behind is
// dropped rather than waited for, and should reconnect.

/// Called with each request and a `reply` to answer it. `reply` may be called
/// from any thread, later than the handler returns; only the first call counts.
public typealias IPCReply = @Sendable (IPCResponse) -> Void
public typealias IPCRequestHandler = (IPCRequest, @escaping IPCReply) -> Void

/// Listens on the socket and hands each command to `handler` on `queue`.
///
/// With `queue: .main` (the default) the handler runs on the main thread, so
/// the app can use `MainActor.assumeIsolated` in it. Lines that are not a
/// command are answered by the server itself and never reach the handler.
/// A reply is written before a later `stop()` runs (both are queued in
/// order), so `reply(.ok)` then `stop()` still answers a `quit`; a reply too
/// big for the socket buffer finishes in the background after `stop()`, so
/// don't exit the process right away after a big one. The reply is encoded
/// on the thread that calls `reply`.
///
/// Once started, the server keeps itself alive until `stop()`.
public final class IPCServer: @unchecked Sendable {
    /// Where it listens: the first usable of the `paths` it was given. Read
    /// it after `start()`.
    public private(set) var path: String
    private let paths: [String]

    private let handlerQueue: DispatchQueue
    private let handler: IPCRequestHandler
    private let ioTimeout: TimeInterval
    private let replyTimeout: TimeInterval?
    private let maxRequestLength: Int
    private let maintenanceInterval: TimeInterval

    /// Everything below is touched only on `queue`.
    private let queue = DispatchQueue(label: "vestal.ipc", qos: .userInitiated)
    private var acceptSource: DispatchSourceRead?
    private var acceptPaused = false
    private var maintenanceTimer: DispatchSourceTimer?
    private var boundFile: FileIdentity?
    private var lockFD: Int32 = -1
    private var connections: [Int: IPCConnection] = [:]
    private var nextConnectionID = 0

    /// Guards the two below, which other threads read: the handler queue
    /// (main) never waits for the server's queue.
    private let stateLock = NSLock()
    /// Connections whose command is on its way to the handler.
    private var awaitingHandler: Set<Int> = []
    private var lostOwnershipHandler: (() -> Void)?
    private var subscribeHandler: ((IPCRequest, IPCSubscription) -> Void)?

    /// A subscriber this far behind (unsent bytes) is dropped. Set
    /// it before `start()`.
    public var streamBacklogLimit = 4 * 1024 * 1024

    /// The user whose processes and files count as ours; a test sets another.
    var ownUID = geteuid()

    /// More than this many requests at once, or this many subscribers, are
    /// told the server is busy. Subscribers, which stay, never keep commands out.
    private static let maxConnections = 32
    private static let busyLine = [UInt8](IPCResponse.failure("busy: too many connections").jsonLine())
    /// Generous: on Darwin a full accept queue refuses connections, so
    /// clients would think vestal isn't running. The queue is drained on
    /// `queue`, so a busy main thread doesn't fill it.
    private static let backlog = SOMAXCONN

    /// Listens on the first of `paths` it can use (the others are fallbacks)
    /// and refuses to start if an instance of ours answers on any of them.
    /// The default is `IPC.candidateSocketPaths()`.
    ///
    /// - Parameters:
    ///   - queue: where `handler` (and `onLostOwnership`) runs.
    ///   - ioTimeout: how long a client gets to send its request line, and
    ///     to take its reply.
    ///   - replyTimeout: how long the handler gets to reply, for tests; nil:
    ///     the request's own `replyTimeout`. Past it the client is told the
    ///     app timed out and a late reply is dropped.
    ///   - maxRequestLength: longer request lines are refused, in bytes.
    ///   - maintenanceInterval: how often the socket and lock files are
    ///     checked (and restored if they went missing) and their timestamps
    ///     refreshed.
    public init(
        paths: [String] = IPC.candidateSocketPaths(),
        queue: DispatchQueue = .main,
        ioTimeout: TimeInterval = 2,
        replyTimeout: TimeInterval? = nil,
        maxRequestLength: Int = 16_384,
        maintenanceInterval: TimeInterval = 60,
        handler: @escaping IPCRequestHandler
    ) {
        self.paths = paths.isEmpty ? [IPC.defaultSocketPath()] : paths
        self.path = self.paths[0]
        self.handlerQueue = queue
        self.ioTimeout = IPC.clampTimeout(ioTimeout, minimum: 0.01, fallback: 2)
        self.replyTimeout = replyTimeout
        self.maxRequestLength = max(1, maxRequestLength)
        self.maintenanceInterval = IPC.clampTimeout(maintenanceInterval, minimum: 0.05, fallback: 60)
        self.handler = handler
    }

    /// Called on the handler queue if another instance of ours has taken the
    /// socket path over (someone deleted both files and started a second
    /// instance). The server has stopped by then; the app should quit.
    public var onLostOwnership: (() -> Void)? {
        get { stateLock.withLock { lostOwnershipHandler } }
        set { stateLock.withLock { lostOwnershipHandler = newValue } }
    }

    /// Called on the handler queue with each `subscribe` request and its
    /// open stream. Without one, `subscribe` is answered with an error. The
    /// handler queue must be serial (main is): the stream's client lines are
    /// delivered on it after this call.
    public var subscriptionHandler: ((IPCRequest, IPCSubscription) -> Void)? {
        get { stateLock.withLock { subscribeHandler } }
        set { stateLock.withLock { subscribeHandler = newValue } }
    }

    /// Binds and starts accepting. Throws `IPCError.alreadyRunning` if
    /// another instance holds the lock or answers on one of the paths, and
    /// removes a stale socket file first. If a path can't be used (its
    /// directory is missing, it is too long, ...), the next one is tried;
    /// when none works, the first one's error is thrown. Calling it while
    /// running does nothing.
    public func start() throws {
        try queue.sync {
            guard acceptSource == nil else { return }
            defer { if acceptSource == nil { path = paths[0] } }
            var firstError: Error?
            for candidate in paths {
                do {
                    try start(on: candidate, checking: paths.filter { $0 != candidate })
                    return
                } catch {
                    if case .alreadyRunning? = error as? IPCError { throw error }
                    if firstError == nil { firstError = error }
                }
            }
            throw firstError ?? IPCError.notRunning(path: paths[0])
        }
    }

    /// Stops accepting and removes the socket file if it is still the one
    /// this server bound (a newer instance may have replaced it). Hangs up on
    /// clients that are still sending or waiting for the handler (commands
    /// not yet handed to it are dropped); replies already being written
    /// finish in the background. Idempotent; callable from any thread, the
    /// handler included.
    public func stop() {
        queue.sync {
            guard acceptSource != nil else { return }
            removeOwnSocketFile()
            shutDown()
        }
    }

    /// Runs the periodic check now: restores the socket and lock files if
    /// they went missing (see `maintenanceInterval`). Handy after the machine
    /// wakes from sleep, when temp cleaners may have run.
    public func checkSocket() {
        queue.sync { maintain() }
    }

    // MARK: Binding (on `queue`)

    private func start(on candidate: String, checking others: [String]) throws {
        let address = try SocketAddress(candidate)  // before creating anything
        path = candidate
        let lock = try acquireLock()
        let fd: Int32
        do {
            for other in others where IPCClient.isRunning(path: other) {
                throw IPCError.alreadyRunning(path: other)
            }
            fd = try claimSocket(address)
        } catch {
            _ = close(lock)
            throw error
        }
        lockFD = lock
        installListener(fd)

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { self.maintain() }
        timer.schedule(deadline: .now() + maintenanceInterval, repeating: maintenanceInterval,
                       leeway: .milliseconds(Int(maintenanceInterval * 100)))
        maintenanceTimer = timer
        timer.resume()
    }

    private var lockPath: String { path + ".lock" }

    /// Locks <path>.lock (never deleted: deleting a lock file races). Fails
    /// with `.alreadyRunning` while another instance holds it.
    private func acquireLock() throws -> Int32 {
        let fd = open(lockPath, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw IPCError.system(call: "open(\(lockPath))", errno: errno) }
        // In a shared temporary directory someone else could have made it,
        // or could hold it open to lock it themselves.
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == ownUID,
              info.st_nlink == 1, fchmod(fd, 0o600) == 0
        else {
            _ = close(fd)
            throw IPCError.pathUnusable(path: lockPath, reason: "the lock file there is not ours")
        }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            if code == EINTR { continue }
            _ = close(fd)
            if code == EWOULDBLOCK { throw IPCError.alreadyRunning(path: path) }
            throw IPCError.system(call: "flock(\(lockPath))", errno: code)
        }
        return fd
    }

    private func claimSocket(_ address: SocketAddress) throws -> Int32 {
        // Normally one round. bind() fails with EADDRINUSE only if something
        // appeared at the path after the stale check; then look again.
        for _ in 0..<3 {
            try removeStaleSocket(address)
            let fd = Posix.makeStreamSocket()
            guard fd >= 0 else { throw IPCError.system(call: "socket", errno: errno) }
            #if !canImport(Darwin)
            // Linux creates the socket file with the socket's own mode (minus
            // the umask), so it is never connectable by others, not even
            // between bind() and the chmod below. Darwin ignores this.
            _ = fchmod(fd, 0o600)
            #endif
            if address.withSockaddr({ bind(fd, $0, $1) }) == 0 {
                // Best effort: the peer check on accept is what keeps others
                // out, and the usual directories are private anyway.
                _ = chmod(path, 0o600)
                guard listen(fd, Self.backlog) == 0 else {
                    let code = errno
                    _ = close(fd)
                    _ = unlink(path)
                    throw IPCError.system(call: "listen(\(path))", errno: code)
                }
                return fd
            }
            let code = errno
            _ = close(fd)
            guard code == EADDRINUSE else { throw IPCError.system(call: "bind(\(path))", errno: code) }
        }
        throw IPCError.pathUnusable(path: path, reason: "a socket keeps reappearing there")
    }

    /// Returns if the path is free or held a stale socket (now removed);
    /// throws `.alreadyRunning` if a server of ours answers there. Runs under
    /// the lock, so no other instance can be starting up on this path.
    private func removeStaleSocket(_ address: SocketAddress) throws {
        guard let existing = FileIdentity(path: path) else { return }
        guard existing.isSocket else {
            throw IPCError.pathUnusable(path: path, reason: "a file that is not a socket is in the way")
        }
        guard existing.owner == ownUID else {
            throw IPCError.pathUnusable(path: path, reason: "the socket there belongs to uid \(existing.owner)")
        }
        switch Posix.probe(address) {
        case .alive:
            throw IPCError.alreadyRunning(path: path)
        case .foreign(let uid):
            throw IPCError.pathUnusable(path: path, reason: "a server of uid \(uid) listens there")
        case .absent:
            return
        case .failed(let code):
            throw IPCError.system(call: "connect(\(path))", errno: code)
        case .refused:
            // Stale: nothing listens, and a live instance would hold the lock.
            if let current = FileIdentity(path: path), current.isSameFile(as: existing) {
                _ = unlink(path)
            }
        }
    }

    /// Accepts on `fd` from now on, in place of any previous listener.
    private func installListener(_ fd: Int32) {
        cancelListener()
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { self.acceptConnections(fd) }
        source.setCancelHandler { _ = close(fd) }
        acceptSource = source
        boundFile = FileIdentity(path: path)
        source.resume()
    }

    private func cancelListener() {
        guard let source = acceptSource else { return }
        if acceptPaused {
            acceptPaused = false
            source.resume()  // a suspended source never runs its cancel handler
        }
        source.cancel()  // closes the listening socket
        acceptSource = nil
    }

    /// Everything `stop()` does except removing the socket file.
    private func shutDown() {
        maintenanceTimer?.cancel()
        maintenanceTimer = nil
        boundFile = nil
        cancelListener()
        for connection in Array(connections.values) where connection.phase != .writing {
            finish(connection)
        }
        _ = close(lockFD)  // releases the lock
        lockFD = -1
    }

    /// Keeps the instance reachable and the only one: takes the lock file
    /// again and binds the socket again if either is gone or was replaced
    /// (this server holds the lock, so the path is its to take), and
    /// otherwise refreshes their timestamps, since temp cleaners go by age.
    /// It steps down only when another instance of ours answers on the path.
    /// Anything else (a contended lock, a failed bind) is retried next time.
    private func maintain() {
        guard acceptSource != nil else { return }
        let socketIsOurs = ownsSocketFile()
        if !lockFileIsOurs() {
            if let lock = try? acquireLock() {
                _ = close(lockFD)
                lockFD = lock
            } else {
                // Someone else holds the new lock file. If our socket is still
                // in place, that is an instance starting up that will find us
                // and give up; if another server of ours answers, it won.
                if !socketIsOurs && IPCClient.isRunning(path: path) { abandon() }
                return
            }
        }
        if socketIsOurs {
            _ = utimes(path, nil)
            _ = utimes(lockPath, nil)
            return
        }
        do {
            installListener(try claimSocket(SocketAddress(path)))
        } catch IPCError.alreadyRunning {
            abandon()
        } catch {
            return
        }
    }

    /// Whether the file at `path` is the socket this server bound.
    private func ownsSocketFile() -> Bool {
        guard let bound = boundFile, let current = FileIdentity(path: path) else { return false }
        return current.isSameFile(as: bound)
    }

    private func removeOwnSocketFile() {
        if ownsSocketFile() { _ = unlink(path) }
    }

    /// Whether <path>.lock is still the file this server has locked.
    private func lockFileIsOurs() -> Bool {
        guard let held = FileIdentity(fd: lockFD), let there = FileIdentity(path: lockPath) else { return false }
        return held.isSameFile(as: there)
    }

    /// Another instance owns the path now: stop, and tell the app.
    private func abandon() {
        removeOwnSocketFile()
        shutDown()
        if let callback = onLostOwnership { handlerQueue.async { callback() } }
    }

    // MARK: Connections (on `queue`)

    private func acceptConnections(_ listener: Int32) {
        guard acceptSource != nil else { return }
        while true {
            let fd = accept(listener, nil, nil)
            if fd < 0 {
                switch errno {
                case EINTR, ECONNABORTED:
                    continue
                case EMFILE, ENFILE, ENOBUFS, ENOMEM:
                    // The connection stays queued, so the source would fire
                    // again at once. Back off instead of spinning.
                    pauseAccepting()
                    return
                default:
                    return  // EAGAIN: drained
                }
            }
            Posix.configure(fd)
            // Only our own user's processes (strangers get no answer at all).
            guard Posix.peerUID(fd) == ownUID else {
                _ = close(fd)
                continue
            }
            guard connections.values.lazy.filter({ $0.phase != .streaming }).count < Self.maxConnections else {
                // Best effort: one short line always fits a fresh socket's buffer.
                var sent = 0
                _ = Posix.sendAll(fd, Self.busyLine, from: &sent)
                _ = close(fd)
                continue
            }
            startConnection(fd)
        }
    }

    private func pauseAccepting() {
        guard let source = acceptSource, !acceptPaused else { return }
        acceptPaused = true
        source.suspend()
        queue.asyncAfter(deadline: .now() + 0.25) {
            // Touches whatever source is current: stop() and installListener
            // clear the flag, and resuming a newer paused source early is
            // harmless.
            guard self.acceptPaused else { return }
            self.acceptPaused = false
            self.acceptSource?.resume()
        }
    }

    private func startConnection(_ fd: Int32) {
        let connection = IPCConnection(id: nextConnectionID, fd: fd)
        nextConnectionID += 1
        connections[connection.id] = connection

        connection.reader = source(of: connection) { self.readInput(connection) }

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { self.deadlinePassed(connection) }
        timer.schedule(deadline: .now() + ioTimeout)
        connection.timer = timer

        timer.resume()
    }

    private func readInput(_ connection: IPCConnection) {
        while connection.isReading {
            let count = Posix.receive(connection.fd, into: &connection.input)
            switch count {
            case -EAGAIN:
                return
            case 0:
                // EOF. A connect-and-hang-up (an instance probing for a live
                // server) sends nothing; a last line without its newline
                // still counts.
                if !connection.input.isEmpty {
                    connection.input.append(UInt8(ascii: "\n"))
                    takeLines(connection)
                }
                if connection.isReading { finish(connection) }
            case ..<0:
                finish(connection)
            default:
                takeLines(connection)
            }
        }
    }

    /// Takes the complete lines out of the input: the request, then what a
    /// subscriber sends.
    private func takeLines(_ connection: IPCConnection) {
        while connection.isReading, let newline = connection.input.firstIndex(of: UInt8(ascii: "\n")) {
            guard newline <= maxRequestLength else { return lineTooLong(connection) }
            let line = String(decoding: connection.input[..<newline], as: UTF8.self)
            connection.input.removeSubrange(...newline)
            if let subscription = connection.subscription {
                deliver(line, to: subscription, of: connection)
            } else {
                received(connection, line: line)
            }
        }
        if connection.isReading, connection.input.count > maxRequestLength { lineTooLong(connection) }
    }

    private func lineTooLong(_ connection: IPCConnection) {
        guard connection.phase == .streaming else {
            return respond(connection, .failure("request too long (limit \(maxRequestLength) bytes)"))
        }
        // Nothing sensible can follow a runaway line.
        vestalLog("subscriber \(connection.id) sent a line over \(maxRequestLength) bytes: dropped")
        finish(connection)
    }

    private func received(_ connection: IPCConnection, line: String) {
        let request: IPCRequest
        switch IPCRequest.parse(line) {
        case .success(let parsed):
            request = parsed
        case .failure(let error):
            respond(connection, .failure(error.message))
            return
        }
        if request.command == .subscribe {
            guard let handler = subscriptionHandler else {
                respond(connection, .failure("this instance can't stream the render model (subscribe)"))
                return
            }
            guard connections.values.lazy.filter({ $0.phase == .streaming }).count < Self.maxConnections else {
                return respond(connection, .failure("busy: too many subscribers"))
            }
            return startStreaming(connection, request: request, handler: handler)
        }
        stopReading(connection)
        connection.phase = .handling
        connection.timer?.schedule(deadline: .now() + (replyTimeout ?? request.replyTimeout))
        let id = connection.id
        setAwaitingHandler(id, true)
        handlerQueue.async {
            // Skip commands whose client is gone: it timed out (and was told
            // so) or the server stopped. A late toggle would only surprise.
            guard self.isAwaitingHandler(id) else { return }
            self.handler(request) { response in
                // Encode on the replying thread; a big status reply must not
                // hold up the queue that serves everyone else.
                let line = [UInt8](response.jsonLine())
                self.queue.async { self.replied(line, to: id) }
            }
        }
    }

    private func replied(_ line: [UInt8], to id: Int) {
        // Late, repeated, or after stop(): ignored.
        guard let connection = connections[id], connection.phase == .handling else { return }
        respond(connection, line: line)
    }

    private func respond(_ connection: IPCConnection, _ response: IPCResponse) {
        respond(connection, line: [UInt8](response.jsonLine()))
    }

    private func respond(_ connection: IPCConnection, line: [UInt8]) {
        guard connection.phase != .closed else { return }
        stopReading(connection)
        setAwaitingHandler(connection.id, false)
        connection.phase = .writing
        connection.output = line
        connection.written = 0
        connection.timer?.schedule(deadline: .now() + ioTimeout)
        flush(connection)
    }

    /// Writes what is queued. What the socket doesn't take (its buffer is
    /// small for unix sockets on macOS) goes when the client has read some.
    private func flush(_ connection: IPCConnection) {
        guard connection.phase == .writing || connection.phase == .streaming else { return }
        let code = Posix.sendAll(connection.fd, connection.output, from: &connection.written)
        if code == EAGAIN {
            guard connection.writer == nil else { return }
            connection.writer = source(of: connection, writing: true) { self.flush(connection) }
            return
        }
        // Another code: the client left.
        guard code == 0, connection.phase == .streaming, !connection.closeWhenFlushed else { return finish(connection) }
        connection.output = []
        connection.written = 0
        connection.writer?.cancel()  // it would fire constantly
        connection.writer = nil
    }

    private func deadlinePassed(_ connection: IPCConnection) {
        switch connection.phase {
        case .reading:
            respond(connection, .failure("timed out waiting for a request"))
        case .handling:
            respond(connection, IPCResponse(ok: false, error: "timed out waiting for vestal to reply",
                                            code: IPCResponse.timedOut))
        case .writing, .closed:
            finish(connection)
        case .streaming:
            break  // no deadline once subscribed
        }
    }

    private func stopReading(_ connection: IPCConnection) {
        connection.reader?.cancel()
        connection.reader = nil
    }

    /// Hangs up. The descriptor is closed once no source watches it any more.
    private func finish(_ connection: IPCConnection) {
        guard connection.phase != .closed else { return }
        let wasStreaming = connection.phase == .streaming
        connection.phase = .closed
        connections[connection.id] = nil
        setAwaitingHandler(connection.id, false)
        connection.timer?.cancel()
        connection.timer = nil
        connection.reader?.cancel()
        connection.reader = nil
        connection.writer?.cancel()
        connection.writer = nil
        closeIfDone(connection)
        if wasStreaming, let subscription = connection.subscription {
            connection.subscription = nil
            connection.output = []
            subscription.markClosed()
            handlerQueue.async { subscription.closed() }
        }
    }

    // MARK: Streams (on `queue`)

    /// `subscribe`: the connection stays open with no deadline. Lines the
    /// client sends (after the request) go to the subscription's `onMessage`
    /// on the handler queue; `send` queues output.
    private func startStreaming(_ connection: IPCConnection, request: IPCRequest,
                                handler: @escaping (IPCRequest, IPCSubscription) -> Void) {
        connection.phase = .streaming
        connection.timer?.cancel()
        connection.timer = nil
        let id = connection.id
        let subscription = IPCSubscription(
            send: { [weak self] bytes in self?.queue.async { self?.enqueue(bytes, to: id) } },
            close: { [weak self] in self?.queue.async { self?.closeStream(id) } })
        connection.subscription = subscription
        handlerQueue.async { handler(request, subscription) }
    }

    /// A subscriber with this many lines not yet handled is dropped: input
    /// is bounded like output, so a client can't queue unlimited work.
    static let maxPendingLines = 256

    private func deliver(_ line: String, to subscription: IPCSubscription, of connection: IPCConnection) {
        let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard connection.pendingLines < Self.maxPendingLines else {
            vestalLog("subscriber \(connection.id) sent more than \(Self.maxPendingLines) lines ahead of vestal: dropped")
            return finish(connection)
        }
        connection.pendingLines += 1
        handlerQueue.async {
            subscription.received(text)
            self.queue.async { connection.pendingLines -= 1 }
        }
    }

    /// Queues `bytes` (one or more whole lines) for the client. A client
    /// more than `streamBacklogLimit` behind is dropped.
    private func enqueue(_ bytes: [UInt8], to id: Int) {
        guard let connection = connections[id], connection.phase == .streaming, !connection.closeWhenFlushed else { return }
        if connection.written > 0 {
            connection.output.removeFirst(connection.written)
            connection.written = 0
        }
        guard connection.output.count + bytes.count <= streamBacklogLimit else {
            vestalLog("subscriber \(id) is more than \(streamBacklogLimit) bytes behind: dropped")
            finish(connection)
            return
        }
        connection.output += bytes
        flush(connection)
    }

    /// The subscription asked to close: after what is queued is written.
    private func closeStream(_ id: Int) {
        guard let connection = connections[id], connection.phase == .streaming else { return }
        connection.closeWhenFlushed = true
        flush(connection)
    }

    /// Watches a connection's descriptor, and counts the sources that do: it
    /// must not be closed (and its number reused) while one still watches it;
    /// cancellation completes in the cancel handler.
    private func source(of connection: IPCConnection, writing: Bool = false,
                        ready: @escaping () -> Void) -> DispatchSourceProtocol {
        connection.openSources += 1
        return descriptorSource(connection.fd, writing: writing, queue: queue, ready: ready) {
            connection.openSources -= 1
            self.closeIfDone(connection)
        }
    }

    private func closeIfDone(_ connection: IPCConnection) {
        guard connection.phase == .closed, connection.openSources == 0, !connection.fdClosed else { return }
        connection.fdClosed = true
        _ = close(connection.fd)
    }

    private func setAwaitingHandler(_ id: Int, _ awaiting: Bool) {
        stateLock.withLock {
            if awaiting { _ = awaitingHandler.insert(id) } else { _ = awaitingHandler.remove(id) }
        }
    }

    private func isAwaitingHandler(_ id: Int) -> Bool {
        stateLock.withLock { awaitingHandler.contains(id) }
    }
}

/// One client connection's state. Touched only on the server's queue.
private final class IPCConnection: @unchecked Sendable {
    /// `streaming`: a `subscribe` connection (reads and writes at once).
    enum Phase { case reading, handling, writing, streaming, closed }

    let id: Int
    let fd: Int32
    var phase = Phase.reading
    var input: [UInt8] = []
    var output: [UInt8] = []
    var written = 0
    var reader: DispatchSourceProtocol?
    var writer: DispatchSourceProtocol?
    var timer: DispatchSourceTimer?
    var openSources = 0
    var fdClosed = false
    var subscription: IPCSubscription?
    var closeWhenFlushed = false
    /// Client lines handed to the handler queue and not yet handled.
    var pendingLines = 0

    var isReading: Bool { phase == .reading || phase == .streaming }

    init(id: Int, fd: Int32) {
        self.id = id
        self.fd = fd
    }
}

/// One `subscribe` connection, as the subscription handler sees it.
/// `send` queues lines for the client and never blocks; `close` hangs up
/// once they are written. `onMessage` gets each line the client sends and
/// `onClosed` runs once when the connection ends (either side, or dropped
/// for falling behind). Both run on the server's handler queue; set them in
/// the subscription handler, before it returns.
public final class IPCSubscription: @unchecked Sendable {
    private let sendBytes: ([UInt8]) -> Void
    private let closeStream: () -> Void
    private let lock = NSLock()
    private var isClosedValue = false
    private var messageHandler: ((String) -> Void)?
    private var closeHandler: (() -> Void)?

    init(send: @escaping ([UInt8]) -> Void, close: @escaping () -> Void) {
        sendBytes = send
        closeStream = close
    }

    /// A subscription not attached to a socket, for tests of what uses one:
    /// `send` hands each line (without its newline) to `sent`, and `close`
    /// calls `closed`.
    public convenience init(sent: @escaping (String) -> Void, closed: @escaping () -> Void = {}) {
        self.init(send: { bytes in
            for line in String(decoding: bytes, as: UTF8.self).split(separator: "\n") { sent(String(line)) }
        }, close: closed)
    }

    public var onMessage: ((String) -> Void)? {
        get { lock.withLock { messageHandler } }
        set { lock.withLock { messageHandler = newValue } }
    }

    public var onClosed: (() -> Void)? {
        get { lock.withLock { closeHandler } }
        set { lock.withLock { closeHandler = newValue } }
    }

    /// Whether the connection has ended.
    public var isClosed: Bool { lock.withLock { isClosedValue } }

    /// Queues one line; the newline is added.
    public func send(line: String) {
        var bytes = [UInt8](line.utf8)
        bytes.append(UInt8(ascii: "\n"))
        send(bytes)
    }

    /// Queues raw bytes: whole lines, each ending in a newline.
    public func send(_ bytes: [UInt8]) {
        guard !isClosed else { return }
        sendBytes(bytes)
    }

    /// Hangs up after the queued lines are written.
    public func close() {
        guard !isClosed else { return }
        closeStream()
    }

    func markClosed() {
        lock.withLock { isClosedValue = true }
    }

    /// For the server (and tests): a line from the client.
    public func received(_ line: String) {
        onMessage?(line)
    }

    /// For the server (and tests): the connection ended.
    public func closed() {
        markClosed()
        let handler = lock.withLock {
            defer { (closeHandler, messageHandler) = (nil, nil) }
            return closeHandler
        }
        handler?()
    }
}
