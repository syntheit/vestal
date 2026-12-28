import Dispatch
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - IPC sockets
//
// The socket is vestal-<uid>.sock in the temporary directory. On Linux
// $XDG_RUNTIME_DIR/vestal.sock comes first when that is set, and
// /run/user/<uid>/vestal.sock (systemd's usual value) when it isn't but that
// directory is ours; clients fall back to the temporary-directory path and a
// starting server checks it too, so contexts with and without the variable
// still find each other. macOS ignores XDG_RUNTIME_DIR and TMPDIR: the
// directory is the per-user one from confstr(_CS_DARWIN_USER_TEMP_DIR),
// private and the same for launchd agents and every shell, whatever they
// export (`nix develop` sets its own TMPDIR).
//
// Every descriptor is close-on-exec, and writes never raise SIGPIPE
// (SO_NOSIGPIPE on Darwin, MSG_NOSIGNAL on Linux).
//
// Portable: Foundation, Dispatch and POSIX sockets (Darwin/Glibc).

public enum IPCError: Error, Equatable, CustomStringConvertible {
    /// Another instance holds the socket. The caller should say so and exit 0.
    case alreadyRunning(path: String)
    /// Nothing listens on the socket: no file there, or a stale one.
    case notRunning(path: String)
    /// The path does not fit in `sockaddr_un`; `limit` is the longest that does, in bytes.
    case pathTooLong(path: String, limit: Int)
    /// Something that is not ours is in the way: a regular file, another
    /// user's socket, lock file or server.
    case pathUnusable(path: String, reason: String)
    /// The client got no complete reply within its timeout.
    case timedOut(seconds: TimeInterval)
    /// The instance closed the connection without a reply: it is exiting.
    case closed
    /// The reply was not a JSON response line.
    case badResponse(String)
    /// A system call failed.
    case system(call: String, errno: Int32)

    public var description: String {
        switch self {
        case .alreadyRunning(let path):
            return "vestal is already running (\(path))"
        case .notRunning(let path):
            return "vestal is not running (nothing listens on \(path))"
        case .pathTooLong(let path, let limit):
            // Only Linux takes the socket's directory from the environment.
            let hint = IPC.usesRuntimeDirectory ? " (use a shorter XDG_RUNTIME_DIR or TMPDIR)" : ""
            return "socket path is \(path.utf8.count) bytes, over the limit of \(limit): \(path)\(hint)"
        case .pathUnusable(let path, let reason):
            return "can't use \(path): \(reason)"
        case .timedOut(let seconds):
            let whole = seconds.isFinite && seconds == seconds.rounded() && abs(seconds) < 1e15
            return "no reply within \(whole ? String(Int(seconds)) : String(seconds))s"
        case .closed:
            return "the connection closed without a reply"
        case .badResponse(let detail):
            return "bad reply: \(detail)"
        case .system(let call, let code):
            return "\(call): \(String(cString: strerror(code)))"
        }
    }
}

public enum IPC {
    /// How long a `fetch` request may take when it doesn't say.
    public static let defaultFetchTimeout: TimeInterval = 30

    /// Whether `$XDG_RUNTIME_DIR` is honored: on Linux, not on macOS.
    #if os(macOS)
    public static let usesRuntimeDirectory = false
    #else
    public static let usesRuntimeDirectory = true
    #endif

    /// Where the runtime directory is honored: `$XDG_RUNTIME_DIR/vestal.sock`
    /// when that holds an absolute path (the XDG spec says to ignore relative
    /// ones), else `/run/user/<uid>/vestal.sock` when `isOwnDirectory` says
    /// that directory is the user's. Otherwise, and always on macOS,
    /// `vestal-<uid>.sock` in `temporaryDirectory()`.
    public static func defaultSocketPath(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        temporaryDirectory: String = IPC.temporaryDirectory(),
        uid: uid_t = getuid(),
        usesRuntimeDirectory: Bool = IPC.usesRuntimeDirectory,
        isOwnDirectory: (String, uid_t) -> Bool = IPC.isOwnDirectory
    ) -> String {
        if usesRuntimeDirectory {
            if let runtime = environment["XDG_RUNTIME_DIR"], runtime.hasPrefix("/") {
                return join(runtime, "vestal.sock")
            }
            // Contexts without the variable (cron, a bare ssh session) still
            // meet a session or service that has systemd's usual value.
            let standard = "/run/user/\(uid)"
            if isOwnDirectory(standard, uid) { return join(standard, "vestal.sock") }
        }
        return join(temporaryDirectory, "vestal-\(uid).sock")
    }

    /// Where an instance may be listening: `defaultSocketPath`, then the
    /// temporary-directory path if the runtime directory moved the default.
    /// Clients try both, and a starting server refuses if either answers.
    public static func candidateSocketPaths(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        temporaryDirectory: String = IPC.temporaryDirectory(),
        uid: uid_t = getuid(),
        usesRuntimeDirectory: Bool = IPC.usesRuntimeDirectory,
        isOwnDirectory: (String, uid_t) -> Bool = IPC.isOwnDirectory
    ) -> [String] {
        let primary = defaultSocketPath(environment: environment, temporaryDirectory: temporaryDirectory,
                                        uid: uid, usesRuntimeDirectory: usesRuntimeDirectory,
                                        isOwnDirectory: isOwnDirectory)
        let fallback = join(temporaryDirectory, "vestal-\(uid).sock")
        return primary == fallback ? [primary] : [primary, fallback]
    }

    /// The per-user temporary directory. On macOS straight from
    /// confstr(_CS_DARWIN_USER_TEMP_DIR), which ignores $TMPDIR, so every
    /// shell and the launchd agent agree; NSTemporaryDirectory() elsewhere,
    /// or if that fails.
    public static func temporaryDirectory() -> String {
        #if canImport(Darwin)
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
        if length > 1, length <= buffer.count { return String(cString: buffer) }
        #endif
        return NSTemporaryDirectory()
    }

    /// A real directory (not a symlink) owned by `uid`.
    public static func isOwnDirectory(_ path: String, uid: uid_t) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR && info.st_uid == uid
    }

    /// The longest usable socket path in bytes: `sun_path` minus its NUL
    /// terminator (103 on Darwin, 107 on Linux).
    public static let maxPathLength: Int = MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1

    private static func join(_ directory: String, _ name: String) -> String {
        directory.hasSuffix("/") ? directory + name : directory + "/" + name
    }

    /// Below `minimum` becomes `minimum`, NaN becomes `fallback`, and the cap
    /// is a day (DispatchTime arithmetic traps on infinity).
    static func clampTimeout(_ seconds: TimeInterval, minimum: TimeInterval, fallback: TimeInterval) -> TimeInterval {
        seconds.isNaN ? fallback : min(max(seconds, minimum), 86_400)
    }
}

/// A filled-in `sockaddr_un`.
struct SocketAddress {
    let path: String
    private var storage = sockaddr_un()

    init(_ path: String) throws {
        self.path = path
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty, !bytes.contains(0) else {
            throw IPCError.pathUnusable(path: path, reason: "not a valid socket path")
        }
        guard bytes.count <= IPC.maxPathLength else {
            throw IPCError.pathTooLong(path: path, limit: IPC.maxPathLength)
        }
        storage.sun_family = sa_family_t(AF_UNIX)
        #if canImport(Darwin)
        storage.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        #endif
        // The rest of sun_path stays zero, which terminates the string.
        withUnsafeMutableBytes(of: &storage.sun_path) { $0.copyBytes(from: bytes) }
    }

    func withSockaddr<Result>(_ body: (UnsafePointer<sockaddr>, socklen_t) -> Result) -> Result {
        var address = storage
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }
}

/// What `lstat` says about a path; enough to tell whether it is still the
/// same file.
struct FileIdentity {
    let device: UInt64
    let inode: UInt64
    let owner: uid_t
    let isSocket: Bool

    init?(path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        self.init(info)
    }

    init?(fd: Int32) {
        var info = stat()
        guard fd >= 0, fstat(fd, &info) == 0 else { return nil }
        self.init(info)
    }

    private init(_ info: stat) {
        device = UInt64(truncatingIfNeeded: info.st_dev)
        inode = UInt64(truncatingIfNeeded: info.st_ino)
        owner = info.st_uid
        isSocket = (info.st_mode & S_IFMT) == S_IFSOCK
    }

    func isSameFile(as other: FileIdentity) -> Bool {
        device == other.device && inode == other.inode
    }
}

enum Posix {
    enum Probe: Equatable {
        /// A server of ours accepted the connection.
        case alive
        /// Another user's server did.
        case foreign(uid_t)
        case refused, absent
        case failed(Int32)
    }

    /// A unix stream socket: close-on-exec, non-blocking, no SIGPIPE.
    /// Returns -1 with `errno` set on failure.
    static func makeStreamSocket() -> Int32 {
        #if canImport(Darwin)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        #else
        // Close-on-exec from the start: no window for a concurrent exec.
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0)
        #endif
        if fd >= 0 { configure(fd) }
        return fd
    }

    /// Close-on-exec, non-blocking and (Darwin) SO_NOSIGPIPE. Darwin has no
    /// SOCK_CLOEXEC and Glibc's Swift module lacks accept4, so accepted
    /// sockets get FD_CLOEXEC right after accept(). Foundation's Process
    /// closes stray descriptors in the child anyway; this is the backstop.
    static func configure(_ fd: Int32) {
        _ = fcntl(fd, F_SETFD, fcntl(fd, F_GETFD) | FD_CLOEXEC)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        #if canImport(Darwin)
        var on: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #endif
    }

    /// Sends `bytes` from `sent` on, until all are sent (0) or the socket
    /// takes no more. Returns that error code: EAGAIN when its buffer is full.
    /// Never raises SIGPIPE when the peer is gone.
    static func sendAll(_ fd: Int32, _ bytes: [UInt8], from sent: inout Int) -> Int32 {
        #if canImport(Darwin)
        let flags: Int32 = 0  // SO_NOSIGPIPE is set on the socket
        #else
        let flags = Int32(MSG_NOSIGNAL)
        #endif
        while sent < bytes.count {
            let count = bytes.withUnsafeBytes { send(fd, $0.baseAddress! + sent, $0.count - sent, flags) }
            let code = errno
            if count > 0 {
                sent += count
            } else if count == 0 || code != EINTR {
                return count == 0 ? EPIPE : code
            }
        }
        return 0
    }

    /// Appends what has arrived to `buffer`. Returns how much, 0 when the
    /// other end hung up, or a negative error code: -EAGAIN when nothing has.
    static func receive(_ fd: Int32, into buffer: inout [UInt8]) -> Int32 {
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            let code = errno
            if count < 0, code == EINTR { continue }
            buffer += chunk.prefix(max(count, 0))
            return count < 0 ? -code : Int32(count)
        }
    }

    /// The effective uid of the process at the other end of a connected
    /// socket (as of connect() or listen()); nil if it can't be read.
    static func peerUID(_ fd: Int32) -> uid_t? {
        #if canImport(Darwin)
        var uid: uid_t = 0
        var gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 ? uid : nil
        #else
        // struct ucred { pid_t pid; uid_t uid; gid_t gid; }, which Glibc's
        // Swift module doesn't import.
        var credentials: (pid: Int32, uid: UInt32, gid: UInt32) = (0, 0, 0)
        let size = socklen_t(MemoryLayout.size(ofValue: credentials))
        var length = size
        guard getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &credentials, &length) == 0 else { return nil }
        guard length == size else {
            errno = EINVAL
            return nil
        }
        return credentials.uid
        #endif
    }

    /// Connects and hangs up at once.
    static func probe(_ address: SocketAddress, ownUID: uid_t = geteuid()) -> Probe {
        let fd = makeStreamSocket()
        guard fd >= 0 else { return .failed(errno) }
        defer { _ = close(fd) }
        if address.withSockaddr({ connect(fd, $0, $1) }) == 0 {
            guard let peer = peerUID(fd) else { return .failed(errno) }
            return peer == ownUID ? .alive : .foreign(peer)
        }
        let code = errno
        switch code {
        case ECONNREFUSED:
            return .refused
        case ENOENT:
            return .absent
        case EAGAIN, EINPROGRESS, EISCONN:
            // A listener with a full accept queue (Linux). Not connected, so
            // no peer to ask; the socket file's owner will do.
            if let file = FileIdentity(path: address.path), file.owner != ownUID {
                return .foreign(file.owner)
            }
            return .alive
        default:
            return .failed(code)
        }
    }

    /// The pending error on a socket (SO_ERROR), 0 if none.
    static func socketError(_ fd: Int32) -> Int32 {
        var code: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &code, &length) == 0 else { return errno }
        return code
    }

    /// Waits until `fd` is ready for `events` (or has an error, which the
    /// next call reports), or throws `.timedOut` at the deadline.
    static func waitUntilReady(_ fd: Int32, for events: Int32, until deadline: DispatchTime, timeout: TimeInterval) throws {
        while true {
            let now = DispatchTime.now()
            guard now < deadline else { throw IPCError.timedOut(seconds: timeout) }
            let remaining = (deadline.uptimeNanoseconds - now.uptimeNanoseconds + 999_999) / 1_000_000
            var entry = pollfd(fd: fd, events: Int16(events), revents: 0)
            let result = poll(&entry, 1, Int32(clamping: remaining))
            if result > 0 { return }
            if result < 0 && errno != EINTR { throw IPCError.system(call: "poll", errno: errno) }
        }
    }
}
