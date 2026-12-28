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
    private func watching(_ paths: Set<String>, _ told: Told) async throws -> PathWatcher {
        let watcher = PathWatcher()
        watcher.watch(paths) { told.add($0) }
        try await Task.sleep(nanoseconds: 50_000_000)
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
        let watcher = try await watching([file, link], told)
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
        let watcher = try await watching([file], told)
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
        let watcher = try await watching([dir], told)
        defer { watcher.stop() }
        try await waitForChange(told, dir, "a file moved into place") {
            XCTAssertEqual(rename(dir + "/.new", dir + "/1.json"), 0)
        }
        try await waitForChange(told, dir, "a deletion") { try FileManager.default.removeItem(atPath: dir + "/1.json") }
    }

    @MainActor
    func testABurstIsToldAFewTimesAndNothingAfterTheEnd() async throws {
        let dir = try makeTemporaryDirectory().path, file = dir + "/file.json", told = Told()
        let watcher = try await watching([file], told)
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
        try await Task.sleep(nanoseconds: 50_000_000)
        try write("[]", to: file)
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(told.count(file), count)
    }
}
