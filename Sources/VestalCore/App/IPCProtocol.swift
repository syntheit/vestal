import Foundation

// MARK: - IPC messages
//
// The resident app and the `vestal` CLI talk over a unix domain socket, one
// request per connection. The client writes a command and a newline
// (`toggle`, `status`, ...: `IPCCommand`), or, when the request has arguments,
// one line of JSON: `{"cmd":"show","view":"focus"}`
// (a line that starts with `{`). The server answers with one line of JSON and
// closes the connection:
//
//     {"ok":true}
//     {"error":"unknown command 'x' ...","ok":false}
//     {"ok":true,"status":{"pid":4242,"visible":false,...}}
//     {"message":"no window (running headless); ...","ok":true}
//
// Keys are sorted and dates are seconds since 1970. Decoding ignores unknown
// keys and fills in missing ones (but a source in a status needs its `name`
// and `type`), so a CLI and a resident app from different builds still
// understand each other.

/// A request. The raw value is the line sent over the socket.
public enum IPCCommand: String, CaseIterable, Codable, Sendable {
    case toggle, show, hide, reload, status, quit
    /// Every source with its state (`vestal sources`).
    case sources
    /// One source's data, fetched now or cached (`vestal fetch`);
    /// needs `IPCRequest.source`.
    case fetch
    /// The render model of a view with the instance's data (`vestal
    /// render`); takes `view` and `press`.
    case render
    /// An expression's outputs with the instance's data (`vestal
    /// eval`); needs `expr`, takes `source`, `template` and `at`.
    case eval
    /// A long-lived connection that streams the render model;
    /// takes `role`, `protocol`, `minor`,
    /// `client`, `capabilities`, `whileHidden`, `control` and `view`. The
    /// server hands it to its `subscriptionHandler`, never to the request
    /// handler.
    case subscribe
    /// A key for the dashboard, as if typed on it (`vestal press`);
    /// needs `key`.
    case press
    /// A render model drawn offscreen by the instance's UI (`vestal
    /// screenshot` on Linux); takes `model` (a snapshot file; without one,
    /// `view` rendered now), `path` (the PNG) and `frames`. A UI that can't
    /// answers with `code: unsupported`.
    case screenshot
}

/// A command with its arguments. On the wire it is the bare command word
/// when there are none, which every server understands, and a JSON object
/// otherwise: `{"cmd":"show","view":"focus"}`,
/// `{"cmd":"fetch","raw":true,"source":"system","timeout":10}`. A server
/// ignores JSON keys it doesn't know, so later arguments stay compatible.
public struct IPCRequest: Codable, Equatable, Sendable {
    public var command: IPCCommand
    /// The view `show` and `toggle` open.
    public var view: String?
    /// `fetch`: the source's name.
    public var source: String?
    /// `fetch`: the data before `transform`.
    public var raw: Bool?
    /// `fetch`: the latest snapshot; nothing is fetched.
    public var cached: Bool?
    /// `fetch`: seconds the fetch may take.
    public var timeout: Double?
    /// `render`: keys to press first, in order.
    public var press: [String]?
    /// `eval`: the expression (or text, with `template`).
    public var expression: String?
    /// `eval`: read `expression` as a text field.
    public var template: Bool?
    /// `render`, `eval`: the time `now` gives, in epoch seconds;
    /// `screenshot`: the time clock faces and the `sky` show.
    public var at: Double?
    /// `subscribe`: `ui`, `observer` or `control` (an observer with control).
    public var role: String?
    /// `subscribe`: the protocol major versions the client speaks.
    public var protocols: [Int]?
    /// `subscribe`: the `minor` the client understands.
    public var minor: Int?
    /// `subscribe`: the client's name and version, for logs.
    public var client: String?
    /// `subscribe`: what a UI can do: `copy`, `notify`, `screenshot`.
    public var capabilities: [String]?
    /// `subscribe`: keep evaluating while the dashboard is hidden.
    public var whileHidden: Bool?
    /// `subscribe`: an observer whose `invoke`, `key`, `hide` and `view`
    /// count.
    public var control: Bool?
    /// `press`: the key, in the hotkey grammar.
    public var key: String?
    /// `screenshot`: the render model to draw, a snapshot file.
    public var model: String?
    /// `screenshot`: the PNG to write, an absolute path (nil: none).
    public var path: String?
    /// `screenshot`: the frames file to write, an absolute path.
    public var frames: String?
    /// `screenshot`: the moving background's moment, in seconds.
    public var backgroundTime: Double?

    public init(_ command: IPCCommand, view: String? = nil, source: String? = nil, raw: Bool? = nil,
                cached: Bool? = nil, timeout: Double? = nil) {
        self.command = command
        self.view = view
        self.source = source
        self.raw = raw
        self.cached = cached
        self.timeout = timeout
    }

    /// The commands that take a `view`.
    public static let viewCommands: Set<IPCCommand> = [.show, .toggle, .render, .screenshot, .subscribe]

    /// How long the source of a `fetch` may take: at most 5 minutes.
    var fetchTimeout: TimeInterval { min(max(timeout ?? IPC.defaultFetchTimeout, 0), 300) }

    /// How long the instance gets to answer. A client waits a second more, so
    /// that it hears why there is no answer.
    var replyTimeout: TimeInterval {
        switch command {
        case .fetch: fetchTimeout + 2
        case .render, .eval: 14
        case .screenshot: 10  // the UI has to lay out and draw
        default: 4
        }
    }

    enum CodingKeys: String, CodingKey {
        case command = "cmd", expression = "expr", protocols = "protocol"
        case view, source, raw, cached, timeout, press, template, at, role, minor, client, capabilities, whileHidden
        case control, key, model, path, frames, backgroundTime
    }

    /// The request line, without its newline.
    public var wireLine: String {
        guard self != IPCRequest(command) else { return command.rawValue }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // JSON has no such numbers (`--at inf`). As a string the server refuses it.
        encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? command.rawValue
    }

    /// Parses a request line (surrounding whitespace ignored). The error is
    /// the message to send back.
    public static func parse(_ line: String) -> Result<IPCRequest, IPCRequestError> {
        struct Name: Decodable { var cmd: String }
        let text = line.trimmingCharacters(in: .whitespacesAndNewlines), data = Data(text.utf8)
        let isJSON = text.hasPrefix("{")
        let expected = "one of \(IPCCommand.allCases.map(\.rawValue).joined(separator: ", "))"
        func failure(_ message: String) -> Result<IPCRequest, IPCRequestError> { .failure(IPCRequestError(message)) }
        do {
            let name = isJSON ? try JSONDecoder().decode(Name.self, from: data).cmd : text
            guard let command = IPCCommand(rawValue: name) else {
                return failure(text.isEmpty ? "empty request (expected \(expected))" : "unknown command '\(name)' (expected \(expected))")
            }
            guard isJSON else { return .success(IPCRequest(command)) }
            let request = try JSONDecoder().decode(IPCRequest.self, from: data)
            guard request.view == nil || viewCommands.contains(command) else { return failure("'\(name)' takes no view") }
            return .success(request)
        } catch DecodingError.keyNotFound {
            return failure("invalid request: \"cmd\" must be a string (\(expected))")
        } catch DecodingError.typeMismatch(_, let context), DecodingError.valueNotFound(_, let context),
                DecodingError.dataCorrupted(let context) {
            return failure("invalid request: " + (context.codingPath.first.map { "\"\($0.stringValue)\" has the wrong type" } ?? "not a JSON object, or a number in it doesn't fit"))
        } catch {
            return failure("invalid request: \(error)")
        }
    }
}

/// One source as `vestal sources` lists it.
public struct IPCSourceInfo: Codable, Equatable, Sendable {
    public var name: String
    public var type: String
    public var refresh: String
    /// "always" or "visible".
    public var when: String
    /// "config", "builtin", "inline" or "health" (a systemHealth host).
    public var origin: String
    /// The main view's widgets that read it, as `view/widget`.
    public var usedBy: [String] = []
    public var fetchedAt: Date?
    public var lastError: String?
    /// A note from the last fetch (an info diagnostic).
    public var info: String?
    /// Bytes of data held; nil without data.
    public var size: Int?
    /// "ok", "error", "idle" (visible-only and not read, or not yet
    /// fetched) or "cache" (read from the disk cache: no instance runs).
    public var status: String
}


public struct IPCRequestError: Error, Equatable, Sendable {
    public var message: String
    public init(_ message: String) { self.message = message }
}

/// One source as `vestal status` reports it.
public struct IPCSourceStatus: Codable, Equatable, Sendable {
    public var name: String
    public var type: String
    /// The last successful fetch (or the cached one); nil if there is none.
    public var fetchedAt: Date?
    /// Why the last fetch failed; nil if it succeeded.
    public var lastError: String?

    /// Seconds since `fetchedAt`; nil if nothing was fetched yet.
    public func age(at now: Date = Date()) -> TimeInterval? {
        fetchedAt.map { now.timeIntervalSince($0) }
    }
}

/// The payload of a `status` reply. Every key is optional on the wire.
public struct IPCStatus: Codable, Equatable, Sendable {
    public var pid: Int32
    /// Version and build, e.g. "0.5.0 (abc1234)".
    public var version: String
    /// Whether the dashboard is on screen.
    public var visible: Bool
    /// The config file in use; nil when running on the built-in defaults.
    public var configPath: String?
    /// The built-in hotkey as configured; nil when none is registered.
    public var hotkey: String?
    /// Config warnings (unknown keys, parse errors, ...).
    public var warnings: [String] = []
    public var sources: [IPCSourceStatus] = []
    /// This machine's stats when the status was taken; nil from an app that
    /// doesn't report them (or an older build).
    public var stats: SystemStatsSample?
    /// The view on screen; nil while hidden (or from an older build).
    public var view: String?
}

extension IPCStatus {
    enum CodingKeys: String, CodingKey {
        case pid, version, visible, configPath, hotkey, warnings, sources, stats, view
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pid        = try c.decodeIfPresent(Int32.self, forKey: .pid) ?? 0
        version    = try c.decodeIfPresent(String.self, forKey: .version) ?? ""
        visible    = try c.decodeIfPresent(Bool.self, forKey: .visible) ?? false
        configPath = try c.decodeIfPresent(String.self, forKey: .configPath)
        hotkey     = try c.decodeIfPresent(String.self, forKey: .hotkey)
        warnings   = try c.decodeIfPresent([String].self, forKey: .warnings) ?? []
        sources    = try c.decodeIfPresent([IPCSourceStatus].self, forKey: .sources) ?? []
        // Stats from another build may not decode; the rest of the status
        // still does.
        stats      = try? c.decodeIfPresent(SystemStatsSample.self, forKey: .stats)
        view       = try? c.decodeIfPresent(String.self, forKey: .view)
    }
}

/// A reply: `ok`, plus `error` when it failed or `status` for `status`, and
/// `message`, something the CLI should tell the user although it worked
/// (`show` on a headless instance says there is no window). New kinds of payload go in as
/// further optional fields.
public struct IPCResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public var error: String?
    public var status: IPCStatus?
    public var message: String?
    /// What kind of failure: `not-found` (exit 4), `unsupported` (exit 5) or
    /// `timed-out`.
    public var code: String?
    /// For `sources`: every source.
    public var sources: [IPCSourceInfo]?
    /// For `fetch`: the data (a string for `raw` sources).
    public var data: AnyJSON?
    /// For `fetch`: when that data was fetched.
    public var fetchedAt: Date?
    /// For `render` and `eval`: the sources they read that have no data.
    public var missing: [String]?
    /// For `render`: the widgets not drawn because their source has no data.
    public var hidden: [HiddenWidget]?

    public init(ok: Bool, error: String? = nil, status: IPCStatus? = nil, message: String? = nil,
                code: String? = nil, sources: [IPCSourceInfo]? = nil, data: AnyJSON? = nil,
                fetchedAt: Date? = nil, missing: [String]? = nil, hidden: [HiddenWidget]? = nil) {
        self.ok = ok
        self.error = error
        self.status = status
        self.message = message
        self.code = code
        self.sources = sources
        self.data = data
        self.fetchedAt = fetchedAt
        self.missing = missing
        self.hidden = hidden
    }

    /// `{"ok":true}`
    public static let ok = IPCResponse(ok: true)

    /// `code` of a failure about something that doesn't exist (exit 4).
    public static let notFound = "not-found"
    /// `code` of a request this instance can't carry out, such as a
    /// screenshot without a UI (exit 5).
    public static let unsupported = "unsupported"
    /// `code` of the server's own reply when the app took too long: the
    /// request was dropped if the app had not started on it.
    public static let timedOut = "timed-out"

    /// `{"error":message,"ok":false}`
    public static func failure(_ message: String) -> IPCResponse {
        IPCResponse(ok: false, error: message)
    }

    /// `{"ok":true,"status":{...}}`
    public static func status(_ status: IPCStatus) -> IPCResponse {
        IPCResponse(ok: true, status: status)
    }

    /// The wire form: compact JSON with sorted keys, then "\n". JSON escapes
    /// control characters inside strings, so this is always a single line.
    public func jsonLine() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .secondsSince1970
        var data = (try? encoder.encode(self)) ?? Data(#"{"error":"reply could not be encoded","ok":false}"#.utf8)
        data.append(UInt8(ascii: "\n"))
        return data
    }

    /// Parses one reply line; the trailing newline is optional.
    public init(jsonLine: Data) throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        self = try decoder.decode(IPCResponse.self, from: jsonLine)
    }
}
