import Foundation

/// Changes a file of the user's (`toggleTodo`, `toggleHabit`) in one step: the
/// new content goes to a temporary file in the same directory, with the
/// original's permissions, and is renamed over the original, so a reader sees
/// the old file or the new one. A symbolic link stays: the file it points to
/// is replaced.
enum FileEdit {
    struct Failure: Error, CustomStringConvertible {
        var description: String

        init(_ description: String) {
            self.description = description
        }
    }

    /// One edit at a time, so that two clicks don't undo each other.
    private static let lock = NSLock()

    /// Writes what `change` makes of the file at `path`, unless that is nil.
    /// When something else writes the file meanwhile, `change` is asked again.
    static func edit(_ path: String, _ change: (Data) throws -> Data?) throws {
        let target = URL(fileURLWithPath: CommandRunner.expandTilde(path)).resolvingSymlinksInPath().path
        try lock.withLock {
            for _ in 0..<5 {
                let original = try read(target)
                guard let changed = try change(original) else { return }
                if try replace(target, with: changed, ifStill: original) { return }
            }
            throw Failure("\((path as NSString).lastPathComponent) keeps changing; nothing was written")
        }
    }

    private static func read(_ path: String) throws -> Data {
        guard FileManager.default.fileExists(atPath: path) else { throw Failure("no such file: \(path)") }
        do { return try LiveFetcher.readLimited(path) } catch { throw Failure(AppRuntime.describe(error)) }
    }

    /// False, with nothing written, when `path` no longer holds `original`.
    private static func replace(_ path: String, with data: Data, ifStill original: Data) throws -> Bool {
        let directory = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        let temporary = "\(directory)/.\(name).vestal-\(getpid())-\(UInt32.random(in: 0...UInt32.max))"
        let manager = FileManager.default
        let permissions = (try? manager.attributesOfItem(atPath: path))?[.posixPermissions] as? NSNumber
        guard manager.createFile(atPath: temporary, contents: nil, attributes: [.posixPermissions: NSNumber(value: 0o600)]),
              let handle = FileHandle(forWritingAtPath: temporary) else {
            throw Failure("can't write next to \(name)")
        }
        defer { try? manager.removeItem(atPath: temporary) }
        do {
            defer { try? handle.close() }
            try handle.write(contentsOf: data)
            try handle.synchronize()
            if let permissions { try manager.setAttributes([.posixPermissions: permissions], ofItemAtPath: temporary) }
        } catch {
            throw Failure("can't write \(name): \(error.localizedDescription)")
        }
        guard try read(path) == original else { return false }
        guard rename(temporary, path) == 0 else { throw Failure("can't replace \(name): \(String(cString: strerror(errno)))") }
        return true
    }
}
