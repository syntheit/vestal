#if os(macOS)
import AppKit
import MetalKit
import QuartzCore
import VestalCore

// MARK: - Headless background benchmark (`vestal bench-background`)
//
// Draws a background with no window, through the MTKView the dashboard uses.
// Named backgrounds (or `all`) are drawn for N seconds at a frame rate, and
// the process CPU time per second is printed; `burst <name>` draws one 3000
// times back to back and prints the time per draw.

public enum BackgroundBench {
    public static func run(_ arguments: [String]) -> Int32 {
        var names: [String] = []
        var seconds = 10.0
        var fps = Backgrounds.defaultFPS
        var width = 3024, height = 1964
        var scale: Double?
        var i = 0
        while i < arguments.count {
            let a = arguments[i]
            func next() -> String? { i += 1; return i < arguments.count ? arguments[i] : nil }
            switch a {
            case "--seconds": seconds = Double(next() ?? "") ?? seconds
            case "--fps": fps = Int(next() ?? "") ?? fps
            case "--scale": scale = Double(next() ?? "")
            case "--size":
                let parts = (next() ?? "").split(separator: "x").compactMap { Int($0) }
                if parts.count == 2 { width = parts[0]; height = parts[1] }
            default: names.append(a)
            }
            i += 1
        }
        if names.first == "burst" { burst(names.count > 1 ? names[1] : "mesh", 3000); return 0 }
        if names.isEmpty || names == ["all"] { names = ["aurora"] + Backgrounds.library }
        for name in names {
            let r = scale ?? (name == "aurora" ? 1 : Backgrounds.defaultResolution(name))
            let w = max(16, Int((Double(width) * r).rounded())), h = max(10, Int((Double(height) * r).rounded()))
            let view = makeView(name, w, h)
            let cpu = pace(seconds, fps) { view.draw() }
            let pct = cpu.reduce(0, +) / Double(max(cpu.count, 1)) * 100
            let list = cpu.map { String(format: "%.1f", $0 * 100) }.joined(separator: " ")
            print("\(name) \(w)x\(h) @\(fps)fps: " + String(format: "%.2f%% CPU", pct) + "  [\(list)]")
        }
        return 0
    }

    private static func cpuSeconds() -> Double {
        var u = rusage()
        getrusage(RUSAGE_SELF, &u)
        func s(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return s(u.ru_utime) + s(u.ru_stime)
    }

    /// Calls `frame` `fps` times a second for `seconds`, on the main run
    /// loop, and returns the CPU share of each second.
    private static func pace(_ seconds: Double, _ fps: Int, _ frame: @escaping () -> Void) -> [Double] {
        var out: [Double] = []
        var last = cpuSeconds()
        var lastWall = CACurrentMediaTime()
        let start = lastWall
        let timer = Timer(timeInterval: 1.0 / Double(fps), repeats: true) { _ in
            frame()
            let now = CACurrentMediaTime()
            if now - lastWall >= 1 {
                let c = cpuSeconds()
                out.append((c - last) / (now - lastWall))
                last = c; lastWall = now
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        while CACurrentMediaTime() - start < seconds + 0.2 {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
        }
        timer.invalidate()
        return out
    }

    /// The dashboard's view for a background, with a drawable of `w` x `h`.
    private static func makeView(_ name: String, _ w: Int, _ h: Int) -> MTKView {
        _ = NSApplication.shared
        let view: MTKView
        if name == "aurora" {
            view = AuroraMTKView()
        } else {
            let background = BackgroundMTKView()
            background.configure(RenderTheme(background: name))
            view = background
        }
        view.frame = CGRect(x: 0, y: 0, width: Double(w) / 2, height: Double(h) / 2)
        view.drawableSize = CGSize(width: w, height: h)
        return view
    }

    /// Back-to-back draws: CPU and wall milliseconds per draw.
    private static func burst(_ name: String, _ count: Int) {
        let view = makeView(name, 756, 491)
        for _ in 0..<20 { view.draw() }
        let c0 = cpuSeconds(), w0 = CACurrentMediaTime()
        for _ in 0..<count { view.draw() }
        let c = cpuSeconds() - c0, w = CACurrentMediaTime() - w0
        print("burst \(name): cpu \(c / Double(count) * 1000) ms/draw, wall \(w / Double(count) * 1000) ms/draw")
    }
}
#endif
