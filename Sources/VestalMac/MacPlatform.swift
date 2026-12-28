#if os(macOS)
import EventKit
import Foundation
import UserNotifications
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

    /// A banner of Vestal's own, for which macOS asks once. A build that has
    /// none (not a bundle, or not signed well enough) shows it as a script's.
    static let notify: Notifier = { title, body in
        guard Bundle.main.bundleURL.pathExtension == "app" else { return DesktopNotification.send(title, body) }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { granted, _ in
            guard granted else {
                UNUserNotificationCenter.current().getNotificationSettings { settings in
                    if settings.authorizationStatus != .denied { DesktopNotification.send(title, body) }
                }
                return
            }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "timer", content: content, trigger: nil))
        }
    }
}

// MARK: - System stats (Mach, SMC/IOKit, sysctl)

/// CPU and network are rates: each call reports the change since the
/// previous call, kept in this instance (the process stays up; nothing goes
/// to disk). Call it from one thread, the main actor.
final class MacSystemStats: SystemStatsProvider {
    private var lastTicks: CPUTicks?

    func cpuPercent() -> Int {
        guard let cores = SystemBridge.getPerCoreTicks() else { return 0 }
        let now = CPUTicks(busy: cores.values.reduce(0) { $0 + $1.busy }, total: cores.values.reduce(0) { $0 + $1.total })
        defer { lastTicks = now }
        return now.percent(since: lastTicks)
    }

    func temperature() -> Int { SystemBridge.getTemp() }
    func battery() -> BatteryInfo? { SystemBridge.getBattery() }

    func uptime() -> TimeInterval { SystemBridge.getUptime() }

    // What the `system` source adds

    private var lastInterfaces: (time: TimeInterval, totals: [String: NetworkCounters])?

    func loadAverage() -> [Double]? { SystemBridge.getLoadAverage() }
    func memoryBytes() -> MemoryBytes? { SystemBridge.getMemoryBytes() }

    func disks(_ mountpoints: [String]) -> [MountUsage] {
        var seen = Set<String>()
        return mountpoints.compactMap { mount in
            guard seen.insert(mount).inserted, let usage = SystemBridge.getDisk(mountpoint: mount) else { return nil }
            return MountUsage(mountpoint: mount, totalBytes: usage.totalBytes, freeBytes: usage.freeBytes,
                              name: SystemBridge.getVolumeName(mount))
        }
    }

    // The detail fields

    private var lastCores: [Int: CPUTicks] = [:]
    private var lastProcesses: (time: TimeInterval, samples: [Int: ProcessSample])?

    /// The kernel numbers the efficiency cores first.
    func cpuCoreLoads() -> [CoreLoad]? {
        guard let now = SystemBridge.getPerCoreTicks(), !now.isEmpty else { return nil }
        defer { lastCores = now }
        var kinds: [Int: String] = [:]
        if let levels = SystemBridge.getCoreLevels(), levels.efficiency + levels.performance == now.count {
            for index in now.keys { kinds[index] = index < levels.efficiency ? "efficiency" : "performance" }
        }
        return SystemRates.coreLoads(now, since: lastCores.count == now.count ? lastCores : [:], kinds: kinds)
    }

    func memoryParts() -> MemoryParts? { SystemBridge.getMemoryParts() }
    func swapUsage() -> SwapUsage? { SystemBridge.getSwap() }
    func memoryState() -> String? { SystemBridge.getMemoryState() }
    func batteryDetail() -> BatteryDetail? { SystemBridge.getBatteryDetail() }

    func networkCounters(_ names: [String]?) -> [String: NetworkCounters]? {
        SystemBridge.getInterfaceTotals().map { totals in
            let selected = selectedInterfaces(names, of: totals)
            return totals.filter { selected.contains($0.key) }
        }
    }

    func topProcesses(_ count: Int) -> [ProcessUsage]? {
        let samples = SystemBridge.getProcessSamples()
        guard !samples.isEmpty else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        defer { lastProcesses = (now, samples) }
        return SystemRates.topProcesses(count, samples, since: lastProcesses?.samples ?? [:],
                                        elapsed: lastProcesses.map { now - $0.time } ?? 0,
                                        name: { SystemBridge.getProcessName(Int32($0)) })
    }

    func interfaceRates(_ names: [String]?) -> [InterfaceRate]? {
        guard let totals = SystemBridge.getInterfaceTotals() else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        defer { lastInterfaces = (now, totals) }
        return SystemRates.interfaceRates(selectedInterfaces(names, of: totals), totals, since: lastInterfaces?.totals ?? [:],
                                          elapsed: lastInterfaces.map { now - $0.time } ?? 0)
    }

    /// `names`, or without them every interface but loopback that has carried
    /// traffic since boot (the rest add nothing to the total), by name.
    private func selectedInterfaces(_ names: [String]?, of totals: [String: NetworkCounters]) -> [String] {
        names ?? totals.filter { $0.key != "lo0" && ($0.value.bytesIn > 0 || $0.value.bytesOut > 0) }.keys.sorted()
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
        let known = lock.withLock { () -> NowPlaying? in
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
            lock.withLock {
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
        let first = lock.withLock { () -> Bool in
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
                let changed = self.lock.withLock { () -> (@Sendable () -> Void)? in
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

    /// Where Music's covers are written (one file per track, `MediaScript.track`):
    /// `artwork/` of the cache directory, created here, keeping the 40 most
    /// recent files.
    static func artworkDirectory() -> String {
        let directory = SnapshotCache.platformDirectory() + "/artwork"
        let fm = FileManager.default
        SnapshotCache.makePrivateDirectory(directory)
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
    func readVolume() async -> VolumeInfo? { SystemBridge.readVolume() }
    func volumeUp() { SystemBridge.changeVolume(by: 0.05) }
    func volumeDown() { SystemBridge.changeVolume(by: -0.05) }
    func toggleMute() { SystemBridge.toggleMute() }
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
        lock.withLock { self.changed = changed }
        DispatchQueue.global(qos: .utility).async {
            if EKEventStore.authorizationStatus(for: .event) == .fullAccess { self.watch() }
        }
    }

    /// Once followed and with access: a store made before access was granted
    /// may never hear of a change.
    private func watch() {
        let first = lock.withLock { () -> Bool in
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
        lock.withLock { watched = store }
    }

    /// A sync says it many times over: one read, 2 s after the first.
    private func storeChanged() {
        let first = lock.withLock { () -> Bool in
            defer { pending = true }
            return !pending
        }
        guard first else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { [self] in
            let changed = lock.withLock { () -> (@Sendable () -> Void)? in
                pending = false
                return self.changed
            }
            changed?()
        }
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
