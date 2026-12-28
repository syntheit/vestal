import Foundation

// MARK: - vestal subscribe
//
// The reference client of the subscribe protocol, and a debugging tool:
// connects to the running instance and prints every message it sends
// (hello, snapshot, patch, visibility, effect, error) as one JSON line, until
// the instance hangs up or Ctrl-C. `--input` forwards the JSON lines typed on
// stdin (`{"cmd":"key","key":"2"}`), which count only for a `ui` (the most
// recent one) or with `--control`. `--view` asks for that view (with
// control, while the dashboard is shown). Exit 0 when the instance closes
// the stream, 1 when none runs or it refuses, 2 for usage, 4 for an unknown
// view.

public enum SubscribeCommand {
    public typealias Output = ConfigCommands.Output

    public struct Options: Equatable, Sendable {
        public var view: String?
        public var whileHidden = false
        public var role = "observer"
        public var control = false
        public var minor = RenderProtocol.minor
        public var input = false
        public init() {}
    }

    static let syntax = CommandSyntax(
        usage: """
            usage: vestal subscribe [--view <name>] [--while-hidden] [--role ui|observer|control] [--control]
                                    [--minor <n>] [--input]
            """,
        flags: ["while-hidden", "control", "input"], values: ["view", "role", "minor"])

    public static func parse(_ arguments: [String]) throws(CLIError) -> Options {
        let given = try syntax.read(arguments)
        var options = Options()
        options.view = given["view"]
        options.whileHidden = given.has("while-hidden")
        options.role = try given.choice("role", ["ui", "observer", "control"]) ?? options.role
        options.control = given.has("control")
        options.minor = try given.value("minor", "a whole number, 0 or more", CommandArguments.count) ?? options.minor
        options.input = given.has("input")
        return options
    }

    /// The `subscribe` request for `options`.
    public static func request(_ options: Options) -> IPCRequest {
        var request = IPCRequest(.subscribe, view: options.view)
        request.role = options.role
        request.protocols = [RenderProtocol.version]
        request.minor = options.minor
        request.client = "vestal-subscribe/\(BuildInfo.version)"
        request.capabilities = []
        request.whileHidden = options.whileHidden
        request.control = options.control || options.view != nil ? true : nil
        return request
    }

    /// Streams until the instance hangs up; each server line goes to
    /// `write` as it arrives (with its newline).
    public static func run(
        _ arguments: [String],
        paths: [String] = IPC.candidateSocketPaths(),
        write: (String) -> Void,
        readInput: @escaping @Sendable () -> String? = { Swift.readLine() }
    ) -> Output {
        let options: Options
        do { options = try parse(arguments) } catch { return syntax.failure(error, arguments) }
        let stream: IPCStream
        do {
            stream = try IPCClient.openStream(request(options), paths: paths)
        } catch IPCError.notRunning {
            return Output(status: 1, stderr: "vestal: not running\n")
        } catch {
            return Output(status: 1, stderr: "vestal: \(error)\n")
        }
        defer { stream.close() }
        if options.input {
            Thread.detachNewThread {
                while let line = readInput() {
                    let text = line.trimmingCharacters(in: .whitespaces)
                    guard !text.isEmpty else { continue }
                    guard (try? stream.send(line: text)) != nil else { return }
                }
            }
        }
        var first = true
        var failure: String?
        while let line = stream.readLine() {
            if first {
                first = false
                // An instance that can't stream answers like a one-shot
                // request: {"error": …, "ok": false}.
                if let response = try? IPCResponse(jsonLine: Data(line.utf8)), !response.ok {
                    return Output(status: 1, stderr: "vestal: \(response.error ?? "subscribe failed")\n")
                }
            }
            write(line + "\n")
            // After any error but `command` the instance hangs up.
            if case .success(let json) = AnyJSON.parse(Data(line.utf8)), let object = json.objectValue,
               object["type"]?.stringValue == "error", object["code"]?.stringValue != "command" {
                failure = object["message"]?.stringValue ?? "error"
            }
        }
        if let failure { return Output(status: 1, stderr: "vestal: \(failure)\n") }
        return Output(status: 0)
    }
}
