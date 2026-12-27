import Foundation
@testable import VestalCore
import XCTest

/// Request lines: bare words and JSON (`{"cmd": "show", "view": "focus"}`).
final class IPCRequestTests: XCTestCase {
    func testWireForm() {
        XCTAssertEqual(IPCRequest(.show).wireLine, "show", "no arguments: the bare word every server knows")
        XCTAssertEqual(IPCRequest(.toggle, view: "focus").wireLine, #"{"cmd":"toggle","view":"focus"}"#)
        XCTAssertEqual(IPCRequest(.show, view: "a\"b").wireLine, #"{"cmd":"show","view":"a\"b"}"#)
        var endless = IPCRequest(.render)
        endless.at = .infinity
        XCTAssertEqual(IPCRequest.parse(endless.wireLine), .failure(IPCRequestError("invalid request: \"at\" has the wrong type")))
    }

    /// The lines that the commands and the daemon of 0.5.0 (70cc196, headless)
    /// wrote, with other paths, numbers and process ids: they parse, and are
    /// written the same today.
    func testTheLinesOf050() throws {
        for line in try String(contentsOf: Fixture.url("ipc-0.5.0/requests.txt"), encoding: .utf8).split(separator: "\n") {
            XCTAssertEqual(IPCRequest.parse(String(line)).map(\.wireLine), .success(String(line)))
        }
        for line in try String(contentsOf: Fixture.url("ipc-0.5.0/replies.txt"), encoding: .utf8).split(separator: "\n") {
            XCTAssertEqual(try String(decoding: IPCResponse(jsonLine: Data(line.utf8)).jsonLine(), as: UTF8.self), line + "\n")
        }
    }

    func testDeadlines() {
        XCTAssertEqual(IPCRequest(.toggle).replyTimeout, 4)
        XCTAssertEqual(IPCRequest(.render).replyTimeout, 14)
        XCTAssertEqual(IPCRequest(.fetch).replyTimeout, 32)
        XCTAssertEqual(IPCRequest(.fetch, timeout: 600).fetchTimeout, 300)
        XCTAssertEqual(IPCRequest(.fetch, timeout: 600).replyTimeout, 302)
        XCTAssertEqual(IPCRequest(.fetch, timeout: -1).replyTimeout, 2)
    }

    /// A server whose handler never replies.
    private func startSilentServer(replyTimeout: TimeInterval? = nil) throws -> String {
        let path = try makeSocketPath()
        let server = IPCServer(paths: [path], queue: DispatchQueue(label: "vestal.tests.ipc-silent"), replyTimeout: replyTimeout) { _, _ in }
        try server.start()
        addTeardownBlock { server.stop() }
        return path
    }

    func testTheServerGivesUpAtTheRequestsDeadlineBeforeTheClient() throws {
        let path = try startSilentServer()
        XCTAssertEqual(try IPCClient.send(IPCRequest(.fetch, timeout: 0), paths: [path]).code, IPCResponse.timedOut)
    }

    func testTheClientWaitsASecondLongerThanTheRequestsDeadline() throws {
        let path = try startSilentServer(replyTimeout: 10)
        XCTAssertThrowsError(try IPCClient.send(IPCRequest(.fetch, timeout: 0), paths: [path])) {
            XCTAssertEqual($0 as? IPCError, .timedOut(seconds: 3))
        }
    }

    func testAReplyIsReadAlthoughTheServerHungUpDuringTheRequest() throws {
        let path = try startSilentServer()
        let request = IPCRequest(.fetch, source: String(repeating: "x", count: 1 << 20))
        XCTAssertEqual(try IPCClient.send(request, paths: [path]).error, "request too long (limit 16384 bytes)")
    }

    func testParsing() {
        func parse(_ line: String) -> Result<IPCRequest, IPCRequestError> { IPCRequest.parse(line) }
        XCTAssertEqual(parse("status"), .success(IPCRequest(.status)))
        XCTAssertEqual(parse("  hide \r\n"), .success(IPCRequest(.hide)))
        XCTAssertEqual(parse(#"{"cmd": "show", "view": "focus"}"#), .success(IPCRequest(.show, view: "focus")))
        XCTAssertEqual(parse(#"  {"cmd":"toggle"}  "#), .success(IPCRequest(.toggle)))
        XCTAssertEqual(parse(#"{"cmd": "show", "view": null, "later": 1}"#), .success(IPCRequest(.show)),
                       "keys from later versions are ignored")

        let known = "toggle, show, hide, reload, status, quit, sources, fetch, render, eval, subscribe, press, screenshot"
        XCTAssertEqual(parse("bogus"), .failure(IPCRequestError("unknown command 'bogus' (expected one of \(known))")))
        XCTAssertEqual(parse(""), .failure(IPCRequestError("empty request (expected one of \(known))")))
        XCTAssertEqual(parse(#"{"cmd": "fly"}"#), .failure(IPCRequestError("unknown command 'fly' (expected one of \(known))")))
        XCTAssertEqual(parse(#"{"view": "x"}"#),
                       .failure(IPCRequestError("invalid request: \"cmd\" must be a string (one of \(known))")))
        XCTAssertEqual(parse(#"{"cmd": "hide", "view": "x"}"#), .failure(IPCRequestError("'hide' takes no view")))
        XCTAssertEqual(parse(#"{"cmd": "show", "view": 3}"#),
                       .failure(IPCRequestError("invalid request: \"view\" has the wrong type")))
        for wrong in [#""at": "2020""#, #""press": "2""#, #""press": ["2", 3]"#, #""raw": 1"#, #""protocol": 1"#] {
            let key = wrong.split(separator: "\"")[0]
            XCTAssertEqual(parse(#"{"cmd": "render", \#(wrong)}"#), .failure(IPCRequestError("invalid request: \"\(key)\" has the wrong type")), wrong)
        }
        for bad in ["{nope", #"{"cmd": "subscribe", "minor": 1.5}"#] {
            guard case .failure(let error) = parse(bad) else { XCTFail(bad); continue }
            XCTAssertTrue(error.message.hasPrefix("invalid request: "), error.message)
        }
        XCTAssertEqual(parse("[1]"), .failure(IPCRequestError("unknown command '[1]' (expected one of \(known))")))
    }

    func testOverTheSocket() throws {
        let queue = DispatchQueue(label: "vestal.tests.ipc-request")
        let dir = try makeSocketDirectory()

        let seen = Locked<[IPCRequest]>([])
        let server = IPCServer(paths: [dir + "/a.sock"], queue: queue) { request, reply in
            seen.append(request)
            reply(.ok)
        }
        try server.start()
        addTeardownBlock { server.stop() }
        XCTAssertEqual(try IPCClient.send(.show, paths: [dir + "/a.sock"]), .ok)
        XCTAssertEqual(try IPCClient.send(IPCRequest(.toggle, view: "focus"), paths: [dir + "/a.sock"]), .ok)
        XCTAssertEqual(seen.value, [IPCRequest(.show), IPCRequest(.toggle, view: "focus")])
    }
}
