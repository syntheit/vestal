import Foundation

// MARK: - The arguments of a command

/// What is wrong with a command's arguments, or a name it doesn't know.
public struct CLIError: Error, CustomStringConvertible {
    public var message: String
    /// Names that were probably meant, best first.
    public var suggestions: [String] = []
    /// Printed after them; not part of the JSON error.
    var more = ""

    init(_ message: String, suggestions: [String] = [], more: String = "") {
        self.message = message
        self.suggestions = suggestions
        self.more = more
    }

    public var description: String {
        message + (DidYouMean.phrase(suggestions).map { "; \($0)" } ?? "") + more
    }
}

/// What a command prints, and its exit status.
public struct CommandOutput: Equatable, Sendable {
    public var status: Int32
    public var stdout: String
    public var stderr: String

    public init(status: Int32, stdout: String = "", stderr: String = "") {
        self.status = status; self.stdout = stdout; self.stderr = stderr
    }
}

extension CommandOutput {
    /// `error` on stderr, as the command reference promises: prose, or with
    /// `--json` one object, `{"error": {"code", "message", "suggestion"}}`.
    static func failure(_ error: CLIError, code: String = "usage", status: Int32 = 2, json: Bool) -> Self {
        guard json else { return Self(status: status, stderr: "vestal: \(error)\n") }
        var object: [String: AnyJSON] = ["code": .string(code), "message": .string(error.message)]
        object["suggestion"] = error.suggestions.first.map(AnyJSON.string)
        return Self(status: status, stderr: AnyJSON.object(["error": .object(object)]).canonicalText() + "\n")
    }
}

/// The arguments a command takes. A test compares the options with `usage`
/// and with the command's line in docs/reference/cli.md.
struct CommandSyntax: Sendable {
    let usage: String
    /// How many arguments besides the options, at most.
    var operands = 0
    var flags: Set<String> = []
    /// Options with a value, `--out f` or `--out=f`. Any may be repeated.
    var values: Set<String> = []
    /// Options that take every word up to the next option: `--only a b c`.
    var lists: Set<String> = []
    /// `-n` for `null-input`.
    var short: [String: String] = [:]
    /// `-1` and `-.a` are operands, not unknown options.
    var dashedOperands = false

    var help: String { usage + "\n\n`vestal docs cli` explains the arguments." }

    var options: Set<String> { flags.union(values).union(lists) }

    /// After `--` everything is an operand; `-` always is one.
    func read(_ arguments: [String]) throws(CLIError) -> CommandArguments {
        var given = CommandArguments()
        var rest = arguments[...]
        while let word = rest.popFirst() {
            if word == "--" {
                given.operands += rest
                break
            }
            if !word.hasPrefix("-") || word == "-" || (dashedOperands && !word.hasPrefix("--") && short[word] == nil) {
                given.operands.append(word)
                continue
            }
            let parts = word.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            let name = word.hasPrefix("--") ? String(parts[0].dropFirst(2)) : short[word] ?? parts[0]
            if flags.contains(name) {
                guard parts.count == 1 else { throw CLIError("--\(name) takes no value") }
                given.options.append((name, ""))
            } else if values.contains(name) || lists.contains(name) {
                guard let value = parts.count == 2 ? parts[1] : rest.popFirst(),
                      parts.count == 2 || !lists.contains(name) || !value.hasPrefix("-") else {
                    throw CLIError("--\(name) needs a value")
                }
                given.options.append((name, value))
                while lists.contains(name), parts.count == 1, let next = rest.first, !next.hasPrefix("-") {
                    given.options.append((name, next))
                    rest.removeFirst()
                }
            } else {
                throw CLIError("unknown option '\(parts[0])'",
                               suggestions: DidYouMean.suggestions(for: name, among: Array(options)).map { "--" + $0 })
            }
        }
        if given.operands.count > operands { throw CLIError("unexpected argument '\(given.operands[operands])'") }
        return given
    }

    /// Exit 2 with what is wrong with `arguments`, and the usage.
    func failure(_ error: CLIError, _ arguments: [String]) -> CommandOutput {
        .failure(CLIError(error.message, suggestions: error.suggestions, more: "\n" + usage),
                 json: arguments.prefix { $0 != "--" }.contains("--json"))
    }
}

/// What `CommandSyntax` read, in the order given.
struct CommandArguments {
    var operands: [String] = []
    var options: [(name: String, value: String)] = []

    func has(_ name: String) -> Bool { options.contains { $0.name == name } }

    /// The value of an option; the last one when it is repeated.
    subscript(name: String) -> String? { options.last { $0.name == name }?.value }

    func all(_ name: String) -> [String] { options.filter { $0.name == name }.map(\.value) }

    /// The value of an option as `convert` reads it; `expected` says what it takes.
    func value<T>(_ name: String, _ expected: String, _ convert: (String) -> T?) throws(CLIError) -> T? {
        guard let text = self[name] else { return nil }
        guard let value = convert(text) else { throw CLIError("--\(name): '\(text)' is not \(expected)") }
        return value
    }

    func choice(_ name: String, _ choices: [String]) throws(CLIError) -> String? {
        try value(name, "one of " + choices.joined(separator: ", ")) { choices.contains($0) ? $0 : nil }
    }

    static func count(_ text: String) -> Int? { Int(text).flatMap { $0 >= 0 ? $0 : nil } }

    /// The config file: the operand or `--config`.
    func configPath() throws(CLIError) -> String? {
        guard operands.isEmpty || !has("config") else { throw CLIError("give one path at most") }
        return operands.first ?? self["config"]
    }
}
