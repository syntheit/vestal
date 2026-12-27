#if os(macOS)
import EventKit
import Foundation
import VestalCore

// MARK: - macOS platform services
//
// VestalCore's platform protocols, implemented with the existing macOS code in
// SystemBridge (Mach, SMC/IOKit, CoreAudio, AppleScript) and EventKit below.
// The app and the runtime go through these.

enum MacPlatform {
    static let calendar: CalendarProvider = EventKitCalendar()
    static let audio: AudioProvider = CoreAudioOutput()

    /// What the runtime's built-in sources read: EventKit, the `system`
    /// source's own stats provider (its rates are per instance, apart from
    /// `vestal status`'s) and AppleScript players. One per process: the
    /// provider keeps its previous sample for the process's lifetime.
    static let sources = SourcePlatform(
        calendar: calendar,
        system: SystemSampler(stats: MacSystemStats(), audio: CoreAudioOutput(),
                              stateDirectory: SnapshotCache.platformDirectory() + "/state"),
        media: AppleScriptBackend())
}

// MARK: - System stats (Mach, SMC/IOKit, getifaddrs)

/// CPU and network are rates: each call reports the change since the
/// previous call, kept in this instance (the process stays up; nothing goes
/// to disk). Call it from one thread, the main actor.
final class MacSystemStats: SystemStatsProvider {
    private var lastTicks: CPUTicks?
    private var lastNetwork: (time: TimeInterval, bytesIn: Int64, bytesOut: Int64)?

    func cpuPercent() -> Int {
        guard let now = SystemBridge.getCPUTicks() else { return 0 }
        defer { lastTicks = now }
        guard let prev = lastTicks else {
            // First call: the average since boot.
            return now.total > 0 ? Int(now.busy * 100 / now.total) : 0
        }
        let dt = now.total - prev.total
        let db = now.busy - prev.busy
        guard dt > 0 else { return 0 }
        return min(100, max(0, Int(db * 100 / dt)))
    }

    func memory() -> MemoryInfo { SystemBridge.getMemory() }
    func temperature() -> Int { SystemBridge.getTemp() }
    func battery() -> BatteryInfo? { SystemBridge.getBattery() }

    func networkRate() -> NetworkRate {
        guard let totals = SystemBridge.getNetworkTotals() else { return NetworkRate(bytesIn: 0, bytesOut: 0) }
        let now = Date().timeIntervalSince1970
        defer { lastNetwork = (now, totals.bytesIn, totals.bytesOut) }
        // First call: no rate yet.
        guard let prev = lastNetwork else { return NetworkRate(bytesIn: 0, bytesOut: 0) }
        let dt = now - prev.time
        guard dt > 0.1 else { return NetworkRate(bytesIn: 0, bytesOut: 0) }
        return NetworkRate(
            bytesIn: max(0, Int64(Double(totals.bytesIn - prev.bytesIn) / dt)),
            bytesOut: max(0, Int64(Double(totals.bytesOut - prev.bytesOut) / dt))
        )
    }

    func disk() -> DiskUsage? { SystemBridge.getDisk() }
    func uptime() -> TimeInterval { SystemBridge.getUptime() }

    // What the `system` source adds

    private var lastInterfaces: (time: TimeInterval, totals: [String: (bytesIn: Int64, bytesOut: Int64)])?

    func loadAverage() -> [Double]? { SystemBridge.getLoadAverage() }
    func memoryBytes() -> MemoryBytes? { SystemBridge.getMemoryDetail()?.bytes }

    func disks(_ mountpoints: [String]) -> [MountUsage] {
        var seen = Set<String>()
        return mountpoints.compactMap { mount in
            guard seen.insert(mount).inserted, let usage = SystemBridge.getDisk(mountpoint: mount) else { return nil }
            return MountUsage(mountpoint: mount, totalBytes: usage.totalBytes, freeBytes: usage.freeBytes,
                              name: SystemBridge.getVolumeName(mount))
        }
    }

    // The detail fields

    private var lastCores: [CPUTicks]?
    private var lastProcesses: (time: TimeInterval, cpu: [Int32: UInt64])?

    /// Efficiency cores come first in the kernel's order; the output lists
    /// performance cores first.
    func cpuCoreLoads() -> [CoreLoad]? {
        guard let now = SystemBridge.getPerCoreTicks(), !now.isEmpty else { return nil }
        defer { lastCores = now }
        let levels = SystemBridge.getCoreLevels()
        let loads: [(index: Int, load: CoreLoad)] = now.enumerated().map { index, ticks in
            var percent = ticks.total > 0 ? Int(ticks.busy * 100 / ticks.total) : 0
            if let prev = lastCores, prev.count == now.count {
                let dt = ticks.total - prev[index].total
                percent = dt > 0 ? min(100, max(0, Int((ticks.busy - prev[index].busy) * 100 / dt))) : 0
            }
            var kind: String?
            if let levels, levels.efficiency + levels.performance == now.count {
                kind = index < levels.efficiency ? "efficiency" : "performance"
            }
            return (index, CoreLoad(percent: percent, kind: kind))
        }
        func rank(_ load: CoreLoad) -> Int { load.kind == "efficiency" ? 1 : 0 }
        return loads.sorted { (rank($0.load), $0.index) < (rank($1.load), $1.index) }.map { $0.load }
    }

    func memoryParts() -> MemoryParts? { SystemBridge.getMemoryParts() }
    func swapUsage() -> SwapUsage? { SystemBridge.getSwap() }
    func memoryState() -> String? { SystemBridge.getMemoryState() }
    func batteryDetail() -> BatteryDetail? { SystemBridge.getBatteryDetail() }

    /// Same interfaces as `interfaceRates`: a list as given, else all but
    /// loopback that have carried traffic. Never `getInterfaceTotals`, whose
    /// 32-bit counters would read as a reboot.
    func networkCounters(_ names: [String]?) -> [String: NetworkCounters]? {
        SystemBridge.getInterfaceTotals64()?
            .filter { name, bytes in names?.contains(name) ?? (name != "lo0" && (bytes.bytesIn > 0 || bytes.bytesOut > 0)) }
            .mapValues { NetworkCounters(bytesIn: $0.bytesIn, bytesOut: $0.bytesOut) }
    }

    func topProcesses(_ count: Int) -> [ProcessUsage]? {
        let samples = SystemBridge.getProcessSamples()
        guard !samples.isEmpty else { return nil }
        let now = Date().timeIntervalSince1970
        let previous = lastProcesses
        lastProcesses = (now, Dictionary(samples.map { ($0.pid, $0.cpuNanoseconds) }, uniquingKeysWith: { first, _ in first }))
        let elapsed = previous.map { now - $0.time } ?? 0
        let ranked = samples.map { sample -> (sample: SystemBridge.ProcessSample, cpu: Double?) in
            guard let before = previous?.cpu[sample.pid], elapsed > 0.1, sample.cpuNanoseconds >= before else { return (sample, nil) }
            return (sample, Double(sample.cpuNanoseconds - before) / 1e9 / elapsed * 100)
        }.sorted { a, b in
            if (a.cpu ?? 0) != (b.cpu ?? 0) { return (a.cpu ?? 0) > (b.cpu ?? 0) }
            if a.sample.resident != b.sample.resident { return a.sample.resident > b.sample.resident }
            return a.sample.pid < b.sample.pid
        }
        return ranked.prefix(count).map { item in
            ProcessUsage(pid: Int(item.sample.pid), name: SystemBridge.getProcessName(item.sample.pid),
                         cpu: item.cpu, memory: item.sample.resident)
        }
    }

    /// `names` nil: every interface but loopback that has carried traffic
    /// since boot (the rest add nothing to the total), by name.
    func interfaceRates(_ names: [String]?) -> [InterfaceRate]? {
        guard let totals = SystemBridge.getInterfaceTotals() else { return nil }
        let now = Date().timeIntervalSince1970
        let previous = lastInterfaces
        lastInterfaces = (now, totals)
        let selected: [String]
        if let names {
            var seen = Set<String>()
            selected = names.filter { totals[$0] != nil && seen.insert($0).inserted }
        } else {
            selected = totals.filter { $0.key != "lo0" && ($0.value.bytesIn > 0 || $0.value.bytesOut > 0) }
                .keys.sorted()
        }
        return selected.map { name in
            let current = totals[name] ?? (0, 0)
            // First call, or too close to the last one: no rate yet.
            guard let previous, let before = previous.totals[name], now - previous.time > 0.1 else {
                return InterfaceRate(name: name, bytesIn: 0, bytesOut: 0)
            }
            let dt = now - previous.time
            return InterfaceRate(
                name: name,
                bytesIn: max(0, Int64(Double(current.bytesIn - before.bytesIn) / dt)),
                bytesOut: max(0, Int64(Double(current.bytesOut - before.bytesOut) / dt)))
        }
    }
}

// MARK: - Media (a player over AppleScript, off the main thread)

/// The widget's `player` (Spotify by default), asked with the scripts from
/// `MediaScript`: the name only ever appears inside a quoted literal.
final class AppleScriptMedia: MediaProvider {
    private let player: String

    init(player: String) { self.player = player }

    func playPause() { SystemBridge.run(player: player, script: MediaScript.playPause(player: player)) }
    func next() { SystemBridge.run(player: player, script: MediaScript.nextTrack(player: player)) }
    func previous() { SystemBridge.run(player: player, script: MediaScript.previousTrack(player: player)) }
}

/// The `media` source on macOS: `player` names an application, asked over
/// AppleScript; `auto` is Spotify, then Music, the first one running. Only
/// a running player is asked (a `tell` to an app that isn't installed would
/// ask the user where it is). `players` lists the running ones of Spotify
/// and Music.
///
/// From the first `follow` on, Spotify's and Music's own notifications
/// keep what each said (`MediaHeard`), and a read is answered from that
/// while it holds: a playing track is asked again every half minute for its
/// position, a paused one not at all. Without `follow` (the command line),
/// every read asks the player.
final class AppleScriptBackend: MediaBackend, @unchecked Sendable {
    /// The notifications and the player each one speaks for.
    static let notices = [
        "com.spotify.client.PlaybackStateChanged": "Spotify",
        "com.apple.Music.playerInfo": "Music",
        "com.apple.iTunes.playerInfo": "Music",
    ]

    private let lock = NSLock()
    /// What each player said last, by lowercased name; only while listening.
    private var heard: [String: MediaHeard] = [:]
    private var listening = false
    private var changed: (@Sendable () -> Void)?

    func read(_ wanted: [String]) async -> MediaReading {
        let players = MediaScript.autoPlayers.filter(SystemBridge.isRunning)
        guard let player = MediaScript.candidates(wanted).first(where: SystemBridge.isRunning) else {
            return MediaReading(player: nil, playing: .off, players: players)
        }
        let key = player.lowercased()
        // Only Spotify and Music post notifications; any other player is
        // always asked.
        let notifies = Set(Self.notices.values).contains { $0.caseInsensitiveCompare(player) == .orderedSame }
        let started = Date()
        let known = withLock { () -> NowPlaying? in
            guard listening else { return nil }
            // A player that quit starts over when it runs again.
            heard = heard.filter { entry in players.contains { $0.lowercased() == entry.key } }
            return notifies ? heard[key]?.reading(at: started) : nil
        }
        if let known { return MediaReading(player: player, playing: known, players: players) }
        let directory = player.caseInsensitiveCompare("Music") == .orderedSame ? Self.artworkDirectory() : nil
        let answer = await SystemBridge.track(player: player, script: MediaScript.track(player: player, artworkDirectory: directory))
        // A script that failed (Automation not allowed yet, a timeout) is
        // asked again next time.
        if let answer, notifies {
            withLock {
                // A notification that came while the script ran is newer.
                if listening, (heard[key]?.at ?? .distantPast) <= started { heard[key] = MediaHeard(playing: answer, at: started) }
            }
        }
        return MediaReading(player: player, playing: answer ?? .off, players: players)
    }

    /// The first list starts keeping what Spotify and Music say. An empty one
    /// only silences `changed`, so the next show is answered from memory.
    /// Call on the main thread.
    func follow(_ wanted: [[String]], changed: @escaping @Sendable () -> Void) {
        let first = withLock { () -> Bool in
            self.changed = wanted.isEmpty ? nil : changed
            if listening || wanted.isEmpty { return false }
            listening = true
            return true
        }
        guard first else { return }
        RunningApps.watch()
        let center = DistributedNotificationCenter.default()
        for (name, player) in Self.notices {
            _ = center.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] note in
                guard let self else { return }
                let notice = Self.notice(note.userInfo)
                let key = player.lowercased()
                let changed = self.withLock { () -> (@Sendable () -> Void)? in
                    guard let new = MediaHeard.hearing(notice, previous: self.heard[key], at: Date()) else { return nil }
                    self.heard[key] = new
                    return self.changed
                }
                changed?()
            }
        }
    }

    /// A notification's `userInfo` as plain values.
    static func notice(_ info: [AnyHashable: Any]?) -> MediaNotice {
        func number(_ key: String) -> Double? { (info?[key] as? NSNumber)?.doubleValue }
        return MediaNotice(state: info?["Player State"] as? String, title: info?["Name"] as? String,
                           artist: info?["Artist"] as? String, album: info?["Album"] as? String,
                           durationMilliseconds: number("Duration") ?? number("Total Time"),
                           position: number("Playback Position"))
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// Where Music's covers are written (one file per track, `MediaScript.track`):
    /// `artwork/` of the cache directory, created here, keeping the 40 most
    /// recent files.
    static func artworkDirectory() -> String {
        let directory = SnapshotCache.platformDirectory() + "/artwork"
        let fm = FileManager.default
        try? fm.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        if let files = try? fm.contentsOfDirectory(at: URL(fileURLWithPath: directory), includingPropertiesForKeys: keys),
           files.count > 40 {
            let dated = files.map { ($0, (try? $0.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? Date.distantPast) }
            for (file, _) in dated.sorted(by: { $0.1 > $1.1 }).dropFirst(40) { try? fm.removeItem(at: file) }
        }
        return directory
    }

    func provider(for player: String) -> MediaProvider { AppleScriptMedia(player: player) }
}

// MARK: - Audio (CoreAudio default output device)

final class CoreAudioOutput: AudioProvider {
    func volume() -> VolumeInfo { SystemBridge.getVolume() }
    func setMuted(_ muted: Bool) { SystemBridge.setMuted(muted) }
    func readVolume() async -> VolumeInfo? { SystemBridge.readVolume() }
    func volumeUp() { SystemBridge.changeVolume(by: 0.05) }
    func volumeDown() { SystemBridge.changeVolume(by: -0.05) }
}

// MARK: - Calendar (EventKit; handles recurring events)

/// A fresh `EKEventStore` per read: reads are minutes apart, and they run off
/// the main thread (the store is slow to create). `follow` keeps one more,
/// which EventKit tells about changes.
final class EventKitCalendar: CalendarProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var changed: (@Sendable () -> Void)?
    private var watching = false
    private var watched: EKEventStore?
    /// A change was said and `changed` has yet to run for it.
    private var pending = false

    func requestAccess() async -> Bool {
        let store = EKEventStore()
        let granted: Bool = await withCheckedContinuation { cont in
            if #available(macOS 14, *) {
                store.requestFullAccessToEvents { ok, _ in cont.resume(returning: ok) }
            } else {
                store.requestAccess(to: .event) { ok, _ in cont.resume(returning: ok) }
            }
        }
        // Nothing uses the store after the request; keep it alive until the
        // answer is in anyway.
        withExtendedLifetime(store) {}
        if granted { watch() }
        return granted
    }

    /// Without access yet, `requestAccess` starts watching once it has it.
    func follow(_ changed: (@Sendable () -> Void)?) {
        withLock { self.changed = changed }
        DispatchQueue.global(qos: .utility).async {
            if EKEventStore.authorizationStatus(for: .event) == .fullAccess { self.watch() }
        }
    }

    /// Once followed and with access: a store made before access was granted
    /// may never hear of a change.
    private func watch() {
        let first = withLock { () -> Bool in
            if watching || changed == nil { return false }
            watching = true
            return true
        }
        guard first else { return }
        let store = EKEventStore()
        _ = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: store, queue: nil) { [weak self] _ in
            self?.storeChanged()
        }
        // A store that never read may not be connected to the calendars.
        _ = store.calendars(for: .event)
        withLock { watched = store }
    }

    /// A sync says it many times over: one read, 2 s after the first.
    private func storeChanged() {
        let first = withLock { () -> Bool in
            defer { pending = true }
            return !pending
        }
        guard first else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { [self] in
            let changed = withLock { () -> (@Sendable () -> Void)? in
                pending = false
                return self.changed
            }
            changed?()
        }
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    func events(from start: Date, to end: Date, calendars names: [String]?) async throws -> [CalendarEntry] {
        let store = EKEventStore()
        var calendars: [EKCalendar]?
        if let names {
            calendars = store.calendars(for: .event).filter { names.contains($0.title) }
            // EventKit documents nil as "all calendars" but not an empty
            // list; no matching calendar means no events.
            if calendars?.isEmpty == true { return [] }
        }
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: calendars)
        return store.events(matching: predicate).map { e in
            CalendarEntry(
                title: e.title ?? "",
                start: e.startDate,
                end: e.endDate,
                allDay: e.isAllDay,
                calendar: e.calendar?.title ?? "",
                location: e.location.flatMap { $0.isEmpty ? nil : $0 },
                url: e.url?.absoluteString,
                notes: e.notes
            )
        }
    }
}
#endif
