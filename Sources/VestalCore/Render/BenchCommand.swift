import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - vestal bench-tick (hidden)
//
//   vestal bench-tick --data <dir> [--ticks <n>] [--config <path>] [--view <name>] [--at <time>]
//
// The CPU time of what the engine does for a shown dashboard, nothing drawn:
// render everything (a show), render the next second (a tick), diff it into a
// patch, and encode the model. It runs off the main thread, as the engine does,
// and counts that thread's CPU only.

public enum BenchCommand {
    public typealias Output = ConfigCommands.Output

    static let usage = "usage: vestal bench-tick --data <dir> [--ticks <n>] [--config <path>] [--view <name>] [--at <time>]"

    public static func run(_ arguments: [String], platform: SourcePlatform) -> Output {
        func fail(_ message: String) -> Output { Output(status: 2, stderr: "vestal bench-tick: \(message)\n\(usage)\n") }
        var rest = arguments, ticks = 300
        if let i = rest.firstIndex(of: "--ticks") {
            guard i + 1 < rest.count, let n = Int(rest[i + 1]), n > 0 else { return fail("--ticks takes a count") }
            ticks = n
            rest.removeSubrange(i...(i + 1))
        }
        let options: RenderCommands.Options
        switch RenderCommands.parse(rest) {
        case .failure(let error): return fail(error.description)
        case .success(let parsed): options = parsed
        }
        guard case .fixtures = options.mode else { return fail("give the fixtures with --data") }
        let prepared: RenderCommands.Prepared
        switch RenderCommands.prepare(options, local: true, platform: platform,
                                      client: { _, _ in throw SourceError("not asked") }) {
        case .failure(let failure): return failure.output
        case .success(let p): prepared = p
        }
        guard let session = prepared.session, let data = prepared.data else { return fail("nothing to render") }

        let steps = SourceCommands.blocking { [ticks] in
            measure(session, data, from: prepared.snapshot, at: prepared.now, ticks: ticks)
        }
        let lines = steps.map { step, seconds in
            let sorted = seconds.sorted().map { $0 * 1000 }
            return step + String(format: " %.3f ms, lowest %.3f\n", sorted[ticks / 2], sorted[0])
        }
        return Output(status: 0, stdout: "CPU time of each step, the median of \(ticks):\n" + lines.joined())
    }

    private static func measure(_ session: RenderSession, _ data: RenderData, from first: RenderSnapshot, at now: Date,
                                ticks: Int) -> [(String, [Double])] {
        var render: [Double] = [], tick: [Double] = [], patch: [Double] = [], encode: [Double] = []
        var previous = first
        for _ in 1...ticks { render.append(cpuSeconds { previous = session.render(data: data, now: now) }) }
        for second in 1...ticks {
            var next = previous
            tick.append(cpuSeconds {
                next = session.render(data: data, now: now.addingTimeInterval(Double(second)), changed: [], tick: true)
            })
            patch.append(cpuSeconds { previous = RenderEngine.patch(from: previous, to: next).0 })
            encode.append(cpuSeconds { _ = RenderCommands.jsonText(previous) })
        }
        return [("render", render), ("tick", tick), ("patch", patch), ("encode", encode)]
    }

    private static func cpuSeconds(_ body: () -> Void) -> Double {
        func now() -> Double {
            var t = timespec()
            clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t)
            return Double(t.tv_sec) + Double(t.tv_nsec) / 1e9
        }
        let start = now()
        body()
        return now() - start
    }
}
