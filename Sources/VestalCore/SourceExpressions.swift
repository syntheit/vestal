import Foundation

// MARK: - Source expressions
//
// A source's `transform` and its histories' `value`: jq, evaluated with the
// vestal functions and the config's own `functions`, under the expression
// limits.

public struct SourceExpressions: Sendable {
    public let environment: ExprEnvironment

    public init(environment: ExprEnvironment = .standard) {
        self.environment = environment
    }

    /// With the user functions of `config` (its expanded `functions`).
    public init(config: Config) {
        self.init(environment: ExprEnvironment.forConfig(config))
    }

    public func transform(_ expression: String, _ data: AnyJSON) throws -> AnyJSON {
        let compiled: JQExpression
        switch environment.compile(expression) {
        case .failure(let error): throw SourceError("transform: \(error.message)")
        case .success(let c): compiled = c
        }
        switch environment.first(compiled, input: JQValue(data), variables: [:], context: JQEvalContext()) {
        case .failure(let error): throw SourceError("transform: \(error.message)")
        case .success(let value): return (value ?? .null).anyJSON
        }
    }

    public func number(_ expression: String, _ data: AnyJSON) -> Double? {
        guard case .success(let compiled) = environment.compile(expression),
              case .success(let value?) = environment.first(compiled, input: JQValue(data), variables: [:],
                                                             context: JQEvalContext())
        else { return nil }
        switch value {
        case .number(let d): return d.isFinite ? d : nil
        case .string(let s): return Double(s).flatMap { $0.isFinite ? $0 : nil }
        default: return nil
        }
    }
}

// MARK: - Reading a source's data

public enum SourceData {
    /// Transformed data above this fails.
    public static let maxTransformed = 4 * 1024 * 1024

    /// A snapshot's bytes as JSON: parsed for JSON-producing sources, a
    /// string for `raw` ones. Nil if JSON bytes don't parse.
    public static func json(_ data: Data, parse: String) -> AnyJSON? {
        if parse == "raw" { return .string(String(decoding: data, as: UTF8.self)) }
        return AnyJSON.decode(data)
    }

    /// The data widgets see: `source.transform` applied (none: as is).
    public static func transformed(
        _ data: Data, source: SourceConfig, expressions: SourceExpressions = SourceExpressions()
    ) throws -> AnyJSON {
        guard let json = json(data, parse: source.parse) else { throw SourceError("not valid JSON") }
        guard let transform = source.transform else { return json }
        let result = try expressions.transform(transform, json)
        guard result.canonicalData().count <= maxTransformed else {
            throw SourceError("transformed data is larger than 4 MiB")
        }
        return result
    }
}
