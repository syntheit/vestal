import Foundation

/// A failed fetch, worded for logs and `vestal status`.
public struct SourceError: Error, Equatable, CustomStringConvertible {
    public var description: String
    /// The server wants other credentials (HTTP 401 or 403).
    var refused = false
    /// The seconds a server asked to wait (HTTP 429 or 503).
    var retryAfter: TimeInterval?
    /// The server was reached and answered with an error.
    var answered = false

    public init(_ description: String) {
        self.description = description
    }
}
