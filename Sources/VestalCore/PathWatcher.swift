import Dispatch
import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// MARK: - Path watcher
//
// Tells which of some files and folders changed: inotify on Linux, vnode
// sources on macOS. Each path is watched itself, through a link, which catches
// writes in place, and in the folder that has it (`ConfigLoader.watchedEntries`),
// which catches a rename over it, a link that is replaced (Home Manager's
// switch) and a file that comes later. After a change the path is watched
// anew, as another file may be there, and only then told, so whoever reads it
// then misses nothing. Attribute changes are left out: reading a file may
// touch its access time.
//
// A link to a folder on the way that is pointed elsewhere goes unnoticed. On
// macOS a folder says only that a file came, went or was replaced, not which
// one or that one was written in place.

public final class PathWatcher: @unchecked Sendable {
    /// The changes of this many seconds are told once.
    static let delay = 0.2

    /// Opening a path may hang (a network mount), so not on the main thread.
    private let queue = DispatchQueue(label: "vestal.path-watcher")
    // Used on `queue` only.
    private var paths: Set<String> = []
    private var changed: @Sendable (Set<String>) -> Void = { _ in }
    private var touched: Set<String> = []

    public init() {}

    /// Watches `paths`, which may not exist yet, instead of those before.
    /// `changed` runs on any thread with those that changed.
    public func watch(_ paths: Set<String>, changed: @escaping @Sendable (Set<String>) -> Void) {
        queue.async { self.set(paths, changed) }
    }

    private func set(_ new: Set<String>, _ changed: @escaping @Sendable (Set<String>) -> Void) {
        let differing = paths.symmetricDifference(new)
        paths = new
        self.changed = changed
        differing.forEach(arm)
    }

    private func touch(_ path: String) {
        if touched.isEmpty { queue.asyncAfter(deadline: .now() + Self.delay) { [weak self] in self?.tell() } }
        touched.insert(path)
    }

    private func tell() {
        let told = touched.intersection(paths)
        touched = []
        told.forEach(arm)
        if !told.isEmpty { changed(told) }
    }

    #if os(Linux)
    private var inotify: Int32 = -1
    private var events: DispatchSourceRead?
    /// By inotify watch: the paths it is for, each with the only name in the
    /// watched folder that counts; nil: everything does.
    private var watches: [Int32: [(path: String, name: String?)]] = [:]

    deinit { events?.cancel() }

    /// Watches what is there now for `path`, or nothing if it is not one of
    /// `paths` any more.
    private func arm(_ path: String) {
        let before = watches.keys
        watches = watches.mapValues { $0.filter { $0.path != path } }.filter { !$0.value.isEmpty }
        if paths.contains(path), start() {
            // Not IN_MODIFY for the folder: every write to a file that stays
            // open next to the path would wake vestal.
            let folderEvents = IN_CLOSE_WRITE | IN_MOVED_FROM | IN_MOVED_TO | IN_CREATE | IN_DELETE | IN_DELETE_SELF | IN_MOVE_SELF
            for entry in ConfigLoader.watchedEntries(path) {
                add(folder(of: entry), folderEvents, path, name: (entry as NSString).lastPathComponent)
            }
            add(path, folderEvents | IN_MODIFY, path, name: nil)
        }
        for watch in before where watches[watch] == nil { inotify_rm_watch(inotify, watch) }
    }

    private func add(_ target: String, _ events: Int32, _ path: String, name: String?) {
        let watch = inotify_add_watch(inotify, target, UInt32(events | IN_MASK_ADD))
        if watch >= 0 { watches[watch, default: []].append((path, name)) }
    }

    private func start() -> Bool {
        if events != nil { return true }
        let descriptor = inotify_init1(Int32(IN_NONBLOCK | IN_CLOEXEC))
        guard descriptor >= 0 else {
            vestalLog("inotify_init1 failed (errno \(errno)): changed files are noticed late; after a change of the config run `vestal reload`")
            return false
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.read() }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        inotify = descriptor
        events = source
        return true
    }

    /// One read: the source fires again while there is more.
    private func read() {
        let header = MemoryLayout<inotify_event>.size
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = Glibc.read(inotify, &buffer, buffer.count)
        var offset = 0
        while offset + header <= count {
            let event = buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: inotify_event.self) }
            let end = offset + header + Int(event.len)
            // Without a name the watched file or folder itself changed.
            let name = event.len == 0 ? nil : String(decoding: buffer[(offset + header)..<end].prefix { $0 != 0 }, as: UTF8.self)
            if event.mask & UInt32(IN_Q_OVERFLOW) != 0 { paths.forEach(touch) }
            for watch in watches[event.wd] ?? [] where name == nil || watch.name == nil || watch.name == name { touch(watch.path) }
            offset = end
        }
    }
    #else
    private var sources: [String: [DispatchSourceFileSystemObject]] = [:]

    deinit { for source in sources.values.joined() { source.cancel() } }

    /// Watches what is there now for `path`, or nothing if it is not one of
    /// `paths` any more.
    private func arm(_ path: String) {
        for source in sources.removeValue(forKey: path) ?? [] { source.cancel() }
        guard paths.contains(path) else { return }
        for target in Set(ConfigLoader.watchedEntries(path).map(folder)).union([path]) {
            // O_EVTONLY doesn't keep a volume from unmounting.
            let descriptor = open(target, O_EVTONLY)
            guard descriptor >= 0 else { continue }  // not there (yet)
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: descriptor, eventMask: [.write, .extend, .delete, .rename, .link, .revoke], queue: queue)
            source.setEventHandler { [weak self] in self?.touch(path) }
            source.setCancelHandler { close(descriptor) }
            source.resume()
            sources[path, default: []].append(source)
        }
    }
    #endif

    private func folder(of entry: String) -> String {
        let folder = (entry as NSString).deletingLastPathComponent
        return folder.isEmpty ? "." : folder
    }
}

extension PathWatcher: ConfigWatcher {
    /// Returns once `path` is watched, so that a save after that counts.
    public func watch(_ path: String, onChange: @escaping @MainActor () -> Void) {
        queue.sync {
            set([], { _ in })
            set([path]) { _ in Task { @MainActor in onChange() } }
        }
    }

    public func stop() {
        watch([]) { _ in }
    }
}
