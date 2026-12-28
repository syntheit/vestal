import Foundation

// MARK: - The `request` action
//
// An HTTP request that a click or a key sends. It may carry secrets, so
// where it goes is the config's own text: scheme, host and port are
// written out, or come from template parameters that the config gives a
// value. The expansion fills those in (`settled`), when it loads the config
// or opens a popup; whatever is still a hole there when the action runs came
// from data, and nothing is sent.
//
// Each hole is evaluated once. At the click those that read data are, and
// their values become holes over a constant beside those over `$secrets` and
// `$env`, which wait until it is sent (`SecretStore.send`).

public struct RequestAction: Equatable, Sendable {
    static let methods = ["POST", "PUT", "PATCH", "DELETE", "GET"]

    /// The request with the data in it, each value as a hole over a constant.
    let source: SourceConfig

    /// `value` evaluates a hole in the scope of the click; nil for one that
    /// waits for the secrets.
    init(_ members: [String: AnyJSON], value: (String) throws -> String?) throws {
        var source = Self.written(members)
        guard Self.methods.contains(source.method) else {
            throw SourceError("the method is one of \(Self.methods.joined(separator: ", "))")
        }
        let address = try Self.address(source.url ?? "", value: value)
        source.url = nil
        source = try source.mapLoadTimeText { text in
            try Self.template(text).parts.map { part in
                let filled: String
                switch part {
                case .literal(let literal): filled = literal
                case .hole(let expression, _):
                    guard let value = try value(expression) else { return "{{ \(expression) }}" }
                    filled = value
                }
                return "{{ \(ComputedValue.constant(.string(filled))) }}"
            }.joined()
        }
        let headers = (source.headers ?? [:]).values.map { Self.shown($0) { _ in "" } }.joined()
        if headers.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) {
            throw SourceError("a header can't hold a line break or another control character")
        }
        source.url = TextTemplate.escape(address)
        self.source = source
    }

    /// The action as the source that would send the same request.
    static func written(_ members: [String: AnyJSON]) -> SourceConfig {
        let method = members["method"]?.stringValue?.uppercased() ?? "POST"
        return SourceConfig(
            type: "http", url: members["request"]?.stringValue,
            timeout: members["timeout"]?.stringValue ?? "\(Int(RenderActionRunner.defaultTimeout))s",
            method: method,
            headers: members["headers"].map(ComputedValue.raw)?.objectValue?.mapValues { TextTemplate.stringify(JQValue($0)) },
            body: method == "GET" ? nil : members["body"].map(ComputedValue.raw))
    }

    /// A text of `source` with its constants read back, and `hole` for the rest.
    private static func shown(_ text: String, hole: (String) -> String) -> String {
        ((try? template(text).parts) ?? []).map { part in
            guard case .hole(let expression, _) = part else { return "" }
            guard case .success(.string(let value)) = AnyJSON.parse(Data(expression.utf8)) else { return hole(expression) }
            return value
        }.joined()
    }

    /// What is sent where, with the names of the headers and, for a secret,
    /// its hole.
    var summary: String {
        func text(_ written: String) -> String { Self.shown(written) { "{{ \($0) }}" } }
        var summary = "\(source.method) \(source.url ?? "")"
        if let body = source.body { summary += " " + (body.stringValue.map(text) ?? body.mapStrings(text).canonicalText()) }
        if let headers = source.headers, !headers.isEmpty { summary += " with headers \(headers.keys.sorted().joined(separator: ", "))" }
        return summary
    }

    // MARK: Where it goes

    static let needsOrigin = "the address starts with a scheme and a host that the config writes out, such as \"http://host:8123/…\"; "
        + "only a template's parameter with a written value may stand for them"

    /// The end of `text`'s scheme, host and port; nil when they are not all
    /// there, or are written in a way that programs read differently.
    static func originEnd(_ text: String) -> String.Index? {
        text.range(of: #"\A(?i:https?)://(\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9._-]+)(:[0-9]{1,5})?(?=[/?#]|\z)"#, options: .regularExpression)?.upperBound
    }

    /// `text` with the template parameters that name its scheme, host and port
    /// filled in; nil when the config doesn't settle them.
    static func settled(_ text: String, parameters: [String: AnyJSON]) -> String? {
        guard let parts = try? template(text).parts else { return nil }
        var start = "", rest = parts[...]
        while let part = rest.first, originEnd(start) ?? start.endIndex == start.endIndex {
            switch part {
            case .literal(let literal): start += literal
            case .hole(let expression, _):
                guard let value = ConfigExpansion.parameter(expression, in: parameters) else { return nil }
                let written = TextTemplate.stringify(JQValue(value))
                guard !TextTemplate.hasHoles(written) else { return nil }
                start += written
            }
            rest.removeFirst()
        }
        guard originEnd(start) != nil else { return nil }
        return rest.reduce(TextTemplate.escape(start)) { text, part in
            switch part {
            case .literal(let literal): return text + TextTemplate.escape(literal)
            case .hole(let expression, _): return text + "{{ \(expression) }}"
            }
        }
    }

    /// `text`, settled, with its holes filled in and escaped, so that a value
    /// stays within its place in the path or the query.
    private static func address(_ text: String, value: (String) throws -> String?) throws -> String {
        let parts = try template(text).parts
        guard case .literal(let start)? = parts.first, let end = originEnd(start), parts.count == 1 || end < start.endIndex else {
            throw SourceError(needsOrigin)
        }
        var address = start
        for part in parts.dropFirst() {
            switch part {
            case .literal(let literal): address += literal
            case .hole(let expression, _):
                guard let value = try value(expression) else { throw SourceError("a secret goes in a header or the body, not in the address") }
                guard !value.isEmpty || address.contains("?") else { throw SourceError("\"{{ \(expression) }}\" is empty, in the path") }
                address += value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
            }
        }
        let path = address.dropFirst(start.distance(from: start.startIndex, to: end)).prefix { $0 != "?" && $0 != "#" }
        if path.split(separator: "/").contains(where: { [".", ".."].contains($0.removingPercentEncoding) }) {
            throw SourceError("the path can't hold \"..\"")
        }
        guard LiveFetcher.httpURL(address) != nil else { throw SourceError("not an address: \(address)") }
        return address
    }

    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    private static func template(_ text: String) throws -> TextTemplate {
        try TextTemplate.parse(text).mapError { SourceError($0.message) }.get()
    }
}

extension LiveFetcher {
    /// Sends a `request` action. A redirect to another scheme, host or port is
    /// not followed.
    static func send(_ source: SourceConfig) async throws -> FetchResult {
        guard let url = httpURL(source.url) else { throw SourceError("not an address") }
        let (_, response) = try await download(url, source: source) { !RedirectPolicy.isSameOrigin(url, $0) }
        if let response, !response.isSuccess { throw SourceError("HTTP \(response.statusCode)", response: response) }
        return FetchResult(data: Data())
    }
}
