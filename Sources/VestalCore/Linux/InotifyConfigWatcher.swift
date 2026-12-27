import Dispatch
import Foundation
#if canImport(Glibc)
import Glibc
#endif

// MARK: - Config file watcher (inotify)
//
// The Linux counterpart of VestalMac's DispatchConfigWatcher: one inotify
// descriptor that watches the config file's directory and the file itself. The
// directory catches Home Manager's switch, which replaces the symlink
// `config.json` (the file it points to, in the Nix store, never changes), and
// editors that save through a temporary file and a rename; it only counts
// events for the config's own name, or for the directory itself going away.
// The file watch follows a symlink, so it catches writes in place to a file
// that lives elsewhere (an out-of-store symlink); while that file is missing,
// its directory, or the nearest one above that exists, is watched for its
// return. Attribute changes are left out, as on macOS. `Resident` calls `watch` again at every reload, which watches
// whatever is there now, and debounces (300ms).
//
// A directory that doesn't exist yet, or a link to one that is pointed
// elsewhere, goes unnoticed; SIGHUP and `vestal reload` still work.
//
// The event decoding and the choice of which events count are portable and
// tested on every platform; the watcher itself is Linux-only.

/// The kernel's inotify ABI (linux/inotify.h), for decoding events anywhere.
public enum Inotify {
    public static let modify: UInt32 = 0x0000_0002
    public static let closeWrite: UInt32 = 0x0000_0008
    public static let movedFrom: UInt32 = 0x0000_0040
    public static let movedTo: UInt32 = 0x0000_0080
    public static let create: UInt32 = 0x0000_0100
    public static let delete: UInt32 = 0x0000_0200
    public static let deleteSelf: UInt32 = 0x0000_0400
    public static let moveSelf: UInt32 = 0x0000_0800
    public static let unmount: UInt32 = 0x0000_2000
    public static let queueOverflow: UInt32 = 0x0000_4000
    public static let ignored: UInt32 = 0x0000_8000
    public static let onlyDirectory: UInt32 = 0x0100_0000

    /// What a directory watch asks for. Not `modify`: every write to a file
    /// that stays open next to the config would wake vestal.
    public static let directoryMask: UInt32 =
        closeWrite | movedFrom | movedTo | create | delete | deleteSelf | moveSelf | onlyDirectory
    /// What the file watch asks for.
    public static let fileMask: UInt32 = modify | closeWrite | deleteSelf | moveSelf

    public struct Event: Equatable, Sendable {
        public var watch: Int32
        public var mask: UInt32
        public var cookie: UInt32
        /// The entry's name, for events inside a watched directory.
        public var name: String

        public init(watch: Int32, mask: UInt32, cookie: UInt32 = 0, name: String = "") {
            self.watch = watch
            self.mask = mask
            self.cookie = cookie
            self.name = name
        }
    }

    /// The `struct inotify_event` records in what one read() returned: wd,
    /// mask, cookie and len as native 32-bit integers, then `len` bytes of
    /// name padded with NULs. A truncated record at the end is dropped.
    public static func events(_ bytes: [UInt8]) -> [Event] {
        let header = 16
        var events: [Event] = []
        var offset = 0
        bytes.withUnsafeBytes { raw in
            while offset + header <= raw.count {
                let wd = raw.loadUnaligned(fromByteOffset: offset, as: Int32.self)
                let mask = raw.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self)
                let cookie = raw.loadUnaligned(fromByteOffset: offset + 8, as: UInt32.self)
                let length = Int(raw.loadUnaligned(fromByteOffset: offset + 12, as: UInt32.self))
                guard offset + header + length <= raw.count else { break }
                let nameBytes = raw[(offset + header)..<(offset + header + length)].prefix { $0 != 0 }
                events.append(Event(watch: wd, mask: mask, cookie: cookie, name: String(decoding: nameBytes, as: UTF8.self)))
                offset += header + length
            }
        }
        return events
    }

    /// Whether `event` may mean the config changed: anything on the file's
    /// own watch, a watched directory itself going away, a change to an
    /// entry in `names` (by directory watch), or lost events (queue overflow).
    public static func affectsConfig(_ event: Event, names: [Int32: Set<String>], fileWatch: Int32?) -> Bool {
        if event.mask & queueOverflow != 0 { return true }
        if let fileWatch, event.watch == fileWatch { return true }
        guard let names = names[event.watch] else { return false }
        return event.mask & (deleteSelf | moveSelf | unmount) != 0 || names.contains(event.name)
    }
}

#if os(Linux)
@MainActor
public final class InotifyConfigWatcher: ConfigWatcher {
    private var source: DispatchSourceRead?

    public init() {}

    public func watch(_ path: String, onChange: @escaping @MainActor () -> Void) {
        stop()
        let fd = inotify_init1(Int32(IN_NONBLOCK | IN_CLOEXEC))
        guard fd >= 0 else {
            vestalLog("config watch: inotify_init1 failed (errno \(errno)); reload with SIGHUP or `vestal reload`")
            return
        }
        var names: [Int32: Set<String>] = [:]
        for entry in ConfigLoader.watchedEntries(path) {
            let parent = (entry as NSString).deletingLastPathComponent
            let watch = inotify_add_watch(fd, parent.isEmpty ? "." : parent, Inotify.directoryMask)
            if watch >= 0 { names[watch, default: []].insert((entry as NSString).lastPathComponent) }
        }
        let file = inotify_add_watch(fd, path, Inotify.fileMask)
        let fileWatch: Int32? = file >= 0 ? file : nil
        guard !names.isEmpty || fileWatch != nil else {
            close(fd)
            return
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler {
            // One read: the source fires again while there is more.
            var buffer = [UInt8](repeating: 0, count: 4096)
            let count = Glibc.read(fd, &buffer, buffer.count)
            guard count > 0 else { return }
            let changed = Inotify.events(Array(buffer[..<count])).contains {
                Inotify.affectsConfig($0, names: names, fileWatch: fileWatch)
            }
            if changed { MainActor.assumeIsolated { onChange() } }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        self.source = source
    }

    public func stop() {
        source?.cancel()
        source = nil
    }
}
#endif
