import Foundation

/// The latest state of a source.
public struct SourceSnapshot: Equatable, Sendable {
    /// The last good result, as fetched and parsed, before `transform`:
    /// JSON, unless the source parses `raw`. A failed fetch leaves it alone.
    public var data: Data?
    /// When the fetch that produced `data` started.
    public var fetchedAt: Date?
    /// Why the latest fetch failed, or why the source can never run; nil
    /// after a success.
    public var lastError: String?
    /// A note from the latest successful fetch (an info diagnostic, such as
    /// "no calendar backend"); nil usually.
    public var info: String?
}

/// A source's metadata: what `$meta` and `meta(name)` give an
/// expression and `vestal sources --json` shows.
public struct SourceMeta: Codable, Equatable, Sendable {
    public var name: String
    /// The last success, or nil.
    public var fetchedAt: Date?
    /// Seconds since `fetchedAt`; nil without one.
    public var age: Double?
    /// The latest fetch succeeded (or nothing failed yet and there is data).
    public var ok: Bool
    /// The latest fetch's error, or nil.
    public var error: String?
    /// `age` is more than twice `refresh`.
    public var stale: Bool
    /// There is data.
    public var loaded: Bool

    public init(name: String, snapshot: SourceSnapshot?, refresh: TimeInterval, now: Date) {
        self.name = name
        fetchedAt = snapshot?.fetchedAt
        age = snapshot?.fetchedAt.map { max(0, now.timeIntervalSince($0)) }
        error = snapshot?.lastError
        loaded = snapshot?.data != nil
        ok = loaded && error == nil
        stale = age.map { $0 > 2 * refresh } ?? false
    }

    /// As an expression sees it: epoch seconds, every key present.
    public var json: AnyJSON {
        .object([
            "name": .string(name),
            "fetchedAt": fetchedAt.flatMap { Int(fitting: $0.timeIntervalSince1970) }.map(AnyJSON.int) ?? .null,
            "age": age.flatMap(Int.init(fitting:)).map(AnyJSON.int) ?? .null,
            "ok": .bool(ok),
            "error": error.map { .string($0) } ?? .null,
            "stale": .bool(stale),
            "loaded": .bool(loaded),
        ])
    }
}
