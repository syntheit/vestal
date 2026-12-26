import Foundation

// MARK: - AppRuntime
//
// Owns the data the dashboard shows, and one scheduler for all of it. Each
// piece of work is a job:
//
//   - a source: every source in the config, the inline
//     ones and those the legacy widgets read (`Config.runtimeSources`). An
//     `always` source runs whether or not the dashboard is visible (an
//     unchanged built-in one only when something that can come on screen
//     reads it: `TreeReaders.reachable`), every `refresh`, counted from the
//     start of its last run so its cadence doesn't drift. A `visible` source
//     (`system`, `media` and `claude` by default) runs only while the
//     dashboard is shown and something in the current view can read it
//     (TreeReaders), counted from the end of its last run, so a hanging
//     AppleScript or command never runs back to back; showing the dashboard
//     fetches it at once when it is stale. A fetch in flight ends and is kept
//     whatever is on screen by then; only a reload that changes or removes its
//     source, or for `calendar` and `astro` a new time zone, cancels it. Its
//     last good result is kept on disk (SnapshotCache) unless `cache` is
//     false, and served on the next start unless it is older than `maxAge`.
//   - a host's health (`host:<name>`), for each foyer host the main view
//     shows: the command `foyer-api --host <url> /api/health`, every
//     `interval`, visible-only as above, served from the cache on the next
//     start if it is less than 30 minutes old.
//
// A job is due when it isn't running, it may run now and its interval has
// passed; `calendar` and `astro` also once the local day of their last start
// is over. After an error it waits 60 s, twice as long after each further one
// up to 15 minutes, but never longer than the interval, ±10% jitter; showing
// the dashboard tries again at once. It never asks before a server's
// Retry-After.
// One timer sleeps until the next job is due. A finished job, `setVisible`
// and `apply` re-plan at once.
//
// Before a fetch, the source's load-time text is evaluated (SecretStore),
// again with fresh secrets if the server refuses the first ones;
// every error is scrubbed of secret values. After a successful fetch its
// histories are sampled (HistoryStore, through SourceExpressions).
//
// Updates are pushed: `observe` callbacks run on the main actor after every
// snapshot change. Nothing polls. Portable: the platform layer injects its
// providers through `LiveFetcher` (SourcePlatform).

/// Names a snapshot: a source from the config, or a host's health.
public enum RuntimeKey: Hashable, Sendable, CustomStringConvertible {
    case source(String)
    case host(String)

    public var description: String {
        switch self {
        case .source(let name): return name
        case .host(let name): return "host:\(name)"
        }
    }

    fileprivate var logName: String {
        switch self {
        case .source(let name): return "source \(name)"
        case .host(let name): return "host \(name)"
        }
    }
}

/// What `AppRuntime.observe` callbacks receive.
public enum RuntimeEvent: Hashable, Sendable {
    /// The snapshot for this key changed: new data, a new error, or the key
    /// is gone (after `apply`).
    case snapshot(RuntimeKey)
}

/// The latest state of a source or of a host's health.
public struct SourceSnapshot: Equatable, Sendable {
    /// The last good result, as fetched and parsed, before `transform`:
    /// JSON, unless the source parses `raw`. A failed fetch leaves it alone.
    public var data: Data?
    /// When the fetch that produced `data` started.
    public var fetchedAt: Date?
    /// Why the latest fetch failed, or why the source can never run; nil
    /// after a success.
    public var lastError: String?
    /// A note from the latest successful fetch (an info diagnostic, such as
    /// "no calendar backend"); nil usually.
    public var info: String?

    public init(data: Data? = nil, fetchedAt: Date? = nil, lastError: String? = nil, info: String? = nil) {
        self.data = data; self.fetchedAt = fetchedAt; self.lastError = lastError; self.info = info
    }
}

/// A source's metadata: what `$meta` and `meta(name)` give an
/// expression and `vestal sources --json` shows.
public struct SourceMeta: Codable, Equatable, Sendable {
    public var name: String
    /// The last success, or nil.
    public var fetchedAt: Date?
    /// Seconds since `fetchedAt`; nil without one.
    public var age: Double?
    /// The latest fetch succeeded (or nothing failed yet and there is data).
    public var ok: Bool
    /// The latest fetch's error, or nil.
    public var error: String?
    /// `age` is more than twice `refresh`.
    public var stale: Bool
    /// There is data.
    public var loaded: Bool

    public init(name: String, snapshot: SourceSnapshot?, refresh: TimeInterval, now: Date) {
        self.name = name
        fetchedAt = snapshot?.fetchedAt
        age = snapshot?.fetchedAt.map { max(0, now.timeIntervalSince($0)) }
        error = snapshot?.lastError
        loaded = snapshot?.data != nil
        ok = loaded && error == nil
        stale = age.map { $0 > 2 * refresh } ?? false
    }

    /// As an expression sees it: epoch seconds, every key present.
    public var json: AnyJSON {
        .object([
            "name": .string(name),
            "fetchedAt": fetchedAt.flatMap { Int(fitting: $0.timeIntervalSince1970) }.map(AnyJSON.int) ?? .null,
            "age": age.flatMap(Int.init(fitting:)).map(AnyJSON.int) ?? .null,
            "ok": .bool(ok),
            "error": error.map { .string($0) } ?? .null,
            "stale": .bool(stale),
            "loaded": .bool(loaded),
        ])
    }
}

/// Returned by `AppRuntime.observe`, for `removeObserver`.
public struct RuntimeObservation: Hashable, Sendable {
    fileprivate let id: Int
}

@MainActor
public final class AppRuntime {
    /// The wait after a job's first failure; it doubles up to
    /// `maxRetryDelay`. The job's interval, if shorter, wins.
    static let firstRetryDelay: TimeInterval = 60
    static let maxRetryDelay: TimeInterval = 900
    /// How long one foyer health request may take.
    static let hostTimeout = "10s"
    /// A host's health from the disk cache shows at startup only if it is
    /// younger than this.
    static let hostCacheMaxAge: TimeInterval = 1800
    /// A source refreshing faster than this writes its cache at most this
    /// often: the cache only serves the next start.
    static let minCacheInterval: TimeInterval = 30

    public private(set) var isVisible = false
    /// When the dashboard was last shown (SourceConfig.showRefreshSeconds).
    private var shownAt: Date?
    /// The system's time zone when the dashboard was last shown.
    private var timeZone = TimeZone.current
    /// The view whose widgets count as readers: visible-only sources are
    /// fetched for this view only (views not shown cost nothing). The
    /// render engine sets it when it switches views.
    public private(set) var view = "main"
    /// The config in effect and what reads its sources, for replanning on a
    /// view switch.
    private var config: Config
    private var readers: TreeReaders
    /// The histories of every source.
    public let histories: HistoryStore

    private let fetcher: SourceFetcher
    private let cache: SnapshotCache?
    /// With the config's `functions`, renewed on every `apply`.
    private var expressions: SourceExpressions
    private var secrets: SecretStore
    /// Makes a secret store for a config (tests pass their own).
    private let makeSecrets: (Config) -> SecretStore
    /// The scheduler's clock. The timer sleeps in real time for the gap this
    /// clock reports, so a fake clock only moves when a test moves it.
    private let now: () -> Date
    /// A retry's wait is multiplied by this (±10% by default).
    private let jitter: () -> Double
    private var jobs: [RuntimeKey: Job] = [:]
    /// Running jobs, apart from `jobs` so that deinit can cancel them.
    private var tasks: [RuntimeKey: Task<Outcome, Never>] = [:]
    private var observers: [(id: Int, handler: @MainActor (RuntimeEvent) -> Void)] = []
    private var lastObserverID = 0
    /// The latest start's number (`Start`), across all jobs.
    public private(set) var lastStart = 0
    private var started = false
    /// The `player` lists of the `media` sources last handed to the fetcher
    /// to follow (`syncMediaFollow`).
    private var followedMedia: [[String]] = []
    /// Media sources being read because a player changed, and the ones that
    /// changed again meanwhile.
    private var mediaTasks: [RuntimeKey: Task<Void, Never>] = [:]
    private var mediaDirty = Set<RuntimeKey>()
    /// Set by `shutdown()`: nothing runs any more.
    private var stopped = false
    private var timer: Task<Void, Never>?

    /// Plans the config's sources and hosts and serves the disk cache at
    /// once (`snapshot(_:)`); nothing runs until `start()`. `cache` nil keeps
    /// nothing on disk (histories included).
    public init(
        config: Config,
        fetcher: SourceFetcher = LiveFetcher(),
        cache: SnapshotCache? = SnapshotCache(),
        secrets: @escaping (Config) -> SecretStore = { SecretStore($0.secrets) },
        now: @escaping () -> Date = Date.init,
        jitter: @escaping () -> Double = { Double.random(in: 0.9...1.1) }
    ) {
        self.fetcher = fetcher
        self.cache = cache
        self.config = config
        readers = TreeReaders(config: config)
        expressions = SourceExpressions(config: config)
        self.makeSecrets = secrets
        self.secrets = secrets(config)
        self.now = now
        self.jitter = jitter
        histories = HistoryStore(cache: cache)
        for (key, plan) in Self.plans(for: config, readers: readers, view: view) {
            jobs[key] = makeJob(key, plan)
        }
        configureHistories()
    }

    deinit {
        // Kills running commands; nothing may call back into a runtime
        // that is gone.
        timer?.cancel()
        for task in tasks.values { task.cancel() }
    }

    /// `text` with every secret value that has been read replaced, for
    /// messages that may quote a command's output (failed actions).
    public func scrub(_ text: String) -> String {
        secrets.scrub(text)
    }

    /// Makes `view`'s widgets the readers (the dashboard switched views):
    /// its visible-only sources become due (stale ones fetch at once while
    /// shown), the previous view's no longer do. Sources keep their data.
    public func setView(_ view: String) {
        guard view != self.view else { return }
        self.view = view
        let plans = Self.plans(for: config, readers: readers, view: view)
        for (key, job) in jobs {
            guard let plan = plans[key], plan != job.plan, plan.source == job.plan.source else { continue }
            job.plan = plan
        }
        replan()
    }

    /// The latest snapshot for `key`; nil if the config has no such source
    /// or foyer host.
    public func snapshot(_ key: RuntimeKey) -> SourceSnapshot? {
        job(key)?.snapshot
    }

    /// The number of the start (`lastStart`) that `snapshot(key)`'s data came
    /// from; 0 for data from the disk cache.
    public func dataNumber(_ key: RuntimeKey) -> Int {
        job(key)?.dataNumber ?? 0
    }

    /// The definition behind `key`: the source, or a host's health command.
    public func source(_ key: RuntimeKey) -> SourceConfig? {
        job(key)?.plan.source
    }

    /// What reads `key`, in every view (`view/widget`).
    public func readers(_ key: RuntimeKey) -> [String] {
        readers.readers(of: key.description)
    }

    /// `key`'s metadata now.
    public func meta(_ key: RuntimeKey) -> SourceMeta? {
        guard let job = job(key) else { return nil }
        return SourceMeta(name: key.description, snapshot: job.snapshot, refresh: job.plan.interval, now: now())
    }

    /// The job for `key`. A host's health is the source `host:<name>` when
    /// the legacy adapter made one: its data is the
    /// same foyer payload, untransformed.
    private func job(_ key: RuntimeKey) -> Job? {
        if let job = jobs[key] { return job }
        if case .host(let name) = key { return jobs[.source("host:\(name)")] }
        return nil
    }

    /// Every source and host health job, sources first, each sorted by name.
    public var keys: [RuntimeKey] {
        var sources: [String] = [], hosts: [String] = []
        for key in jobs.keys {
            switch key {
            case .source(let name): sources.append(name)
            case .host(let name): hosts.append(name)
            }
        }
        return sources.sorted().map { .source($0) } + hosts.sorted().map { .host($0) }
    }

    // MARK: Lifecycle

    /// Starts scheduling: every due job runs now, the rest on time.
    public func start() {
        guard !started, !stopped else { return }
        started = true
        startDueJobs()
        syncMediaFollow()
    }

    /// Stops for good, when the app quits: cancels the timer and every
    /// running job and starts nothing more, whatever calls follow. Unlike
    /// `setVisible(false)` it never re-plans, so no fetch or command starts
    /// on the way out. Every command still running in this process, the
    /// runtime's or not, is killed at once (`killRunningChildren`), so none
    /// outlives the app.
    public func shutdown() {
        stopped = true
        started = false
        timer?.cancel()
        timer = nil
        for key in Array(tasks.keys) { cancel(key) }
        syncMediaFollow()
        CommandRunner.killRunningChildren()
        SnapshotCache.flush()
    }

    /// Visible-only jobs start only while this is true. Becoming visible runs
    /// every one whose interval has passed at once (or whose data is older
    /// than its source's `showRefreshSeconds`). The render engine sets it,
    /// after `setView`, so only the view shown fetches.
    public func setVisible(_ visible: Bool) {
        guard visible != isVisible else { return }
        isVisible = visible
        if visible {
            shownAt = now()
            followTimeZone()
        }
        replan()
    }

    /// Foundation keeps the zone it read first until told (macOS tells it).
    /// What covers the local day is due at once in another zone, unless the
    /// server said to wait. A read still running is for the old one.
    private func followTimeZone() {
        NSTimeZone.resetSystemTimeZone()
        guard timeZone != .current else { return }
        timeZone = .current
        for (key, job) in jobs where job.plan.source.endsWithDay && job.retryAfter ?? .distantPast <= now() {
            cancel(key)
            job.lastStart = nil
            job.lastEnd = nil
        }
    }

    /// Switches to `config` (a reload). Unchanged sources and hosts keep their
    /// snapshot and schedule. Changed ones keep their data for now and fetch
    /// again at once. Removed ones are canceled and dropped.
    /// Secrets are read again when next needed. A source that failed is due
    /// at once, unless the server said to wait.
    public func apply(_ config: Config) {
        self.config = config
        readers = TreeReaders(config: config)
        let oldSecrets = secrets
        secrets = makeSecrets(config)
        secrets.follow(oldSecrets)
        expressions = SourceExpressions(config: config)
        let plans = Self.plans(for: config, readers: readers, view: view)
        var changed: [RuntimeKey] = []
        for (key, job) in jobs {
            guard let plan = plans[key] else {
                cancel(key)
                jobs[key] = nil
                changed.append(key)
                continue
            }
            if job.refused || job.snapshot.lastError != nil, job.retryAfter ?? .distantPast <= now() {
                job.lastStart = nil
                job.lastEnd = nil
            }
            guard plan != job.plan else { continue }
            if plan.fetchesSame(as: job.plan), plan.problem == nil, job.problem == nil {
                // Only its readers or scheduling changed: keep its state.
                job.plan = plan
                continue
            }
            cancel(key)
            let replacement = makeJob(key, plan, hydrate: false)
            replacement.snapshot.data = job.snapshot.data
            replacement.snapshot.fetchedAt = job.snapshot.fetchedAt
            jobs[key] = replacement
            changed.append(key)
        }
        for (key, plan) in plans where jobs[key] == nil {
            jobs[key] = makeJob(key, plan)
            changed.append(key)
        }
        configureHistories()
        for key in changed { notify(.snapshot(key)) }
        replan()
    }

    // MARK: Observers

    /// Calls `handler` after every snapshot change, on the main actor.
    @discardableResult
    public func observe(_ handler: @escaping @MainActor (RuntimeEvent) -> Void) -> RuntimeObservation {
        lastObserverID += 1
        observers.append((lastObserverID, handler))
        return RuntimeObservation(id: lastObserverID)
    }

    public func removeObserver(_ observation: RuntimeObservation) {
        observers.removeAll { $0.id == observation.id }
    }

    // MARK: Fetching on demand

    /// Fetches `key` now, whether or not it is scheduled (`vestal fetch`, a
    /// `refresh` action), and lands the result if the source is still the
    /// same. It never joins a fetch already running, which may have started
    /// before the change it is asked to see. Fails after `timeout` seconds
    /// if given.
    public func fetchNow(_ key: RuntimeKey, timeout: TimeInterval? = nil) async -> Result<SourceSnapshot, SourceError> {
        guard let job = job(key) else { return .failure(SourceError("no source named \"\(key)\"")) }
        let plan = job.plan
        if let problem = job.problem { return .failure(SourceError(problem)) }
        let start = nextStart()
        let fetch = fetching(plan.source, name: key.description)
        let outcome: Outcome
        if let timeout {
            do {
                outcome = try await withTimeout(timeout) { await fetch() }
            } catch {
                // The caller's limit says nothing about the source.
                return .failure(SourceError(Self.describe(error)))
            }
        } else {
            // Not canceled with the caller: PlayerctlBackend answers a cancel
            // with "no player", and that would land as data.
            outcome = await Task(operation: fetch).value
        }
        if !stopped, let current = self.job(key), current.plan.fetchesSame(as: plan) {
            land(key, current, start, outcome)
        }
        switch outcome {
        case .fetched(let data, let info, _, _):
            return .success(SourceSnapshot(data: data, fetchedAt: start.time, info: info))
        case .failed(let message, _):
            return .failure(SourceError(message))
        }
    }

    // MARK: Scheduling

    /// Starts every job that is due and sets the timer for the next one. The
    /// timer calls this; tests with a fake clock call it too.
    public func startDueJobs() {
        guard !stopped else { return }
        let now = self.now()
        // The clock went back: a show in the future would make every run look
        // older than it, and due again.
        shownAt = shownAt.map { min($0, now) }
        for (key, job) in jobs {
            if let due = nextRun(key, job, now: now), due <= now { launch(key, job, at: now) }
        }
        setTimer(now: now)
    }

    /// Something changed what is due. A runtime that isn't started does
    /// nothing on its own.
    private func replan() {
        if started { startDueJobs() }
        syncMediaFollow()
    }

    /// The `media` sources a shown dashboard reads.
    private func readMediaKeys() -> [RuntimeKey] {
        guard started, !stopped, isVisible else { return [] }
        return jobs.filter { $0.value.problem == nil && $0.value.plan.wanted && $0.value.plan.source.type == "media" }
            .keys.sorted { $0.description < $1.description }
    }

    /// Has the fetcher follow the players of the `media` sources while the
    /// dashboard is shown (a backend told by a process, as on Linux, then
    /// pushes a change at once), and stop when it is hidden or the runtime
    /// stops. A repeat with the same sources changes nothing.
    private func syncMediaFollow() {
        var lists: [[String]] = []
        for key in readMediaKeys() {
            let list = jobs[key]?.plan.source.player ?? [SourceConfig.defaultPlayer]
            if !lists.contains(list) { lists.append(list) }
        }
        if lists.isEmpty {
            for task in mediaTasks.values { task.cancel() }
            mediaTasks = [:]
            mediaDirty = []
        }
        guard lists != followedMedia else { return }
        followedMedia = lists
        fetcher.followMedia(lists) { [weak self] in
            guard let self else { return }
            Task { @MainActor in self.mediaChanged() }
        }
    }

    /// A followed player changed: reads every shown `media` source now (once
    /// at a time each, and again if it changed meanwhile).
    private func mediaChanged() {
        for key in readMediaKeys() {
            if mediaTasks[key] != nil {
                mediaDirty.insert(key)
                continue
            }
            mediaTasks[key] = Task { @MainActor in
                repeat {
                    mediaDirty.remove(key)
                    // Hidden or stopped since it was queued: no read.
                    guard !Task.isCancelled, !readMediaKeys().isEmpty else { return }
                    _ = await fetchNow(key)
                } while mediaDirty.contains(key) && !Task.isCancelled
                if !Task.isCancelled {
                    mediaTasks[key] = nil
                    mediaDirty.remove(key)
                }
            }
        }
    }

    /// When `job` should next start; nil while it runs, can never run, waits
    /// for the dashboard to show, or is a visible-only source nobody reads.
    /// The interval counts from the last start, or from the last end for a
    /// `fromEnd` job.
    private func nextRun(_ key: RuntimeKey, _ job: Job, now: Date) -> Date? {
        let plan = job.plan
        guard job.problem == nil, tasks[key] == nil, isVisible || !plan.visibleOnly, plan.wanted else { return nil }
        // Never ran, or the clock went back: due now.
        guard let last = plan.fromEnd ? job.lastEnd : job.lastStart, last <= now else { return now }
        if job.failures > 0 {
            var retry = last.addingTimeInterval(
                min(plan.interval, Self.maxRetryDelay, Self.firstRetryDelay * pow(2, Double(job.failures - 1))) * job.retryJitter)
            // Shown since it failed: due now.
            if isVisible, let shownAt, let ended = job.lastEnd, ended < shownAt { retry = min(retry, shownAt) }
            return max(retry, job.retryAfter ?? retry)
        }
        // Shown with data older than the source's show threshold, and not
        // run since: due now, once per show.
        if plan.visibleOnly, let threshold = plan.source.showRefreshSeconds, let shownAt,
           last < shownAt, shownAt.timeIntervalSince(last) >= threshold {
            return min(shownAt, now)
        }
        let next = last.addingTimeInterval(plan.interval)
        guard plan.source.endsWithDay,
              let midnight = Calendar.current.dateInterval(of: .day, for: job.lastStart ?? last)?.end else { return next }
        return min(next, midnight)
    }

    private func setTimer(now: Date) {
        timer?.cancel()
        timer = nil
        guard started, let next = jobs.compactMap({ nextRun($0.key, $0.value, now: now) }).min() else { return }
        // At most a day: a far-off refresh just re-plans once a day.
        let delay = min(max(next.timeIntervalSince(now), 0.005), 86_400)
        timer = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            } catch {
                return  // replaced by a newer timer
            }
            self?.startDueJobs()
        }
    }

    private func launch(_ key: RuntimeKey, _ job: Job, at now: Date) {
        let start = nextStart(at: now)
        job.lastStart = now
        job.running = start.number
        let work = Task(operation: fetching(job.plan.source, name: key.description))
        tasks[key] = work
        Task { [weak self] in
            let outcome = await work.value
            self?.finish(key, start, outcome)
        }
    }

    /// One start of a fetch, scheduled or on demand.
    private struct Start {
        /// Later starts have higher numbers, whatever the clock does.
        var number: Int
        var time: Date
    }

    private func nextStart(at time: Date? = nil) -> Start {
        lastStart += 1
        return Start(number: lastStart, time: time ?? now())
    }

    private func fetching(_ source: SourceConfig, name: String) -> @Sendable () async -> Outcome {
        let fetcher = self.fetcher, secrets = self.secrets, expressions = self.expressions
        return { await Self.fetch(source, name: name, fetcher: fetcher, secrets: secrets, expressions: expressions) }
    }

    /// Off the main actor: load-time text, the fetch and the history values.
    nonisolated private static func fetch(
        _ source: SourceConfig, name: String, fetcher: SourceFetcher, secrets: SecretStore, expressions: SourceExpressions
    ) async -> Outcome {
        do {
            let result = try await secrets.fetch(source, name: name, with: fetcher)
            return .fetched(result.data, info: result.info.map(secrets.scrub),
                            samples: samples(result.data, source: source, expressions: expressions), refused: result.refused)
        } catch {
            return .failed(secrets.scrub(describe(error)), retryAfter: (error as? SourceError)?.retryAfter)
        }
    }

    /// Each history's value for freshly fetched data (after `transform`).
    nonisolated private static func samples(
        _ data: Data, source: SourceConfig, expressions: SourceExpressions
    ) -> [String: Double] {
        guard let histories = source.history, !histories.isEmpty,
              let json = try? SourceData.transformed(data, source: source, expressions: expressions)
        else { return [:] }
        return histories.compactMapValues { expressions.number($0.value, json) }
    }

    /// A scheduled run ended.
    private func finish(_ key: RuntimeKey, _ start: Start, _ outcome: Outcome) {
        // The result of a run that was canceled, or whose job was replaced
        // or removed since, is dropped.
        guard let job = jobs[key], job.running == start.number else { return }
        tasks[key] = nil
        let ended = now()
        job.lastEnd = ended
        land(key, job, start, outcome)
        // Unless newer data landed meanwhile.
        if case .failed(_, let retryAfter) = outcome, start.number > job.dataNumber {
            job.failures += 1
            job.retryAfter = retryAfter.map(ended.addingTimeInterval)
            job.retryJitter = jitter()
        }
        replan()
    }

    /// Takes a fetch's outcome, the only place that does. Data and history
    /// samples count when no fetch that started later gave data, an error
    /// when none that started later has ended.
    private func land(_ key: RuntimeKey, _ job: Job, _ start: Start, _ outcome: Outcome) {
        let latest = start.number > job.lastLanded
        if latest { job.lastLanded = start.number }
        switch outcome {
        case .fetched(let data, let info, let samples, let refused) where start.number > job.dataNumber:
            job.dataNumber = start.number
            job.refused = refused
            job.failures = 0
            job.snapshot = SourceSnapshot(data: data, fetchedAt: start.time,
                                          lastError: latest ? nil : job.snapshot.lastError, info: info)
            record(samples, source: key, at: start.time)
            store(job)
        case .failed(let message, _) where latest:
            // Once per new error, not on every retry.
            if message != job.snapshot.lastError { vestalLog("\(key.logName): \(message)") }
            job.snapshot.lastError = message
        default:
            break
        }
        notify(.snapshot(key))
    }

    /// Writes new data to the disk cache, for a source that refreshes fast
    /// only every `minCacheInterval`.
    private func store(_ job: Job) {
        guard let cache, let name = job.plan.cacheName, job.snapshot.data != job.lastCachedData,
              let time = job.snapshot.fetchedAt else { return }
        // A negative age: the clock went back.
        if job.plan.interval < Self.minCacheInterval, let last = job.lastCached,
           (0..<Self.minCacheInterval).contains(time.timeIntervalSince(last)) { return }
        cache.save(job.snapshot, source: job.plan.source, secrets: job.plan.secrets, as: name)
        job.lastCached = time
        job.lastCachedData = job.snapshot.data
    }

    private func record(_ samples: [String: Double], source key: RuntimeKey, at time: Date) {
        guard !samples.isEmpty else { return }
        let name = key.description
        var appended = false
        for (history, value) in samples {
            if histories.append(source: name, name: history, value: value, at: time) { appended = true }
        }
        // `"cache": false` keeps its histories in memory too.
        guard appended, cache != nil, jobs[key]?.plan.source.cache ?? false else { return }
        histories.save(name)
    }

    private func configureHistories() {
        var names = Set<String>()
        for (key, job) in jobs {
            guard case .source(let name) = key else { continue }
            names.insert(name)
            histories.configure(source: name, specs: job.plan.source.history ?? [:], refresh: job.plan.interval,
                                persist: job.plan.source.cache)
        }
        histories.retain(sources: names)
    }

    private func cancel(_ key: RuntimeKey) {
        tasks.removeValue(forKey: key)?.cancel()
        jobs[key]?.running = 0   // no run has 0
    }

    private func notify(_ event: RuntimeEvent) {
        for observer in observers { observer.handler(event) }
    }

    nonisolated static func describe(_ error: Error) -> String {
        switch error {
        case let error as SourceError: return error.description
        case let error as CommandError: return error.description
        case is CancellationError: return "cancelled"
        case let error as URLError where error.code == .cancelled: return "cancelled"
        default: return SecretStore.stripQueries(error.localizedDescription)
        }
    }

    // MARK: Jobs

    /// A source or host job as the config describes it; `apply` compares them.
    private struct Plan: Equatable {
        var source: SourceConfig
        /// The definitions of the secrets the source reads.
        var secrets: [String: SecretConfig] = [:]
        var interval: TimeInterval
        var visibleOnly: Bool
        /// The disk cache entry.
        var cacheName: String?
        /// A cache entry older than this is not served.
        var maxCacheAge: TimeInterval?
        /// The interval counts from the end of the last run.
        var fromEnd = false
        /// Set when the config rules the job out (an unknown provider).
        var problem: String?
        /// Scheduled at all: something on screen can read it, or it is an
        /// `always` source, and not a built-in one that nothing can bring on
        /// screen.
        var wanted = true

        func fetchesSame(as other: Plan) -> Bool { source == other.source && secrets == other.secrets }
    }

    private enum Outcome: Sendable {
        case fetched(Data, info: String?, samples: [String: Double], refused: Bool)
        case failed(String, retryAfter: TimeInterval?)
    }

    private final class Job {
        var plan: Plan
        /// Why the job can never run; it is never scheduled.
        var problem: String?
        var snapshot = SourceSnapshot()
        var lastStart: Date?
        var lastEnd: Date?
        /// The failed runs since the last success.
        var failures = 0
        /// The server asked for no request before this, when the last run failed.
        var retryAfter: Date?
        /// The data came, but a server refused the credentials for part of it.
        var refused = false
        /// The current retry's jitter factor.
        var retryJitter: Double = 1
        /// When and what the cache last got from this job.
        var lastCached: Date?
        var lastCachedData: Data?
        /// The scheduled run's start number; 0 when none runs.
        var running = 0
        /// The start `snapshot`'s data came from, and the latest one to end.
        var dataNumber = 0
        var lastLanded = 0

        init(_ plan: Plan) { self.plan = plan }
    }

    /// Every source (`Config.runtimeSources`), plus the health of each foyer
    /// host in the main view's systemHealth widgets. Local hosts come from
    /// the `system` source, and a host with a `source` reads that source
    /// instead. A name listed twice keeps its first entry, as on the
    /// dashboard (`DashboardLayout.hosts`), so a later `url` host of that
    /// name gets no job.
    private static func plans(for config: Config, readers: TreeReaders, view: String) -> [RuntimeKey: Plan] {
        var plans: [RuntimeKey: Plan] = [:]
        let shown = readers.sources(in: view)
        for (name, source) in config.runtimeSources {
            let visibleOnly = source.isVisibleOnly
            let runsUnread = !visibleOnly && (readers.reachable.contains(name) || config.origin(ofSource: name) != "builtin")
            plans[.source(name)] = Plan(
                source: source, secrets: LoadTimeText.definitions(for: source, in: config.secrets),
                interval: source.refreshSeconds, visibleOnly: visibleOnly,
                cacheName: name, maxCacheAge: source.maxAge.flatMap(ConfigDuration.seconds),
                fromEnd: visibleOnly, wanted: shown.contains(name) || runsUnread)
        }
        let defaultInterval = ConfigDuration.seconds(OriginalWidgets.healthInterval) ?? 5
        var names = Set<String>()
        for entry in DashboardLayout(config: config).entries where entry.kind == .systemHealth {
            let widget = entry.widget
            let provider = widget.provider ?? OriginalWidgets.healthProvider
            for host in widget.hosts ?? [] where names.insert(host.name).inserted {
                guard host.source == nil, let url = host.url else { continue }
                // The adapter's `host:<name>` source fetches it.
                if config.runtimeSources["host:\(host.name)"] != nil { continue }
                let command = SourceConfig(type: "command", refresh: host.interval,
                                           argv: AsyncData.foyerHealthArgv(url: url), timeout: hostTimeout)
                plans[.host(host.name)] = Plan(
                    source: command, interval: ConfigDuration.seconds(host.interval) ?? defaultInterval,
                    visibleOnly: true, cacheName: "host:\(host.name)", maxCacheAge: hostCacheMaxAge,
                    fromEnd: true,
                    problem: provider == "foyer" ? nil : "unknown health provider \"\(provider)\"")
            }
        }
        return plans
    }

    /// A cache entry to show at startup: one younger than `maxCacheAge`, if
    /// the plan has one.
    private func servable(_ entry: SnapshotCache.Entry, for plan: Plan) -> Bool {
        guard let maxAge = plan.maxCacheAge else { return true }
        guard let fetchedAt = entry.snapshot.fetchedAt else { return false }
        return now().timeIntervalSince(fetchedAt) < maxAge
    }

    /// A job for `plan`, with its snapshot from the disk cache if `hydrate`.
    private func makeJob(_ key: RuntimeKey, _ plan: Plan, hydrate: Bool = true) -> Job {
        let job = Job(plan)
        let knownType = SourceConfig.keysByType[plan.source.type] != nil
        if let problem = plan.problem
            ?? (knownType ? fetcher.problem(with: plan.source) : "unknown source type \"\(plan.source.type)\"") {
            vestalLog("\(key.logName): \(problem)")
            job.problem = problem
            job.snapshot.lastError = problem
            return job
        }
        guard let cache, let name = plan.cacheName else { return job }
        guard plan.source.cache else {
            // `"cache": false`: nothing stays on disk, not even an old entry.
            cache.remove(name)
            return job
        }
        if hydrate, let entry = cache.load(name), servable(entry, for: plan) {
            job.snapshot = entry.snapshot
            // Data from another definition of the source shows until the new
            // fetch lands, which runs at once. A file from before definitions
            // were recorded (nil) counts as this one.
            if entry.source == nil || entry.source == SnapshotCache.fingerprint(plan.source, secrets: plan.secrets) {
                job.lastStart = entry.snapshot.fetchedAt
                job.lastEnd = entry.snapshot.fetchedAt
                job.lastCached = entry.snapshot.fetchedAt
                job.lastCachedData = entry.snapshot.data
            }
        }
        return job
    }
}

/// To the system log (stderr on Linux). The message is an argument, never
/// the format: it may quote config values containing `%`.
func vestalLog(_ message: String) {
    NSLog("%@", "[vestal] " + message)
}
