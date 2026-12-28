import Foundation

public enum SourceListing {
    /// From the running runtime.
    @MainActor
    public static func live(config: Config, runtime: AppRuntime) -> [IPCSourceInfo] {
        runtime.keys.compactMap { name in
            guard let source = runtime.source(name) else { return nil }
            let snapshot = runtime.snapshot(name)
            return info(name, source: source, config: config, usedBy: runtime.readers(name),
                        snapshot: snapshot, status: status(snapshot))
        }
    }

    /// From the disk cache, when no instance runs: every entry marked
    /// `cache` (or idle when nothing is cached).
    public static func cached(config: Config, cache: SnapshotCache) -> [IPCSourceInfo] {
        let readers = TreeReaders(config: config)
        return config.sources.sorted { order($0.key) < order($1.key) }.map { name, source in
            let entry = source.cache ? cache.load(name) : nil
            return info(name, source: source, config: config, usedBy: readers.readers(of: name), snapshot: entry?.snapshot,
                        status: entry == nil ? "idle" : "cache")
        }
    }

    private static func order(_ name: String) -> (Int, String) {
        (name.hasPrefix("host:") ? 1 : 0, name)
    }

    private static func info(
        _ name: String, source: SourceConfig, config: Config, usedBy: [String],
        snapshot: SourceSnapshot?, status: String
    ) -> IPCSourceInfo {
        let origin = config.origin(ofSource: name)
        // Not `command`, which its template runs.
        let foyer = origin == "health" && source.argv?.first == "foyer-api"
        return IPCSourceInfo(
            name: name, type: foyer ? "foyer" : source.type, refresh: source.refresh, when: source.when, origin: origin,
            usedBy: usedBy, fetchedAt: snapshot?.fetchedAt, lastError: snapshot?.lastError,
            info: snapshot?.info, size: snapshot?.data?.count, status: status)
    }

    private static func status(_ snapshot: SourceSnapshot?) -> String {
        if snapshot?.lastError != nil { return "error" }
        return snapshot?.data != nil ? "ok" : "idle"
    }

    /// A `fetch` reply: the data, after `transform` unless `raw`.
    public static func reply(_ name: String, _ snapshot: SourceSnapshot, source: SourceConfig, raw: Bool,
                             environment: ExprEnvironment = .standard) -> IPCResponse {
        guard let data = snapshot.data else { return .failure("\(name): no data yet") }
        switch SourceData.fetched(data, source, raw: raw, environment) {
        case .success(let value):
            return IPCResponse(ok: true, message: snapshot.info, data: value, fetchedAt: snapshot.fetchedAt)
        case .failure(let error): return .failure("\(name): \(error.message)")
        }
    }

    /// The table, then one line per source with an
    /// error or a note.
    public static func table(_ sources: [IPCSourceInfo], now: Date) -> String {
        let header = ["NAME", "TYPE", "REFRESH", "WHEN", "AGE", "STATUS", "USED BY"]
        let rows = sources.map { source -> [String] in
            [source.name, source.type, source.refresh, source.when,
             source.fetchedAt.map { Format.age(now.timeIntervalSince($0)) } ?? "-",
             source.status, source.usedBy.isEmpty ? "-" : source.usedBy.joined(separator: ", ")]
        }
        let widths = (0..<header.count).map { column in
            ([header] + rows).map { $0[column].count }.max() ?? 0
        }
        func line(_ cells: [String]) -> String {
            cells.enumerated().map { index, cell in
                index == cells.count - 1 ? cell : cell + String(repeating: " ", count: widths[index] - cell.count + 2)
            }.joined()
        }
        var text = ([header] + rows).map(line).joined(separator: "\n") + "\n"
        for source in sources {
            if let error = source.lastError { text += "\(source.name): error: \(error)\n" }
            if let info = source.info { text += "\(source.name): \(info)\n" }
        }
        return text
    }

    /// `--json`: the list, pretty, sorted keys, dates in epoch seconds.
    public static func jsonText(_ sources: [IPCSourceInfo]) -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let data = try? encoder.encode(sources), let tree = AnyJSON.decode(data) else { return "[]\n" }
        return tree.canonicalText(indent: 2) + "\n"
    }
}
