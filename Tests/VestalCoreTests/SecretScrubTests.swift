import Foundation
@testable import VestalCore
import XCTest

final class SecretScrubTests: XCTestCase {
    private let secret = "p@ss w/rd+1&x=é"

    private func store() -> SecretStore {
        let s = SecretStore(["e": SecretConfig(env: "TOKEN")], environment: ["TOKEN": secret])
        // Values are read on first use; scrub only knows what was read.
        let done = expectation(description: "read")
        Task { _ = try? await s.value("e"); done.fulfill() }
        wait(for: [done], timeout: 5)
        return s
    }

    func testExactAndPercentEncodedForms() {
        let s = store()
        XCTAssertEqual(s.scrub("a \(secret) b"), "a <secret> b")
        let query = secret.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!
        let strict = secret.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        XCTAssertNotEqual(query, strict)
        XCTAssertEqual(s.scrub("https://x/?t=\(query)&u=1"), "https://x/?t=<secret>&u=1")
        XCTAssertEqual(s.scrub("https://x/?t=\(strict)"), "https://x/?t=<secret>")
    }

    func testBase64FormsAndBasicHeader() {
        let s = store()
        let b64 = Data(secret.utf8).base64EncodedString()
        XCTAssertEqual(s.scrub("v=\(b64);"), "v=<secret>;")
        let url = b64.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        XCTAssertEqual(s.scrub("v=\(url);"), "v=<secret>;")
        let basic = Data("alice:\(secret)".utf8).base64EncodedString()
        XCTAssertEqual(s.scrub("Authorization: Basic \(basic)"), "Authorization: Basic <secret>")
        XCTAssertEqual(s.scrub("Basic authentication failed"), "Basic authentication failed")
    }

    func testStripQueriesFromUrlsInErrorText() {
        XCTAssertEqual(SecretStore.stripQueries("could not load https://api.example.com/v1/x?key=abc&b=2 (timed out)"),
                       "could not load https://api.example.com/v1/x?... (timed out)")
        XCTAssertEqual(SecretStore.stripQueries("\"http://h/p?q=1\" and https://h2/a?z"), "\"http://h/p?...\" and https://h2/a?...")
        XCTAssertEqual(SecretStore.stripQueries("is it ok? https://h/plain"), "is it ok? https://h/plain")
    }

    private func store(_ value: String) -> SecretStore {
        let s = SecretStore(["e": SecretConfig(env: "TOKEN")], environment: ["TOKEN": value])
        let done = expectation(description: "read")
        Task { _ = try? await s.value("e"); done.fulfill() }
        wait(for: [done], timeout: 5)
        return s
    }

    func testLowercasePercentEscapesAndUnpaddedBase64url() {
        let s = store("ab/cd/ef+gh")
        XCTAssertEqual(s.scrub("t=ab%2fcd%2fef%2bgh;"), "t=<secret>;")
        XCTAssertEqual(s.scrub("t=ab%2Fcd%2Fef%2Bgh;"), "t=<secret>;")
        let wide = store("\u{FF}\u{FF}\u{FF}\u{FF}")  // base64url "w7_Dv8O_w78"
        XCTAssertEqual(wide.scrub("v=w7_Dv8O_w78."), "v=<secret>.")
    }

    func testBasicHeaderWithoutASecretIsLeftAlone() {
        let s = store()
        let other = Data("alice:hunter2hunter2".utf8).base64EncodedString()
        XCTAssertEqual(s.scrub("Authorization: Basic \(other)"), "Authorization: Basic \(other)")
    }

    func testShortSecretsDoNotCorruptOrdinaryText() {
        let s = store("x")
        XCTAssertEqual(s.scrub("createAction x"), "createAction <secret>")
        let three = store("abc")
        XCTAssertEqual(three.scrub("YWJj abc"), "YWJj <secret>")
    }

    // MARK: What fetches

    /// A command that fails with the token in its message, as `vestal fetch`,
    /// `vestal render` and the running instance report it.
    @MainActor
    func testNoCallerShowsASecretInAnError() async throws {
        let home = try makeTemporaryDirectory()
        let config = home.appendingPathComponent("config.json").path
        try Data(#"""
            { "secrets": { "t": { "env": "TOKEN" } },
              "sources": { "s": { "type": "command", "argv": ["sh", "-c", "echo \"no: $T\" >&2; exit 1"], "env": { "T": "{{ $secrets.t }}" } } },
              "views": { "main": { "children": [{ "type": "text", "source": "s", "text": "x" }] } } }
            """#.utf8).write(to: URL(fileURLWithPath: config))
        let environment = ["VESTAL_CONFIG": config, "TOKEN": secret]
        let cache = SnapshotCache(directory: home.path + "/cache")
        let client: SourceCommands.Client = { _ in throw IPCError.notRunning(path: "/nowhere") }
        let message = "sh exited with status 1: no: <secret>"

        let fetched = SourceCommands.fetch(["s"], environment: environment, home: home.path, platform: SourcePlatform(),
                                           client: client, cache: cache)
        XCTAssertEqual(fetched.stderr, "vestal: s: \(message)\n")
        let rendered = RenderCommands.render([], environment: environment, home: home.path, platform: SourcePlatform(),
                                             client: client, cache: cache)
        XCTAssertTrue(rendered.stderr.contains(message), rendered.stderr)
        XCTAssertFalse((rendered.stderr + rendered.stdout).contains(secret), rendered.stderr)

        let loaded = ConfigLoader.load(path: config).config
        let runtime = AppRuntime(config: loaded, fetcher: LiveFetcher(), cache: nil,
                                 secrets: { SecretStore($0.secrets, environment: environment) })
        defer { runtime.shutdown() }
        guard case .failure(let error) = await runtime.fetchNow("s") else { return XCTFail("the command fails") }
        XCTAssertEqual(error.description, message)
        XCTAssertEqual(runtime.snapshot("s")?.lastError, message)
    }

    /// A note on data that did arrive, and what a failure says of the server.
    func testASecretInANoteIsHiddenAndTheRestOfAnErrorKept() async throws {
        struct Echo: SourceFetcher {
            func fetch(_ source: SourceConfig) async throws -> Data { Data() }
            func fetchResult(_ source: SourceConfig, name: String) async throws -> FetchResult {
                guard source.type == "http" else { return FetchResult(data: Data(), info: "left out \(source.path ?? "")") }
                var error = SourceError("busy: \(source.url ?? "")")
                error.retryAfter = 7
                throw error
            }
        }
        let store = store()
        let result = try await store.fetch(SourceConfig(type: "file", path: "{{ $secrets.e }}"), with: Echo())
        XCTAssertEqual(result.info, "left out <secret>")
        do {
            _ = try await store.fetch(SourceConfig(type: "http", url: "{{ $secrets.e }}"), with: Echo())
            XCTFail("it fails")
        } catch let error as SourceError {
            XCTAssertEqual(error.description, "busy: <secret>")
            XCTAssertEqual(error.retryAfter, 7)
        }
    }
}
