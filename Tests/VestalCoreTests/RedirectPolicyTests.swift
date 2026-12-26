import Foundation
@testable import VestalCore
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class RedirectPolicyTests: XCTestCase {
    private func request(_ url: String, _ headers: [String: String] = [:]) -> URLRequest {
        var r = URLRequest(url: URL(string: url)!)
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        return r
    }

    func testSameHostKeepsHeaders() {
        let old = request("https://api.example.com/a", ["X-Api-Key": "k", "Authorization": "Bearer t"])
        let new = request("https://API.example.com:443/b", ["X-Api-Key": "k", "Authorization": "Bearer t"])
        XCTAssertEqual(RedirectPolicy.follow(from: old, to: new), new)
    }

    func testSchemeDowngradeAndNonWebTargetsAreRefused() {
        let old = request("https://api.example.com/a", ["X-Api-Key": "k"])
        XCTAssertNil(RedirectPolicy.follow(from: old, to: request("http://api.example.com/a")))
        XCTAssertNil(RedirectPolicy.follow(from: old, to: request("file:///etc/passwd")))
        XCTAssertNil(RedirectPolicy.follow(from: old, to: request("ftp://api.example.com/a")))
    }

    func testOtherHostOrPortStripsConfiguredHeaders() throws {
        let headers = ["X-Api-Key": "k", "Authorization": "Basic abc", "Accept": "application/json"]
        let old = request("https://api.example.com/a", headers)
        for target in ["https://evil.example.net/a", "https://api.example.com:8443/a", "https://api.example.org/a"] {
            let out = try XCTUnwrap(RedirectPolicy.follow(from: old, to: request(target, headers)), target)
            XCTAssertNil(out.value(forHTTPHeaderField: "X-Api-Key"), target)
            XCTAssertNil(out.value(forHTTPHeaderField: "Authorization"), target)
            XCTAssertNil(out.value(forHTTPHeaderField: "Accept"), target)
            XCTAssertEqual(out.url?.absoluteString, target)
        }
        // A header the redirect adds itself survives; credentials always go.
        var added = request("https://evil.example.net/a", ["Referer": "r", "Cookie": "s=1"])
        added.setValue("x", forHTTPHeaderField: "Authorization")
        let out = try XCTUnwrap(RedirectPolicy.follow(from: request("https://api.example.com/a"), to: added))
        XCTAssertEqual(out.value(forHTTPHeaderField: "Referer"), "r")
        XCTAssertNil(out.value(forHTTPHeaderField: "Cookie"))
        XCTAssertNil(out.value(forHTTPHeaderField: "Authorization"))
    }

    /// A body may hold a token: it goes to no other origin.
    func testAPostIsNotSentToAnotherOrigin() {
        func post(_ url: String) -> URLRequest {
            var r = request(url)
            r.httpMethod = "POST"
            return r
        }
        let old = post("http://api.example.com/a")
        for target in ["http://api.example.com:8080/a", "https://api.example.com/a", "http://other.example.com/a"] {
            XCTAssertNil(RedirectPolicy.follow(from: old, to: post(target)), target)
            XCTAssertNotNil(RedirectPolicy.follow(from: old, to: request(target)), "\(target): became a GET")
        }
        XCTAssertNotNil(RedirectPolicy.follow(from: old, to: post("http://api.example.com/b")))
    }

    func testRedirectsArriveWhereTheyPoint() async throws {
        let answer: @Sendable (LocalHTTPServer.Request, (String) -> Bool) -> Void = { request, write in
            let locations = ["/feed": "/feed/", "/a/b/rel": "../x/?q=1", "/hop/one": "two", "/q": "?q=1&r=/", "/hop/two": "three/"]
            if let location = locations[request.path] {
                _ = write("HTTP/1.1 301 Moved\r\nLocation: \(location)\r\nContent-Length: 0\r\n\r\n")
            } else {
                let body = "\"\(request.path)\""
                _ = write("HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)")
            }
        }
        let server = try LocalHTTPServer(answer)
        let other = try LocalHTTPServer { request, write in
            _ = write("HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:\(server.port)/end/?a=b\r\nContent-Length: 0\r\n\r\n")
        }
        defer { server.stop(); other.stop() }
        for (path, end) in ["/feed": "/feed/", "/a/b/rel": "/a/x/?q=1", "/hop/one": "/hop/three/", "/q": "/q?q=1&r=/"] {
            let data = try await LiveFetcher().fetch(http("http://127.0.0.1:\(server.port)\(path)"))
            XCTAssertEqual(String(decoding: data, as: UTF8.self), "\"\(end)\"", path)
        }
        let data = try await LiveFetcher().fetch(http("http://127.0.0.1:\(other.port)/"))
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "\"/end/?a=b\"")
    }

    func testAPostStopsAtARedirectToAnotherPort() async throws {
        let target = try LocalHTTPServer { _, write in _ = write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}") }
        let server = try LocalHTTPServer { _, write in
            _ = write("HTTP/1.1 307 Moved\r\nLocation: http://127.0.0.1:\(target.port)/\r\nContent-Length: 0\r\n\r\n")
        }
        defer { server.stop(); target.stop() }
        var source = http("http://127.0.0.1:\(server.port)/")
        source.method = "POST"
        source.body = .string("token")
        do {
            _ = try await LiveFetcher().fetch(source)
            XCTFail("followed")
        } catch { XCTAssertEqual("\(error)", "HTTP 307") }
        XCTAssertEqual(target.requests.count, 0)
    }

    func testUpgradeToHttpsStripsBecausePortChanges() throws {
        let old = request("http://api.example.com/a", ["X-Api-Key": "k"])
        let out = try XCTUnwrap(RedirectPolicy.follow(from: old, to: request("https://api.example.com/a", ["X-Api-Key": "k"])))
        XCTAssertNil(out.value(forHTTPHeaderField: "X-Api-Key"))
    }
}
