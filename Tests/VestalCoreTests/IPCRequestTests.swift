import Foundation
@testable import VestalCore
import XCTest

/// Request lines: bare words and JSON (`{"cmd": "show", "view": "focus"}`).
final class IPCRequestTests: XCTestCase {
    func testWireForm() {
        XCTAssertEqual(IPCRequest(.show).wireLine, "show", "no arguments: the bare word every server knows")
        XCTAssertEqual(IPCRequest(.toggle, view: "focus").wireLine, #"{"cmd":"toggle","view":"focus"}"#)
        XCTAssertEqual(IPCRequest(.show, view: "a\"b").wireLine, #"{"cmd":"show","view":"a\"b"}"#)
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

    /// What the instance gives itself is always less than what the client waits.
    func testDeadlines() {
        XCTAssertEqual(IPCRequest(.toggle).replyTimeout, 4)
        XCTAssertEqual(IPCRequest(.render).replyTimeout, 14)
        XCTAssertEqual(IPCRequest(.fetch).replyTimeout, 32)
        XCTAssertEqual(IPCRequest(.fetch, timeout: 600).fetchTimeout, 300)
        XCTAssertEqual(IPCRequest(.fetch, timeout: 600).replyTimeout, 302)
        XCTAssertEqual(IPCRequest(.fetch, timeout: -1).replyTimeout, 2)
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
