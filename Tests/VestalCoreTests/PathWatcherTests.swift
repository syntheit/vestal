import Foundation
import XCTest
@testable import VestalCore

/// `PathWatcher` with real files.
final class PathWatcherTests: XCTestCase {
    private func write(_ text: String, to path: String) throws {
        try text.write(toFile: path, atomically: false, encoding: .utf8)
    }

    /// The paths told so far.
    private final class Told: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [String] = []

        func add(_ paths: Set<String>) { lock.withLock { recorded += paths } }
        func count(_ path: String) -> Int { lock.withLock { recorded.filter { $0 == path }.count } }
    }

    /// Watches `paths` and waits until they are watched.
    private func watching(_ paths: Set<String>, _ told: Told) -> PathWatcher {
        let watcher = PathWatcher()
        watcher.watch(paths) { told.add($0) }
        watcher.queue.sync {}
        return watcher
    }

    @MainActor
    private func waitForChange(_ told: Told, _ path: String, _ what: String, _ change: () throws -> Void) async throws {
        let before = told.count(path)
        try change()
        await waitUntil(what) { told.count(path) > before }
        // The rest of a burst is over.
        try await Task.sleep(nanoseconds: 300_000_000)
    }

    @MainActor
    func testWritesRenamesAndLinks() async throws {
        let dir = try makeTemporaryDirectory().path, manager = FileManager.default
        let file = dir + "/file.json", link = dir + "/link.json", told = Told()
        for path in [file, dir + "/1.json", dir + "/2.json"] { try write("{}", to: path) }
        try manager.createSymbolicLink(atPath: link, withDestinationPath: dir + "/1.json")
        let watcher = watching([file, link], told)
        defer { watcher.stop() }

        try await waitForChange(told, file, "a write in place") { try self.write("[1]", to: file) }
        try await waitForChange(told, file, "a rename over it") {
            try self.write("[2]", to: dir + "/.new")
            XCTAssertEqual(rename(dir + "/.new", file), 0)
        }
        try await waitForChange(told, file, "a write to the new file") { try self.write("[3]", to: file) }
        try await waitForChange(told, file, "a deletion") { try manager.removeItem(atPath: file) }
        try await waitForChange(told, file, "its return") { try self.write("[4]", to: file) }
        // ln -sfn, as Home Manager's switch.
        try await waitForChange(told, link, "a replaced link") {
            try manager.createSymbolicLink(atPath: dir + "/.link", withDestinationPath: dir + "/2.json")
            XCTAssertEqual(rename(dir + "/.link", link), 0)
        }
        try await waitForChange(told, link, "a write through the link") { try self.write("[5]", to: dir + "/2.json") }
        #if os(Linux)  // macOS doesn't say which file of a folder changed
        let before = (told.count(file), told.count(link))
        try write("x", to: dir + "/notes.txt")
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(told.count(file), before.0)
        XCTAssertEqual(told.count(link), before.1)
        #endif
    }

    @MainActor
    func testAFileThatComesLater() async throws {
        let dir = try makeTemporaryDirectory().path, file = dir + "/a/b/file.json", told = Told()
        let watcher = watching([file], told)
        defer { watcher.stop() }
        try await waitForChange(told, file, "its folders and the file at once") {
            try FileManager.default.createDirectory(atPath: dir + "/a/b", withIntermediateDirectories: true)
            try self.write("{}", to: file)
        }
        try await waitForChange(told, file, "a write") { try self.write("[1]", to: file) }
    }

    @MainActor
    func testAFolder() async throws {
        let dir = try makeTemporaryDirectory().path, told = Told()
        try write("{}", to: dir + "/.new")
        let watcher = watching([dir], told)
        defer { watcher.stop() }
        try await waitForChange(told, dir, "a file moved into place") {
            XCTAssertEqual(rename(dir + "/.new", dir + "/1.json"), 0)
        }
        try await waitForChange(told, dir, "a deletion") { try FileManager.default.removeItem(atPath: dir + "/1.json") }
    }

    @MainActor
    func testABurstIsToldAFewTimesAndNothingAfterTheEnd() async throws {
        let dir = try makeTemporaryDirectory().path, file = dir + "/file.json", told = Told()
        let watcher = watching([file], told)
        for i in 0..<100 {
            try write("[\(i)]", to: file)
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try await Task.sleep(nanoseconds: 400_000_000)
        let count = told.count(file)
        XCTAssertGreaterThan(count, 0)
        // A busy machine may take longer than the second.
        XCTAssertLessThan(count, 20)

        watcher.stop()
        watcher.queue.sync {}
        try write("[]", to: file)
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(told.count(file), count)
    }
}

/// `watch` on a `file` source, in a runtime with the real fetcher and files.
final class WatchedFileTests: XCTestCase {
    @MainActor
    private func makeRuntime(_ path: String, when: String = "always", other: String = "/nonexistent",
                             fetcher: SourceFetcher = LiveFetcher()) -> (AppRuntime, EventLog) {
        let runtime = AppRuntime(config: loadConfig("""
            {"sources": {"file": {"type": "file", "path": "\(path)", "watch": true, "when": "\(when)", "refresh": "1h"},
                         "other": {"type": "file", "path": "\(other)", "watch": true, "refresh": "1h"}},
             "widgets": {"file": {"type": "text", "source": "file", "text": "{{ . }}"}},
             "views": {"main": {"children": ["file"]}}}
            """), fetcher: fetcher, cache: nil)
        return (runtime, EventLog(runtime))
    }

    @MainActor
    func testAFileIsReadWhenItIsWrittenAndABurstAFewTimes() async throws {
        let dir = try makeTemporaryDirectory().path, path = dir + "/later/agents.json"
        try "0".write(toFile: dir + "/other.json", atomically: true, encoding: .utf8)
        let (runtime, events) = makeRuntime(path, other: dir + "/other.json")
        defer { runtime.shutdown() }
        runtime.start()
        await waitUntil { runtime.snapshot("file")?.lastError != nil }

        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try "[1]".write(toFile: path, atomically: true, encoding: .utf8)
        await waitUntil { runtime.snapshot("file")?.data == Data("[1]".utf8) }
        XCTAssertNil(runtime.snapshot("file")?.lastError)

        try await Task.sleep(nanoseconds: 300_000_000)
        let before = events.count("file"), others = events.count("other"), started = Date()
        for i in 1...100 {
            try "[\(i)]".write(toFile: path, atomically: true, encoding: .utf8)
            try await Task.sleep(nanoseconds: 8_000_000)
        }
        let seconds = Date().timeIntervalSince(started)
        await waitUntil { runtime.snapshot("file")?.data == Data("[100]".utf8) }
        XCTAssertLessThanOrEqual(Double(events.count("file") - before), seconds / PathWatcher.delay + 2)
        XCTAssertGreaterThan(others, 0)
        XCTAssertEqual(events.count("other"), others, "a change makes only its own source due")
    }

    @MainActor
    func testAVisibleFileIsWatchedOnlyWhileShownAndReadOnShow() async throws {
        let path = try makeTemporaryDirectory().path + "/state.json"
        try "1".write(toFile: path, atomically: true, encoding: .utf8)
        let fetcher = FollowRecordingFetcher(inner: LiveFetcher())
        func isWatched() -> Bool? { fetcher.follows.last?.contains { $0.path == path } }
        let (runtime, _) = makeRuntime(path, when: "visible", fetcher: fetcher)
        defer { runtime.shutdown() }
        runtime.start()
        runtime.setVisible(true)
        await waitUntil { runtime.snapshot("file")?.data == Data("1".utf8) }
        XCTAssertEqual(isWatched(), true)
        runtime.setVisible(false)
        XCTAssertEqual(isWatched(), false)
        try "2".write(toFile: path, atomically: true, encoding: .utf8)
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(runtime.snapshot("file")?.data, Data("1".utf8), "nothing reads it while hidden")
        runtime.setVisible(true)
        await waitUntil { runtime.snapshot("file")?.data == Data("2".utf8) }
        try "3".write(toFile: path, atomically: true, encoding: .utf8)
        await waitUntil { runtime.snapshot("file")?.data == Data("3".utf8) }
    }

    @MainActor
    func testAPathWithEnvIsWatched() async throws {
        let dir = try makeTemporaryDirectory().path, path = dir + "/a.json"
        setenv("VESTAL_TEST_WATCHED_DIR", dir, 1)
        defer { unsetenv("VESTAL_TEST_WATCHED_DIR") }
        try "1".write(toFile: path, atomically: true, encoding: .utf8)
        let (runtime, _) = makeRuntime("{{ $env.VESTAL_TEST_WATCHED_DIR }}/a.json")
        defer { runtime.shutdown() }
        runtime.start()
        await waitUntil { runtime.snapshot("file")?.data == Data("1".utf8) }
        try "2".write(toFile: path, atomically: true, encoding: .utf8)
        await waitUntil { runtime.snapshot("file")?.data == Data("2".utf8) }
    }

    /// 0.5.0 took `$env` in it too, and looked every second.
    @MainActor
    func testAPrivacyStateFileWithEnvIsWatched() async throws {
        let dir = try makeTemporaryDirectory().path
        setenv("VESTAL_TEST_PRIVACY_DIR", dir, 1)
        defer { unsetenv("VESTAL_TEST_PRIVACY_DIR") }
        let runtime = AppRuntime(config: loadConfig("""
            {"widgets": {"systemBar": {"type": "systemBar", "show": ["privacy"],
                                       "privacy": {"command": ["true"], "stateFile": "{{ $env.VESTAL_TEST_PRIVACY_DIR }}/on"}}},
             "views": {"main": {"children": ["systemBar"]}}}
            """), cache: nil)
        defer { runtime.shutdown() }
        let key = try XCTUnwrap(runtime.keys.first { runtime.source($0)?.isWatched == true })
        func exists() -> Bool? {
            runtime.snapshot(key)?.data.map { String(decoding: $0, as: UTF8.self).contains("true") }
        }
        runtime.start()
        runtime.setVisible(true)
        await waitUntil { exists() == false }
        // The read on show is over and the file watched.
        try await Task.sleep(nanoseconds: 300_000_000)
        try "".write(toFile: dir + "/on", atomically: true, encoding: .utf8)
        await waitUntil { exists() == true }
    }
}
