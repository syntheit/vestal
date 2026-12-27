import Foundation
@testable import VestalCore
import XCTest

// The data layer, the pure parts: hashing and canonical JSON, source
// definitions, inline and adapter-made sources, secrets, path expressions,
// histories, the cache's privacy rules and the built-in shapes.

final class CanonicalJSONTests: XCTestCase {
    func testSHA256KnownVectors() {
        XCTAssertEqual(SHA256.hex(""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(SHA256.hex("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(SHA256.hex("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
                       "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
        // Two blocks of padding.
        XCTAssertEqual(SHA256.hex(String(repeating: "a", count: 1000)),
                       "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3")
    }

    func testCanonicalTextSortsEscapesAndPrintsWholeNumbers() {
        let value: AnyJSON = .object([
            "b": .array([.int(1), .double(2.0), .double(2.5), .null, .bool(true)]),
            "a": .string("q\"\\\n\t\u{01}é"),
            "Z": .object([:]),
        ])
        XCTAssertEqual(value.canonicalText(), #"{"Z":{},"a":"q\"\\\n\t\u0001é","b":[1,2,2.5,null,true]}"#)
        XCTAssertEqual(AnyJSON.double(.nan).canonicalText(), "null")
        XCTAssertEqual(AnyJSON.decode(value.canonicalData()).map { $0.canonicalText() }, value.canonicalText())
    }
}

final class SourceDefinitionTests: XCTestCase {
    private func decode(_ json: String) throws -> SourceConfig {
        try JSONDecoder().decode(SourceConfig.self, from: Data(json.utf8))
    }

    func testPerTypeDefaults() throws {
        let system = try decode(#"{"type": "system"}"#)
        XCTAssertEqual(system.refresh, "3s")
        XCTAssertEqual(system.when, "visible")
        XCTAssertEqual(system.disks, ["/"])
        XCTAssertTrue(system.isVisibleOnly)
        let media = try decode(#"{"type": "media", "player": "Spotify"}"#)
        XCTAssertEqual(media.player, ["Spotify"])
        XCTAssertEqual(try decode(#"{"type": "media"}"#).player, ["auto"])
        let claude = try decode(#"{"type": "claude"}"#)
        XCTAssertEqual(claude.refresh, "5m")
        XCTAssertNil(claude.path)
        XCTAssertEqual(claude.when, "visible")
        XCTAssertEqual(claude.showRefreshSeconds, 60)
        XCTAssertEqual(try decode(#"{"type": "claude", "argv": ["x"]}"#).argv, ["x"])
        XCTAssertNil(try decode(#"{"type": "claude", "path": "~/.claude/projects"}"#).path, "ignored")
        let codex = try decode(#"{"type": "codex"}"#)
        XCTAssertEqual(codex.refresh, "5m")
        XCTAssertEqual(codex.when, "visible")
        XCTAssertEqual(codex.showRefreshSeconds, 60)
        XCTAssertEqual(try decode(#"{"type": "codex", "refresh": "30s"}"#).showRefreshSeconds, 30)
        let file = try decode(#"{"type": "file", "path": "~/x.json"}"#)
        XCTAssertEqual(file.refresh, "30s")
        XCTAssertEqual(file.when, "always")
        let http = try decode(#"{"type": "http", "url": "https://x.example", "method": "post", "when": "sometimes"}"#)
        XCTAssertEqual(http.refresh, "30m")
        XCTAssertEqual(http.method, "POST")
        XCTAssertEqual(http.when, "always", "an unknown value is the type's default")
        XCTAssertEqual(try decode(#"{"type": "eventkit", "ics": "~/cal.ics"}"#).ics, ["~/cal.ics"])
        XCTAssertEqual(SourceConfig(type: "system"), system)
    }

    func testCanonicalJSONFillsDefaultsSoEquivalentDefinitionsShareAName() throws {
        let short = try decode(#"{"type": "media"}"#)
        let long = try decode(#"{"type": "media", "player": ["auto"], "refresh": "3s", "when": "visible", "cache": true}"#)
        XCTAssertEqual(short.canonicalJSON, long.canonicalJSON)
        XCTAssertEqual(short.inlineName, long.inlineName)
        XCTAssertTrue(short.inlineName.hasPrefix("inline:"))
        XCTAssertEqual(short.inlineName, "inline:38c8c4dc", "another name loses the cache and the histories")
        XCTAssertNotEqual(short.inlineName, try decode(#"{"type": "media", "player": "Music"}"#).inlineName)
        // Text is hashed as written: a secret counts by its name.
        let a = try decode(#"{"type": "http", "url": "https://x.example/?k={{ $secrets.k }}"}"#)
        XCTAssertTrue(a.canonicalJSON.contains("{{ $secrets.k }}"))
        XCTAssertEqual(a.definitionHash.count, 64)
    }

    func testInlineSourcesBecomeNamedSourcesAndDedupe() {
        let json = """
        {
          "widgets": {
            "a": { "type": "agendaList", "source": { "type": "file", "path": "/tmp/a.json" } },
            "b": { "type": "keyValueList", "source": { "path": "/tmp/a.json", "type": "file", "refresh": "30s" },
                   "items": [{ "label": "x", "pick": "x" }] }
          },
          "views": { "main": { "order": ["a", "b"] } }
        }
        """
        let loaded = ConfigLoader.load(data: Data(json.utf8))
        let name = SourceConfig(type: "file", path: "/tmp/a.json").inlineName
        XCTAssertEqual(TreeReaders(config: loaded.config).readers(of: name), ["main/a", "main/b"], "the same definition shares one source")
        XCTAssertEqual(loaded.config.sources[name], SourceConfig(type: "file", path: "/tmp/a.json"))
        XCTAssertEqual(loaded.config.origin(ofSource: name), "inline")
        XCTAssertEqual(loaded.warnings, [], "an inline source is valid where a name is")
    }

    func testTheV03WidgetsReadTheirSources() throws {
        let loaded = ConfigLoader.load(path: Fixture.example("full.json").path)
        let config = loaded.config
        let spotify = SourceConfig(type: "media", player: ["Spotify"])
        XCTAssertEqual(config.sources[spotify.inlineName], spotify)
        XCTAssertEqual(config.origin(ofSource: spotify.inlineName), "inline")
        XCTAssertEqual(config.origin(ofSource: "system"), "builtin")
        XCTAssertEqual(config.origin(ofSource: "rates"), "config")

        let readers = TreeReaders(config: config)
        XCTAssertEqual(readers.readers(of: "system"), ["main/systemBar", "main/spotify", "main/systems"])
        XCTAssertEqual(readers.readers(of: spotify.inlineName), ["main/spotify"])
        XCTAssertEqual(readers.readers(of: "claude"), ["main/systemBar"], "the claudeUsage item reads the named source")
        XCTAssertEqual(readers.readers(of: "rates"), ["main/exchange"])
        XCTAssertEqual(readers.readers(of: "media"), [], "the built-in media source has no reader in a v0.3 layout")
    }

    func testDefaultsDefineTheBuiltInSources() {
        let sources = DefaultConfig.config.sources
        XCTAssertEqual(sources["system"], SourceConfig(type: "system"))
        XCTAssertEqual(sources["media"], SourceConfig(type: "media", player: ["auto"]))
        XCTAssertEqual(sources["claude"], SourceConfig(type: "claude"))
        XCTAssertEqual(sources["codex"], SourceConfig(type: "codex"))
    }
}

final class SecretsTests: XCTestCase {
    func testSecretsAreReadOnceTrimmedAndScrubbed() async throws {
        let dir = try makeTemporaryDirectory()
        let file = dir.appendingPathComponent("token")
        try "  file-secret-value\n".write(to: file, atomically: true, encoding: .utf8)
        let store = SecretStore([
            "f": SecretConfig(file: file.path),
            "e": SecretConfig(env: "TOKEN"),
            "c": SecretConfig(command: ["echo", "command-secret"]),
        ], environment: ["TOKEN": "env-secret"])
        let fromFile = try await store.value("f"), fromEnv = try await store.value("e")
        let fromCommand = try await store.value("c")
        XCTAssertEqual(fromFile, "file-secret-value")
        XCTAssertEqual(fromEnv, "env-secret")
        XCTAssertEqual(fromCommand, "command-secret")
        try "changed".write(to: file, atomically: true, encoding: .utf8)
        let again = try await store.value("f")
        XCTAssertEqual(again, "file-secret-value", "read once per load")
        XCTAssertEqual(store.scrub("401 for https://x/?t=env-secret and command-secret"),
                       "401 for https://x/?t=<secret> and <secret>")

        let source = SourceConfig(type: "http", url: "https://x.example/{{ $secrets.e }}",
                                  headers: ["Authorization": "Bearer {{ $secrets.f }}"])
        let resolved = try await store.resolve(source)
        XCTAssertEqual(resolved.url, "https://x.example/env-secret")
        XCTAssertEqual(resolved.headers, ["Authorization": "Bearer file-secret-value"])
    }

    /// A command that prints `value 1`, `value 2`… and the number of times it ran.
    private func counter(_ directory: URL, before: String = "") -> (argv: [String], runs: () -> Int) {
        let log = directory.appendingPathComponent("runs").path
        return (["sh", "-c", "echo x >> \"$0\"; \(before) echo value $(wc -l < \"$0\")", log],
                { (try? String(contentsOfFile: log, encoding: .utf8))?.count { $0 == "x" } ?? 0 })
    }

    func testSourcesThatWaitTogetherShareOneRun() async throws {
        let command = counter(try makeTemporaryDirectory(), before: "sleep 0.3;")
        let store = SecretStore(["c": SecretConfig(command: command.argv)])
        let cancelled = Task { try await store.value("c") }
        let others = (0..<3).map { _ in Task { try await store.value("c") } }
        try await Task.sleep(nanoseconds: 100_000_000)
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            XCTFail("a cancelled fetch does not wait for the command")
        } catch {}
        for other in others {
            let value = try await other.value
            XCTAssertEqual(value, "value 1")
        }
        XCTAssertEqual(command.runs(), 1)
    }

    func testAFailedRunIsTriedAgainAndSaysWhy() async throws {
        let command = counter(try makeTemporaryDirectory(), before: "[ $(wc -l < \"$0\") = 1 ] && { echo not logged in >&2; exit 4; };")
        let store = SecretStore(["c": SecretConfig(command: command.argv)])
        do {
            _ = try await store.value("c")
            XCTFail("the first run fails")
        } catch { XCTAssertEqual("\(error)", "secret \"c\": sh exited with status 4: not logged in") }
        let value = try await store.value("c")
        XCTAssertEqual(value, "value 2")
    }

    /// Answers a request that sends `accepted`, and refuses any other.
    private func server(accepting accepted: Locked<String>) throws -> LocalHTTPServer {
        let server = try LocalHTTPServer { request, write in
            let ok = request.path == "/" + accepted.value
            _ = write("HTTP/1.1 \(ok ? "200 OK" : "401 Unauthorized")\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}")
        }
        addTeardownBlock { server.stop() }
        return server
    }

    func testARefusedCommandSecretIsReadAgainButNotTooOften() async throws {
        let command = counter(try makeTemporaryDirectory(), before: "printf t;")
        let accepted = Locked("tvalue%201"), clock = FakeClock()
        let server = try server(accepting: accepted)
        let store = SecretStore(["c": SecretConfig(command: command.argv)], now: { clock.now })
        let source = http("http://127.0.0.1:\(server.port)/{{ $secrets.c | @uri }}")
        _ = try await store.fetch(source, with: LiveFetcher())
        XCTAssertEqual(server.requests.count, 1)

        // The token expires.
        accepted.mutate { $0 = "tvalue%202" }
        clock.advance(3600)
        _ = try await store.fetch(source, with: LiveFetcher())
        XCTAssertEqual(command.runs(), 2)
        XCTAssertEqual(server.requests.map(\.path), ["/tvalue%201", "/tvalue%201", "/tvalue%202"], "read once more, sent once more")
        XCTAssertEqual(store.scrub("tvalue 1, tvalue 2"), "<secret>, <secret>", "the replaced value too")

        // Nothing helps: the command runs every five minutes, not on every retry.
        accepted.mutate { $0 = "other" }
        for _ in 0..<6 {
            clock.advance(60)
            do {
                _ = try await store.fetch(source, with: LiveFetcher())
                XCTFail("refused")
            } catch { XCTAssertEqual("\(error)", "HTTP 401") }
        }
        XCTAssertEqual(command.runs(), 3)
    }

    func testARefusedFileSecretIsReadAgainAtOnce() async throws {
        let file = try makeTemporaryDirectory().appendingPathComponent("token")
        try "one".write(to: file, atomically: true, encoding: .utf8)
        let server = try server(accepting: Locked("two"))
        let store = SecretStore(["f": SecretConfig(file: file.path)])
        let source = http("http://127.0.0.1:\(server.port)/{{ $secrets.f }}")
        do {
            _ = try await store.fetch(source, with: LiveFetcher())
            XCTFail("refused")
        } catch { XCTAssertEqual("\(error)", "HTTP 401") }
        XCTAssertEqual(server.requests.count, 1, "an unchanged secret is not sent again")
        try "two".write(to: file, atomically: true, encoding: .utf8)
        _ = try await store.fetch(source, with: LiveFetcher())
        XCTAssertEqual(server.requests.map(\.path), ["/one", "/one", "/two"])
    }

    func testEverySourceTypeSendsARefusedSecretAgain() async throws {
        let file = try makeTemporaryDirectory().appendingPathComponent("token")
        let server = try server(accepting: Locked("two"))
        let base = "http://127.0.0.1:\(server.port)/", url = base + "{{ $secrets.f }}"
        var also = http(base + "two")
        also.also = [url]
        let sources = ["also": also, "ics": SourceConfig(type: "calendar", ics: [url]), "caldav": SourceConfig(type: "calendar", caldav: [url])]
        for (name, source) in sources {
            try "one".write(to: file, atomically: true, encoding: .utf8)
            let store = SecretStore(["f": SecretConfig(file: file.path)])
            try "two".write(to: file, atomically: true, encoding: .utf8)
            let before = server.requests.count
            // What the server then answers is no calendar.
            _ = try? await store.fetch(source, with: LiveFetcher())
            let paths = server.requests.dropFirst(before).map(\.path)
            XCTAssertTrue(paths.contains("/one"), "\(name): \(paths)")
            // `also` has one from the first round too.
            XCTAssertGreaterThanOrEqual(paths.filter { $0 == "/two" }.count, name == "also" ? 2 : 1, "\(name): \(paths)")
        }
    }

    /// A `flake`'s refused token leaves data and a note, not an error.
    func testARefusalThatStillGaveDataReadsTheSecretAgain() async throws {
        let file = try makeTemporaryDirectory().appendingPathComponent("token")
        try "one".write(to: file, atomically: true, encoding: .utf8)
        let store = SecretStore(["f": SecretConfig(file: file.path)])
        try "two".write(to: file, atomically: true, encoding: .utf8)
        let fetcher = RefusingFetcher(accepted: "two")
        let result = try await store.fetch(SourceConfig(type: "flake", headers: ["Authorization": "{{ $secrets.f }}"], path: "x", behind: true),
                                           with: fetcher)
        XCTAssertEqual(fetcher.sent.value, ["one", "two"])
        XCTAssertFalse(result.refused)
    }

    func testALongSecretInACommandsErrorIsScrubbedWhole() async throws {
        let token = String(repeating: "0123456789abcdef", count: 25)
        let file = try makeTemporaryDirectory().appendingPathComponent("token")
        try token.write(to: file, atomically: true, encoding: .utf8)
        let source = SourceConfig(type: "command", argv: ["sh", "-c", "echo \"bad credentials: Bearer $T\" >&2; exit 1"],
                                  env: ["T": "{{ $secrets.f }}"])
        let store = SecretStore(["f": SecretConfig(file: file.path)])
        do {
            _ = try await store.fetch(source, with: LiveFetcher())
            XCTFail("the command fails")
        } catch { XCTAssertEqual(store.scrub("\(error)"), "sh exited with status 1: bad credentials: Bearer <secret>") }
    }

    func testDraftsDontRunCommandSecretsAndUnknownSecretsFail() async {
        let store = SecretStore(["c": SecretConfig(command: ["echo", "x"])], environment: [:], allowCommands: false)
        do {
            _ = try await store.value("c")
            XCTFail("a draft must not run a command secret")
        } catch let error as SourceError {
            XCTAssertTrue(error.description.contains("--allow-commands"), error.description)
        } catch { XCTFail("\(error)") }
        do {
            _ = try await store.value("nope")
            XCTFail("unknown secret")
        } catch let error as SourceError {
            XCTAssertTrue(error.description.contains("no secret named"), error.description)
        } catch { XCTFail("\(error)") }
    }
}

final class SourceDataTests: XCTestCase {
    func testAValueIsParsedThenTransformed() throws {
        func value(_ data: String, _ source: SourceConfig) throws -> String {
            try SourceData.value(Data(data.utf8), source).get().jsonText()
        }
        XCTAssertEqual(try value(#"{"zeta": 1, "alpha": 2}"#, SourceConfig(type: "file", transform: "keys_unsorted", path: "/x")),
                       #"["zeta","alpha"]"#, "keys keep the document's order")
        XCTAssertEqual(try value("hello\n", SourceConfig(type: "file", parse: "raw", path: "/x")), #""hello\n""#)
        for (data, transform, message) in [("{", ".", "not valid JSON"), ("{}", "error(\"odd\")", "transform: odd")] {
            XCTAssertThrowsError(try value(data, SourceConfig(type: "file", transform: transform, path: "/x"))) {
                XCTAssertEqual(($0 as? ExprError)?.message, message)
            }
        }
    }

    /// `vestal fetch` in this process and through an instance.
    func testFetchPrintsWhatWidgetsSeeAndRawIsExact() throws {
        let home = try makeTemporaryDirectory()
        let data = Data(#"{"zeta": 1234567890123456789, "alpha": 1.0}"#.utf8)
        try data.write(to: home.appendingPathComponent("data.json"))
        let config = home.appendingPathComponent("config.json")
        for (transform, seen) in [("null", #"{"alpha":1,"zeta":1234567890123456800}"#), (#""to_entries | map(.key)""#, #"["zeta","alpha"]"#)] {
            try Data(#"{"version": 1, "sources": {"s": {"type": "file", "path": "~/data.json", "transform": \#(transform)}}}"#.utf8).write(to: config)
            let source = try XCTUnwrap(ConfigLoader.load(path: config.path).config.sources["s"])
            for (options, expected) in [([], seen), (["--raw"], #"{"alpha":1,"zeta":1234567890123456789}"#)] {
                func fetch(_ client: @escaping SourceCommands.Client) -> ConfigCommands.Output {
                    SourceCommands.fetch(["s"] + options, environment: ["VESTAL_CONFIG": config.path], home: home.path,
                                         platform: SourcePlatform(), client: client, cache: SnapshotCache(directory: home.path + "/cache"))
                }
                let local = fetch { _, _ in throw IPCError.notRunning(path: "/nowhere") }
                XCTAssertEqual(local.stderr, "")
                XCTAssertEqual(AnyJSON.decode(Data(local.stdout.utf8))?.canonicalText(), expected)
                let remote = fetch { request, _ in
                    if request.command == .status {
                        return .status(IPCStatus(pid: 1, version: "", visible: false, configPath: config.path))
                    }
                    let reply = SourceListing.reply("s", SourceSnapshot(data: data), source: source, raw: request.raw ?? false)
                    return try JSONDecoder().decode(IPCResponse.self, from: JSONEncoder().encode(reply))
                }
                XCTAssertEqual(remote.stdout, local.stdout, "\(options)")
            }
        }
    }
}

final class HistoryStoreTests: XCTestCase {
    func testSamplesRespectEveryAndSizeAndPersist() throws {
        let dir = try makeTemporaryDirectory().path
        let store = HistoryStore(directory: dir)
        store.configure(source: "btc", specs: ["price": HistorySpec(value: ".usd", size: 3, every: "5m")], refresh: 60)
        let t0 = Date(timeIntervalSince1970: 1_790_000_000)
        XCTAssertTrue(store.append(source: "btc", name: "price", value: 1, at: t0))
        XCTAssertFalse(store.append(source: "btc", name: "price", value: 2, at: t0 + 60), "closer than every")
        for i in 1...4 { XCTAssertTrue(store.append(source: "btc", name: "price", value: Double(i + 1), at: t0 + Double(i * 300))) }
        XCTAssertFalse(store.append(source: "btc", name: "price", value: .nan, at: t0 + 3000))
        XCTAssertEqual(store.values(source: "btc", name: "price"), [3, 4, 5])
        XCTAssertEqual(store.times(source: "btc", name: "price"), [600, 900, 1200].map { 1_790_000_000 + $0 })
        store.save("btc")

        let path = try XCTUnwrap(store.path(for: "btc"))
        let permissions = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)

        let reloaded = HistoryStore(directory: dir)
        reloaded.configure(source: "btc", specs: ["price": HistorySpec(value: ".usd", size: 2, every: "5m")], refresh: 60)
        XCTAssertEqual(reloaded.values(source: "btc", name: "price"), [4, 5], "kept across restarts, trimmed to size")
        reloaded.configure(source: "btc", specs: ["price": HistorySpec(value: ".eur", size: 2)], refresh: 60)
        XCTAssertEqual(reloaded.values(source: "btc", name: "price"), [], "a new value expression starts over")
        XCTAssertFalse(reloaded.append(source: "btc", name: "other", value: 1, at: t0), "only configured histories")
    }

    func testAClockSetBackLosesOnlyTheSamplesFromAfterTheNewTime() {
        let store = HistoryStore(directory: nil), t0 = Date(timeIntervalSince1970: 1_790_000_000)
        store.configure(source: "s", specs: ["v": HistorySpec(value: ".")], refresh: 60)
        for (value, minute) in [(1.0, 0.0), (2, 1), (3, 61), (4, 62)] {
            XCTAssertTrue(store.append(source: "s", name: "v", value: value, at: t0 + minute * 60))
        }
        XCTAssertTrue(store.append(source: "s", name: "v", value: 5, at: t0 + 120))
        XCTAssertEqual(store.values(source: "s", name: "v"), [1, 2, 5])
        XCTAssertFalse(store.append(source: "s", name: "v", value: 6, at: t0 + 90), "still `every` apart")
    }
}

final class CachePrivacyTests: XCTestCase {
    func testFilesAre0600AndTheDirectory0700() throws {
        let dir = try makeTemporaryDirectory().appendingPathComponent("cache").path
        let cache = SnapshotCache(directory: dir)
        let source = SourceConfig(type: "file", path: "/x")
        cache.save(SourceSnapshot(data: Data("[1]".utf8), fetchedAt: Date()), source: source, as: "a")
        SnapshotCache.flush()
        let manager = FileManager.default
        XCTAssertEqual((try manager.attributesOfItem(atPath: dir)[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual((try manager.attributesOfItem(atPath: cache.path(for: "a"))[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(cache.load("a")?.source, source.definitionHash)
        XCTAssertEqual(cache.load("a")?.snapshot.data, Data("[1]".utf8))
    }

    func testCacheFalseIsNeverWritten() throws {
        let cache = SnapshotCache(directory: try makeTemporaryDirectory().path)
        cache.save(SourceSnapshot(data: Data("[1]".utf8), fetchedAt: Date()),
                   source: SourceConfig(type: "file", cache: false, path: "/x"), as: "secret")
        XCTAssertNil(cache.load("secret"))
    }

    func testTrimRemovesTheOldestFilesFirst() throws {
        let dir = try makeTemporaryDirectory().path
        let cache = SnapshotCache(directory: dir)
        let manager = FileManager.default
        for (i, name) in ["old", "middle", "new"].enumerated() {
            let path = "\(dir)/\(name).json"
            try Data(repeating: 65, count: 1000).write(to: URL(fileURLWithPath: path))
            try manager.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(1_000_000 + i))], ofItemAtPath: path)
        }
        cache.trim(maxBytes: 2000)
        XCTAssertFalse(manager.fileExists(atPath: "\(dir)/old.json"))
        XCTAssertTrue(manager.fileExists(atPath: "\(dir)/middle.json"))
        XCTAssertTrue(manager.fileExists(atPath: "\(dir)/new.json"))
    }

    func testOnlyOldFilesOfUnusedInlineSourcesAreRemovedAndOnlyForTheUsualConfig() throws {
        let dir = try makeTemporaryDirectory().path, manager = FileManager.default
        let cache = SnapshotCache(directory: dir), now = Date()
        func load(_ text: String?) throws -> LoadedConfig {
            guard let text else { return ConfigLoader.load(path: nil) }
            let path = try makeTemporaryDirectory().appendingPathComponent("config.json").path
            try text.write(toFile: path, atomically: true, encoding: .utf8)
            return ConfigLoader.load(path: path)
        }
        let config = """
            {"widgets": {"a": {"type": "text", "text": "x", "source": {"type": "file", "path": "/a.json"}}},
             "views": {"main": {"children": ["a"]}}}
            """
        let used = SourceConfig(type: "file", path: "/a.json").inlineName
        XCTAssertNotNil(try load(config).config.sources[used])

        let leftovers = ["inline:0a1b2c3d.json", "history/inline:0a1b2c3d.json"]
        let kept = ["\(used).json", "history/\(used).json", "gone.json", "history/gone.json", "host:nas.json",
                    "media:spotify.json", "state/network-today.json", "state/inline:0a1b2c3d.json", "images/0a1b2c3d"]
        for folder in ["history", "state", "images"] {
            try manager.createDirectory(atPath: "\(dir)/\(folder)", withIntermediateDirectories: true)
        }
        for (files, days) in [(leftovers + kept, 31.0), (["inline:11111111.json", "history/inline:11111111.json"], 29.0)] {
            for file in files {
                try Data("{}".utf8).write(to: URL(fileURLWithPath: "\(dir)/\(file)"))
                try manager.setAttributes([.modificationDate: now - days * 86_400], ofItemAtPath: "\(dir)/\(file)")
            }
        }
        let all = Set(try manager.subpathsOfDirectory(atPath: dir))
        func left(_ loaded: LoadedConfig, _ environment: [String: String] = [:]) throws -> Set<String> {
            cache.removeLeftovers(of: loaded, environment: environment, now: now)
            SnapshotCache.flush()
            return Set(try manager.subpathsOfDirectory(atPath: dir))
        }
        XCTAssertEqual(try left(load(config), ["VESTAL_CONFIG": "/other.json"]), all, "another config")
        XCTAssertEqual(try left(load(config + "}")), all, "a broken one")
        XCTAssertEqual(try left(load(config.replacingOccurrences(of: "\"file\"", with: "\"flie\""))), all, "a mistyped source")
        XCTAssertEqual(try left(load(nil)), all, "none")
        XCTAssertEqual(try left(load(config), ["VESTAL_CONFIG": ""]), all.subtracting(leftovers))
    }
}

// MARK: - Built-in shapes

/// A provider with fixed values; `nil` fields fall back to the protocol's
/// defaults (unknown).
struct FixedStats: SystemStatsProvider {
    var bytes: MemoryBytes? = MemoryBytes(used: 61, total: 100)
    var psi: Double? = 1.5
    var batteryInfo: BatteryInfo? = BatteryInfo(percent: 81, charging: false, acPower: false, timeRemaining: 245)
    var temperatureValue = 54

    func cpuPercent() -> Int { 12 }
    func temperature() -> Int { temperatureValue }
    func battery() -> BatteryInfo? { batteryInfo }
    func disks(_ mountpoints: [String]) -> [MountUsage] { [MountUsage(mountpoint: "/", totalBytes: 1000, freeBytes: 264)] }
    func uptime() -> TimeInterval { 273_600.7 }
    func loadAverage() -> [Double]? { [1.214, 1.43, 1.5] }
    func cpuCoreLoads() -> [CoreLoad]? { [CoreLoad(percent: 20, kind: "performance"), CoreLoad(percent: 4)] }
    func memoryBytes() -> MemoryBytes? { bytes }
    func memoryParts() -> MemoryParts? { MemoryParts(app: 30, wired: 19, compressed: 12, cached: 9, free: 30) }
    func memoryPSI() -> Double? { psi }
    func interfaceRates(_ names: [String]?) -> [InterfaceRate]? {
        [InterfaceRate(name: "en0", bytesIn: 12345, bytesOut: 678), InterfaceRate(name: "en1", bytesIn: 5, bytesOut: 2)]
    }
}

final class FixedAudio: AudioProvider {
    var reading: VolumeInfo?
    init(_ reading: VolumeInfo?) { self.reading = reading }
    func toggleMute() {}
    func readVolume() async -> VolumeInfo? { reading }
}

final class BuiltinShapeTests: XCTestCase {
    private func keys(_ value: AnyJSON, prefix: String = "") -> [String] {
        guard case .object(let members) = value else { return [] }
        return members.keys.sorted().flatMap { key in [prefix + key] + keys(members[key]!, prefix: prefix + key + ".") }
    }

    func testSystemShapeIsTheSameOnBothOperatingSystems() async throws {
        let mac = try await SystemSampler(stats: FixedStats(), audio: FixedAudio(VolumeInfo(level: 42, muted: false)),
                                      host: "atlas", os: "macos").read(SourceConfig(type: "system"))
        let linux = try await SystemSampler(stats: FixedStats(), audio: FixedAudio(nil), host: "mantle", os: "linux")
            .read(SourceConfig(type: "system"))
        XCTAssertEqual(keys(mac), keys(linux))
        XCTAssertEqual(keys(mac), [
            "audio", "audio.muted", "audio.volume", "battery", "battery.ac", "battery.charging", "battery.cycles",
            "battery.health", "battery.percent", "battery.power", "battery.remaining", "battery.temperature", "cpu",
            "cpu.cores", "cpu.load", "cpu.perCore", "cpu.percent", "disks", "gpu", "host", "memory",
            "memory.compressed", "memory.parts", "memory.parts.app", "memory.parts.cached", "memory.parts.compressed",
            "memory.parts.free", "memory.parts.wired", "memory.percent", "memory.pressure", "memory.psi", "memory.state",
            "memory.swap", "memory.total", "memory.used", "network", "network.interfaces", "network.rx",
            "network.today", "network.tx", "os", "processes", "services", "temperature", "temperature.cpu", "uptime",
        ])
        let expected: AnyJSON = .object([
            "host": .string("atlas"), "os": .string("macos"), "uptime": .int(273_600),
            "cpu": .object(["percent": .int(12), "cores": .int(2), "load": .array([.double(1.21), .double(1.43), .double(1.5)]),
                            "perCore": .array([.object(["percent": .int(20), "kind": .string("performance")]),
                                               .object(["percent": .int(4), "kind": .null])])]),
            "memory": .object(["percent": .int(61), "pressure": .int(12), "compressed": .int(12), "psi": .null,
                               "used": .int(61), "total": .int(100),
                               "parts": .object(["app": .int(30), "wired": .int(19), "compressed": .int(12), "cached": .int(9), "free": .int(30)]),
                               "swap": .null, "state": .null]),
            "temperature": .object(["cpu": .int(54)]),
            "battery": .object(["percent": .int(81), "charging": .bool(false), "ac": .bool(false), "remaining": .int(14_700),
                                 "power": .null, "health": .null, "cycles": .null, "temperature": .null]),
            "disks": .array([.object(["mount": .string("/"), "name": .null, "total": .int(1000), "free": .int(264),
                                      "used": .int(736), "percent": .double(73.6)])]),
            "network": .object(["rx": .int(12350), "tx": .int(680), "interfaces": .array([
                .object(["name": .string("en0"), "rx": .int(12345), "tx": .int(678)]),
                .object(["name": .string("en1"), "rx": .int(5), "tx": .int(2)]),
            ]), "today": .null]),
            "audio": .object(["volume": .int(42), "muted": .bool(false)]),
            "processes": .array([]), "gpu": .null, "services": .object([:]),
        ])
        XCTAssertEqual(mac, expected)
        // Linux: pressure is PSI, compressed is null; audio fields null.
        guard case .object(let l) = linux else { return XCTFail() }
        XCTAssertEqual(l["memory"]?.objectValue?["pressure"], .double(1.5))
        XCTAssertEqual(l["memory"]?.objectValue?["compressed"], .null)
        XCTAssertEqual(l["memory"]?.objectValue?["psi"], .double(1.5))
        XCTAssertEqual(l["audio"], .object(["volume": .null, "muted": .null]), "audio is always an object")
    }

    func testUnknownValuesAreNullNeverZero() async throws {
        var stats = FixedStats()
        stats.bytes = nil
        stats.psi = nil
        stats.batteryInfo = nil
        stats.temperatureValue = 0
        guard case .object(let o) = try await SystemSampler(stats: stats, audio: nil, os: "linux").read(SourceConfig(type: "system"))
        else { return XCTFail() }
        XCTAssertEqual(o["battery"], .null)
        XCTAssertEqual(o["temperature"], .object(["cpu": .null]))
        XCTAssertEqual(o["memory"]?.objectValue?["used"], .null)
        XCTAssertEqual(o["memory"]?.objectValue?["pressure"], .null)
        let muteOnly = try await SystemSampler(stats: stats, audio: FixedAudio(VolumeInfo(level: nil, muted: true)), os: "macos")
            .read(SourceConfig(type: "system"))
        XCTAssertEqual(muteOnly.objectValue?["audio"], .object(["volume": .null, "muted": .bool(true)]))
    }

    func testMediaShape() {
        let playing = MediaReading(player: "Spotify",
                                   playing: NowPlaying(title: "Windowlicker", artist: "Aphex Twin", state: "playing",
                                                       album: "Windowlicker", position: 83.24, duration: 367),
                                   players: ["Spotify", "Music"])
        XCTAssertEqual(MediaSource.shape(playing), .object([
            "player": .string("Spotify"), "state": .string("playing"), "title": .string("Windowlicker"), "artwork": .null,
            "artist": .string("Aphex Twin"), "album": .string("Windowlicker"), "position": .double(83.2),
            "duration": .double(367), "players": .array([.string("Spotify"), .string("Music")]),
        ]))
        let off = MediaSource.shape(MediaReading(player: nil, playing: .off, players: []))
        XCTAssertEqual(off, .object([
            "player": .null, "state": .string("off"), "title": .string(""), "artist": .string(""),
            "album": .null, "artwork": .null, "position": .null, "duration": .null, "players": .array([]),
        ]))
    }

    func testMediaScriptTrackParsing() {
        let sep = String(MediaScript.separator)
        XCTAssertEqual(MediaScript.parseTrack(["playing", "Song", "Band", "Album", "83,2", "367000"].joined(separator: sep),
                                              player: "Spotify"),
                       NowPlaying(title: "Song", artist: "Band", state: "playing", album: "Album",
                                  position: 83.2, duration: 367))
        XCTAssertEqual(MediaScript.parseTrack(["paused", "A | B", "C", "", "", "241.5"].joined(separator: sep), player: "Music"),
                       NowPlaying(title: "A | B", artist: "C", state: "paused", album: nil, position: nil, duration: 241.5))
        XCTAssertEqual(MediaScript.parseTrack("off", player: "Music"), .off)
        XCTAssertEqual(MediaScript.parseTrack("", player: "Music"), .off)
        XCTAssertEqual(MediaScript.parseTrack("playing\(sep)Song", player: "Music"), .off, "a cut-off answer")
        XCTAssertTrue(MediaScript.track(player: "Music").contains("tell application \"Music\""))
        XCTAssertEqual(MediaScript.nextTrack(player: "Spotify"), #"tell application "Spotify" to next track"#)
        XCTAssertEqual(MediaScript.candidates(["auto"]), ["Spotify", "Music"])
        XCTAssertEqual(MediaScript.candidates(["Music", "auto"]), ["Music", "Spotify"])
    }
}
