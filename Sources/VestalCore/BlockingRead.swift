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
            throw SourceError(message ?? "timed out after \(CLI.age(seconds))")
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}
