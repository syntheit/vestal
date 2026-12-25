import Foundation
import VestalCore
import XCTest

/// Foyer `/api/health` payloads.
final class FoyerTests: XCTestCase {
    private func payload() throws -> [String: Any] {
        try XCTUnwrap(Fixture.json("foyer-health.json") as? [String: Any])
    }

    func testHealthArgvKeepsTheURLAsOneArgument() {
        XCTAssertEqual(AsyncData.foyerHealthArgv(url: "https://box.example; rm -rf ~"),
                       ["foyer-api", "--host", "https://box.example; rm -rf ~", "/api/health"])
    }

    func testDetail() throws {
        let detail = AsyncData.parseServerDetail(name: "box", json: try payload())
        XCTAssertEqual(detail.name, "box")
        XCTAssertTrue(detail.ok)
        XCTAssertEqual(detail.cpuPercent, 23)
        XCTAssertEqual(detail.ramPercent, 61)
        XCTAssertEqual(detail.memCompressed, 4)
        XCTAssertEqual(detail.cpuTemp, 54)
        XCTAssertEqual(detail.uptimeSecs, 1_234_567)
        XCTAssertEqual(detail.gpu, AsyncData.GPUDetail(
            name: "RTX 3060", utilPercent: 12, memUsedMB: 1024, memTotalMB: 12288,
            temp: 45, powerWatts: 31.5))
        XCTAssertEqual(detail.pools, [
            AsyncData.PoolDetail(name: "tank", usagePercent: 71, totalBytes: 16_000_000_000_000,
                                 usedBytes: 11_408_000_000_000, health: "ONLINE"),
            AsyncData.PoolDetail(name: "scratch", usagePercent: 12, totalBytes: 1_000_000_000_000,
                                 usedBytes: 120_000_000_000, health: "DEGRADED"),
        ], "a pool without a name is dropped")
        XCTAssertEqual(detail.mounts, [
            AsyncData.MountDetail(mountpoint: "/", usagePercent: 40, totalBytes: 500_000_000_000,
                                  usedBytes: 201_000_000_000),
        ])
        // The interface with the most traffic in total (wg0: 9000 + 7000),
        // not the highest rx (eth0) and not the sum (bridges double-count).
        XCTAssertEqual(detail.rxBytesPerSec, 9000)
        XCTAssertEqual(detail.txBytesPerSec, 7000)
        XCTAssertEqual(detail.dockerRunning, 2)
        XCTAssertEqual(detail.jellyfinStreams, 2)
        XCTAssertEqual(detail.minecraft, AsyncData.MinecraftDetail(online: true, players: 3, maxPlayers: 20))
    }

    /// Traffic adds up past an Int64, and nothing here fits an Int.
    func testHugeNumbers() throws {
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(#"""
            {"cpu": {"usage_percent": 1e300}, "memory": {"usage_percent": -1e300, "compressed_percent": 1e19},
             "system": {"uptime_seconds": 1e19},
             "gpu": {"utilization_percent": 1e19, "memory_used_mb": 10000000000000000000, "memory_total_mb": 1e30},
             "disk": {"pools": [{"name": "tank", "usage_percent": 1e19, "total_bytes": 10000000000000000000, "used_bytes": 1e30}],
                      "mounts": [{"mountpoint": "/", "usage_percent": 1e19, "total_bytes": 10000000000000000000}]},
             "network": {"interfaces": [{"rx_bytes_per_sec": 10000000000000000000, "tx_bytes_per_sec": 10000000000000000000},
                                        {"rx_bytes_per_sec": 9000000000000000000, "tx_bytes_per_sec": 9000000000000000000}]}}
            """#.utf8)) as? [String: Any])
        let detail = AsyncData.parseServerDetail(name: "box", json: json)
        XCTAssertEqual(detail.cpuPercent, .max)
        XCTAssertEqual(detail.ramPercent, .min)
        XCTAssertEqual(detail.uptimeSecs, .max)
        XCTAssertEqual(detail.gpu?.memUsedMB, .max)
        XCTAssertEqual(detail.pools.first?.totalBytes, .max)
        XCTAssertEqual(detail.mounts.first?.totalBytes, .max)
        XCTAssertEqual(detail.rxBytesPerSec, .max)
        XCTAssertEqual(detail.txBytesPerSec, .max)
    }

    func testDetailWithMissingSections() {
        let detail = AsyncData.parseServerDetail(name: "bare", json: ["cpu": ["usage_percent": 5.0]])
        XCTAssertEqual(detail, AsyncData.ServerDetail(
            name: "bare", ok: true, cpuPercent: 5, ramPercent: 0,
            memCompressed: 0, cpuTemp: 0, uptimeSecs: 0,
            gpu: nil, pools: [], mounts: [],
            rxBytesPerSec: 0, txBytesPerSec: 0,
            dockerRunning: nil, jellyfinStreams: nil, minecraft: nil))
    }
}
