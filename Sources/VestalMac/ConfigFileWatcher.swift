#if os(macOS)
import Darwin
import Dispatch
import Foundation
import VestalCore

// MARK: - Config file watcher
//
// DispatchSource vnode sources on the config file's directory and the file
// itself. The directory catches Home Manager's switch, which replaces the
// symlink `config.json` (the file it points to, in the Nix store, never
// changes), and editors that save through a temporary file and a rename; the
// file catches writes in place. While the file a symlink points to is missing,
// its directory, or the nearest one above that exists, is watched for its
// return. Attribute changes are left out (reading the file may touch its
// access time). The resident app calls `watch`
// again at every reload, which opens whatever file is there now. O_EVTONLY
// descriptors don't keep a volume from unmounting.

@MainActor
final class DispatchConfigWatcher: ConfigWatcher {
    private var sources: [DispatchSourceFileSystemObject] = []

    func watch(_ path: String, onChange: @escaping @MainActor () -> Void) {
        stop()
        var targets: [(String, DispatchSource.FileSystemEvent)] = []
        for entry in ConfigLoader.watchedEntries(path) {
            let parent = (entry as NSString).deletingLastPathComponent
            targets.append((parent.isEmpty ? "." : parent, [.write, .delete, .rename, .revoke]))
        }
        targets.append((path, [.write, .extend, .delete, .rename, .link, .revoke]))
        for (target, events) in targets {
            let fd = open(target, O_EVTONLY)
            guard fd >= 0 else { continue }  // not there (yet)
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: events, queue: .main)
            source.setEventHandler { onChange() }
            source.setCancelHandler { close(fd) }
            source.resume()
            sources.append(source)
        }
    }

    func stop() {
        for source in sources { source.cancel() }
        sources = []
    }
}
#endif
