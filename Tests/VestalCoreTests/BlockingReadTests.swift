import Foundation
@testable import VestalCore
import XCTest

/// `file` sources with a limit of 10 ms; the shortest in a config is 1 s.
private struct ShortFetcher: SourceFetcher {
    func fetch(_ source: SourceConfig) async throws -> Data {
        let path = source.path ?? ""
        return try await BlockingRead.run(path, timeout: 0.01) { try LiveFetcher.readFile(path, parse: source.parse) }
    }
}

/// Reads that never return, as on a dead mount: a named pipe that a writer
/// keeps open and never writes to.
final class BlockingReadTests: XCTestCase {
    private var writers: [Int32] = []

    /// The stuck reads end, so their threads do too.
    override func tearDown() {
        for writer in writers { close(writer) }
        writers = []
        super.tearDown()
    }

    private func temporaryDirectory() -> String {
        let directory = NSTemporaryDirectory() + "/vestal-read-\(UUID().uuidString)"
        XCTAssertNoThrow(try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true))
        addTeardownBlock { try? FileManager.default.removeItem(atPath: directory) }
        return directory
    }

    private func stuckFile() -> String {
        let path = temporaryDirectory() + "/stuck"
        XCTAssertEqual(mkfifo(path, 0o600), 0)
        writers.append(open(path, O_RDWR))
        return path
    }

    /// The threads reading `path`: how often it is open, less the writer.
    private func readers(_ path: String) -> Int {
        var file = stat()
        guard stat(path, &file) == 0 else { return -1 }
        return (0..<Int32(1024)).filter { descriptor in
            var opened = stat()
            return fstat(descriptor, &opened) == 0 && opened.st_ino == file.st_ino && opened.st_dev == file.st_dev
        }.count - 1
    }

    private func message(_ body: () async throws -> some Sendable) async -> String? {
        do { _ = try await body(); return nil } catch { return AppRuntime.describe(error) }
    }

    func testStuckFilesDoNotStopACommand() async throws {
        let fetcher = LiveFetcher()
        let paths = (0..<32).map { _ in stuckFile() }
        let stuck = paths.map { path in
            Task { try await fetcher.fetch(SourceConfig(type: "file", timeout: "30s", path: path)) }
        }
        await waitUntil { paths.allSatisfy { self.readers($0) == 1 } }
        let start = Date()
        let answer = try await fetcher.fetch(SourceConfig(type: "command", argv: ["echo", "1"], timeout: "5s"))
        XCTAssertEqual(String(decoding: answer, as: UTF8.self), "1\n")
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        // Canceled, a fetch ends although its read does not.
        for task in stuck { task.cancel() }
        for task in stuck {
            let error = await message { try await task.value }
            XCTAssertEqual(error, "cancelled")
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
    }

    @MainActor
    func testAStuckSourceHoldsOneThread() async throws {
        let clock = FakeClock(), path = stuckFile(), key = RuntimeKey.source("notes")
        let source = SourceConfig(type: "file", refresh: "1m", when: "always", path: path)
        let runtime = AppRuntime(config: Config(sources: ["notes": source]), fetcher: ShortFetcher(), cache: nil, now: { clock.now })
        var runs = 0
        runtime.observe { if $0 == .snapshot(key) { runs += 1 } }
        runtime.start()
        await waitUntil { runs == 1 }
        for period in 1...20 {
            // Past the longest wait after a failure.
            clock.advance(1000)
            runtime.startDueJobs()
            await waitUntil { runs == 2 * period }
            // Shown, a failed source is tried again.
            clock.advance(1)
            runtime.setVisible(true)
            runtime.setVisible(false)
            await waitUntil { runs == 2 * period + 1 }
        }
        XCTAssertEqual(runs, 41)
        XCTAssertEqual(readers(path), 1)
        XCTAssertEqual(runtime.snapshot(key)?.lastError, "still reading \(path)")

        // Once the read comes back, the file is read again.
        close(writers.removeLast())
        try FileManager.default.removeItem(atPath: path)
        try Data("[7]".utf8).write(to: URL(fileURLWithPath: path))
        await waitUntil {
            clock.advance(1000)
            runtime.startDueJobs()
            return runtime.snapshot(key)?.data == Data("[7]".utf8)
        }
        runtime.shutdown()
    }

    func testAStuckDiskStopsOnlyTheSourcesThatListIt() async throws {
        let hold = DispatchSemaphore(value: 0)
        defer { hold.signal() }
        let files = DumpFiles(["/proc/self/mounts": "/dev/a / ext4 rw 0 0\nnas:/x /stuck nfs rw 0 0\n"])
        let sampler = SystemSampler(stats: LinuxSystemStats(files: files, fileSystemUsage: { path in
            if path == "/stuck" { hold.wait() }
            return DiskUsage(totalBytes: 100, freeBytes: 40)
        }), audio: nil, os: "linux")
        let stuck = SourceConfig(type: "system", timeout: "1s", disks: ["/", "/stuck"])
        for _ in 0..<2 {
            let error = await message { try await sampler.read(stuck, name: "storage") }
            XCTAssertEqual(error, "still reading /, /stuck")
        }
        let other = try await sampler.read(SourceConfig(type: "system"), name: "system")
        XCTAssertEqual(other.objectValue?["disks"]?.arrayValue?.count, 1)
    }

    func testAStuckCalendarFileIsGivenUp() async throws {
        let fetcher = LiveFetcher(), path = stuckFile()
        let calendar = await message { try await fetcher.fetch(SourceConfig(type: "calendar", timeout: "1s", ics: [path])) }
        XCTAssertEqual(calendar, "still reading \(path)")
    }

    /// The second read is given up while the first one is stuck, and skipped.
    func testAReadNobodyWaitsForIsSkipped() async throws {
        let hold = DispatchSemaphore(value: 0), ran = expectation(description: "read")
        ran.expectedFulfillmentCount = 2
        for _ in 0..<2 {
            let error = await message { try await BlockingRead.run("skipped", timeout: 0.05) { ran.fulfill(); hold.wait() } }
            XCTAssertEqual(error, "still reading skipped")
        }
        hold.signal()
        // The queue reads in order, so this one ends after the second would have.
        try await BlockingRead.run("skipped", timeout: 10) { ran.fulfill() }
        await fulfillment(of: [ran], timeout: 5)
    }

    func testOnlyTheTimerSaysTimedOut() async {
        let late = await message { try await withTimeout(0.02) { try await Task.sleep(nanoseconds: 60_000_000_000) } }
        XCTAssertEqual(late?.hasPrefix("timed out after"), true, late ?? "")
        let cancelled = await message { try await withTimeout(60) { throw CancellationError() } }
        XCTAssertEqual(cancelled, "cancelled")
        let work = Task { try await withTimeout(60) { try await Task.sleep(nanoseconds: 60_000_000_000) } }
        work.cancel()
        let stopped = await message { try await work.value }
        XCTAssertEqual(stopped, "cancelled")
    }
}
