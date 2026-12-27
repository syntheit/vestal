import Dispatch
import Foundation

// MARK: - Data for a render outside the running instance
//
// Fixtures (`<dir>/<source>.json`), the disk cache, or fetched now. What to
// fetch is what a render read and didn't have, so a source that only shows
// once another has loaded is found too.

/// The sources' data for one command, kept once loaded.
public final class RenderLoader {
    /// How often `settle` and `SourceCommands.ask` load what is missing.
    static let maxRounds = 4

    private let model: RenderConfigModel
    private let mode: RenderCommands.DataMode
    private let timeout: TimeInterval
    private let deadline: DispatchTime
    private let now: Date
    private let fetcher: LiveFetcher
    private let secrets: SecretStore
    private let secretNames: [String]
    private var snapshots: [String: SourceSnapshot] = [:]
    private var histories: [String: [String: [HistorySample]]] = [:]
    private let transforms: RenderTransformCache
    /// The sources the last evaluation read.
    private var read: Set<String> = []
    /// What is loaded, as expressions see it.
    public private(set) var data = RenderData(sources: [:])

    /// Reads the fixtures or, except with `--fetch`, the cache. `timeout`
    /// is for all the fetches together.
    public init(model: RenderConfigModel, mode: RenderCommands.DataMode, platform: SourcePlatform = SourcePlatform(),
                cache: SnapshotCache = SnapshotCache(), allowCommands: Bool = false, allowNetwork: Bool = false,
                timeout: TimeInterval = 10, now: Date, secrets: [String: SecretConfig] = [:],
                environment: [String: String] = ProcessInfo.processInfo.environment,
                home: String = CommandRunner.homeDirectory()) {
        self.model = model
        transforms = RenderTransformCache(environment: model.environment)
        self.mode = mode
        self.timeout = timeout
        self.now = now
        deadline = .now() + timeout
        fetcher = LiveFetcher(platform: platform, allowCommands: allowCommands, allowNetwork: allowNetwork, home: home)
        self.secrets = SecretStore(secrets, environment: environment, home: home, allowCommands: allowCommands)
        secretNames = secrets.keys.sorted()
        let store = HistoryStore(cache: cache)
        for name in model.sourceNames {
            guard let definition = model.sources[name] else { continue }
            if case .fixtures(let directory) = mode {
                snapshots[name] = fixture(name, in: directory)
                histories[name] = Self.fixtureHistories(directory, name: name, definition: definition, now: now)
                continue
            }
            if mode != .fetch, let entry = cache.load(name), entry.snapshot.data != nil,
               mode == .cached || entry.source == nil || entry.source == SnapshotCache.fingerprint(definition, secrets: secrets) {
                snapshots[name] = entry.snapshot
            }
            if let specs = definition.history, !specs.isEmpty {
                store.configure(source: name, specs: specs, refresh: definition.refreshSeconds)
                histories[name] = store.histories(source: name).mapValues { series in
                    zip(series.times, series.values).map { HistorySample(time: $0, value: $1) }
                }
            }
        }
        update()
    }

    private func update() {
        let inputs = model.sourceNames.sorted().map { name in
            let definition = model.sources[name], snapshot = snapshots[name]
            let meta = SourceMeta(name: name, snapshot: snapshot, refresh: definition?.refreshSeconds ?? 60, now: now)
            return RenderSourceInput(name: name, definition: definition, data: snapshot?.data, meta: meta.json,
                                     histories: histories[name] ?? [:])
        }
        data = transforms.data(for: inputs, names: model.sourceNames)
    }

    // MARK: Loading

    /// Evaluates with the data at hand, loads the sources that `evaluate`
    /// read and that weren't tried yet, and evaluates again: at most
    /// `maxRounds` times, until the deadline. Fixtures and the cache are read
    /// once.
    public func settle<T>(_ evaluate: (RenderData) -> (T, reads: Set<String>)) -> T {
        for _ in 0..<Self.maxRounds {
            let (result, reads) = evaluate(data)
            guard load(reads) else { return result }
        }
        let (result, reads) = evaluate(data)
        read = reads.intersection(model.sourceNames)
        return result
    }

    /// Loads those of `names` that weren't tried yet; false when there is
    /// nothing to load.
    @discardableResult
    public func load(_ names: Set<String>) -> Bool {
        read = names.intersection(model.sourceNames)
        let wanted = read.filter { snapshots[$0] == nil }
        let left = Self.seconds(until: deadline)
        guard mode == .auto || mode == .fetch, !wanted.isEmpty, left > 0 else { return false }
        let definitions = wanted.compactMap { name in model.sources[name].map { (name, $0) } }
        let results = SourceCommands.blocking { [fetcher, secrets, deadline, timeout] in
            await withTaskGroup(of: (String, SourceSnapshot).self) { group in
                for (name, definition) in definitions {
                    group.addTask {
                        switch await SourceCommands.fetchOnce(definition, name: name, fetcher: fetcher, secrets: secrets, timeout: left) {
                        case .success(let result): return (name, SourceSnapshot(data: result.data, fetchedAt: Date(), info: result.info))
                        case .failure(let error):
                            return (name, SourceSnapshot(lastError: Self.reason(error.description, deadline: deadline, timeout: timeout)))
                        }
                    }
                }
                return await group.reduce(into: [:]) { $0[$1.0] = $1.1 }
            }
        }
        snapshots.merge(results) { _, new in new }
        update()
        return true
    }

    static func seconds(until deadline: DispatchTime) -> TimeInterval {
        let now = DispatchTime.now()
        return now < deadline ? Double(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1e9 : 0
    }

    // MARK: What is missing

    /// The sources the last evaluation read that have no data, with the
    /// reason. A fixture that says the fetch failed is no gap.
    public var missing: [String: String] {
        var reasons: [String: String] = [:]
        for name in read where snapshots[name]?.data == nil {
            if case .fixtures = mode {
                if snapshots[name] == nil { reasons[name] = "no fixture (\(fixtureFiles(name).joined(separator: " or ")))" }
            } else if let error = snapshots[name]?.lastError {
                reasons[name] = error
            } else if mode == .cached {
                reasons[name] = "no data yet"
            } else {
                reasons[name] = Self.untried(left: Self.seconds(until: deadline), timeout: timeout)
            }
        }
        return reasons
    }

    /// Why a fetch failed: with `error`, or because the command's time was up.
    static func reason(_ error: String, deadline: DispatchTime, timeout: TimeInterval) -> String {
        seconds(until: deadline) > 0 ? error : untried(left: 0, timeout: timeout)
    }

    static func untried(left: TimeInterval, timeout: TimeInterval) -> String {
        left > 0 ? "not loaded: only read after \(maxRounds) rounds of fetches" : "not loaded within \(CLI.age(timeout))"
    }

    /// `missing` as lines for stderr. An inline source has no name to go by,
    /// so what reads it follows.
    static func notes(_ missing: [String: String], model: RenderConfigModel) -> String {
        guard !missing.isEmpty else { return "" }
        let readers = TreeReaders(model: model)
        return missing.sorted { $0.key < $1.key }.map { name, reason in
            let by = name.hasPrefix("inline:") ? readers.readers(of: name) : []
            return "vestal: \(name)\(by.isEmpty ? "" : " (\(by.joined(separator: ", ")))"): \(reason)\n"
        }.joined()
    }

    // MARK: Fixtures

    /// The files that can hold a source's data, the first one found counts:
    /// `<name>.json` (`.txt` for `raw` sources); for an inline source also
    /// one named after its source template, or its type.
    private func fixtureFiles(_ name: String) -> [String] {
        let definition = model.sources[name]
        var names = [name]
        if name.hasPrefix("inline:"), let type = definition?.type {
            names += [model.expanded.inlineSourceTemplates[name], type].compactMap { $0 }
        }
        return names.map { Self.file($0, definition?.parse == "raw" ? "txt" : "json") }
    }

    /// `<name>.<suffix>`; "/" is "_", as in the cache.
    private static func file(_ name: String, _ suffix: String) -> String {
        name.replacingOccurrences(of: "/", with: "_") + "." + suffix
    }

    private func fixture(_ name: String, in directory: String) -> SourceSnapshot? {
        let data = fixtureFiles(name).lazy.compactMap { FileManager.default.contents(atPath: "\(directory)/\($0)") }.first
        // The last fetch failed with this message.
        let failure = FileManager.default.contents(atPath: "\(directory)/\(Self.file(name, "error"))")
            .map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
        guard data != nil || failure != nil else { return nil }
        return SourceSnapshot(data: data, fetchedAt: data == nil ? nil : now, lastError: failure)
    }

    /// `<source>.history.json`, an object of number lists (oldest first)
    /// keyed by a history's name or by its `value` expression, the last
    /// sample being at `now` and the others one `every` (the source's
    /// refresh) apart.
    private static func fixtureHistories(_ directory: String, name: String, definition: SourceConfig,
                                         now: Date) -> [String: [HistorySample]]? {
        guard let specs = definition.history, !specs.isEmpty,
              let raw = FileManager.default.contents(atPath: "\(directory)/\(file(name, "history.json"))"),
              case .success(let json) = AnyJSON.parse(raw), let lists = json.objectValue else { return nil }
        var series: [String: [HistorySample]] = [:]
        for (history, spec) in specs {
            guard let values = (lists[history] ?? lists[spec.value])?.arrayValue?.compactMap(\.numberValue) else { continue }
            let step = spec.every.flatMap(ConfigDuration.seconds) ?? definition.refreshSeconds
            series[history] = values.enumerated().map { index, value in
                HistorySample(time: now.timeIntervalSince1970 - Double(values.count - 1 - index) * step, value: value)
            }
        }
        return series
    }

    // MARK: Recording

    /// Writes what the last evaluation read as fixtures into `directory`,
    /// which must be new, so that nothing is replaced, no link is followed and
    /// only the user can open it. The config's secrets are taken out. Returns
    /// lines for stderr.
    func record(to directory: String) throws -> String {
        // With a slash at the end, mkdir on macOS follows a dangling link.
        var directory = directory
        while directory.count > 1, directory.hasSuffix("/") { directory.removeLast() }
        guard mkdir(directory, 0o700) == 0 else {
            throw SourceError(errno == EEXIST ? "\(directory) exists; give a new folder"
                : "can't make \(directory): \(String(cString: strerror(errno)))")
        }
        var notes = ""
        // One that no fetch needed may be in the data all the same.
        for name in secretNames {
            let secret = SourceCommands.blocking { [secrets] in
                do { return Result<String, Error>.success(try await secrets.value(name)) } catch { return .failure(error) }
            }
            if case .failure(let error) = secret {
                notes += "vestal: \(secrets.scrub(AppRuntime.describe(error))): the files may show its value\n"
            }
        }
        var recorded = 0
        for name in read.sorted() {
            guard let snapshot = snapshots[name] else { continue }
            var files: [(suffix: String, text: String)] = []
            if let data = snapshot.data {
                let text = String(decoding: data, as: UTF8.self)
                let isText = model.sources[name]?.parse == "raw"
                files.append(isText ? ("txt", secrets.scrub(text)) : ("json", scrubbed(json: text)))
            }
            if let error = snapshot.lastError { files.append(("error", secrets.scrub(error))) }
            let histories = (histories[name] ?? [:]).filter { !$0.value.isEmpty }
            if !histories.isEmpty {
                let lists = histories.mapValues { AnyJSON.array($0.map { .double($0.value) }) }
                files.append(("history.json", AnyJSON.object(lists).canonicalText()))
            }
            for (suffix, text) in files {
                let file = Self.file(name, suffix)
                if secrets.scrub(text) != text {
                    notes += "vestal: \(file) left out: a secret could not be taken out of it\n"
                } else if !SnapshotCache.writePrivate(Data(text.utf8), to: "\(directory)/\(file)") {
                    throw SourceError("can't write \(directory)/\(file)")
                }
            }
            recorded += 1
        }
        return notes + """
            vestal: recorded \(recorded) source\(recorded == 1 ? "" : "s") in \(directory)
            vestal: the files hold your real data: read them before you share them
            vestal: render from them with --data \(directory) --at \(Int(now.timeIntervalSince1970))

            """
    }

    /// JSON text without the secrets in its strings, keys and numbers.
    private func scrubbed(json text: String) -> String {
        // Without an escape every string is there as it is.
        guard secrets.scrub(text) != text || text.contains("\\"), case .success(let json) = AnyJSON.parse(Data(text.utf8)) else { return text }
        func scrub(_ value: AnyJSON) -> AnyJSON {
            switch value {
            case .string(let string): return .string(secrets.scrub(string))
            case .array(let items): return .array(items.map(scrub))
            case .object(let members):
                return .object(Dictionary(members.map { (secrets.scrub($0.key), scrub($0.value)) }) { first, _ in first })
            case .int, .double:
                let number = value.canonicalText()
                return secrets.scrub(number) == number ? value : .string("<secret>")
            case .bool, .null: return value
            }
        }
        let clean = scrub(json)
        return clean == json ? text : clean.canonicalText()
    }
}
