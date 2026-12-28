import Foundation

// MARK: - A source's data

public enum SourceData {
    /// The data widgets see, for the dashboard, histories and `vestal fetch`:
    /// parsed (a `raw` source's as a string), then through `transform`.
    public static func value(_ data: Data, _ source: SourceConfig?,
                             _ environment: ExprEnvironment = .standard) -> Result<JQValue, ExprError> {
        let parsed: JQValue
        if source?.parse == "raw" {
            parsed = .string(String(decoding: data, as: UTF8.self))
        } else if let json = try? JQValue.parse(data) {
            parsed = json
        } else {
            return .failure(invalid)
        }
        guard let transform = source?.transform else { return .success(parsed) }
        return environment.transform(transform, parsed).mapError {
            ExprError(kind: $0.kind, code: $0.code, message: "transform: \($0.message)")
        }
    }

    /// What `vestal fetch` prints: `value`, or with `raw` the data before
    /// `transform`, its whole numbers exact.
    static func fetched(_ data: Data, _ source: SourceConfig, raw: Bool,
                        _ environment: ExprEnvironment) -> Result<AnyJSON, ExprError> {
        guard raw else { return value(data, source, environment).map(\.anyJSON) }
        if source.parse == "raw" { return .success(.string(String(decoding: data, as: UTF8.self))) }
        return AnyJSON.decode(data).map(Result.success) ?? .failure(invalid)
    }

    private static let invalid = ExprError(kind: .runtime, code: "expr-runtime", message: "not valid JSON")
}
