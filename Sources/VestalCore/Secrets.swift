import Foundation

// MARK: - Secrets and load-time text
//
// A source definition's text fields (`url`, `argv[]`, `env.*`, `headers.*`,
// `path`, `ics[]`, `caldav[]`, `also[]`, and the strings of an http `body`) are evaluated once before the source is fetched, with
// `$secrets` and `$env` in scope. A secret is
// read from a file, an environment variable or a command the first time a
// source asks for it after a (re)load, and again when a server answers HTTP
// 401 or 403, trimmed of surrounding whitespace, and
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

    /// The names of the secrets that `source` reads. `texts` has those of its
    /// texts that are parsed already (`RequestAction`).
    public static func secretNames(in source: SourceConfig, texts: [String: TextTemplate] = [:]) throws -> Set<String> {
        var names = Set<String>()
        _ = try source.mapLoadTimeText { text in
            for case .hole(_, let compiled) in try parts(of: text, texts) {
                names.formUnion(compiled.references.variables.filter { $0.name == "secrets" }.compactMap(\.path.first))
            }
            return text
        }
        return names
    }

    /// The members of `$secrets` or `$env` that `source` names, also next to a
    /// template's parameters that aren't filled in.
    static func names(of variable: String, in source: SourceConfig) -> Set<String> {
        var names = Set<String>()
        _ = source.mapLoadTimeText { text in
            for hole in (try? TextTemplate.parse(text).get().holes) ?? [] {
                guard case .success(let compiled) = ExprEnvironment.standard.compile(hole.expression) else { continue }
                names.formUnion(compiled.references.variables.filter { $0.name == variable }.compactMap(\.path.first))
            }
            return text
        }
        return names
    }

    /// The definitions in `secrets` of those that `source` reads.
    static func definitions(for source: SourceConfig, in secrets: [String: SecretConfig]) -> [String: SecretConfig] {
        let names = (try? secretNames(in: source)) ?? []
        return secrets.filter { names.contains($0.key) }
    }

    /// `text` with each `{{ … }}` replaced by its value;
    /// `{{{{` writes a literal `{{`. A hole is any jq expression
    /// over `$secrets` and `$env` (template parameters were filled in when
    /// the config was expanded). A secret missing from `secrets` is an error.
    public static func evaluate(_ text: String, texts: [String: TextTemplate] = [:], secrets: [String: String],
                                environment: [String: String]) throws -> String {
        var out = ""
        for part in try parts(of: text, texts) {
            switch part {
            case .literal(let literal):
                out += literal
            case .hole(let expression, let compiled):
                var scopes: [String: [String: AnyJSON]] = ["secrets": [:], "env": [:]]
                var read: [String] = []
                for use in compiled.references.variables {
                    guard let key = use.path.first else { continue }
                    // An unset variable stays out of `$env`, so it reads as null.
                    if use.name == "env", environment[key] == nil { continue }
                    guard let value = use.name == "env" ? environment[key] : secrets[key] else {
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
    private static func parts(of text: String, _ texts: [String: TextTemplate]) throws -> [Part] {
        let template: TextTemplate
        if let parsed = texts[text] {
            template = parsed
        } else {
            guard hasHoles(text) else { return [.literal(text)] }
            switch TextTemplate.parse(text) {
            case .failure(let error): throw SourceError("\(quoted(text)): \(error.message)")
            case .success(let parsed): template = parsed
            }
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
/// until the next load, or until a server refuses one; errors are scrubbed of
/// every value read so far.
public final class SecretStore: @unchecked Sendable {
    /// How long a `command` secret may run.
    public static let commandTimeout: TimeInterval = 10
    /// A refused `command` secret runs again only this long after its last
    /// run: it may ask the user something, and the server may be the problem.
    static let commandRereadInterval: TimeInterval = 300
    /// Replaced values that `scrub` still knows.
    private static let maxReplaced = 100

    private let definitions: [String: SecretConfig]
    private let environment: [String: String]
    private let home: String
    /// False for a draft config: `command` secrets
    /// are not run.
    private let allowCommands: Bool
    private let now: () -> Date
    private let lock = NSLock()
    private var values: [String: String] = [:]
    /// The values before those, oldest first.
    private var replaced: [String] = []
    private var runs: [String: Task<String, Error>] = [:]
    private var lastRun: [String: Date] = [:]

    public init(
        _ definitions: [String: SecretConfig],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = CommandRunner.homeDirectory(),
        allowCommands: Bool = true,
        now: @escaping () -> Date = Date.init
    ) {
        self.definitions = definitions
        self.environment = environment
        self.home = home
        self.allowCommands = allowCommands
        self.now = now
        // `file` and `env` secrets are read now, at load: cheap, and then
        // every error is scrubbed of them, even one from a source that
        // doesn't use them. `command` secrets run on first use, off the main
        // actor.
        for (name, definition) in definitions { values[name] = try? stored(name, definition) }
    }

    /// A secret's value, read now if it hasn't been. `refused` is a value the
    /// server turned down: if the secret still has it, it is read again.
    public func value(_ name: String, refused: String? = nil) async throws -> String {
        if let value = lock.withLock({ values[name] }), value != refused { return value }
        guard let definition = definitions[name] else {
            throw SourceError("no secret named \"\(name)\" (define it under \"secrets\")")
        }
        if let value = try stored(name, definition) {
            lock.withLock { keep(value, as: name) }
            return value
        }
        guard let argv = definition.command, !argv.isEmpty else {
            throw SourceError("secret \"\(name)\" needs \"file\", \"env\" or \"command\"")
        }
        guard allowCommands else {
            throw SourceError("secret \"\(name)\" not read (draft: pass --allow-commands)")
        }
        let run = lock.withLock { self.run(argv, for: name, refused: refused) }
        // Not `run.value`, which would keep a cancelled fetch waiting.
        let (results, result) = AsyncThrowingStream<String, Error>.makeStream()
        Task {
            do { result.yield(try await run.value); result.finish() } catch { result.finish(throwing: error) }
        }
        for try await value in results { return value }
        throw CancellationError()
    }

    /// The run of a `command` secret that every source waiting for it shares,
    /// started if there is none. It gives a refused value back if the last run
    /// was too recent. Not cancelled with the fetch that started it. Under the
    /// lock.
    private func run(_ argv: [String], for name: String, refused: String?) -> Task<String, Error> {
        if let value = values[name], value != refused { return Task { value } }
        if let run = runs[name] { return run }
        let now = self.now()
        if let refused, let last = lastRun[name], (0..<Self.commandRereadInterval).contains(now.timeIntervalSince(last)) {
            return Task { refused }
        }
        lastRun[name] = now
        let run = Task {
            defer { lock.withLock { runs[name] = nil } }
            let result = try await CommandRunner.run(argv, timeout: Self.commandTimeout, maxStderr: LiveFetcher.maxStderr)
            if let failure = result.failure(of: argv[0]) { throw SourceError("secret \"\(name)\": \(failure)") }
            let value = Self.trimmed(result.stdout)
            lock.withLock { keep(value, as: name) }
            return value
        }
        runs[name] = run
        return run
    }

    /// The value of a `file` or `env` secret now; nil for any other.
    private func stored(_ name: String, _ definition: SecretConfig) throws -> String? {
        if let file = definition.file {
            let path = CommandRunner.expandTilde(file, home: home)
            guard let data = FileManager.default.contents(atPath: path) else {
                throw SourceError("secret \"\(name)\": can't read \(path)")
            }
            return Self.trimmed(data)
        }
        guard let variable = definition.env else { return nil }
        guard let value = environment[variable] else { throw SourceError("secret \"\(name)\": $\(variable) is not set") }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func trimmed(_ data: Data) -> String {
        String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Under the lock.
    private func keep(_ value: String, as name: String) {
        let old = values.updateValue(value, forKey: name)
        if let old, old != value { scrubToo([old]) }
    }

    private func scrubToo(_ old: [String]) {
        replaced = Array((replaced + old.filter { !replaced.contains($0) }).suffix(Self.maxReplaced))
    }

    /// Keeps scrubbing the values that `old`, the store of the config before a
    /// reload, has read.
    func follow(_ old: SecretStore) {
        let known = old.lock.withLock { old.replaced + old.values.values }
        lock.withLock { scrubToo(known) }
    }

    /// `text` with every secret value read so far replaced by `<secret>`, in
    /// the forms it takes in a URL or a header too: percent-encoded (query
    /// or strict), base64 and base64url, and any `Basic` credentials.
    public func scrub(_ text: String) -> String {
        let known = lock.withLock { values.values + replaced }.filter { !$0.isEmpty }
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

    /// Fetches `source` with its load-time text evaluated. If the server
    /// refuses the request (HTTP 401 or 403), the secrets it sent are read
    /// again, and when one has changed the fetch runs once more. Neither the
    /// result's `info` nor the error holds a secret.
    func fetch(_ source: SourceConfig, name: String = "", with fetcher: SourceFetcher) async throws -> FetchResult {
        try await send(source) { try await fetcher.fetchResult($0, name: name) }
    }

    /// The same for any `send`. `texts` has those of the source's texts that
    /// are parsed already.
    func send(_ source: SourceConfig, texts: [String: TextTemplate] = [:],
              with send: (SourceConfig) async throws -> FetchResult) async throws -> FetchResult {
        do {
            var result = try await trying(source, texts, send)
            result.info = result.info.map(scrub)
            return result
        } catch {
            var error = error as? SourceError ?? SourceError(AppRuntime.describe(error))
            error.description = scrub(error.description)
            throw error
        }
    }

    private func trying(_ source: SourceConfig, _ texts: [String: TextTemplate],
                        _ send: (SourceConfig) async throws -> FetchResult) async throws -> FetchResult {
        var sent: [String: String] = [:]
        for name in try LoadTimeText.secretNames(in: source, texts: texts).sorted() { sent[name] = try await value(name) }
        func filled(with secrets: [String: String]) throws -> SourceConfig {
            try source.mapLoadTimeText { try LoadTimeText.evaluate($0, texts: texts, secrets: secrets, environment: environment) }
        }
        let first: Result<FetchResult, Error>
        do {
            let result = try await send(try filled(with: sent))
            guard result.refused else { return result }
            first = .success(result)
        } catch let error as SourceError where error.refused {
            first = .failure(error)
        }
        var fresh = sent
        for (name, value) in sent { fresh[name] = (try? await self.value(name, refused: value)) ?? value }
        guard fresh != sent else { return try first.get() }
        return try await send(try filled(with: fresh))
    }
}

// MARK: - Default secrets

/// Secrets a built-in source template reads that the config need not define:
/// `github`, the token the GitHub presets send (`vestal docs templates`),
/// is `gh auth token` until the config defines a secret of that name. It is
/// added only when some source or `request` action reads it, so a config that
/// uses no GitHub preset gains no `gh` command.
public enum DefaultSecrets {
    public static let github = "github"

    public static let definitions: [String: SecretConfig] = [
        github: SecretConfig(command: ["gh", "auth", "token"]),
    ]

    /// The default secrets that `sources` read, and those of `names`.
    static func needed(by sources: some Sequence<SourceConfig>, and names: Set<String>) -> [String: SecretConfig] {
        let names = names.union(sources.flatMap { (try? LoadTimeText.secretNames(in: $0)) ?? [] })
        return definitions.filter { names.contains($0.key) }
    }
}
