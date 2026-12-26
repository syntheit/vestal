import Foundation
import VestalCore
import XCTest

/// An http source's `timeout` bounds the whole request: a server that sends
/// a byte now and then (so the connection is never idle) can't hold a
/// fetch open.
final class HTTPDeadlineTests: XCTestCase {
    func testATricklingServerTimesOutAfterTheSourceTimeout() async throws {
        // A 200 whose 60-byte body comes one byte every 0.1 s.
        let server = try LocalHTTPServer { _, write in
            var open = write("HTTP/1.1 200 OK\r\nContent-Length: 60\r\nContent-Type: text/plain\r\n\r\n")
            for _ in 0..<60 where open {
                open = write("a")
                Thread.sleep(forTimeInterval: 0.1)
            }
        }
        defer { server.stop() }
        var source = http("http://127.0.0.1:\(server.port)/")
        source.timeout = "1s"
        let started = Date()
        do {
            _ = try await LiveFetcher().fetch(source)
            XCTFail("the fetch should have timed out")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut, "\(error)")
        }
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(elapsed, 3, "the idle timeout alone would wait for the whole trickle (6 s)")
    }

    func testAFinishedRequestLetsGoOfItsSessionBeforeTheTimeout() async throws {
        #if os(Linux)
        let server = try LocalHTTPServer { _, write in _ = write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}") }
        defer { server.stop() }
        var source = http("http://127.0.0.1:\(server.port)/")
        source.timeout = "60s"
        _ = try await LiveFetcher().fetch(source)
        let before = try openPipesAndSockets()
        for _ in 0..<20 { _ = try await LiveFetcher().fetch(source) }
        // Sessions close on their own queues, a moment later.
        let deadline = Date().addingTimeInterval(5)
        var open = try openPipesAndSockets()
        while open > before + 4 && Date() < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
            open = try openPipesAndSockets()
        }
        XCTAssertLessThanOrEqual(open, before + 4, "20 requests kept their sessions")
        #else
        throw XCTSkip("counts /proc/self/fd, Linux only")
        #endif
    }
}
