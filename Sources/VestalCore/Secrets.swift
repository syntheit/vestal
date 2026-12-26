import Foundation

// MARK: - Secrets and load-time text
//
// A source definition's text fields (`url`, `argv[]`, `env.*`, `headers.*`,
// `path`, `ics[]`, `caldav[]`, `also[]`, and the strings of an http `body`) are evaluated once before the source is fetched, with
// `$secrets` and `$env` in scope. A secret is
// read from a file, an environment variable or a command the first time a
// source asks for it after a (re)load, trimmed of surrounding whitespace, and
// kept in memory only. Every error a fetch reports is scrubbed of every
// secret value before it reaches `vestal status`, `vestal sources` or the
// log.
//
// A `{{ … }}` hole is any jq expression over `$secrets` and `$env`; a
// template's parameters were written into the text when the config was
// expanded (ConfigExpansion.bindParameters).

public enum LoadTimeText {
    private enum Part {
        case literal(String)
        case hole(String, JQExpression)
    }

    /// Whether `text` has anything to evaluate.
    public static func hasHoles(_ text: String) -> Bool {
        text.contains("{{")
    }

    /// The names of the secrets that `source` reads.
    public static func secretNames(in source: SourceConfig) throws -> Set<String> {
        var names = Set<String>()
        _ = try source.mapLoadTimeText { text in
            for case .hole(_, let compiled) in try parts(of: text) {
                names.formUnion(compiled.references.variables.filter { $0.name == "secrets" }.compactMap(\.path.first))
            }
            return text
        }
        return names
    }

    /// `text` with each `{{ … }}` replaced by its value;
    /// `{{{{` writes a literal `{{`. A hole is any jq expression
    /// over `$secrets` and `$env` (template parameters were filled in when
    /// the config was expanded). A secret missing from `secrets` is an error.
    public static func evaluate(_ text: String, secrets: [String: String], environment: [String: String]) throws -> String {
        var out = ""
        for part in try parts(of: text) {
            switch part {
            case .literal(let literal):
                out += literal
            case .hole(let expression, let compiled):
                var scopes: [String: [String: AnyJSON]] = ["secrets": [:], "env": [:]]
                var read: [String] = []
                for use in compiled.references.variables {
                    guard let key = use.path.first else { continue }
                    guard let value = use.name == "env" ? environment[key] ?? "" : secrets[key] else {
                        throw SourceError("\"{{ \(expression) }}\": unknown $\(use.name).\(key)")
                    }
                    scopes[use.name]?[key] = .string(value)
                    read.append(value)
                }
                let variables = scopes.mapValues { JQValue(AnyJSON.object($0)) }
                switch ExprEnvironment.standard.first(compiled, input: .null, variables: variables, context: JQEvalContext()) {
                case .failure(let error):
                    // The message may quote a value the hole read: scrub them.
                    let message = read.filter { !$0.isEmpty }.sorted { $0.count > $1.count }
                        .reduce(error.message) { $0.replacingOccurrences(of: $1, with: "<hidden>") }
                    throw SourceError("\"{{ \(expression) }}\": \(message) (source definitions see only $secrets and $env)")
                case .success(let value):
                    out += TextTemplate.stringify(value)
                }
            }
        }
        return out
    }

    /// `text` split at its holes. Fails on one that reads anything but named
    /// secrets and environment variables.
    private static func parts(of text: String) throws -> [Part] {
        guard hasHoles(text) else { return [.literal(text)] }
        let template: TextTemplate
        switch TextTemplate.parse(text) {
        case .failure(let error): throw SourceError("\(quoted(text)): \(error.message)")
        case .success(let parsed): template = parsed
        }
        return try template.parts.map { part in
            switch part {
            case .literal(let literal): return .literal(literal)
            case .hole(let expression, _): return .hole(expression, try compile(expression))
            }
        }
    }

    private static func compile(_ expression: String) throws -> JQExpression {
        func failure(_ message: String) -> SourceError { SourceError("\"{{ \(expression) }}\": \(message)") }
        let compiled: JQExpression
        switch ExprEnvironment.standard.compile(expression) {
        case .failure(let error): throw failure(error.message)
        case .success(let c): compiled = c
        }
        if compiled.references.callsNow { throw failure("source definitions have no `now`") }
        for use in compiled.references.variables {
            guard use.name == "secrets" || use.name == "env" else {
                throw failure("only $secrets and $env are in scope in source definitions")
            }
            guard !use.path.isEmpty else {
                throw failure("name the \(use.name == "env" ? "variable" : "secret"), as in $\(use.name).<name>")
            }
        }
        return compiled
    }

    private static func quoted(_ text: String) -> String {
        "\"" + (text.count > 60 ? text.prefix(60) + "…" : Substring(text)) + "\""
    }
}

extension SourceConfig {
    /// This source with `change` applied to every text that is evaluated
    /// before a fetch. ConfigExpansion has the names of the same fields, for
    /// a definition that is still JSON.
    func mapLoadTimeText(_ change: (String) throws -> String) rethrows -> SourceConfig {
        var mapped = self
        mapped.url = try url.map(change)
        mapped.path = try path.map(change)
        mapped.argv = try argv?.map(change)
        mapped.ics = try ics?.map(change)
        mapped.caldav = try caldav?.map(change)
        mapped.also = try also?.map(change)
        mapped.env = try env?.mapValues(change)
        // A flake's headers are for the GitHub request that `behind` makes.
        mapped.headers = type == "flake" && behind != true ? nil : try headers?.mapValues(change)
        mapped.body = try body?.mapStrings(change)
        return mapped
    }
}

/// The secrets of one loaded config. Values are read on first use and kept
/// until the next load; errors are scrubbed of every value read so far.
public final class SecretStore: @unchecked Sendable {
    /// How long a `command` secret may run.
    public static let commandTimeout: TimeInterval = 10

    private let definitions: [String: SecretConfig]
    private let environment: [String: String]
    private let home: String
    /// False for a draft config: `command` secrets
    /// are not run.
    private let allowCommands: Bool
    private let lock = NSLock()
    private var values: [String: String] = [:]

    public init(
        _ definitions: [String: SecretConfig],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = CommandRunner.homeDirectory(),
        allowCommands: Bool = true
    ) {
        self.definitions = definitions
        self.environment = environment
        self.home = home
        self.allowCommands = allowCommands
        // `file` and `env` secrets are read now, at load: cheap, and then
        // every error is scrubbed of them, even one from a source that
        // doesn't use them. `command` secrets run on first use, off the main
        // actor.
        for (name, definition) in definitions {
            var raw: String?
            if let file = definition.file {
                raw = FileManager.default.contents(atPath: CommandRunner.expandTilde(file, home: home))
                    .map { String(decoding: $0, as: UTF8.self) }
            } else if let variable = definition.env {
                raw = environment[variable]
            }
            if let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines) { values[name] = value }
        }
    }

    /// A secret's value, read now if it hasn't been.
    public func value(_ name: String) async throws -> String {
        if let cached = withLock({ values[name] }) { return cached }
        guard let definition = definitions[name] else {
            throw SourceError("no secret named \"\(name)\" (define it under \"secrets\")")
        }
        let raw: String
        if let file = definition.file {
            let path = CommandRunner.expandTilde(file, home: home)
            guard let data = FileManager.default.contents(atPath: path) else {
                throw SourceError("secret \"\(name)\": can't read \(path)")
            }
            raw = String(decoding: data, as: UTF8.self)
        } else if let variable = definition.env {
            guard let value = environment[variable] else {
                throw SourceError("secret \"\(name)\": $\(variable) is not set")
            }
            raw = value
        } else if let argv = definition.command, !argv.isEmpty {
            guard allowCommands else {
                throw SourceError("secret \"\(name)\" not read (draft: pass --allow-commands)")
            }
            let result = try await CommandRunner.run(argv, timeout: Self.commandTimeout)
            guard result.status == 0 else {
                throw SourceError("secret \"\(name)\": \(argv[0]) exited with status \(result.status)")
            }
            raw = result.stdoutString
        } else {
            throw SourceError("secret \"\(name)\" needs \"file\", \"env\" or \"command\"")
        }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        withLock { values[name] = value }
        return value
    }

    /// `text` with every secret value read so far replaced by `<secret>`, in
    /// the forms it takes in a URL or a header too: percent-encoded (query
    /// or strict), base64 and base64url, and any `Basic` credentials.
    public func scrub(_ text: String) -> String {
        let known = withLock { Array(values.values) }.filter { !$0.isEmpty }
        // A secret under 4 characters is matched exactly only, and an encoded
        // form under 8 characters is skipped: both would hit ordinary text.
        let minSecret = 4, minEncoded = 8
        var forms = Set<String>()
        for value in known {
            forms.insert(value)
            guard value.count >= minSecret else { continue }
            var encoded: [String] = []
            for set in [CharacterSet.urlQueryAllowed, .alphanumerics] {
                if let e = value.addingPercentEncoding(withAllowedCharacters: set) {
                    encoded.append(e)
                    encoded.append(Self.lowercaseEscapes(e))
                }
            }
            let b64 = Data(value.utf8).base64EncodedString()
            let url = b64.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            encoded += [b64, url, b64.replacingOccurrences(of: "=", with: ""), url.replacingOccurrences(of: "=", with: "")]
            for e in encoded where e == value || e.count >= minEncoded { forms.insert(e) }
        }
        var out = text
        // Basic credentials first (user:secret holds the secret's base64 as a
        // tail): redacted only when the decoded value contains a secret.
        if !known.isEmpty, let basic = try? NSRegularExpression(pattern: "(Authorization[:=] *\"?Basic )([A-Za-z0-9+/=_-]{8,})", options: .caseInsensitive) {
            let ns = out as NSString
            for match in basic.matches(in: out, range: NSRange(location: 0, length: ns.length)).reversed() {
                var token = ns.substring(with: match.range(at: 2)).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
                while token.count % 4 != 0 { token += "=" }
                guard let data = Data(base64Encoded: token), let decoded = String(data: data, encoding: .utf8),
                      known.contains(where: { decoded.contains($0) }) else { continue }
                out = (out as NSString).replacingCharacters(in: match.range(at: 2), with: "<secret>")
            }
        }
        // Longest first, so a value that contains another is replaced whole.
        return forms.sorted { ($0.count, $0) > ($1.count, $1) }.reduce(out) {
            $0.replacingOccurrences(of: $1, with: "<secret>")
        }
    }

    /// `%2F` as `%2f`: servers and clients echo either case.
    private static func lowercaseEscapes(_ text: String) -> String {
        var out = "", pending = 0
        for ch in text {
            if ch == "%" { pending = 2; out.append(ch) } else if pending > 0 { pending -= 1; out.append(contentsOf: ch.lowercased()) } else { out.append(ch) }
        }
        return out
    }

    /// `text` with the query string of every URL in it cut off: a query
    /// often carries a token, and an error message has no use for it.
    public static func stripQueries(_ text: String) -> String {
        guard text.contains("?"),
              let urls = try? NSRegularExpression(pattern: "(https?://[^\\s?#\"'<>)]*)\\?[^\\s#\"'<>)]*") else { return text }
        return urls.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "$1?...")
    }

    /// `source` with its load-time text evaluated.
    public func resolve(_ source: SourceConfig) async throws -> SourceConfig {
        var values: [String: String] = [:]
        for name in try LoadTimeText.secretNames(in: source).sorted() { values[name] = try await value(name) }
        return try source.mapLoadTimeText { try LoadTimeText.evaluate($0, secrets: values, environment: environment) }
    }

    /// Synchronous, so the async functions above can use it (NSLock is
    /// noasync on macOS).
    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }
}

// MARK: - Default secrets

/// Secrets a built-in source template reads that the config need not define:
/// `github`, the token the GitHub presets send (`vestal docs templates`),
/// is `gh auth token` until the config defines a secret of that name. It is
/// added only when some source reads it, so a config that uses no GitHub
/// preset gains no `gh` command.
public enum DefaultSecrets {
    public static let github = "github"

    public static let definitions: [String: SecretConfig] = [
        github: SecretConfig(command: ["gh", "auth", "token"]),
    ]

    /// The default secrets that `sources` read.
    public static func needed(by sources: some Sequence<SourceConfig>) -> [String: SecretConfig] {
        let names = Set(sources.flatMap { (try? LoadTimeText.secretNames(in: $0)) ?? [] })
        return definitions.filter { names.contains($0.key) }
    }
}
