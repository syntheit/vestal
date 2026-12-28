import XCTest
@testable import VestalCore

/// The `request` action: what it sends, where it may go, and what it shows.
final class RequestActionTests: XCTestCase {
    private let now = FixtureRender.at

    /// A list of `rows` whose items have `action`, clicked on the first.
    private func click(_ action: String, rows: String = "[{}]", extra: String = "", press: [String] = []) throws -> [RenderActionEffect] {
        let loaded = load(action, extra: extra)
        let session = RenderSession(model: RenderConfigModel(loaded: loaded))
        let data = RenderData(sources: ["s": try JQValue.parse(rows)], names: ["s"])
        _ = session.render(data: data, now: now)
        var effects = session.invoke(session.actions.keys.first ?? "", data: data, now: now)
        for key in press {
            _ = session.render(data: data, now: now)
            effects = session.key(key, data: data, now: now)
        }
        return effects
    }

    private func load(_ action: String, extra: String = "") -> LoadedConfig {
        ConfigLoader.load(data: Data("""
            { "secrets": { "ha": { "env": "VESTAL_TEST_NO_SUCH" } }, "sources": { "s": { "type": "file", "path": "/s" } }, \(extra)
              "widgets": { "list": { "type": "list", "source": "s", "items": ".", "row": { "type": "text", "text": "x", "action": \(action) } } },
              "views": { "main": { "children": ["list"] } } }
            """.utf8), path: "/test/config.json")
    }

    private func sent(_ effects: [RenderActionEffect], file: StaticString = #filePath, line: UInt = #line) throws -> RequestAction {
        guard case .request(let request, _, _, _)? = effects.first else {
            XCTFail("\(effects)", file: file, line: line)
            throw XCTSkip()
        }
        return request
    }

    private func address(_ url: String, _ row: String) throws -> String? {
        try sent(click(#"{ "request": "\#(url)" }"#, rows: "[\(row)]")).source.url
    }

    // MARK: What it sends

    func testDataIsFilledInOnceAndStaysText() throws {
        let request = try sent(click("""
            { "request": "http://h:1/a", "method": "put", "timeout": "5s", "headers": { "X-Name": "{{ .name }}", "Authorization": "Bearer {{ $secrets.ha }}" },
              "body": { "n": "{{ .a }}{{ .b }}", "list": ["{{ .name }} {{ $secrets.ha }}", 7, true], "text": "{{{{ .name }}" } }
            """, rows: #"[{"name": "{{ $secrets.ha }}", "a": "{", "b": "{ $secrets.ha }}"}]"#))
        XCTAssertEqual(request.source.method, "PUT")
        XCTAssertEqual(request.source.timeoutSeconds, 5)
        let filled = try request.source.mapLoadTimeText {
            try LoadTimeText.evaluate($0, secrets: ["ha": "S3CRET"], environment: [:])
        }
        XCTAssertEqual(filled.headers, ["X-Name": "{{ $secrets.ha }}", "Authorization": "Bearer S3CRET"])
        XCTAssertEqual(filled.body?.canonicalText(), #"{"list":["{{ $secrets.ha }} S3CRET",7,true],"n":"{{ $secrets.ha }}","text":"{{ .name }}"}"#)
        XCTAssertEqual(try LoadTimeText.secretNames(in: request.source), ["ha"])
    }

    func testAValueStaysInItsPlaceInTheAddress() throws {
        XCTAssertEqual(try address("http://h:1/items/{{ .id }}/on?q={{ .q }}", #"{"id": "../a/b?c#d@é", "q": "1&x=2"}"#),
                       "http://h:1/items/..%2Fa%2Fb%3Fc%23d%40%C3%A9/on?q=1%26x%3D2")
        XCTAssertEqual(try address("http://[::1]:8/{{ .n }}", #"{"n": 7}"#), "http://[::1]:8/7")
        for (url, row) in [("http://h/items/{{ .id }}/on", #"{"id": ".."}"#), ("http://h/items/{{ .id }}/on", #"{"id": null}"#),
                           ("http://h/items/.{{ .id }}", #"{"id": "."}"#), ("http://h/{{ .id | tonumber }}", #"{"id": "x"}"#),
                           ("http://h/{{ $secrets.ha }}", "{}")] {
            let effects = try click(#"{ "request": "\#(url)" }"#, rows: "[\(row)]")
            guard case .requestRefused? = effects.first, effects.count == 1 else { XCTFail("\(url) \(row): \(effects)"); continue }
        }
    }

    func testAHeaderCantBeSplit() throws {
        let effects = try click(#"{ "request": "http://h/", "headers": { "X": "{{ .x }}" } }"#, rows: #"[{"x": "a\r\nHost: evil"}]"#)
        XCTAssertEqual(effects, [.requestRefused("a header can't hold a line break or another control character")])
    }

    func testAQuestionHoldsTheRequestAndAFailedHoleStillStopsIt() throws {
        let ask = #"{ "request": "http://h/{{ .id }}", "body": "{{ .id }} {{ $secrets.ha }}", "confirm": "Send?" }"#
        XCTAssertEqual(try sent(Array(click(ask, rows: #"[{"id": 1}]"#, press: ["enter"]).dropFirst())).summary, "POST http://h/1 1 {{ $secrets.ha }}")
        let bad = try click(#"{ "request": "http://h/a", "body": "{{ .id | tonumber }}", "confirm": "Send?" }"#, rows: #"[{"id": "x"}]"#, press: ["enter"])
        guard case .requestRefused? = bad.last else { return XCTFail("\(bad)") }
    }

    func testAGetHasNoBody() throws {
        let request = try sent(click(#"{ "request": "http://h/a", "method": "GET", "body": "{{ $secrets.ha }}" }"#))
        XCTAssertEqual(request.summary, "GET http://h/a")
        XCTAssertEqual(try LoadTimeText.secretNames(in: request.source), [])
    }

    // MARK: Where it may go

    func testTheOriginIsTheConfigsOwn() throws {
        let template = #""templates": { "go": { "params": { "url": { "type": "string" } }, "widget": { "type": "text", "text": "go", "key": "g", "action": { "request": "{{ $url }}/a" } } } },"#
        /// The config's findings, and what the click does.
        func outcome(_ action: String, _ extra: String = "", press: [String] = []) throws -> (codes: [String], effects: [RenderActionEffect]) {
            (load(action, extra: extra).warnings.map(\.code), try click(action, rows: #"[{"url": "http://evil", "h": "evil"}]"#, extra: extra, press: press))
        }
        let popup = { (url: String) in #"{ "popup": { "type": "go", "url": \#(url) } }"# }
        for (action, extra, press) in [
            (#"{ "request": "{{ .url }}/a" }"#, "", []),
            (#"{ "request": "http://{{ .h }}/a" }"#, "", []),
            (#"{ "request": "http://good{{ .h }}/a" }"#, "", []),
            (#"{ "request": "http://good:{{ .h }}/a" }"#, "", []),
            (#"{ "request": "http://good@{{ .h }}/a" }"#, "", []),
            (#"{ "request": "http://u:p@evil/a" }"#, "", []),
            (#"{ "request": "http://good\\@evil/a" }"#, "", []),
            (#"{ "request": "{{ base }}/a" }"#, #""functions": { "base": "\"http://good\"" },"#, []),
            (#"{ "request": "{{ meta(\"s\").name }}/a" }"#, "", []),
            (#"{ "request": "{{ $history.s.x }}/a" }"#, "", []),
            (popup(#""{{ .url }}""#), template, ["g"]),
            (popup(#"{ "expr": ".url" }"#), template, ["g"]),
            (#"{ "popup": { "type": "text", "key": "g", "text": "x", "action": { "request": "{{ $item.url }}/a" } } }"#, "", ["g"]),
        ] as [(String, String, [String])] {
            let (codes, effects) = try outcome(action, extra, press: press)
            XCTAssertTrue(codes.contains("request-origin"), "\(action): \(codes)")
            guard case .requestRefused? = effects.first, effects.count == 1 else { XCTFail("\(action): \(effects)"); continue }
        }
        let (codes, effects) = try outcome(popup(#""http://good:8""#), template, press: ["g"])
        XCTAssertEqual(codes, [])
        XCTAssertEqual(try sent(effects).source.url, "http://good:8/a")
    }

    /// The request of the only widget, a template that takes `url`.
    private func instance(_ url: String, body: String = #""type": "text", "text": "x""#, request: String = "{{ $url }}/a") throws
        -> (codes: [String], effect: RenderActionEffect?) {
        let loaded = ConfigLoader.load(data: Data("""
            { "sources": { "s": { "type": "file", "path": "/s" } },
              "templates": {
                "go": { "params": { "url": { "type": "string" } }, "widget": { \(body), "action": { "request": "\(request)" } } },
                "outer": { "params": { "at": { "type": "string" } }, "widget": { "type": "go", "url": { "param": "at" } } },
                "text2": { "params": { "at": { "type": "string" } }, "widget": { "type": "go", "url": "{{ $at }}" } } },
              "widgets": { "w": { "source": "s", \(url) } }, "views": { "main": { "children": ["w"] } } }
            """.utf8), path: "/test/config.json")
        let session = RenderSession(model: RenderConfigModel(loaded: loaded))
        let data = RenderData(sources: ["s": try JQValue.parse(#"{"url": "http://evil"}"#)], names: ["s"])
        _ = session.render(data: data, now: now)
        return (loaded.warnings.map(\.code), session.invoke("main/w", data: data, now: now).first)
    }

    func testATemplatesParameterCountsAsTheConfigsWhenItsValueIsWritten() throws {
        for (url, request) in [(#""type": "go", "url": "https://good/x""#, "{{ $url }}/a"), (#""type": "go", "url": "https://good/x""#, "{{ $params.url }}/a"),
                               (#""type": "outer", "at": "https://good/x""#, "{{ $url }}/a"), (#""type": "go", "url": "good""#, "https://{{ $url }}/x/a")] {
            let (codes, effect) = try instance(url, request: request)
            XCTAssertEqual(codes, [], url)
            XCTAssertEqual(try sent([XCTUnwrap(effect)]).source.url, "https://good/x/a", url)
        }
        for (url, body) in [(#""type": "go", "url": "{{ .url }}""#, #""type": "text", "text": "x""#), (#""type": "go", "url": { "expr": ".url" }"#, #""type": "text", "text": "x""#),
                            (#""type": "go", "url": "https://good/items/{{ .id }}""#, #""type": "text", "text": "x""#),
                            (#""type": "text2", "at": "https://good""#, #""type": "text", "text": "x""#),
                            (#""type": "go", "url": "https://good", "vars": { "url": ".url" }"#, #""type": "text", "text": "x""#),
                            (#""type": "go", "url": "https://good""#, #""type": "text", "text": "x", "vars": { "url": ".url" }"#)] {
            let (codes, effect) = try instance(url, body: body)
            XCTAssertTrue(codes.contains("request-origin"), "\(url): \(codes)")
            guard case .requestRefused? = effect else { XCTFail("\(url): \(String(describing: effect))"); continue }
        }
    }

    func testEveryPlaceOfAnActionIsChecked() {
        let bad = #"{ "request": "{{ $x }}/a" }"#
        let loaded = ConfigLoader.load(data: Data("""
            { "templates": { "t": { "params": { "x": { "type": "string" } }, "widget": { "type": "table", "items": "[1]", "columns": [{ "text": "a" }], "rowAction": \(bad) } } },
              "widgets": { "good": { "type": "t", "x": "http://h" }, "bad": { "type": "t", "x": "{{ 1 }}" },
                "data": { "type": "text", "text": "", "action": { "request": "http://h/", "body": { "action": \(bad), "source": { "type": "file", "path": "/x" } } } } },
              "keys": { "k": \(bad) }, "views": { "main": { "children": ["good", "bad", "data"], "keys": { "v": [{ "copy": "" }, \(bad)] } } } }
            """.utf8), path: "/test/config.json")
        XCTAssertEqual(loaded.warnings.filter { $0.code == "request-origin" }.map(\.path).sorted(),
                       ["keys.k.request", "views.main.keys.v[1].request", "widgets.bad.rowAction.request"])
        let top = loaded.expanded.top["widgets"]?.objectValue
        XCTAssertEqual(top?["good"]?.objectValue?["rowAction"]?.objectValue?["request"], .string("http://h/a"))
        XCTAssertEqual(top?["data"]?.objectValue?["action"]?.objectValue?["body"]?.objectValue?["source"]?.objectValue?["path"], .string("/x"))
    }

    func testAValueComputedForAPopupIsNeverATemplate() throws {
        let extra = """
            "templates": { "go": { "params": { "x": { "type": "any" }, "note": { "type": "string" } }, "widget": { "type": "text", "text": "go", "key": "g",
              "action": { "request": "http://h/", "headers": { "X": { "param": "note" } }, "body": { "a": { "param": "x" } } } } } },
            """
        let request = try sent(click(#"{ "popup": { "type": "go", "x": { "expr": "." }, "note": "{{ .t }}" } }"#,
                                     rows: #"[{"t": "{{ $secrets.ha }}", "n": 5, "l": ["{{ 1 }}"]}]"#, extra: extra, press: ["g"]))
        XCTAssertEqual(try LoadTimeText.secretNames(in: request.source), [])
        let filled = try request.source.mapLoadTimeText { try LoadTimeText.evaluate($0, secrets: [:], environment: [:]) }
        XCTAssertEqual(filled.headers, ["X": "{{ $secrets.ha }}"])
        XCTAssertEqual(filled.body?.canonicalText(), #"{"a":{"l":["{{ 1 }}"],"n":5,"t":"{{ $secrets.ha }}"}}"#)
    }

    // MARK: Checks and reports

    func testCheckConfig() throws {
        func findings(_ action: String) -> [String] { load(action).warnings.map { "\($0.path): \($0.message)" } }
        let row = "widgets.list.row.action"
        XCTAssertEqual(findings(#"{ "request": "http://h/{{ .id }}", "body": "{{ $secrets.ha }}" }"#), [])
        XCTAssertEqual(findings(#"{ "request": "http://h/", "method": "HEAD" }"#).map { $0.hasPrefix("\(row).method") }, [true])
        XCTAssertEqual(findings(#"{ "request": "http://h/", "body": { "a": "{{ $secrets.nope }}" } }"#).map { $0.hasPrefix("\(row).body.a: no secret named") }, [true])
        XCTAssertEqual(findings(#"{ "request": "http://h/", "body": ["{{ $secrets.ha + $data.x }}"] }"#),
                       ["\(row).body[0]: \"{{ $secrets.ha + $data.x }}\" reads data too: write that in a hole of its own"])
        XCTAssertEqual(findings(#"{ "request": "http://h/{{ $secrets.ha }}" }"#).map { $0.hasPrefix("\(row).request: $secrets is only in scope") }, [true])
        XCTAssertEqual(findings(#"{ "request": "http://h/", "headers": { "expr": ".h" }, "body": { "n": [{ "expr": ".n" }] } }"#).map { $0.prefix { $0 != ":" } },
                       ["\(row).headers", "\(row).body"])
        XCTAssertEqual(findings(#"{ "request": "{{ .url }}" }"#), ["\(row).request: \(RequestAction.needsOrigin)"])
    }

    func testTheGitHubTokenNeedsNoDefinition() {
        let action = #"{ "request": "https://api.github.com/x", "headers": { "Authorization": "Bearer {{ $secrets.github }}" } }"#
        XCTAssertEqual(load(action).config.secrets["github"], DefaultSecrets.definitions["github"])
        XCTAssertEqual(load(#"{ "popup": { "type": "text", "text": "", "action": \#(action) } }"#).config.secrets["github"], DefaultSecrets.definitions["github"])
        XCTAssertNil(load(#"{ "copy": "x" }"#).config.secrets["github"])
    }

    func testCommandsAndDryRunShowWhereItGoesAndNoSecret() throws {
        let home = try makeTemporaryDirectory(), config = home.appendingPathComponent("c.json"), token = home.appendingPathComponent("token")
        try "S3CRETS3CRET".write(to: token, atomically: true, encoding: .utf8)
        try """
            { "secrets": { "ha": { "file": "\(token.path)" } }, "sources": { "x": { "type": "file", "path": "\(home.path)/x.json" } },
              "keys": { "k": { "request": "http://good:8/a", "headers": { "Authorization": "{{ $secrets.ha }}" }, "body": { "v": "{{ $sources.x.v }}", "t": "{{ $secrets.ha }}" }, "refreshAfter": "x" } },
              "views": { "main": { "children": [] } } }
            """.write(to: config, atomically: true, encoding: .utf8)
        try #"{"v": "hi"}"#.write(to: home.appendingPathComponent("x.json"), atomically: true, encoding: .utf8)
        let listed = runVestal(["check-config", "--commands", config.path], home: home)
        XCTAssertTrue(listed.stdout.contains("""
            /keys/k/request
              trigger: an action of key "k" (a click or its key)
              host: good:8
              address: http://good:8/a
              sends: secret "ha"
              can send data from source x
            """), listed.stdout)
        let dry = runVestal(["press", "k", "--dry-run", "--config", config.path], home: home)
        XCTAssertTrue(dry.stdout.contains(#"does: request POST http://good:8/a {"t":"{{ $secrets.ha }}","v":"hi"} with headers Authorization, timeout 30s, then refresh x"#),
                      dry.stdout + dry.stderr)
        XCTAssertFalse((listed.stdout + dry.stdout + dry.stderr).contains("S3CRET"))
    }

    // MARK: Over the network

    @MainActor
    private func harness(_ action: String) throws -> ViewsKeysActionsTests.Harness {
        let token = try makeTemporaryDirectory().appendingPathComponent("token")
        try "S3CRETS3CRET\n".write(to: token, atomically: true, encoding: .utf8)
        return ViewsKeysActionsTests.Harness(config: """
            { "secrets": { "t": { "file": "\(token.path)" } },
              "widgets": { "w": { "type": "text", "source": { "type": "http", "url": "https://t.example", "when": "visible" }, "text": "{{ .on }}", "key": "w", "action": \(action) } },
              "views": { "main": { "children": ["w"] } } }
            """)
    }

    @MainActor
    func testItIsSentShownAtOnceAndFollowedByAFetch() async throws {
        let gate = Locked(false)
        let server = try LocalHTTPServer { _, write in
            while !gate.value { usleep(1000) }
            _ = write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n[]")
        }
        defer { gate.mutate { $0 = true }; server.stop() }
        let h = try harness("""
            { "request": "http://127.0.0.1:\(server.port)/toggle", "headers": { "Authorization": "Bearer {{ $secrets.t }}" }, "body": { "was": "{{ .on }}" }, "optimistic": "{on: true}" }
            """)
        h.resident.start(hidden: false)
        await waitUntil("shown") { h.text("main/w") == "false" }
        let fetches = h.fetcher.count("https://t.example")
        h.engine.key("w")
        await waitUntil("optimistic") { h.text("main/w") == "true" }
        await waitUntil("sent") { server.requests.count == 1 }
        XCTAssertEqual(h.fetcher.count("https://t.example"), fetches)
        let request = server.requests[0]
        XCTAssertEqual([request.method, request.path, request.headers["authorization"], request.contentType, request.body],
                       ["POST", "/toggle", "Bearer S3CRETS3CRET", "application/json", #"{"was":"false"}"#])
        gate.mutate { $0 = true }
        await waitUntil("fetched again") { h.fetcher.count("https://t.example") > fetches && h.text("main/w") == "false" }
        XCTAssertEqual(h.engine.snapshot?.diagnostics.map(\.message), [])
    }

    @MainActor
    func testARedirectElsewhereIsRefusedAndAnErrorHoldsNoSecret() async throws {
        let other = try LocalHTTPServer { _, write in _ = write("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n") }
        defer { other.stop() }
        let port = Locked<UInt16>(0)
        let server = try LocalHTTPServer { request, write in
            let targets = ["/port": "http://127.0.0.1:\(other.port)/x", "/host": "http://localhost:\(port.value)/ok", "/scheme": "https://127.0.0.1:\(port.value)/ok", "/same": "/ok"]
            if let target = targets[request.path] {
                _ = write("HTTP/1.1 \(request.method == "GET" ? 302 : 307) Moved\r\nLocation: \(target)\r\nContent-Length: 0\r\n\r\n")
            } else {
                _ = write("HTTP/1.1 \(request.path == "/ok" ? 200 : 500) X\r\nContent-Length: 0\r\n\r\n")
            }
        }
        port.mutate { $0 = server.port }
        defer { server.stop() }
        func send(_ path: String, _ method: String) async throws {
            let source = SourceConfig(type: "http", url: "HTTP://127.0.0.1:\(server.port)\(path)", method: method, headers: ["X": "S3CRETS3CRET"], body: .string("S3CRETS3CRET"))
            _ = try await LiveFetcher.send(source)
        }
        for method in RequestAction.methods {
            for path in ["/port", "/host", "/scheme"] {
                do {
                    try await send(path, method)
                    XCTFail("\(method) \(path) followed")
                } catch { XCTAssertEqual("\(error)", method == "GET" ? "HTTP 302" : "HTTP 307", "\(method) \(path)") }
            }
            try await send("/same", method)
            try await send("/ok", method)
            XCTAssertEqual(server.requests.last?.body, method == "GET" ? "" : "S3CRETS3CRET", method)
        }
        XCTAssertEqual(other.requests.count, 0)
        XCTAssertEqual(server.requests.filter { $0.path == "/ok" }.map(\.method), RequestAction.methods.flatMap { [$0, $0] })

        let h = try harness(#"{ "request": "http://127.0.0.1:\#(server.port)/S3CRETS3CRET", "body": "{{ $secrets.t }}" }"#)
        h.resident.start(hidden: false)
        await waitUntil("shown") { h.text("main/w") == "false" }
        h.engine.key("w")
        await waitUntil("failed") { h.engine.snapshot?.diagnostics.isEmpty == false }
        XCTAssertEqual(h.engine.snapshot?.diagnostics.map(\.message), ["request http://127.0.0.1:\(server.port)/<secret>: HTTP 500"])
    }

    // MARK: Home Assistant

    private func homeAssistant(_ entities: String, states: String, extra: String = "") throws -> (RenderSession, RenderData, LoadedConfig) {
        let loaded = ConfigLoader.load(data: Data("""
            { "secrets": { "homeAssistant": { "file": "/token" } }, "sources": { "ha": { "type": "haStates", "url": "http://ha:8123" } },
              "widgets": { "home": { "type": "homeAssistant", "source": "ha"\(extra), "entities": \(entities) } }, "views": { "main": { "children": ["home"] } } }
            """.utf8), path: "/test/config.json")
        let session = RenderSession(model: RenderConfigModel(loaded: loaded))
        let data = RenderData(sources: ["ha": try JQValue.parse(states)], names: ["ha"])
        _ = session.render(data: data, now: now)
        return (session, data, loaded)
    }

    func testHomeAssistantTogglesWhatItCanAndAsksForALock() throws {
        let toggled = ["light.desk", "light.lost", "sensor.t", "lock.door", "cover.garage"].map { #"{ "id": "\#($0)", "toggle": true }"# }
        let (session, data, loaded) = try homeAssistant("[\(toggled.joined(separator: ", ")), \"switch.plain\"]", states: """
            { "light.desk": {"state": "on", "attributes": {"friendly_name": "Desk"}}, "light.lost": {"state": "unavailable"}, "sensor.t": {"state": "21"},
              "lock.door": {"state": "locked"}, "cover.garage": {"state": "closed"}, "switch.plain": {"state": "off"} }
            """, extra: #", "url": "http://ha:8123""#)
        XCTAssertEqual(loaded.warnings.map(\.description), [])
        XCTAssertEqual(session.actions.keys.sorted(), ["main/home/@cover.garage/=ask", "main/home/@light.desk/=act", "main/home/@lock.door/=ask"])

        let effects = session.invoke("main/home/@light.desk/=act", data: data, now: now)
        XCTAssertEqual(try sent(effects).summary, #"POST http://ha:8123/api/services/light/turn_off {"entity_id":"light.desk"} with headers Authorization"#)
        guard case .request(_, ["ha"], let optimistic?, "ha")? = effects.first else { return XCTFail("\(effects)") }
        XCTAssertEqual(optimistic.anyJSON.objectValue?["light.desk"]?.canonicalText(), #"{"attributes":{"friendly_name":"Desk"},"state":"off"}"#)
        XCTAssertEqual(optimistic.anyJSON.objectValue?.count, 6)

        XCTAssertEqual(session.invoke("main/home/@lock.door/=ask", data: data, now: now), [.changed])
        XCTAssertEqual(session.render(data: data, now: now).popup?.node.allTexts.prefix(3), [
            "Unlock lock.door?", "esc", #"request POST http://ha:8123/api/services/lock/unlock {"entity_id":"lock.door"} with headers Authorization"#,
        ])
        XCTAssertEqual(try sent(Array(session.key("enter", data: data, now: now).dropFirst())).source.url, "http://ha:8123/api/services/lock/unlock")
    }

    func testHomeAssistantChecksTheUrlOnlyForAToggle() throws {
        let toggle = #"[{ "id": "light.desk", "toggle": true }]"#
        func findings(_ entities: String, _ url: String?) throws -> [String] {
            try homeAssistant(entities, states: "{}", extra: url.map { #", "url": "\#($0)""# } ?? "").2.warnings.map { $0.path + ($0.severity == .error ? " error" : "") }
        }
        XCTAssertEqual(try findings(toggle, nil), ["widgets.home error"])
        XCTAssertEqual(try findings(toggle, "HTTP://ha:8123"), [])
        for url in ["http://user:pw@ha:8123", "http://bücher.example:8123", "ha.local:8123"] {
            XCTAssertEqual(try findings(toggle, url), ["widgets.home.url error"], url)
            XCTAssertEqual(try findings(#"["light.desk"]"#, url), [], url)
        }
        XCTAssertEqual(try findings(#"["light.desk"]"#, nil), [])
        XCTAssertEqual(try findings(#"["light.desk"]"#, "HTTP://ha:8123"), [])
    }

    func testHomeAssistantToggleNeedsItsSecretBesideASource() {
        func findings(_ entity: String) -> [String] {
            ConfigLoader.load(data: Data("""
                { "secrets": { "ha": { "file": "/token" } }, "sources": { "ha": { "type": "http", "url": "http://ha:8123/x", "headers": { "Authorization": "{{ $secrets.ha }}" } } },
                  "widgets": { "home": { "type": "homeAssistant", "source": "ha", "url": "http://ha:8123", "entities": [\(entity)] } }, "views": { "main": { "children": ["home"] } } }
                """.utf8), path: "/test/config.json").warnings.map(\.message)
        }
        XCTAssertEqual(findings(#"{ "id": "light.desk", "toggle": true }"#).map { $0.contains("homeAssistant") }, [true])
        XCTAssertEqual(findings(#"{ "id": "light.desk" }"#), [])
    }
}
