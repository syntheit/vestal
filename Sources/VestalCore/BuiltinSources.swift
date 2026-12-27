import Foundation

// MARK: - Built-in source types
//
// The data of the `system` and `media` source types (`claude` and `codex`:
// AIUsage.swift), in shapes identical on macOS and Linux: the same keys in
// every case, a value the platform can't read is null (never 0), units are
// bytes, bytes per second, seconds, epoch seconds, °C and percent 0-100.
// The platform supplies the readings (SystemStatsProvider, AudioProvider,
// MediaBackend); everything here is portable and tested with fakes.

// MARK: System

/// The `system` source's reader. The stats provider keeps its previous
/// sample (CPU ticks, network counters) for as long as this object lives,
/// which is the process's lifetime, so a read on show is a delta against the
/// last read however old it is; only the very first read has nothing to
/// compare with (CPU is then the average since boot, rates 0). One reading is
/// taken at a time, on `BlockingRead`'s queue for them.
///
/// Each source has a provider of its own, so the CPU and network deltas of
/// one are not cut short by a read of another. Today's traffic is kept once
/// per `interfaces` list, for every source with that list.
public final class SystemSampler: @unchecked Sendable {
    private let makeStats: () -> SystemStatsProvider
    private let audio: AudioProvider?
    private let host: String
    private let os: String
    private let stateDirectory: String?
    private var providers: [String: SystemStatsProvider] = [:]
    private var days: [[String]?: NetworkDay] = [:]

    /// - Parameters:
    ///   - stats: a provider, evaluated for each source (its rates are per
    ///     instance).
    ///   - audio: the default output; nil reports `audio` fields as null.
    ///   - os: "macos" or "linux": which memory fields apply (5.4).
    ///   - stateDirectory: where today's network total is kept between
    ///     runs; nil keeps it in memory.
    public init(stats: @escaping @autoclosure () -> SystemStatsProvider, audio: AudioProvider?,
                host: String = LocalHost.shortName, os: String = ConfigPlatform.current.rawValue,
                stateDirectory: String? = nil) {
        makeStats = stats
        self.audio = audio
        self.host = host
        self.os = os
        self.stateDirectory = stateDirectory
    }

    /// One reading for the source called `name` (its `disks` and
    /// `interfaces`). The disks are read apart from the rest: one on a dead
    /// mount stops only the sources that list it.
    public func read(_ source: SourceConfig, name: String = "") async throws -> AnyJSON {
        let volume = await audio?.readVolume()
        let paths = source.disks ?? SourceConfig.defaultDisks
        let disks = try await BlockingRead.run(paths.joined(separator: ", "), timeout: source.timeoutSeconds) { [self] in
            makeStats().disks(paths)
        }
        return try await BlockingRead.run("the system's stats", timeout: source.timeoutSeconds) { [self] in
            build(source, name: name, volume: volume, disks: disks)
        }
    }

    private func build(_ source: SourceConfig, name: String, volume: VolumeInfo?, disks: [MountUsage]) -> AnyJSON {
        let stats = providers[name] ?? makeStats()
        providers[name] = stats
        let day = days[source.interfaces] ?? NetworkDay(directory: stateDirectory, interfaces: source.interfaces)
        days[source.interfaces] = day
        return stats.reading {
            Self.shape(stats: stats, volume: volume, audioKnown: audio != nil,
                       disks: disks, interfaces: source.interfaces,
                       processes: source.processes ?? 0, day: day, host: host, os: os)
        }
    }

    /// The `system` shape from one read of each of `stats`' values.
    static func shape(
        stats: SystemStatsProvider, volume: VolumeInfo?, audioKnown: Bool,
        disks: [MountUsage], interfaces: [String]?, processes: Int = 0, day: NetworkDay? = nil,
        host: String, os: String
    ) -> AnyJSON {
        let memory = stats.memory()
        let bytes = stats.memoryBytes()
        let psi = stats.memoryPSI()
        let macos = os == ConfigPlatform.macos.rawValue
        // memory.pressure: compressed memory on macOS, PSI on Linux (5.4).
        let compressed: AnyJSON = macos ? .int(memory.pressurePercent) : .null
        let psiValue: AnyJSON = macos ? .null : (psi.map { .double($0) } ?? .null)
        let temperature = stats.temperature()
        let detail = stats.batteryDetail()
        let battery: AnyJSON = stats.battery().map { battery in
            .object([
                "percent": .int(battery.percent),
                "charging": .bool(battery.charging),
                "ac": .bool(battery.acPower),
                "remaining": battery.timeRemaining.map { .int($0 * 60) } ?? .null,
                "power": detail?.power.map { .double(Self.round1($0)) } ?? .null,
                "health": detail?.health.map { .int($0) } ?? .null,
                "cycles": detail?.cycles.map { .int($0) } ?? .null,
                "temperature": detail?.temperature.map { .double(Self.round1($0)) } ?? .null,
            ])
        } ?? .null

        let counters = stats.networkCounters(interfaces)
        let today: AnyJSON = counters.flatMap { counters in
            day.map { tracker in
                let total = tracker.update(counters)
                return AnyJSON.object(["rx": .int(Int(total.rx)), "tx": .int(Int(total.tx))])
            }
        } ?? .null
        let rates = stats.interfaceRates(interfaces)
        let network: AnyJSON
        if let rates {
            network = .object([
                "rx": .int(Int(rates.reduce(0) { $0 + $1.bytesIn })),
                "tx": .int(Int(rates.reduce(0) { $0 + $1.bytesOut })),
                "interfaces": .array(rates.map {
                    .object(["name": .string($0.name), "rx": .int(Int($0.bytesIn)), "tx": .int(Int($0.bytesOut))])
                }),
                "today": today,
            ])
        } else {
            let total = stats.networkRate()
            network = .object(["rx": .int(Int(total.bytesIn)), "tx": .int(Int(total.bytesOut)), "interfaces": .array([]),
                               "today": today])
        }

        let cores: AnyJSON = stats.cpuCoreLoads().map { loads in
            AnyJSON.array(loads.map { .object(["percent": .int($0.percent), "kind": $0.kind.map { .string($0) } ?? .null]) })
        } ?? .null
        let parts: AnyJSON = stats.memoryParts().map { parts in
            AnyJSON.object(["app": .int(Int(parts.app)), "wired": .int(Int(parts.wired)), "compressed": .int(Int(parts.compressed)),
                            "cached": .int(Int(parts.cached)), "free": .int(Int(parts.free))])
        } ?? .null
        let swap: AnyJSON = stats.swapUsage().map { AnyJSON.object(["used": .int(Int($0.used)), "total": .int(Int($0.total))]) } ?? .null
        let processList: AnyJSON = .array(processes > 0 ? (stats.topProcesses(processes) ?? []).map { process in
            AnyJSON.object(["pid": .int(process.pid), "name": .string(process.name),
                            "cpu": process.cpu.map { .double(Self.round1($0)) } ?? .null, "memory": .int(Int(process.memory))])
        } : [])

        return .object([
            "host": .string(host),
            "os": .string(os),
            "uptime": .int(Int(stats.uptime())),
            "cpu": .object([
                "percent": .int(stats.cpuPercent()),
                "cores": stats.cpuCores().map { .int($0) } ?? .null,
                "load": stats.loadAverage().map { .array($0.map { .double(Self.round2($0)) }) } ?? .null,
                "perCore": cores,
            ]),
            "memory": .object([
                "percent": .int(memory.ramPercent),
                "pressure": macos ? compressed : psiValue,
                "compressed": compressed,
                "psi": psiValue,
                "used": bytes.map { .int(Int($0.used)) } ?? .null,
                "total": bytes.map { .int(Int($0.total)) } ?? .null,
                "parts": parts,
                "swap": swap,
                "state": stats.memoryState().map { .string($0) } ?? .null,
            ]),
            "temperature": .object(["cpu": temperature > 0 ? .int(temperature) : .null]),
            "battery": battery,
            "disks": .array(disks.map(Self.disk)),
            "network": network,
            "audio": .object([
                "volume": volume?.level.map { .int($0) } ?? .null,
                "muted": volume.map { .bool($0.muted) } ?? .null,
            ]),
            "processes": processList,
            "gpu": .null,
            "services": .object([:]),
        ])
    }

    static func disk(_ mount: MountUsage) -> AnyJSON {
        let used = max(0, mount.totalBytes - mount.freeBytes)
        let percent = mount.totalBytes > 0 ? (Double(used) * 1000 / Double(mount.totalBytes)).rounded() / 10 : 0
        return .object([
            "mount": .string(mount.mountpoint),
            "name": mount.name.map { .string($0) } ?? .null,
            "total": .int(Int(mount.totalBytes)),
            "free": .int(Int(mount.freeBytes)),
            "used": .int(Int(used)),
            "percent": .double(percent),
        ])
    }

    private static func round2(_ value: Double) -> Double {
        (value * 100).rounded() / 100
    }

    private static func round1(_ value: Double) -> Double {
        (value * 10).rounded() / 10
    }
}

// MARK: Media

public enum MediaSource {
    /// The `media` shape. `off` (or nothing matched) has empty title and
    /// artist and null album, artwork, position and duration.
    public static func shape(_ reading: MediaReading) -> AnyJSON {
        let playing = reading.player == nil ? NowPlaying.off : reading.playing
        let off = playing.state == "off"
        func optional(_ value: Double?) -> AnyJSON {
            guard !off, let value, value.isFinite else { return .null }
            return .double((value * 10).rounded() / 10)
        }
        return .object([
            "player": reading.player.map { .string($0) } ?? .null,
            "state": .string(playing.state),
            "title": .string(off ? "" : playing.title),
            "artist": .string(off ? "" : playing.artist),
            "album": off ? .null : (playing.album.map { .string($0) } ?? .null),
            "artwork": off ? .null : (playing.artwork.flatMap { $0.isEmpty ? nil : $0 }.map { .string($0) } ?? .null),
            "position": optional(playing.position),
            "duration": optional(playing.duration),
            "players": .array(reading.players.map { .string($0) }),
        ])
    }
}
