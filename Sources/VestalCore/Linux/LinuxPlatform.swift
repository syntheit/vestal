#if os(Linux)
import Foundation

// MARK: - Linux platform services
//
// VestalCore's platform protocols on Linux, the counterpart of VestalMac's
// MacPlatform: /proc and /sys for the stats, wpctl for the volume, playerctl
// for media. Calendars come from ICS only (a `calendar` source without `ics`
// yields `[]` with a note).
// Both the GTK app and `vestal daemon --headless` start from `headless()`.

public enum LinuxPlatform {
    /// What the runtime's built-in sources read: the `system` source's own
    /// stats provider (kept for the process's lifetime, so a read after a
    /// long hide is still a delta), wpctl, playerctl.
    public static let sources = SourcePlatform(
        system: SystemSampler(stats: LinuxSystemStats(), audio: WirePlumberAudio(),
                              stateDirectory: SnapshotCache.platformDirectory() + "/state",
                              makeStats: { LinuxSystemStats() }),
        media: PlayerctlBackend())

    /// For `LinuxApp` and `HeadlessApp`: the sources above, the inotify config watcher, and
    /// stats for `vestal status` from their own provider, read once now so
    /// the first status has CPU and network rates since the start.
    public static func headless() -> HeadlessPlatform {
        let stats = LinuxSystemStats()
        _ = stats.cpuPercent()
        _ = stats.networkRate()
        let audio = WirePlumberAudio()
        audio.refresh()
        return HeadlessPlatform(
            sources: sources,
            watcher: { InotifyConfigWatcher() },
            stats: {
                // The volume is the previous reading (wpctl is a process);
                // the next one starts now.
                let volume = audio.lastKnown
                audio.refresh()
                return SystemStatsSample.read(stats, volume: volume)
            },
            audio: WirePlumberAudio())
    }
}
#endif
