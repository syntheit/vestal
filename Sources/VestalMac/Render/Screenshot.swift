#if os(macOS)
import AppKit
import SwiftUI
import VestalCore

// MARK: - vestal screenshot (macOS)
//
// Draws the model with the SwiftUI views the app uses, offscreen
// (ImageRenderer): no window, no NSApplication and no screen-recording
// permission. The desktop blur can't be captured, so the picture is over the
// palette's `bg` or transparent; the aurora and a background of the library
// are drawn.

public enum MacScreenshot {
    /// The `ScreenshotCommand.Renderer`: the size is the main screen's in
    /// points unless given, the scale 2. Call on the main thread.
    public static func draw(_ snapshot: RenderSnapshot, _ options: ScreenshotCommand.Options) throws -> ScreenshotCommand.Drawing {
        try MainActor.assumeIsolated { try render(snapshot, options) }
    }

    @MainActor
    private static func render(_ snapshot: RenderSnapshot, _ options: ScreenshotCommand.Options) throws -> ScreenshotCommand.Drawing {
        let size = options.size.map { CGSize(width: $0.0, height: $0.1) }
            ?? NSScreen.screens.first?.frame.size ?? CGSize(width: 1512, height: 982)
        let scale = CGFloat(options.scale ?? 2)
        // ImageRenderer allocates the bitmap. `run` has checked a given size, not the screen's.
        guard max(size.width, size.height) * scale <= ScreenshotCommand.maxPixels else {
            throw ScreenshotCommand.Failure("the screen at this --scale has more than \(Int(ScreenshotCommand.maxPixels)) pixels a side", status: 2)
        }
        // Drawn clock faces show the moment asked for.
        if let at = options.render.at { RenderClock.override = at }
        let store = RenderStore { _ in }
        store.apply(snapshot)

        let collector = FrameCollector()
        let library = try options.png == nil || options.transparent ? nil
            : libraryBackground(store.background, size: size, scale: scale, options)
        let content = RenderStageView(store: store)
            .environment(\.renderFrames, collector)
            .frame(width: size.width, height: size.height)
            .background {
                if let library {
                    Image(decorative: library, scale: 1)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: size.width, height: size.height)
                }
            }
            .background(options.transparent ? Color.clear : store.style.rgba("bg").withAlpha(1).color)
            .environment(\.colorScheme, .dark)

        let renderer = ImageRenderer(content: content)
        renderer.scale = scale
        renderer.isOpaque = !options.transparent
        renderer.proposedSize = ProposedViewSize(size)
        guard let image = renderer.cgImage else { throw ScreenshotCommand.Failure("could not render") }
        if let path = options.png {
            let rep = NSBitmapImageRep(cgImage: image)
            rep.size = size
            guard let png = rep.representation(using: .png, properties: [:]) else {
                throw ScreenshotCommand.Failure("could not encode \(path)")
            }
            try png.write(to: URL(fileURLWithPath: path))
        }
        return ScreenshotCommand.Drawing(width: Double(size.width), height: Double(size.height), scale: Double(scale),
                                         frames: collector.frames(of: store, window: CGRect(origin: .zero, size: size)))
    }

    /// The aurora or a background of the library, drawn with Metal at its
    /// own resolution. Nil for the others, which are no picture.
    @MainActor
    private static func libraryBackground(_ theme: RenderTheme, size: CGSize, scale: CGFloat,
                                          _ options: ScreenshotCommand.Options) throws -> CGImage? {
        let aurora = theme.background == "aurora"
        guard aurora || Backgrounds.isLibrary(theme.background) else { return nil }
        let resolution = CGFloat(aurora ? 1 : theme.backgroundResolution ?? Backgrounds.defaultResolution(theme.background))
        guard let image = BackgroundOffscreen.image(theme, width: max(16, Int((size.width * scale * resolution).rounded())),
                                                    height: max(10, Int((size.height * scale * resolution).rounded())),
                                                    time: options.backgroundTime,
                                                    hour: Backgrounds.hour(of: options.render.at ?? Date())) else {
            throw ScreenshotCommand.Failure("could not draw the background \(theme.background): no Metal device, or its shader failed; "
                + "--background transparent leaves it out")
        }
        return image
    }
}
#endif
