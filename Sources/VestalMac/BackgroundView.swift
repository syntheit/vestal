#if os(macOS)
import AppKit
import Metal
import MetalKit
import SwiftUI
import VestalCore
import simd

// MARK: - Background library (macOS)
//
// The shader backgrounds of `theme.background` besides the aurora
// (AuroraView.swift): Metal ports of Resources/shaders, drawn into a
// PacedMTKView (below, which the aurora uses too) at
// `theme.backgroundResolution` of the screen's pixels (per background by
// default) and scaled up by the layer, `theme.backgroundFPS` times a second
// (30). It draws only while its window is on screen (the app stops it on
// hide), and with reduced motion draws one still frame. The uniforms come from
// VestalCore (`Backgrounds.uniforms`); what a background reads from a
// source arrives in the snapshot's theme.

struct BackgroundView: NSViewRepresentable {
    let theme: RenderTheme

    func makeNSView(context: Context) -> BackgroundMTKView { BackgroundMTKView() }

    func updateNSView(_ nsView: BackgroundMTKView, context: Context) {
        nsView.configure(theme)
    }

    static func dismantleNSView(_ nsView: BackgroundMTKView, coordinator: ()) {
        nsView.shutdown()
    }
}

final class BackgroundMTKView: PacedMTKView {
    private var renderer: BackgroundRenderer?

    init() {
        super.init(resolution: 0.5)
        guard device != nil else { return }
        // Never read back: the drawable can go straight to the compositor.
        framebufferOnly = true
        renderer = BackgroundRenderer(view: self)
        delegate = renderer
    }

    required init(coder: NSCoder) { fatalError() }

    func shutdown() { running = false; renderer = nil; delegate = nil }

    /// Takes the theme's background, its parameters, rate and resolution.
    func configure(_ theme: RenderTheme) {
        guard let renderer else { return }
        resolution = theme.backgroundResolution ?? Backgrounds.defaultResolution(theme.background)
        fps = theme.backgroundFPS ?? Backgrounds.defaultFPS
        let changed = renderer.configure(name: theme.background, params: theme.backgroundParams)
        // Reduced motion draws one frame: a changed picture needs another.
        if changed, window?.isVisible == true { running = true }
    }
}

// MARK: - Paced Metal view

/// An MTKView that draws `fps` times a second from a display link of its
/// own, only while `running`, into a drawable of `resolution` times the
/// screen's pixels that the layer scales up. MTKView's own loop stays
/// paused: it wakes a display link thread at the display's full rate
/// whatever `preferredFramesPerSecond` asks, and `autoResizeDrawable`
/// would size the drawable to the full screen again on every layout.
class PacedMTKView: MTKView {
    /// Frames a second.
    var fps = Backgrounds.defaultFPS {
        didSet { if fps != oldValue { link?.preferredFrameRateRange = Self.range(fps) } }
    }
    /// The share of the screen's pixels the drawable has.
    var resolution: Double {
        didSet { if resolution != oldValue { updateDrawableSize() } }
    }
    /// Draws while true: the app sets it when the window shows and hides,
    /// and a view made while the window is hidden (a reload) starts false.
    /// A still frame (reduced motion) clears it once drawn.
    var running = false {
        didSet { if running != oldValue { updateLink() } }
    }
    private var link: CADisplayLink?

    init(resolution: Double) {
        self.resolution = resolution
        guard let dev = MTLCreateSystemDefaultDevice() else {
            super.init(frame: .zero, device: nil)
            return
        }
        super.init(frame: .zero, device: dev)
        wantsLayer = true
        layer?.isOpaque = false
        (layer as? CAMetalLayer)?.isOpaque = false
        colorPixelFormat = .bgra8Unorm
        clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        // Drawn only through `draw()`, from the link below.
        isPaused = true
        enableSetNeedsDisplay = false
        // The drawable is sized by hand, below.
        autoResizeDrawable = false
    }

    required init(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        running = window?.isVisible ?? false
        updateLink()
        updateDrawableSize()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableSize()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    /// A link exists only while drawing, in a window: it holds the view, so
    /// it goes when the view stops or leaves its window.
    private func updateLink() {
        guard running, window != nil, device != nil else {
            link?.invalidate()
            link = nil
            return
        }
        guard link == nil else { return }
        let link = displayLink(target: self, selector: #selector(step(_:)))
        link.preferredFrameRateRange = Self.range(fps)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func step(_ link: CADisplayLink) { draw() }

    private static func range(_ fps: Int) -> CAFrameRateRange {
        let rate = Float(fps)
        return CAFrameRateRange(minimum: rate, maximum: rate, preferred: rate)
    }

    private func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let width = max(16, (bounds.width * scale * resolution).rounded())
        let height = max(10, (bounds.height * scale * resolution).rounded())
        if drawableSize.width != width || drawableSize.height != height {
            drawableSize = CGSize(width: width, height: height)
        }
    }
}

// MARK: - Pipeline

/// One background's Metal pipeline and the uniforms it takes, shared by the
/// live view and the offscreen screenshot.
final class BackgroundPipeline {
    struct Uniforms {
        var resolution: SIMD2<Float>
        var time: Float
        var _pad: Float = 0
        var p: SIMD4<Float>
        var c0: SIMD4<Float>
        var c1: SIMD4<Float>
        var c2: SIMD4<Float>
        var c3: SIMD4<Float>
    }

    let state: MTLRenderPipelineState

    init?(device: MTLDevice, name: String, pixelFormat: MTLPixelFormat) {
        guard let source = BackgroundShaders.source(name) else { return nil }
        let lib: MTLLibrary
        do {
            lib = try device.makeLibrary(source: source, options: nil)
        } catch {
            NSLog("%@", "[vestal] background \(name): \(error)")
            return nil
        }
        guard let vfn = lib.makeFunction(name: BackgroundShaders.vertexName),
              let ffn = lib.makeFunction(name: BackgroundShaders.fragmentName)
        else { return nil }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vfn
        desc.fragmentFunction = ffn
        desc.colorAttachments[0].pixelFormat = pixelFormat
        guard let state = try? device.makeRenderPipelineState(descriptor: desc) else { return nil }
        self.state = state
    }

    static func uniforms(size: SIMD2<Float>, time: Float, _ u: Backgrounds.Uniforms) -> Uniforms {
        func colour(_ i: Int) -> SIMD4<Float> { SIMD4(u.colors[i][0], u.colors[i][1], u.colors[i][2], 0) }
        return Uniforms(resolution: size, time: time, p: SIMD4(u.p[0], u.p[1], u.p[2], u.p[3]),
                        c0: colour(0), c1: colour(1), c2: colour(2), c3: colour(3))
    }

    func encode(_ enc: MTLRenderCommandEncoder, _ uniforms: Uniforms) {
        var u = uniforms
        enc.setRenderPipelineState(state)
        enc.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    }
}

// MARK: - Live renderer

final class BackgroundRenderer: NSObject, MTKViewDelegate {
    private let queue: MTLCommandQueue
    private let device: MTLDevice
    private var pipeline: BackgroundPipeline?
    private var name = ""
    private var params: RenderBackground?
    private var artworkColors: [[Float]]?
    private var artworkPath: String?
    private var time = Backgrounds.Uniforms.stillTime
    private var last: CFTimeInterval = 0
    private var hour = 0.0
    private var hourAt: CFTimeInterval = -1000
    private var viewSize = SIMD2<Float>(0, 0)
    /// The uniform values of the current parameters and hour, which change
    /// far less often than a frame.
    private var values: Backgrounds.Uniforms?

    init?(view: MTKView) {
        guard let dev = view.device, let q = dev.makeCommandQueue() else { return nil }
        device = dev
        queue = q
        super.init()
        motionObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.reducedMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        }
    }

    deinit {
        if let motionObserver { NSWorkspace.shared.notificationCenter.removeObserver(motionObserver) }
    }

    /// Whether the system asks for less motion, read when the setting
    /// changes (a read per frame goes through the accessibility daemon's
    /// preferences).
    private var reducedMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    private var motionObserver: NSObjectProtocol?

    /// True when something changed that a still frame must show.
    func configure(name: String, params: RenderBackground?) -> Bool {
        var changed = false
        if name != self.name {
            self.name = name
            pipeline = BackgroundPipeline(device: device, name: name, pixelFormat: .bgra8Unorm)
            changed = true
            values = nil
        }
        if params != self.params {
            self.params = params
            changed = true
            values = nil
            if params?.artwork != artworkPath {
                artworkPath = params?.artwork
                artworkColors = artworkPath.flatMap(ArtworkColors.extract)
            }
        }
        return changed
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        viewSize = SIMD2(Float(size.width), Float(size.height))
    }

    func draw(in view: MTKView) {
        // The drawable is sized by hand, which not every change reports.
        viewSize = SIMD2(Float(view.drawableSize.width), Float(view.drawableSize.height))
        guard let pipeline, viewSize.x > 0,
              let cmd = queue.makeCommandBuffer(),
              let rpd = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let enc = cmd.makeRenderCommandEncoder(descriptor: rpd)
        else { return }

        let now = CACurrentMediaTime()
        let still = reducedMotion
        let values = currentValues(now)
        if !still {
            // A pause is not time passing: the step is capped.
            time += min(max(now - last, 0), 0.1) * values.timeScale
        } else {
            time = Backgrounds.Uniforms.stillTime
        }
        last = now

        pipeline.encode(enc, BackgroundPipeline.uniforms(size: viewSize, time: Float(time), values))
        enc.endEncoding()
        cmd.present(drawable)
        cmd.commit()
        // With reduced motion, the one frame is drawn: stop until the
        // window is shown again or the parameters change.
        if still { (view as? PacedMTKView)?.running = false }
    }

    /// The uniform values, worked out again when the parameters changed or
    /// (the sky reads it) the hour was read again, every ten seconds.
    private func currentValues(_ now: CFTimeInterval) -> Backgrounds.Uniforms {
        if now - hourAt > 10 {
            hourAt = now
            hour = Backgrounds.hour(of: Date())
            if name == "sky" { values = nil }
        }
        if let values { return values }
        let fresh = Backgrounds.uniforms(name, params: params, hour: hour, artworkColors: artworkColors)
        values = fresh
        return fresh
    }
}

// MARK: - Artwork colors

enum ArtworkColors {
    /// The four colors of a picture, a quadrant each (top left, top right,
    /// bottom right, bottom left), tuned for text on top. Nil when the file
    /// is not a picture or it is too large.
    static func extract(_ path: String) -> [[Float]]? {
        guard ImageFiles.size(path)?.isTooLarge != true,
              let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: 8,
                  kCGImageSourceCreateThumbnailWithTransform: true,
              ] as CFDictionary)
        else { return nil }
        let width = 8, height = 8
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        // CGContext rows run bottom to top in memory only when flipped; here
        // row 0 is the top of the picture.
        return Backgrounds.artworkColors(rgba: pixels, width: width, height: height)
    }
}

// MARK: - Offscreen (vestal screenshot)

enum BackgroundOffscreen {
    /// The background `theme` names, drawn at `width` x `height` pixels at
    /// `time` seconds. Nil for a background the library doesn't have, or
    /// when Metal isn't available.
    static func image(_ theme: RenderTheme, width: Int, height: Int, time: Double, hour: Double) -> CGImage? {
        if theme.background == "aurora" { return aurora(width: width, height: height, time: time) }
        guard Backgrounds.isLibrary(theme.background), width > 0, height > 0,
              let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let pipeline = BackgroundPipeline(device: device, name: theme.background, pixelFormat: .bgra8Unorm)
        else { return nil }
        let colours = theme.backgroundParams?.artwork.flatMap(ArtworkColors.extract)
        let values = Backgrounds.uniforms(theme.background, params: theme.backgroundParams, hour: hour, artworkColors: colours)
        return draw(device: device, queue: queue, width: width, height: height) { enc in
            pipeline.encode(enc, BackgroundPipeline.uniforms(size: SIMD2(Float(width), Float(height)), time: Float(time), values))
        }
    }

    /// The aurora (AuroraView.swift) at `time` seconds, premultiplied, for
    /// the screenshot to lay over the palette's `bg`.
    static func aurora(width: Int, height: Int, time: Double) -> CGImage? {
        guard width > 0, height > 0, let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let pipeline = AuroraRenderer.makePipeline(device: device, pixelFormat: .bgra8Unorm)
        else { return nil }
        return draw(device: device, queue: queue, width: width, height: height) { enc in
            var u = AuroraUniforms(resolution: SIMD2(Float(width), Float(height)), time: Float(time))
            enc.setRenderPipelineState(pipeline)
            enc.setFragmentBytes(&u, length: MemoryLayout<AuroraUniforms>.stride, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
    }

    /// Clears a texture to transparent, lets `encode` draw into it and reads it back.
    private static func draw(device: MTLDevice, queue: MTLCommandQueue, width: Int, height: Int,
                             encode: (MTLRenderCommandEncoder) -> Void) -> CGImage? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: desc) else { return nil }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.colorAttachments[0].storeAction = .store
        guard let cmd = queue.makeCommandBuffer(), let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        encode(enc)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        texture.getBytes(&bytes, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        let info = CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue))
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info, provider: provider, decode: nil,
                       shouldInterpolate: true, intent: .defaultIntent)
    }
}
#endif
