import Foundation

// MARK: - Rates from counters
//
// Loads, rates and the process ranking from two readings of counters that
// only grow. Each platform reads its counters and keeps its previous reading.

/// CPU time since boot, in clock ticks.
public struct CPUTicks: Equatable, Sendable {
    public var busy: Int64
    public var total: Int64

    public init(busy: Int64, total: Int64) {
        self.busy = busy
        self.total = total
    }

    /// Busy 0-100 since `previous`; since boot without one.
    public func percent(since previous: CPUTicks?) -> Int {
        let elapsed = total - (previous?.total ?? 0)
        guard elapsed > 0 else { return 0 }
        return min(100, max(0, Int((busy - (previous?.busy ?? 0)) * 100 / elapsed)))
    }
}

/// What a process has used so far.
public struct ProcessSample: Equatable, Sendable {
    public var cpuNanoseconds: Int64
    /// The resident set, in bytes.
    public var memory: Int64
    /// When it started, in any unit, where that is known.
    public var start: Int64

    public init(cpuNanoseconds: Int64, memory: Int64, start: Int64 = 0) {
        self.cpuNanoseconds = cpuNanoseconds
        self.memory = memory
        self.start = start
    }
}

public enum SystemRates {
    /// Two readings less than this many seconds apart give no rate.
    private static let shortest: TimeInterval = 0.1

    /// Each core's load, by its number, efficiency cores last.
    public static func coreLoads(_ now: [Int: CPUTicks], since previous: [Int: CPUTicks], kinds: [Int: String]) -> [CoreLoad] {
        func rank(_ index: Int) -> Int { kinds[index] == "efficiency" ? 1 : 0 }
        return now.sorted { (rank($0.key), $0.key) < (rank($1.key), $1.key) }.map { index, ticks in
            CoreLoad(percent: ticks.percent(since: previous[index]), kind: kinds[index])
        }
    }

    /// Bytes per second of the interfaces `names`, in that order, each once
    /// and where it exists. One that just appeared, or whose counter went
    /// backwards (it was recreated), is at 0.
    public static func interfaceRates(_ names: [String], _ now: [String: NetworkCounters],
                                      since previous: [String: NetworkCounters], elapsed: TimeInterval) -> [InterfaceRate] {
        var seen = Set<String>()
        return names.compactMap { name in
            guard let current = now[name], seen.insert(name).inserted else { return nil }
            guard let before = previous[name], elapsed > shortest else {
                return InterfaceRate(name: name, bytesIn: 0, bytesOut: 0)
            }
            return InterfaceRate(name: name,
                                 bytesIn: max(0, Int64(Double(current.bytesIn - before.bytesIn) / elapsed)),
                                 bytesOut: max(0, Int64(Double(current.bytesOut - before.bytesOut) / elapsed)))
        }
    }

    /// The `count` busiest processes, by pid: by CPU, then memory. CPU is nil
    /// for one that wasn't there before, or whose pid another process had
    /// (another start, or less time). `name` is asked only for those returned.
    public static func topProcesses(_ count: Int, _ now: [Int: ProcessSample], since previous: [Int: ProcessSample],
                                    elapsed: TimeInterval, name: (Int) -> String) -> [ProcessUsage] {
        now.map { pid, sample -> (pid: Int, cpu: Double?, memory: Int64) in
            guard let before = previous[pid], before.start == sample.start, elapsed > shortest,
                  sample.cpuNanoseconds >= before.cpuNanoseconds else { return (pid, nil, sample.memory) }
            return (pid, Double(sample.cpuNanoseconds - before.cpuNanoseconds) / 1e9 / elapsed * 100, sample.memory)
        }.sorted { a, b in
            if (a.cpu ?? 0) != (b.cpu ?? 0) { return (a.cpu ?? 0) > (b.cpu ?? 0) }
            if a.memory != b.memory { return a.memory > b.memory }
            return a.pid < b.pid
        }.prefix(count).map { ProcessUsage(pid: $0.pid, name: name($0.pid), cpu: $0.cpu, memory: $0.memory) }
    }
}
