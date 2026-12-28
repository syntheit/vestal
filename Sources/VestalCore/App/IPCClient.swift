import Dispatch
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Synchronous (the CLI has nothing else to do) and bounded by a timeout.
public enum IPCClient {
    /// The longest reply accepted. A status reply is a few KB.
    private static let maxReplyLength = 16 * 1024 * 1024

    /// Sends `command` to the first of `paths` where an instance of ours
    /// listens, and waits for the reply. The default is
    /// `IPC.candidateSocketPaths()`.
    ///
    /// Throws `.notRunning` if none listens (when no path gets through, the
    /// first path's error is thrown, which is `.notRunning` unless that path
    /// itself is unusable), `.timedOut` if the reply doesn't arrive within
    /// `timeout` seconds (connecting included; nil: what the request may take), `.closed` if the instance
    /// hangs up without one, and `.badResponse` if it can't be decoded.
    public static func send(
        _ command: IPCCommand,
        paths: [String] = IPC.candidateSocketPaths(),
        timeout: TimeInterval? = nil
    ) throws -> IPCResponse {
        try send(IPCRequest(command), paths: paths, timeout: timeout)
    }

    /// Sends `request`; see `send(_:paths:timeout:)` for a command.
    public static func send(
        _ request: IPCRequest,
        paths: [String] = IPC.candidateSocketPaths(),
        timeout: TimeInterval? = nil
    ) throws -> IPCResponse {
        let seconds = IPC.clampTimeout(timeout ?? request.replyTimeout + 1, minimum: 0, fallback: 5)
        let deadline = DispatchTime.now() + seconds
        let stream = try openStream(request, paths: paths, until: deadline, timeout: seconds)
        let reply = try stream.nextLine(until: deadline, timeout: seconds, limit: maxReplyLength)
        do {
            return try IPCResponse(jsonLine: Data(reply))
        } catch {
            throw IPCError.badResponse(String(decoding: reply.prefix(200), as: UTF8.self))
        }
    }

    /// Whether a server of ours accepts connections on one of `paths`. It
    /// sees a client that hangs up without a request, which it ignores.
    public static func isRunning(paths: [String] = IPC.candidateSocketPaths()) -> Bool {
        paths.contains { isRunning(path: $0) }
    }

    public static func isRunning(path: String) -> Bool {
        guard let address = try? SocketAddress(path) else { return false }
        return Posix.probe(address) == .alive
    }

    /// A connected socket to a server of ours on `path`.
    static func openConnection(to path: String, until deadline: DispatchTime,
                               timeout: TimeInterval, ownUID: uid_t = geteuid()) throws -> Int32 {
        let address = try SocketAddress(path)
        let fd = Posix.makeStreamSocket()
        guard fd >= 0 else { throw IPCError.system(call: "socket", errno: errno) }
        do {
            // For unix sockets this completes at once, except on Linux when
            // the server's accept queue is full (EAGAIN): retry until the
            // deadline.
            connecting: while address.withSockaddr({ connect(fd, $0, $1) }) != 0 {
                let code = errno
                switch code {
                case EISCONN:
                    break connecting
                case ENOENT, ECONNREFUSED:
                    throw IPCError.notRunning(path: path)
                case EAGAIN:
                    guard DispatchTime.now() < deadline else { throw IPCError.timedOut(seconds: timeout) }
                    usleep(10_000)
                case EINPROGRESS, EALREADY, EINTR:
                    try Posix.waitUntilReady(fd, for: POLLOUT, until: deadline, timeout: timeout)
                    let pending = Posix.socketError(fd)
                    if pending == 0 { break connecting }
                    if pending == ECONNREFUSED || pending == ENOENT { throw IPCError.notRunning(path: path) }
                    throw IPCError.system(call: "connect(\(path))", errno: pending)
                default:
                    throw IPCError.system(call: "connect(\(path))", errno: code)
                }
            }
            // Only talk to our own user's instance. In the shared-temporary-
            // directory fallback, someone else could be listening there.
            guard let peer = Posix.peerUID(fd) else {
                throw IPCError.system(call: "peer credentials(\(path))", errno: errno)
            }
            guard peer == ownUID else {
                throw IPCError.pathUnusable(path: path, reason: "the server there runs as uid \(peer)")
            }
            return fd
        } catch {
            _ = close(fd)
            throw error
        }
    }
}

// MARK: - Streaming client
//
// The client end of `subscribe`: `vestal subscribe`
// and the tests' reference client. The request goes out like any other; the
// connection then stays open, and both ends write JSON lines.

extension IPCClient {
    /// Opens a `subscribe` connection to the first of `paths` that connects
    /// and sends `request`. Throws `.notRunning` when no instance listens.
    /// Read the server's lines with `IPCStream.readLine()`.
    public static func openStream(
        _ request: IPCRequest,
        paths: [String] = IPC.candidateSocketPaths(),
        timeout: TimeInterval = 5
    ) throws -> IPCStream {
        let seconds = IPC.clampTimeout(timeout, minimum: 0, fallback: 5)
        return try openStream(request, paths: paths, until: .now() + seconds, timeout: seconds)
    }

    static func openStream(_ request: IPCRequest, paths: [String], until deadline: DispatchTime,
                           timeout: TimeInterval) throws -> IPCStream {
        var firstError: Error?
        for path in paths {
            let stream: IPCStream
            do {
                stream = IPCStream(fd: try openConnection(to: path, until: deadline, timeout: timeout))
            } catch {
                if case .timedOut? = error as? IPCError { throw error }  // no time left for the rest
                if firstError == nil { firstError = error }
                continue
            }
            do {
                try stream.send(line: request.wireLine, until: deadline, timeout: timeout)
            } catch IPCError.system {
                // The server hung up first (busy, or the request is too long):
                // its reply may still be waiting to be read.
            }
            return stream
        }
        throw firstError ?? IPCError.notRunning(path: IPC.defaultSocketPath())
    }
}

/// Lines in both directions over one connection. One thread may read while
/// another sends.
public final class IPCStream: @unchecked Sendable {
    private let fd: Int32
    private var buffer: [UInt8] = []
    /// How much of the buffer is known to hold no newline.
    private var searched = 0
    private let lock = NSLock()
    private var isClosed = false

    init(fd: Int32) {
        self.fd = fd
    }

    deinit {
        close()
    }

    /// The next line from the server, without its newline; nil once the
    /// server has hung up (or on an error). Blocks until one arrives, or
    /// until `timeout` seconds pass (nil: forever), when it returns nil too.
    public func readLine(timeout: TimeInterval? = nil) -> String? {
        let deadline = timeout.map { .now() + IPC.clampTimeout($0, minimum: 0, fallback: 0) } ?? DispatchTime.distantFuture
        return (try? nextLine(until: deadline, timeout: 0)).map { String(decoding: $0, as: UTF8.self) }
    }

    /// The same, throwing `.closed`, `.timedOut` (with `timeout` in it) or a
    /// system error, and `.badResponse` past `limit` bytes without a newline.
    func nextLine(until deadline: DispatchTime, timeout: TimeInterval, limit: Int = .max) throws -> [UInt8] {
        while true {
            if let newline = buffer[searched...].firstIndex(of: UInt8(ascii: "\n")) {
                let line = Array(buffer[..<newline])
                buffer.removeSubrange(...newline)
                searched = 0
                return line
            }
            searched = buffer.count
            guard searched <= limit else { throw IPCError.badResponse("reply too long") }
            let count = Posix.receive(fd, into: &buffer)
            switch count {
            case -EAGAIN:
                try Posix.waitUntilReady(fd, for: POLLIN, until: deadline, timeout: timeout)
            case 0, -ECONNRESET:
                // A last line without its newline still counts.
                guard !buffer.isEmpty else { throw IPCError.closed }
                defer { (buffer, searched) = ([], 0) }
                return buffer
            case ..<0:
                throw IPCError.system(call: "read", errno: -count)
            default:
                break
            }
        }
    }

    /// Sends one line (the newline is added). Blocks while the socket
    /// buffer is full.
    public func send(line: String) throws {
        try send(line: line, until: .distantFuture, timeout: 0)
    }

    func send(line: String, until deadline: DispatchTime, timeout: TimeInterval) throws {
        let bytes = [UInt8]((line + "\n").utf8)
        var sent = 0
        while true {
            let code = Posix.sendAll(fd, bytes, from: &sent)
            if code == 0 { return }
            guard code == EAGAIN else { throw IPCError.system(call: "send", errno: code) }
            try Posix.waitUntilReady(fd, for: POLLOUT, until: deadline, timeout: timeout)
        }
    }

    /// Hangs up. Idempotent.
    public func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed else { return }
        isClosed = true
        closeDescriptor(fd)
    }
}

/// Hangs up first: on Linux a `close` alone neither wakes a thread blocked
/// in `readLine` nor ends the connection while that thread holds it.
private func closeDescriptor(_ fd: Int32) {
    #if canImport(Glibc)
    _ = shutdown(fd, Int32(SHUT_RDWR))
    #else
    _ = shutdown(fd, SHUT_RDWR)
    #endif
    _ = close(fd)
}
