import Foundation

// MARK: - Network traffic today
//
// The `system` source's `network.today`: bytes in and out since local
// midnight. The OS counts since boot, so the tracker adds up each
// interface's change between reads, which also covers the time the dashboard
// was hidden or vestal was not running (the next read sees the growth in one
// step). A counter that went down means a reboot or a new device under the
// old name: what it shows now is new traffic, as for an interface that
// appears later. The part of a read that falls across midnight is not
// counted. The total is kept in a small file so a restart continues it.

public final class NetworkDay: @unchecked Sendable {
    private struct State: Codable {
        var day: String
        var key: String
        var rx: Int64 = 0
        var tx: Int64 = 0
        /// Every interface's last counters, those of absent ones too. Nil
        /// before the first read, and in the files of vestal 0.5.0.
        var last: [String: NetworkCounters]?
    }

    private var state: State?
    private let key: String
    private let path: String?
    private let calendar: Calendar?
    private var lastSave: Date?

    /// - Parameters:
    ///   - directory: where the total is kept; nil keeps it in memory.
    ///   - interfaces: the source's `interfaces`; each list has its own file.
    ///   - calendar: decides what "today" is; nil follows the system's time zone.
    public init(directory: String?, interfaces: [String]? = nil, calendar: Calendar? = nil) {
        let name = (["network-today"] + (interfaces ?? [])).joined(separator: "-")
        let safe = String(name.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "_" })
        path = directory.map { "\($0)/\(safe).json" }
        key = (interfaces ?? ["*"]).joined(separator: ",")
        self.calendar = calendar
    }

    /// Adds the traffic since the previous read to today's total and returns
    /// it. `counters` are the interfaces' bytes since boot, by name.
    public func update(_ counters: [String: NetworkCounters], now: Date = Date()) -> (rx: Int64, tx: Int64) {
        if state == nil, let path, let data = FileManager.default.contents(atPath: path) {
            state = try? JSONDecoder().decode(State.self, from: data)
        }
        let day = dayName(now)
        var current = state.flatMap { $0.key == key ? $0 : nil } ?? State(day: day, key: key)
        if current.day != day {
            current.day = day
            current.rx = 0
            current.tx = 0
        } else if let last = current.last {
            for (name, counter) in counters {
                let before = last[name] ?? NetworkCounters(bytesIn: 0, bytesOut: 0)
                current.rx += counter.bytesIn - (counter.bytesIn < before.bytesIn ? 0 : before.bytesIn)
                current.tx += counter.bytesOut - (counter.bytesOut < before.bytesOut ? 0 : before.bytesOut)
            }
        }
        current.last = (current.last ?? [:]).merging(counters) { _, new in new }
        let rolled = state?.day != day
        state = current
        save(now, force: rolled)
        return (current.rx, current.tx)
    }

    private func dayName(_ date: Date) -> String {
        let c = (calendar ?? .current).dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// At most once a minute (and when the day changes); the file is tiny,
    /// but the dashboard reads every few seconds.
    private func save(_ now: Date, force: Bool) {
        guard let path, let state else { return }
        if !force, let lastSave, now.timeIntervalSince(lastSave) < 60 { return }
        lastSave = now
        let directory = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        guard let data = try? JSONEncoder().encode(state) else { return }
        FileManager.default.createFile(atPath: path, contents: data, attributes: [.posixPermissions: 0o600])
    }
}
