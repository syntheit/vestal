import Foundation
@testable import VestalCore
import XCTest

/// The arithmetic on counters recorded from real machines, with the results
/// written out.
final class SystemRatesTests: XCTestCase {
    func testLoadSinceBootAndBetweenReadings() {
        let first = CPUTicks(busy: 17_946_027, total: 387_280_549)
        let second = CPUTicks(busy: 17_946_639, total: 387_286_651)
        XCTAssertEqual(first.percent(since: nil), 4)
        XCTAssertEqual(second.percent(since: first), 10)
        XCTAssertEqual(second.percent(since: second), 0, "no ticks, no load")
        XCTAssertEqual(CPUTicks(busy: 0, total: 0).percent(since: nil), 0)
    }

    func testLoadOfACounterThatWraps() {
        // 32-bit tick counters start over: one reading of 0, then right again.
        let before = CPUTicks(busy: 900_000_000, total: 4_294_967_000)
        let wrapped = CPUTicks(busy: 900_000_100, total: 900_000_400)
        XCTAssertEqual(wrapped.percent(since: before), 0)
        XCTAssertEqual(CPUTicks(busy: 900_000_150, total: 900_000_600).percent(since: wrapped), 25)
        // Only the busy part fell or jumped: within 0 to 100.
        XCTAssertEqual(CPUTicks(busy: 50, total: 1100).percent(since: CPUTicks(busy: 90, total: 1000)), 0)
        XCTAssertEqual(CPUTicks(busy: 400, total: 1100).percent(since: CPUTicks(busy: 90, total: 1000)), 100)
    }

    func testCoreLoadsWithEfficiencyCoresLast() {
        let first = [0: CPUTicks(busy: 4_532_293, total: 54_948_872), 1: CPUTicks(busy: 2_773_577, total: 54_970_288),
                     2: CPUTicks(busy: 6_707_098, total: 54_857_208), 3: CPUTicks(busy: 6_822_723, total: 54_840_146)]
        let second = [0: CPUTicks(busy: 4_532_327, total: 54_949_103), 1: CPUTicks(busy: 2_773_597, total: 54_970_520),
                      2: CPUTicks(busy: 6_707_136, total: 54_857_436), 3: CPUTicks(busy: 6_822_771, total: 54_840_375)]
        let kinds = [0: "efficiency", 1: "efficiency", 2: "performance", 3: "performance"]
        XCTAssertEqual(SystemRates.coreLoads(first, since: [:], kinds: kinds), [
            CoreLoad(percent: 12, kind: "performance"), CoreLoad(percent: 12, kind: "performance"),
            CoreLoad(percent: 8, kind: "efficiency"), CoreLoad(percent: 5, kind: "efficiency"),
        ])
        XCTAssertEqual(SystemRates.coreLoads(second, since: first, kinds: kinds), [
            CoreLoad(percent: 16, kind: "performance"), CoreLoad(percent: 20, kind: "performance"),
            CoreLoad(percent: 14, kind: "efficiency"), CoreLoad(percent: 8, kind: "efficiency"),
        ])
        XCTAssertEqual(SystemRates.coreLoads(second, since: first, kinds: [:]).map(\.percent), [14, 8, 16, 20])
    }

    func testInterfaceRates() {
        let first = ["en0": NetworkCounters(bytesIn: 282_340_201_419, bytesOut: 253_432_888_090),
                     "lo0": NetworkCounters(bytesIn: 3_077_373_027, bytesOut: 3_077_373_027),
                     "utun3": NetworkCounters(bytesIn: 9000, bytesOut: 100)]
        let second = ["en0": NetworkCounters(bytesIn: 282_344_772_887, bytesOut: 253_433_178_825),
                      "lo0": NetworkCounters(bytesIn: 3_077_443_889, bytesOut: 3_077_443_889),
                      "utun3": NetworkCounters(bytesIn: 50, bytesOut: 405),
                      "en7": NetworkCounters(bytesIn: 1_000_000, bytesOut: 1_000_000)]
        let names = ["lo0", "en9", "en0", "utun3", "en7", "lo0"]
        XCTAssertEqual(SystemRates.interfaceRates(names, second, since: first, elapsed: 3.05), [
            InterfaceRate(name: "lo0", bytesIn: 23233, bytesOut: 23233),
            InterfaceRate(name: "en0", bytesIn: 1_498_841, bytesOut: 95322),
            InterfaceRate(name: "utun3", bytesIn: 0, bytesOut: 100),
            InterfaceRate(name: "en7", bytesIn: 0, bytesOut: 0),
        ])
        for (previous, elapsed) in [([:], 3.05), (first, 0), (first, 0.1)] {
            XCTAssertEqual(SystemRates.interfaceRates(["en0"], second, since: previous, elapsed: elapsed),
                           [InterfaceRate(name: "en0", bytesIn: 0, bytesOut: 0)])
        }
    }

    func testTopProcesses() {
        func sample(_ milliseconds: Int64, _ memory: Int64) -> ProcessSample {
            ProcessSample(cpuNanoseconds: milliseconds * 1_000_000, memory: memory)
        }
        let first = [1: sample(0, 100), 10: sample(10_000, 300), 11: sample(1000, 900), 12: sample(1000, 50), 14: sample(9000, 200)]
        // 10 filled one core for two seconds; 13 is new, and 14 a new process with an old pid.
        let second = [1: sample(0, 100), 10: sample(12_000, 300), 11: sample(1000, 900), 12: sample(1500, 50),
                      13: sample(50, 100), 14: sample(30, 200)]
        var asked: [Int] = []
        func top(_ count: Int, since previous: [Int: ProcessSample], elapsed: TimeInterval) -> [ProcessUsage] {
            SystemRates.topProcesses(count, second, since: previous, elapsed: elapsed) { pid in
                asked.append(pid)
                return "p\(pid)"
            }
        }
        XCTAssertEqual(top(9, since: first, elapsed: 2), [
            ProcessUsage(pid: 10, name: "p10", cpu: 100, memory: 300),
            ProcessUsage(pid: 12, name: "p12", cpu: 25, memory: 50),
            ProcessUsage(pid: 11, name: "p11", cpu: 0, memory: 900),
            ProcessUsage(pid: 14, name: "p14", cpu: nil, memory: 200),
            ProcessUsage(pid: 1, name: "p1", cpu: 0, memory: 100),
            ProcessUsage(pid: 13, name: "p13", cpu: nil, memory: 100),
        ])
        asked = []
        XCTAssertEqual(top(2, since: [:], elapsed: 0).map(\.pid), [11, 10], "no CPU yet: by memory")
        XCTAssertEqual(asked, [11, 10])
        XCTAssertTrue(top(9, since: first, elapsed: 0.1).allSatisfy { $0.cpu == nil })
    }
}
