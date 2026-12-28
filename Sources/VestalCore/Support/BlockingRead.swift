import Foundation

/// `body`'s result, or a failure with `message` ("timed out after …" by
/// default) once `seconds` pass. The body is canceled then, and waited for,
/// so a command it runs is killed before this returns.
func withTimeout<T: Sendable>(
    _ seconds: TimeInterval, _ message: String? = nil, _ body: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask(operation: body)
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(max(seconds, 0.001) * 1_000_000_000))
            throw SourceError(message ?? "timed out after \(Format.age(seconds))")
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}

/// Reads that may never return, such as those of a file on a dead mount. On
/// Swift's shared threads a few of them would stop every fetch, so they run
/// on a Dispatch queue. Each path has its own, serial: a stuck read holds one
/// thread, however often the path is asked for.
enum BlockingRead {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var queues: [String: DispatchQueue] = [:]

    private static func queue(for path: String) -> DispatchQueue {
        lock.lock(); defer { lock.unlock() }
        let queue = queues[path] ?? DispatchQueue(label: "vestal.read")
        queues[path] = queue
        return queue
    }

    /// `body`'s result, or "still reading `path`" after `timeout` seconds.
    /// Returns at once when canceled. A late result is dropped.
    static func run<T: Sendable>(
        _ path: String, timeout: TimeInterval, _ body: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withTimeout(timeout, "still reading \(path)") {
            let (results, result) = AsyncThrowingStream<T?, Error>.makeStream()
            queue(for: path).async {
                // Nobody waits for it any more: don't read.
                if case .terminated = result.yield(nil) { return }
                result.yield(with: Result(catching: body))
            }
            for try await case let value? in results { return value }
            throw CancellationError()
        }
    }
}
