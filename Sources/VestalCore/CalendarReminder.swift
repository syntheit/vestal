import Foundation

/// The notification before each timed event of a calendar source with
/// `remind`. Only the resident has one. Nothing ticks: one timer waits for the
/// next reminder, and is set again when a calendar changes.
@MainActor
final class CalendarReminder {
    private struct Event {
        var title: String
        var start: Date
        var remindAt: Date
        /// Hashed: no title is written to the disk.
        var key: String { SHA256.hex("\(start.timeIntervalSince1970) \(title)") }
    }

    private let runtime: AppRuntime
    private let file: String
    private let now: () -> Date
    private let notify: Notifier
    /// By source.
    private var events: [String: [Event]] = [:]
    /// When the events reminded of start, by `key`, until then. Kept in
    /// `file`, so that a restart repeats none.
    private var reminded: [String: Date]
    private var timer: DispatchWorkItem?

    init(runtime: AppRuntime, file: String, now: @escaping () -> Date = Date.init, notify: @escaping Notifier) {
        self.runtime = runtime
        self.file = file
        self.now = now
        self.notify = notify
        reminded = FileManager.default.contents(atPath: file)
            .flatMap { try? JSONDecoder().decode([String: Date].self, from: $0) } ?? [:]
        for name in runtime.keys { read(name) }
        runtime.observe { [weak self] in self?.read($0) }
    }

    /// Takes the events of the source `name` as widgets see them.
    private func read(_ name: String) {
        let old = events.removeValue(forKey: name)
        if let source = runtime.source(name), source.type == "calendar",
           let lead = source.remind.flatMap(ConfigDuration.seconds),
           let data = runtime.snapshot(name)?.data, case .success(let list) = runtime.values.value(name, data, source) {
            events[name] = (list.arrayValue ?? []).compactMap {
                guard let event = $0.objectValue, let title = event["title"]?.stringValue,
                      let start = event["start"]?.numberValue, event["allDay"]?.boolValue != true else { return nil }
                let date = Date(timeIntervalSince1970: start)
                return Event(title: title, start: date, remindAt: date - lead)
            }
        }
        if old != nil || events[name] != nil { remind() }
    }

    /// Sends what is due and waits for the next one. An event that appears or
    /// moves when its time has passed is due at once, one that started never.
    func remind() {
        let now = now()
        reminded = reminded.filter { $0.value > now }
        let coming = events.values.joined().filter { $0.start > now }.sorted { $0.start < $1.start }
        let due = coming.filter { $0.remindAt <= now && reminded.updateValue($0.start, forKey: $0.key) == nil }
        if !due.isEmpty, let data = try? JSONEncoder().encode(reminded) {
            SnapshotCache.makePrivateDirectory((file as NSString).deletingLastPathComponent)
            SnapshotCache.writePrivate(data, to: file)
        }
        let time = DateFormatter()
        time.locale = SystemLocale.time()
        time.timeStyle = .short
        for event in due {
            // The time goes first: `notify-send` would take a title such as "--help" for an option.
            notify("\(time.string(from: event.start)) \(event.title)",
                   "Starts \(Format.startsIn(minutes: Int((event.start.timeIntervalSince(now) / 60).rounded()))).")
        }
        timer?.cancel()
        guard let next = coming.first(where: { $0.remindAt > now })?.remindAt else { return }
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.remind() } }
        timer = work
        // By the wall clock, which goes on while the machine sleeps. After a
        // day at most it only plans again.
        DispatchQueue.main.asyncAfter(wallDeadline: .now() + min(next.timeIntervalSince(now), 86_400), execute: work)
    }
}
