import Dispatch
import Foundation
@testable import VestalCore
import XCTest

/// The subscribe protocol. The
/// stream layer over a real socket (slow readers, hang-ups, many
/// subscribers), then a reference client against a live RenderEngine: hello,
/// snapshot, patches for a changing source, `key` and `invoke` with their
/// effects, roles, visibility and protocol errors.
final class SubscribeTests: XCTestCase {
    private let handlerQueue = DispatchQueue(label: "vestal.tests.subscribe-handler")

    // MARK: Streams

    func testRequestFieldsRoundTrip() throws {
        var request = IPCRequest(.subscribe, view: "focus")
        request.role = "ui"
        request.protocols = [1]
        request.minor = 0
        request.client = "test/1"
        request.capabilities = ["copy", "notify"]
        request.whileHidden = true
        request.control = false
        guard case .success(let parsed) = IPCRequest.parse(request.wireLine) else { return XCTFail(request.wireLine) }
        XCTAssertEqual(parsed, request)
    }

    func testSubscribeWithoutAHandlerIsRefused() throws {
        let path = try makeSocketPath()
        let server = makeServer(path)
        try server.start()
        let stream = try IPCClient.openStream(IPCRequest(.subscribe), paths: [path])
        let line = try XCTUnwrap(stream.readLine(timeout: 5))
        let response = try IPCResponse(jsonLine: Data(line.utf8))
        XCTAssertFalse(response.ok)
        XCTAssertNil(stream.readLine(timeout: 5), "closed after the reply")
    }

    func testLinesFlowBothWaysWithoutADeadline() throws {
        let path = try makeSocketPath()
        let server = makeServer(path, ioTimeout: 0.2)
        let received = Locked<[String]>([])
        let got = expectation(description: "subscribed")
        server.subscriptionHandler = { request, stream in
            XCTAssertEqual(request.role, "observer")
            stream.onMessage = { line in
                received.append(line)
                stream.send(line: "echo " + line)
            }
            stream.send(line: "hello")
            got.fulfill()
        }
        try server.start()
        var request = IPCRequest(.subscribe)
        request.role = "observer"
        let stream = try IPCClient.openStream(request, paths: [path])
        wait(for: [got], timeout: 5)
        XCTAssertEqual(stream.readLine(timeout: 5), "hello")
        // Longer than the one-shot deadline: the stream stays open.
        Thread.sleep(forTimeInterval: 0.5)
        try stream.send(line: #"{"cmd":"key","key":"a"}"#)
        try stream.send(line: "")  // blank lines are skipped
        try stream.send(line: "second")
        XCTAssertEqual(stream.readLine(timeout: 5), #"echo {"cmd":"key","key":"a"}"#)
        XCTAssertEqual(stream.readLine(timeout: 5), "echo second")
        XCTAssertEqual(received.value, [#"{"cmd":"key","key":"a"}"#, "second"])
    }

    func testASlowReaderIsDroppedPastTheBacklogLimit() throws {
        let path = try makeSocketPath()
        let server = makeServer(path)
        server.streamBacklogLimit = 256 * 1024
        let closed = expectation(description: "dropped")
        let opened = expectation(description: "subscribed")
        let holder = Locked<IPCSubscription?>(nil)
        server.subscriptionHandler = { _, stream in
            stream.onClosed = { closed.fulfill() }
            holder.mutate { $0 = stream }
            opened.fulfill()
        }
        try server.start()
        let stream = try IPCClient.openStream(IPCRequest(.subscribe), paths: [path])
        wait(for: [opened], timeout: 5)
        // 4 MiB for a client that reads nothing.
        let line = String(repeating: "x", count: 16 * 1024)
        for _ in 0..<256 { holder.value?.send(line: line) }
        wait(for: [closed], timeout: 10)
        XCTAssertEqual(holder.value?.isClosed, true)
        // The server serves others meanwhile.
        XCTAssertTrue(IPCClient.isRunning(path: path))
        var count = 0
        while stream.readLine(timeout: 5) != nil { count += 1 }
        XCTAssertLessThan(count, 256, "the backlog was dropped, not delivered")
    }

    func testAClientHangingUpMidWriteIsCleanedUp() throws {
        let path = try makeSocketPath()
        let server = makeServer(path) { _, reply in reply(.ok) }
        let closed = expectation(description: "closed")
        let opened = expectation(description: "subscribed")
        let holder = Locked<IPCSubscription?>(nil)
        server.subscriptionHandler = { _, stream in
            stream.onClosed = { closed.fulfill() }
            holder.mutate { $0 = stream }
            opened.fulfill()
        }
        try server.start()
        let stream = try IPCClient.openStream(IPCRequest(.subscribe), paths: [path])
        wait(for: [opened], timeout: 5)
        let line = String(repeating: "y", count: 64 * 1024)
        for _ in 0..<32 { holder.value?.send(line: line) }  // 2 MiB, under the limit
        XCTAssertEqual(stream.readLine(timeout: 5)?.count, line.count)
        stream.close()
        wait(for: [closed], timeout: 10)
        holder.value?.send(line: "after")  // ignored, no crash
        XCTAssertEqual(try IPCClient.send(.status, paths: [path]).ok, true)
    }

    func testAClientFloodingInputIsDropped() throws {
        let path = try makeSocketPath()
        let busy = DispatchQueue(label: "vestal.tests.busy-handler")
        let server = IPCServer(paths: [path], queue: busy) { _, reply in reply(.ok) }
        addTeardownBlock { server.stop() }
        let opened = expectation(description: "subscribed")
        server.subscriptionHandler = { _, stream in
            stream.onMessage = { _ in }
            opened.fulfill()
        }
        try server.start()
        let stream = try IPCClient.openStream(IPCRequest(.subscribe), paths: [path])
        wait(for: [opened], timeout: 5)
        // The handler is stuck: the lines pile up until the client is dropped.
        busy.suspend()
        defer { busy.resume() }
        for _ in 0..<400 { try? stream.send(line: #"{"cmd":"snapshot"}"#) }
        XCTAssertNil(stream.readLine(timeout: 5), "hung up on")
    }

    func testAClientSendingAnOverlongLineIsDropped() throws {
        let path = try makeSocketPath()
        let server = makeServer(path)
        server.subscriptionHandler = { _, stream in stream.onMessage = { stream.send(line: $0) } }
        try server.start()
        let stream = try IPCClient.openStream(IPCRequest(.subscribe), paths: [path])
        // Its newline arrives in the read that crosses the limit of 16 KiB.
        try stream.send(line: String(repeating: "x", count: 17_000))
        try? stream.send(line: "after")
        XCTAssertNil(stream.readLine(timeout: 5), "hung up on")
    }

    func testManySubscribers() throws {
        let path = try makeSocketPath()
        let server = makeServer(path)
        let streams = Locked<[IPCSubscription]>([])
        server.subscriptionHandler = { _, stream in streams.append(stream) }
        try server.start()
        let clients = try (0..<20).map { _ in try IPCClient.openStream(IPCRequest(.subscribe), paths: [path]) }
        let deadline = Date().addingTimeInterval(5)
        while streams.value.count < 20 && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertEqual(streams.value.count, 20)
        for stream in streams.value { stream.send(line: "all") }
        for client in clients { XCTAssertEqual(client.readLine(timeout: 5), "all") }
        // The server closes one: its client sees the end, the others don't.
        streams.value[0].close()
        XCTAssertNil(clients[0].readLine(timeout: 5))
        streams.value[1].send(line: "still")
        XCTAssertEqual(clients[1].readLine(timeout: 5), "still")
    }

    func testSubscribersDoNotKeepCommandsOut() throws {
        continueAfterFailure = false  // without the limit, SubscribeCommand.run below streams forever
        let path = try makeSocketPath()
        let server = makeServer(path) { _, reply in reply(.ok) }
        server.subscriptionHandler = { _, stream in stream.send(line: "hello") }
        try server.start()
        var clients: [IPCStream] = [], first: [String?] = []
        for _ in 0..<40 {
            clients.append(try IPCClient.openStream(IPCRequest(.subscribe), paths: [path]))
            first.append(clients.last?.readLine(timeout: 5))
        }
        XCTAssertEqual(first, Array(repeating: "hello", count: 32)
            + Array(repeating: #"{"error":"busy: too many subscribers","ok":false}"#, count: 8))
        XCTAssertEqual(try IPCClient.send(.toggle, paths: [path]), .ok)
        let refused = SubscribeCommand.run([], paths: [path], write: { _ in })
        XCTAssertEqual(refused.stderr, "vestal: busy: too many subscribers\n")
        clients[0].close()
        let deadline = Date().addingTimeInterval(5)
        var again: String?
        while again != "hello", Date() < deadline {
            again = try IPCClient.openStream(IPCRequest(.subscribe), paths: [path]).readLine(timeout: 5)
        }
        XCTAssertEqual(again, "hello", "a free place is taken again")
    }

    // MARK: Coalescing and downgrade

    func testCoalescingSupersedesReplacesOfTheSameNodeOrADescendant() {
        let node = { (id: String) in RenderNode(id: id, .spacer(.init())) }
        var ops: [RenderPatchOp] = []
        RenderCoalescing.add(.replace(id: "main/a/0", node: node("main/a/0")), to: &ops)
        RenderCoalescing.add(.replace(id: "main/b", node: node("main/b")), to: &ops)
        RenderCoalescing.add(.replace(id: "main/ab", node: node("main/ab")), to: &ops)
        RenderCoalescing.add(.replace(id: "main/a", node: node("main/a")), to: &ops)
        RenderCoalescing.add(.diagnostics([]), to: &ops)
        RenderCoalescing.add(.replace(id: "main/b", node: node("main/b")), to: &ops)
        RenderCoalescing.add(.diagnostics([]), to: &ops)
        XCTAssertEqual(ops.map(Self.describe), ["replace main/ab", "replace main/a", "replace main/b", "diagnostics"])
        RenderCoalescing.add(.replace(id: "popup/0/1", node: node("popup/0/1")), to: &ops)
        RenderCoalescing.add(.root(node: node("main"), view: "main"), to: &ops)
        XCTAssertEqual(ops.map(Self.describe), ["diagnostics", "replace popup/0/1", "root main"])
        RenderCoalescing.add(.popup(nil), to: &ops)
        XCTAssertEqual(ops.map(Self.describe), ["diagnostics", "root main", "popup"])
    }

    func testDowngradeIsANoOpAtTheCurrentMinor() {
        let tree = RenderNode(id: "main", .stack(.init(children: [RenderNode(id: "main/0", .text(.init(text: "hi")))])))
        XCTAssertEqual(RenderDowngrade.node(tree, toMinor: RenderProtocol.minor), tree)
        XCTAssertEqual(Set(RenderDowngrade.nodeTypeMinor.keys),
                       ["stack", "grid", "text", "icon", "bar", "ring", "spark", "divider", "spacer",
                        "bars", "stackedBar", "heatmap", "timeline", "image", "analog", "flip", "moon", "matrix"])
    }

    // MARK: The protocol against a live engine

    private static let config = """
        {
          "version": 1,
          "sources": { "feed": { "type": "http", "url": "https://feed.test/n", "refresh": "30m" } },
          "widgets": {
            "n": { "type": "text", "source": "feed", "text": "n={{ .n }}", "key": "c",
                   "action": { "copy": "copied {{ .n }}" } }
          },
          "views": { "main": { "children": ["n"] }, "other": { "children": [] } }
        }
        """

    @MainActor
    func testReferenceClientGetsSnapshotPatchesEffectsAndVisibility() async throws {
        let fetcher = FakeFetcher()
        fetcher.reply("https://feed.test/n", .data(#"{"n": 1}"#))
        let loaded = ConfigLoader.load(data: Data(Self.config.utf8), path: "/c.json")
        let runtime = AppRuntime(config: loaded.config, fetcher: fetcher, cache: nil)
        let engine = RenderEngine(runtime: runtime, loaded: loaded)
        engine.onHide = { engine.setVisible(false) }
        let hub = SubscriptionHub()
        hub.serverName = "test"
        hub.attach(engine)
        defer { hub.detach() }
        let path = try makeSocketPath()
        let server = IPCServer(paths: [path], queue: .main) { _, reply in reply(.ok) }
        server.subscriptionHandler = { request, stream in MainActor.assumeIsolated { hub.add(request, stream) } }
        try server.start()
        defer { server.stop() }
        runtime.start()
        defer { runtime.shutdown() }
        await waitUntil { runtime.snapshot("feed")?.data != nil }

        // A UI subscribes while the dashboard is hidden: hello, visibility.
        var request = IPCRequest(.subscribe)
        request.role = "ui"
        request.protocols = [1]
        request.minor = 0
        request.client = "test-ui/1"
        request.capabilities = ["copy"]
        let ui = try Client(IPCClient.openStream(request, paths: [path]))
        await waitUntil { ui.messages.count >= 2 }
        XCTAssertEqual(ui.messages[0]["type"], .string("hello"))
        XCTAssertEqual(ui.messages[0]["protocol"], .int(1))
        XCTAssertEqual(ui.messages[0]["server"], .string("test"))
        XCTAssertEqual(ui.messages[0]["primary"], .bool(true))
        XCTAssertEqual(ui.messages[1], ["type": .string("visibility"), "visible": .bool(false), "view": .string("main")])

        // An observer too.
        var observe = IPCRequest(.subscribe)
        observe.role = "observer"
        let observer = try Client(IPCClient.openStream(observe, paths: [path]))
        await waitUntil { observer.messages.count >= 2 }
        XCTAssertEqual(hub.count, 2)

        // Show: every subscriber gets a snapshot, then visibility.
        engine.setVisible(true)
        await waitUntil { ui.messages.count >= 4 && observer.messages.count >= 4 }
        for client in [ui, observer] {
            XCTAssertEqual(client.messages[2]["type"], .string("snapshot"))
            XCTAssertEqual(client.messages[2]["seq"], .int(1))
            XCTAssertEqual(client.messages[3]["type"], .string("visibility"))
            XCTAssertEqual(client.messages[3]["visible"], .bool(true))
        }
        var model = try XCTUnwrap(ui.snapshot(at: 2))
        XCTAssertEqual(Self.text(model, "main/n"), "n=1")

        // The source changes: a patch that replaces only that node.
        fetcher.reply("https://feed.test/n", .data(#"{"n": 42}"#))
        _ = await runtime.fetchNow("feed")
        await waitUntil { ui.messages.count >= 5 && observer.messages.count >= 5 }
        let patch = try XCTUnwrap(ui.patch(at: 4))
        XCTAssertEqual(patch.seq, 2)
        XCTAssertEqual(patch.base, 1)
        model = try model.applying(patch)
        XCTAssertEqual(Self.text(model, "main/n"), "n=42")
        XCTAssertEqual(patch.ops.map(Self.describe), ["replace main/n"])

        // A key and a click from the primary UI: copy effects, to it only.
        try ui.send(#"{"cmd":"key","key":"c"}"#)
        await waitUntil { ui.messages.contains { $0["type"] == .string("effect") } }
        XCTAssertEqual(ui.messages.last, ["type": .string("effect"), "effect": .string("copy"), "text": .string("copied 42")])
        try ui.send(#"{"cmd":"invoke","id":"main/n"}"#)
        await waitUntil { ui.messages.filter { $0["type"] == .string("effect") }.count == 2 }
        // The observer's input is ignored.
        try observer.send(#"{"cmd":"key","key":"escape"}"#)
        await settle()
        XCTAssertTrue(engine.isVisible)
        XCTAssertFalse(observer.messages.contains { $0["type"] == .string("effect") })

        // A resync gives a fresh snapshot with the next seq.
        try observer.send(#"{"cmd":"snapshot"}"#)
        await waitUntil { observer.messages.count >= 6 }
        XCTAssertEqual(observer.messages[5]["type"], .string("snapshot"))
        XCTAssertEqual(observer.messages[5]["seq"], .int(3))

        // Escape from the UI hides: visibility false to both.
        try ui.send(#"{"cmd":"key","key":"escape"}"#)
        await waitUntil { observer.messages.last?["visible"] == .bool(false) && ui.messages.last?["visible"] == .bool(false) }
        XCTAssertFalse(engine.isVisible)

        // Hidden: no patches.
        let before = observer.messages.count
        fetcher.reply("https://feed.test/n", .data(#"{"n": 7}"#))
        _ = await runtime.fetchNow("feed")
        await settle()
        XCTAssertEqual(observer.messages.count, before)

        // A bad line closes that connection with an error.
        try observer.send("not json")
        await waitUntil { observer.closed }
        XCTAssertEqual(observer.messages.last?["type"], .string("error"))
        await waitUntil { hub.count == 1 }

        // A client of another protocol major gets an error and is closed.
        var future = IPCRequest(.subscribe)
        future.protocols = [2]
        let stranger = try Client(IPCClient.openStream(future, paths: [path]))
        await waitUntil { stranger.closed }
        XCTAssertEqual(stranger.messages.first?["code"], .string("protocol"))
        XCTAssertEqual(stranger.messages.first?["supported"], .array([.int(1)]))
        ui.stream.close()
        await waitUntil { hub.count == 0 }
    }

    @MainActor
    func testWhileHiddenKeepsTheEngineEvaluating() async throws {
        let live = await start(n: "1")
        let (engine, hub) = (live.engine, live.hub)
        let (stream, lines) = live.subscribe { $0.whileHidden = true }
        XCTAssertTrue(engine.evaluatesWhileHidden)
        await waitUntil { lines.value.contains { $0.contains(#""type":"snapshot""#) } }
        let snapshot = try XCTUnwrap(lines.value.first { $0.contains(#""type":"snapshot""#) })
        XCTAssertTrue(snapshot.contains(#""visible":false"#), snapshot)
        XCTAssertTrue(snapshot.contains("n=1"), snapshot)

        await live.set("2")
        await waitUntil { lines.value.contains { $0.contains(#""type":"patch""#) && $0.contains("n=2") } }

        stream.closed()
        await waitUntil { hub.count == 0 }
        XCTAssertFalse(engine.evaluatesWhileHidden)
    }

    /// Changes that land while an earlier render is still on its way (two
    /// sources in the same moment) are patches from the model the UIs have,
    /// never the whole model again: one snapshot, at the show, and every
    /// patch follows the one before it.
    @MainActor
    func testOverlappingRendersArePatchesNotSnapshots() async throws {
        let config = """
            {
              "version": 1,
              "sources": { "a": { "type": "http", "url": "https://feed.test/a", "refresh": "30m" },
                           "b": { "type": "http", "url": "https://feed.test/b", "refresh": "30m" } },
              "widgets": { "a": { "type": "text", "source": "a", "text": "a={{ .n }}" },
                           "b": { "type": "text", "source": "b", "text": "b={{ .n }}" } },
              "views": { "main": { "children": ["a", "b"] } }
            }
            """
        let fetcher = FakeFetcher()
        fetcher.reply("https://feed.test/a", .data(#"{"n": 0}"#))
        fetcher.reply("https://feed.test/b", .data(#"{"n": 0}"#))
        let loaded = ConfigLoader.load(data: Data(config.utf8), path: "/c.json")
        let runtime = AppRuntime(config: loaded.config, fetcher: fetcher, cache: nil)
        let engine = RenderEngine(runtime: runtime, loaded: loaded)
        var snapshots = 0
        var model: RenderSnapshot?
        var broken: String?
        _ = engine.observe { update in
            switch update {
            case .snapshot(let snapshot):
                snapshots += 1
                model = snapshot
            case .patch(let patch):
                guard var current = model, current.seq == patch.base else {
                    broken = "patch \(patch.seq) on base \(patch.base), model at \(model?.seq ?? -1)"
                    return
                }
                do { for op in patch.ops { try current.apply(op) } } catch { broken = "\(error)" }
                current.seq = patch.seq
                model = current
            default:
                break
            }
        }
        runtime.start()
        defer { runtime.shutdown() }
        await waitUntil { runtime.snapshot("a")?.data != nil && runtime.snapshot("b")?.data != nil }
        engine.setVisible(true)
        await waitUntil { engine.snapshot != nil }
        XCTAssertEqual(snapshots, 1)

        for n in 1...40 {
            for name in ["a", "b"] {
                fetcher.reply("https://feed.test/\(name)", .data(#"{"n": \#(n)}"#))
                Task { _ = await runtime.fetchNow(name) }
            }
            if n % 3 == 0 { await Task.yield() }
        }
        func shows(_ text: String) -> Bool {
            guard let snapshot = engine.snapshot, let json = try? JSONEncoder().encode(snapshot) else { return false }
            return String(decoding: json, as: UTF8.self).contains(text)
        }
        await waitUntil { model == engine.snapshot && shows("a=40") && shows("b=40") }
        await settle()
        XCTAssertNil(broken)
        XCTAssertEqual(snapshots, 1, "a change was sent as the whole model")
        XCTAssertEqual(model, engine.snapshot)
    }

    @MainActor
    func testThePrimaryUIHandsOverWhenItLeaves() async throws {
        let live = await start(n: "5", shown: true)
        let hub = live.hub
        var fallback: [String] = []
        hub.copyFallback = { fallback.append($0) }

        func ui(_ name: String, capabilities: [String] = ["copy"]) -> (IPCSubscription, Locked<[String]>) {
            live.subscribe {
                $0.role = "ui"
                $0.client = name
                $0.capabilities = capabilities
            }
        }
        let (first, firstLines) = ui("first")
        let (second, secondLines) = ui("second")
        XCTAssertEqual(hub.primaryClient, "second")
        XCTAssertTrue(firstLines.value[0].contains(#""primary":true"#))
        XCTAssertTrue(secondLines.value[0].contains(#""primary":true"#))

        // Only the primary's key counts, and only it gets the effect.
        first.received(#"{"cmd":"key","key":"c"}"#)
        await settle()
        XCTAssertFalse(firstLines.value.contains { $0.contains("effect") } || secondLines.value.contains { $0.contains("effect") })
        second.received(#"{"cmd":"key","key":"c"}"#)
        await waitUntil { secondLines.value.contains { $0.contains(#""effect":"copy""#) } }
        XCTAssertFalse(firstLines.value.contains { $0.contains("effect") })

        // The second leaves: the first is primary again.
        second.closed()
        XCTAssertEqual(hub.primaryClient, "first")
        first.received(#"{"cmd":"invoke","id":"main/n"}"#)
        await waitUntil { firstLines.value.contains { $0.contains(#""text":"copied 5""#) } }

        // A primary UI that can't copy: the fallback takes it.
        first.closed()
        let (third, _) = ui("third", capabilities: [])
        third.received(#"{"cmd":"key","key":"c"}"#)
        await waitUntil { fallback == ["copied 5"] }
    }

    @MainActor
    func testOnlyAControllingObserversCommandsCount() async {
        let live = await start(n: "1", shown: true)
        let engine = live.engine
        let (watcher, _) = live.subscribe()
        for line in [#"{"cmd":"view","name":"other"}"#, #"{"cmd":"page","step":1}"#, #"{"cmd":"hide"}"#] { watcher.received(line) }
        await settle()
        XCTAssertEqual(engine.view, "main")
        XCTAssertTrue(engine.isVisible)

        let (control, lines) = live.subscribe { $0.control = true }
        control.received(#"{"cmd":"view","name":"other"}"#)
        await waitUntil("the other view") { engine.snapshot?.view == "other" }
        control.received(#"{"cmd":"page","step":-1}"#)
        await waitUntil("the page before it") { engine.snapshot?.view == "main" }
        control.received(#"{"cmd":"hide"}"#)
        await waitUntil("hidden") { lines.value.last == #"{"type":"visibility","view":"main","visible":false}"# }
        XCTAssertFalse(engine.isVisible)
    }

    @MainActor
    func testAnOlderClientGetsNewerNodesAsText() async throws {
        let live = await start(#"""
            { "sources": { "feed": { "type": "http", "url": "https://feed.test/n", "refresh": "30m" } },
              "widgets": { "a": { "type": "analog" }, "m": { "type": "moon" },
                           "f": { "type": "flip", "source": "feed", "text": "{{ .n }}" } },
              "views": { "main": { "children": ["a", "m", "f"] } } }
            """#, n: "1", shown: true)
        let (_, lines) = live.subscribe { $0.minor = 1 }
        let (_, current) = live.subscribe { $0.minor = RenderProtocol.minor }
        func snapshot(_ lines: Locked<[String]>) throws -> RenderSnapshot {
            let line = try XCTUnwrap(lines.value.first { $0.contains(#""type":"snapshot""#) })
            return try RenderJSON.decoder.decode(RenderSnapshot.self, from: Data(line.utf8))
        }
        func types(_ snapshot: RenderSnapshot) -> [String?] {
            ["main/a", "main/m", "main/f"].map { snapshot.root.node(withId: $0)?.type }
        }
        XCTAssertEqual(types(try snapshot(current)), ["analog", "moon", "flip"])
        let old = try snapshot(lines)
        XCTAssertEqual(old.minor, 1)
        XCTAssertEqual(try snapshot(live.subscribe().1).minor, 0, "none given")
        XCTAssertEqual(types(old), ["text", "text", "text"])
        XCTAssertEqual(Self.text(old, "main/a"), "clock")
        XCTAssertEqual(Self.text(old, "main/f"), "1")

        await live.set("2")
        await waitUntil("the patch") { lines.value.contains { $0.contains(#""type":"patch""#) } }
        let patch = try XCTUnwrap(lines.value.first { $0.contains(#""type":"patch""#) })
        let next = try old.applying(try RenderJSON.decoder.decode(RenderPatch.self, from: Data(patch.utf8)))
        XCTAssertEqual(Self.text(next, "main/f"), "2")
    }

    /// Compared with the last snapshot sent, not with the new model: a patch
    /// just over half of that snapshot is under half of the model it makes.
    @MainActor
    func testAPatchOverHalfTheLastSnapshotIsSentAsASnapshot() async throws {
        let live = await start(n: "1", shown: true)
        live.hub.coalesceInterval = 0
        let (_, lines) = live.subscribe()
        func types() -> [AnyJSON?] { lines.value.map { json($0).objectValue?["type"] } }
        let first = types()
        XCTAssertEqual(first.filter { $0 == .string("snapshot") }.count, 1)
        for n in 2...21 {
            await live.set("\(n)")
            await waitUntil("n=\(n)") { lines.value.last?.contains("\"n=\(n)\"") == true }
        }
        XCTAssertEqual(types(), first + Array(repeating: .string("patch"), count: 20))

        let size = try XCTUnwrap(lines.value.first { $0.contains(#""type":"snapshot""#) }).utf8.count
        let long = String(repeating: "x", count: size / 2)
        await live.set("\"\(long)\"")
        await waitUntil("the change") { lines.value.last?.contains(long) == true }
        XCTAssertEqual(types(), first + Array(repeating: .string("patch"), count: 20) + [.string("snapshot")])
        XCTAssertTrue(lines.value.last?.contains(#""seq":22,"#) == true)
    }

    /// An unknown or incomplete command is answered and the stream goes on;
    /// a line that is no JSON object ends it. `vestal subscribe` fails only
    /// for the second.
    @MainActor
    func testAnUnknownCommandKeepsTheStreamOpen() async throws {
        let live = await start(n: "1", shown: true)
        let path = try makeSocketPath()
        let server = IPCServer(paths: [path], queue: .main) { _, reply in reply(.ok) }
        server.subscriptionHandler = { [hub = live.hub] request, stream in MainActor.assumeIsolated { hub.add(request, stream) } }
        try server.start()
        defer { server.stop() }

        func run(_ input: [String]) -> (lines: Locked<[String]>, result: Locked<SubscribeCommand.Output?>) {
            let (lines, result, rest) = (Locked<[String]>([]), Locked<SubscribeCommand.Output?>(nil), Locked(input))
            Thread.detachNewThread {
                let output = SubscribeCommand.run(["--input"], paths: [path], write: { lines.append($0) }, readInput: {
                    var next: String?
                    rest.mutate { next = $0.isEmpty ? nil : $0.removeFirst() }
                    return next
                })
                result.mutate { $0 = output }
            }
            return (lines, result)
        }
        func errors(_ lines: Locked<[String]>) -> [AnyJSON?] {
            lines.value.compactMap { json($0).objectValue }.filter { $0["type"] == .string("error") }.map { $0["code"] }
        }

        let (lines, result) = run([#"{"cmd":"future-thing"}"#, #"{"cmd":"key"}"#, #"{"id":"main/n"}"#, #"{"cmd":"snapshot"}"#])
        await waitUntil("the resync") { lines.value.last?.contains(#""type":"snapshot""#) == true && lines.value.last?.contains(#""seq":2,"#) == true }
        XCTAssertEqual(errors(lines), [.string("command"), .string("command"), .string("command")])
        XCTAssertNil(result.value)

        let (refused, failed) = run(["[1]"])
        await waitUntil("the refusal") { failed.value != nil }
        XCTAssertEqual(errors(refused), [.string("request")])
        XCTAssertEqual(failed.value, SubscribeCommand.Output(status: 1, stderr: "vestal: not a JSON object: [1]\n"))

        XCTAssertEqual(live.hub.count, 1)
        server.stop()
        await waitUntil("the end") { result.value != nil }
        XCTAssertEqual(result.value, SubscribeCommand.Output(status: 0))
    }

    @MainActor
    func testQuickChangesArriveAsOnePatch() async throws {
        let live = await start(n: "1", shown: true)
        live.hub.coalesceInterval = 2
        let (_, lines) = live.subscribe()
        func patches() throws -> [RenderPatch] {
            try lines.value.filter { $0.contains(#""type":"patch""#) }
                .map { try RenderJSON.decoder.decode(RenderPatch.self, from: Data($0.utf8)) }
        }
        // The first goes at once; the next two wait for the interval.
        for n in 2...4 {
            await live.set("\(n)")
            await waitUntil("n=\(n)") { live.engine.snapshot.map { Self.text($0, "main/n") } == "n=\(n)" }
        }
        XCTAssertEqual(try patches().count, 1)
        await waitUntil("the last change", timeout: 10) { lines.value.last?.contains("n=4") == true }
        let all = try patches()
        XCTAssertEqual(all.map(\.seq), [2, 3])
        XCTAssertEqual(all.last?.base, 2)
        XCTAssertEqual(all.last?.ops.map(Self.describe), ["replace main/n"])
        XCTAssertFalse(lines.value.contains { $0.contains("n=3") })
    }

    /// The messages written out in docs/reference/protocol.md are the ones
    /// the server reads and sends.
    @MainActor
    func testTheDocumentedMessagesAreReal() async throws {
        let doc = try String(contentsOf: Fixture.repository("docs/reference/protocol.md"), encoding: .utf8)
        let pieces = doc.components(separatedBy: "\n") + doc.components(separatedBy: "`")
        let examples = pieces.filter { $0.hasPrefix("{\"") }.compactMap { text -> (String, [String: AnyJSON])? in
            guard case .success(let tree) = AnyJSON.parse(Data(text.utf8)), let object = tree.objectValue else { return nil }
            return (text, object)
        }

        var commands: Set<String> = []
        for (text, object) in examples {
            guard let command = object["cmd"]?.stringValue else { continue }
            commands.insert(command)
            if command == "subscribe" {
                let request = try IPCRequest.parse(text).get()
                XCTAssertEqual(request.role, "ui")
                XCTAssertEqual(request.protocols, [RenderProtocol.version])
                XCTAssertEqual(request.minor, RenderProtocol.minor)
                XCTAssertEqual(request.capabilities, ["copy", "notify"])
            } else {
                XCTAssertNoThrow(try RenderJSON.decoder.decode(RenderInput.self, from: Data(text.utf8)), text)
            }
        }
        XCTAssertEqual(commands, ["subscribe", "invoke", "key", "hide", "view", "page", "snapshot"])

        let live = await start(n: "1", shown: true)
        let (ui, sent) = live.subscribe {
            $0.role = "ui"
            $0.capabilities = ["copy"]
        }
        ui.received(#"{"cmd":"key","key":"c"}"#)
        await waitUntil("the effect") { sent.value.contains { $0.contains(#""type":"effect""#) } }
        let (_, refused) = live.subscribe { $0.protocols = [9] }
        let real = (sent.value + refused.value).compactMap { json($0).objectValue }
        for type in ["hello", "visibility", "effect", "error"] {
            let documented = try XCTUnwrap(examples.first { $0.1["type"] == .string(type) }?.1, type)
            let message = try XCTUnwrap(real.first { $0["type"] == .string(type) }, type)
            XCTAssertEqual(documented.keys.sorted(), message.keys.sorted(), type)
            for key in ["protocol", "minor", "supported"] { XCTAssertEqual(documented[key], message[key], "\(type) \(key)") }
        }
    }

    // MARK: Helpers

    /// A live engine over the scripted source `feed`, and its hub, without a
    /// socket.
    @MainActor
    private struct Live {
        let fetcher = FakeFetcher()
        let runtime: AppRuntime
        let engine: RenderEngine
        let hub = SubscriptionHub()

        init(_ config: String) {
            let loaded = ConfigLoader.load(data: Data(config.utf8), path: "/c.json")
            runtime = AppRuntime(config: loaded.config, fetcher: fetcher, cache: nil)
            engine = RenderEngine(runtime: runtime, loaded: loaded)
            engine.onHide = { [engine] in engine.setVisible(false) }
            hub.attach(engine)
        }

        /// Fetches `{"n": <n>}`.
        func set(_ n: String) async {
            fetcher.reply("https://feed.test/n", .data(#"{"n": \#(n)}"#))
            _ = await runtime.fetchNow("feed")
        }

        /// A subscriber and the lines sent to it.
        func subscribe(_ configure: (inout IPCRequest) -> Void = { _ in }) -> (IPCSubscription, Locked<[String]>) {
            let lines = Locked<[String]>([])
            let stream = IPCSubscription(sent: { lines.append($0) })
            var request = IPCRequest(.subscribe)
            configure(&request)
            hub.add(request, stream)
            return (stream, lines)
        }
    }

    @MainActor
    private func start(_ config: String = SubscribeTests.config, n: String, shown: Bool = false) async -> Live {
        let live = Live(config)
        addTeardownBlock { @MainActor in
            live.hub.detach()
            live.runtime.shutdown()
        }
        live.runtime.start()
        await live.set(n)
        if shown {
            live.engine.setVisible(true)
            await waitUntil("the first snapshot") { live.engine.snapshot != nil }
        }
        return live
    }

    private static func describe(_ op: RenderPatchOp) -> String {
        switch op {
        case .replace(let id, _): return "replace \(id)"
        case .root(let node, _): return "root \(node.id)"
        case .popup: return "popup"
        case .theme: return "theme"
        case .diagnostics: return "diagnostics"
        case .unknown(let op): return op
        }
    }

    private static func text(_ snapshot: RenderSnapshot, _ id: String) -> String? {
        func find(_ node: RenderNode) -> RenderNode? {
            if node.id == id { return node }
            for child in node.children { if let hit = find(child) { return hit } }
            return nil
        }
        guard let node = find(snapshot.root), case .text(let text) = node.content else { return nil }
        return text.text
    }

    private func makeServer(_ path: String, ioTimeout: TimeInterval = 2,
                            handler: @escaping IPCRequestHandler = { _, reply in reply(.failure("no")) }) -> IPCServer {
        let server = IPCServer(paths: [path], queue: handlerQueue, ioTimeout: ioTimeout, handler: handler)
        addTeardownBlock { server.stop() }
        return server
    }
}

/// The reference client: reads the server's lines on its own thread.
private final class Client: @unchecked Sendable {
    let stream: IPCStream
    private let lines = Locked<[String]>([])
    private let ended = Locked(false)

    init(_ stream: IPCStream) {
        self.stream = stream
        Thread.detachNewThread { [lines, ended] in
            while let line = stream.readLine() { lines.append(line) }
            ended.mutate { $0 = true }
        }
    }

    var closed: Bool { ended.value }

    var messages: [[String: AnyJSON]] {
        lines.value.map { line in
            guard case .success(let json) = AnyJSON.parse(Data(line.utf8)) else { return [:] }
            return json.objectValue ?? [:]
        }
    }

    func snapshot(at index: Int) -> RenderSnapshot? {
        let all = lines.value
        guard index < all.count else { return nil }
        return try? RenderJSON.decoder.decode(RenderSnapshot.self, from: Data(all[index].utf8))
    }

    func patch(at index: Int) -> RenderPatch? {
        let all = lines.value
        guard index < all.count else { return nil }
        return try? RenderJSON.decoder.decode(RenderPatch.self, from: Data(all[index].utf8))
    }

    func send(_ line: String) throws {
        try stream.send(line: line)
    }
}
