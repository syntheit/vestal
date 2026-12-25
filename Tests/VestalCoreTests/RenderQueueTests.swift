import Foundation
@testable import VestalCore
import XCTest

/// The live engine while an evaluation takes long: the test holds the
/// engine's queue, as a slow render would.
final class RenderQueueTests: XCTestCase {
    private static let config = """
        {
          "version": 1,
          "sources": { "feed": { "type": "http", "url": "https://feed.test/n", "when": "always", "refresh": "1h" } },
          "widgets": {
            "n": { "type": "text", "source": "feed", "text": "n={{ .n }}",
                   "key": "o", "action": { "popup": { "type": "text", "text": "popup" } } },
            "time": { "type": "text", "text": "at={{ now }}" }
          },
          "views": {
            "a": { "key": "1", "children": ["n", "time"] },
            "b": { "key": "2", "children": ["n"] },
            "c": { "key": "3", "children": ["n"] },
            "off": { "enabled": "false", "children": ["n"] }
          },
          "defaultView": "a"
        }
        """

    @MainActor
    private final class Live {
        let fetcher = FakeFetcher()
        let runtime: AppRuntime
        let engine: RenderEngine
        /// Times the engine collected its data, once an evaluation or key press.
        var collected = 0
        var time = 1000.0
        var updates: [RenderUpdate] = []

        init() {
            let loaded = ConfigLoader.load(data: Data(RenderQueueTests.config.utf8), path: "/c.json")
            runtime = AppRuntime(config: loaded.config, fetcher: fetcher, cache: nil)
            engine = RenderEngine(runtime: runtime, loaded: loaded)
            engine.now = { [unowned self] in
                collected += 1
                return Date(timeIntervalSince1970: time)
            }
            engine.observe { [unowned self] in updates.append($0) }
        }

        func set(_ n: Int) async {
            fetcher.reply("https://feed.test/n", .data(#"{"n": \#(n)}"#))
            _ = await runtime.fetchNow(.source("feed"))
        }

        func shows(_ text: String) -> Bool {
            guard let snapshot = engine.snapshot, let json = try? JSONEncoder().encode(snapshot) else { return false }
            return String(decoding: json, as: UTF8.self).contains(text)
        }

        /// Keeps the engine's queue busy until the semaphore is signalled.
        func hold() -> DispatchSemaphore {
            let gate = DispatchSemaphore(value: 0)
            engine.queue.async { _ = gate.wait(timeout: .now() + 20) }
            return gate
        }

        /// Holds the queue with an evaluation in flight, which has `n`.
        func holdEvaluation(_ n: Int) async -> DispatchSemaphore {
            let gate = hold()
            await set(n)
            return gate
        }
    }

    /// Shown on view a with n=1, and nothing in flight.
    @MainActor
    private func shown() async -> Live {
        let live = Live()
        addTeardownBlock { @MainActor in
            live.engine.setVisible(false)
            live.runtime.shutdown()
        }
        live.runtime.start()
        await live.set(1)
        live.engine.setVisible(true)
        await waitUntil("the first render") { live.shows("n=1") }
        await settle()
        return live
    }

    @MainActor
    func testShowDuringAKeyPressKeepsTheNewerView() async {
        // "a" is current until the key's result arrives.
        for (key, view) in [("2", "c"), ("2", "a")] {
            let live = await shown()
            live.engine.key(key)
            live.engine.show(view: view)
            await waitUntil("view \(view)") { live.engine.view == view && live.engine.snapshot?.view == view }
            await settle()
            XCTAssertEqual(live.engine.view, view)
            XCTAssertEqual(live.engine.snapshot?.view, view)
            XCTAssertEqual(live.runtime.view, view)
        }
    }

    /// Not even until the next evaluation: the runtime fetches for the view
    /// and `toggle` compares it.
    @MainActor
    func testAnOlderResultDoesNotMoveTheViewBack() async {
        let live = await shown()
        // A key press's result.
        live.engine.key("2")
        live.engine.show(view: "c")
        var gate = live.hold()
        await settle()
        XCTAssertEqual(live.engine.view, "c")
        XCTAssertEqual(live.runtime.view, "c")
        gate.signal()
        await waitUntil("view c") { live.engine.snapshot?.view == "c" }
        await settle()
        // An evaluation's.
        let evaluation = await live.holdEvaluation(2)
        await settle()
        live.engine.show(view: "a")
        gate = live.hold()
        evaluation.signal()
        await waitUntil("the evaluation's result") { live.shows("n=2") }
        XCTAssertEqual(live.engine.view, "a")
        XCTAssertEqual(live.runtime.view, "a")
        gate.signal()
        await waitUntil("view a") { live.engine.snapshot?.view == "a" }
    }

    @MainActor
    func testShowOfAViewThatIsOffKeepsTheKeysView() async {
        let live = await shown()
        live.engine.key("2")
        live.engine.show(view: "off")
        await waitUntil("view b") { live.engine.view == "b" && live.engine.snapshot?.view == "b" }
        await settle()
        XCTAssertEqual(live.engine.view, "b")
        XCTAssertEqual(live.runtime.view, "b")
    }

    /// The main actor takes a key's result while the queue is busy.
    @MainActor
    func testAKeyPressDoesNotWaitForTheQueue() async {
        let live = await shown()
        live.engine.key("2")
        let gate = live.hold()
        await waitUntil("the key's view") { live.engine.view == "b" }
        XCTAssertEqual(live.engine.snapshot?.view, "a", "not evaluated yet")
        gate.signal()
        await waitUntil("view b") { live.engine.snapshot?.view == "b" }
    }

    @MainActor
    func testChangesAndTicksDuringAnEvaluationTakeOneMore() async {
        let live = await shown()
        let before = live.collected
        let gate = await live.holdEvaluation(2)
        await waitUntil("an evaluation in flight") { live.collected == before + 1 }
        live.time = 2000
        for n in 3...5 {
            live.engine.tickNow()
            await live.set(n)
            await settle()
        }
        XCTAssertEqual(live.collected, before + 1, "nothing else is queued")
        // The first evaluation that shows the new time is the next one.
        var collected: Int?
        live.engine.observe { _ in if collected == nil, live.shows("at=2000") { collected = live.collected } }
        gate.signal()
        await waitUntil("the new time") { collected != nil }
        XCTAssertEqual(collected, before + 2)
        XCTAssertTrue(live.shows("n=5"))
    }

    @MainActor
    func testHidingDuringAnEvaluationDoesNotBlockTheNextOne() async {
        let live = await shown()
        for showsAgainFirst in [false, true] {
            let gate = await live.holdEvaluation(2)
            await settle()
            live.engine.setVisible(false)
            if !showsAgainFirst {
                gate.signal()
                await settle()
            }
            live.updates = []
            live.engine.setVisible(true)
            gate.signal()
            await waitUntil("visible again") {
                live.updates.contains { if case .visibility(true, "a") = $0 { return true } else { return false } }
            }
            await live.set(3)
            await waitUntil("n=3") { live.shows("n=3") }
        }
    }

    @MainActor
    func testReloadingDuringAnEvaluationDoesNotBlockTheNextOne() async {
        let live = await shown()
        let gate = await live.holdEvaluation(2)
        await settle()
        let fresh = Self.config.replacingOccurrences(of: "n={{", with: "fresh={{")
        live.engine.apply(ConfigLoader.load(data: Data(fresh.utf8), path: "/c.json"))
        gate.signal()
        await waitUntil("the new config") { live.shows("fresh=2") }
        await live.set(3)
        await waitUntil("n=3") { live.shows("fresh=3") }
    }
}
