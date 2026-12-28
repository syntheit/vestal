import Dispatch
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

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
