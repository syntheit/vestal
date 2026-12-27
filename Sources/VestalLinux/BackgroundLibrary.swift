#if os(Linux)
import CGtk4
import Foundation
import VestalCore

// MARK: - Backgrounds (GL)
//
// The shaders of `theme.background`, the aurora included, in
// BackgroundArea's GL context: the GLSL of Resources/shaders (embedded as
// EmbeddedShaders) renders into a texture at `theme.backgroundResolution` of
// the area's pixels, and a second pass scales it up with linear filtering
// into the area, over the self-blurred desktop when there is one. The
// uniforms are VestalCore's (`Backgrounds.uniforms`), the same the macOS
// renderer takes.

/// The shader background the area draws, from the theme.
struct BackgroundSettings: Equatable {
    let name: String
    let params: RenderBackground?
    /// The playing track's colors (`artmesh`).
    let artworkColors: [[Float]]?
    let fps: Int
    let resolution: Double
    /// Reduced motion: one still frame.
    var still: Bool

    /// Nil for `blur` and `none`.
    init?(_ theme: RenderTheme, still: Bool) {
        guard theme.background == "aurora" || Backgrounds.isLibrary(theme.background) else { return nil }
        name = theme.background
        params = theme.backgroundParams
        artworkColors = params?.artwork.flatMap(ArtworkPixels.colors)
        fps = theme.backgroundFPS ?? Backgrounds.defaultFPS
        resolution = theme.backgroundResolution ?? Backgrounds.defaultResolution(theme.background)
        self.still = still
    }

    /// Frames a second; nil for one still frame.
    var movingFPS: Int? { still ? nil : fps }
}

final class BackgroundPass {
    private var name = ""
    private var program: GLuint = 0
    private var compositeProgram: GLuint = 0
    /// What the background renders into, at the reduced size.
    private var target: GLTarget?
    /// The background's clock: it counts the time shown.
    private var time = Backgrounds.Uniforms.stillTime
    private var lastMicros = 0
    /// The uniforms of the settings drawn last, and when they were made: the
    /// hour of `sky` moves on.
    private var values = Backgrounds.uniforms("", params: nil, hour: 0)
    private var valuesSettings: BackgroundSettings?
    private var valuesMicros = 0

    /// The fragment shader of background `name`: the shared header, the
    /// background's body and an entry point.
    private static func fragment(_ name: String) -> String? {
        guard let common = EmbeddedShaders.sources["common"], let body = EmbeddedShaders.sources[Backgrounds.shaderName(name)] else {
            return nil
        }
        return common + "\n" + body + "\nout vec4 fragColor;\nvoid main() { fragColor = background(); }\n"
    }

    /// Scales the reduced texture up into the area, over the backdrop.
    private static let compositeSource = """
    uniform sampler2D backdrop;
    uniform sampler2D bgLayer;
    uniform float hasBackdrop;
    uniform float hasLayer;
    uniform vec4 tint;
    uniform float cap;
    in vec2 uv;
    out vec4 fragColor;
    void main() {
        vec4 b = texture(bgLayer, uv) * hasLayer;
        // Premultiplied alpha: no channel above alpha.
        float alpha = min(b.a, 1.0);
        vec3 rgb = min(b.rgb, vec3(alpha));
        if (hasBackdrop < 0.5) {
            fragColor = vec4(rgb, alpha);
            return;
        }
        // The blurred desktop (its rows start at the top) with the macOS
        // material's vibrancy: 40 % more saturated and 8 % darker. Then `bg`
        // at `dim`, no brighter than `cap`, the background over it, and half
        // a level of noise against banding in the smooth gradients.
        vec3 base = texture(backdrop, vec2(uv.x, 1.0 - uv.y)).rgb;
        float luma = dot(base, vec3(0.2126, 0.7152, 0.0722));
        base = clamp(mix(vec3(luma), base, 1.4), 0.0, 1.0) * 0.92;
        base = mix(base, tint.rgb, tint.a);
        base *= min(1.0, cap / max(dot(base, vec3(0.2126, 0.7152, 0.0722)), 0.001));
        float noise = fract(sin(dot(gl_FragCoord.xy, vec2(12.9898, 78.233))) * 43758.5453) - 0.5;
        fragColor = vec4(rgb + (1.0 - alpha) * base + noise / 255.0, 1.0);
    }
    """

    /// Compiles the composite. Context current, as for all below.
    func prepare(header: String) -> GLFailure? {
        switch GLShader.program(header: header, vertex: GLShader.fullscreenVertex, fragment: Self.compositeSource) {
        case .success(let p): compositeProgram = p
        case .failure(let error): return error
        }
        return nil
    }

    /// Compiles the program of `name` when it isn't the one built.
    func prepare(header: String, name: String) -> GLFailure? {
        if name == self.name, program != 0 { return nil }
        if program != 0 { epoxy_glDeleteProgram!(program); program = 0 }
        guard let fragment = Self.fragment(name) else { return GLFailure(description: "no shader for \(name)") }
        switch GLShader.program(header: header, vertex: GLShader.fullscreenVertex, fragment: fragment) {
        case .success(let p): program = p
        case .failure(let error): return error
        }
        self.name = name
        time = Backgrounds.Uniforms.stillTime
        return nil
    }

    /// Deletes everything.
    func destroy() {
        for p in [program, compositeProgram] where p != 0 { epoxy_glDeleteProgram!(p) }
        program = 0; compositeProgram = 0
        target?.delete()
        target = nil
    }

    /// The clock stops until the next frame.
    func pause() { lastMicros = 0 }

    /// Draws a frame of the background at the reduced size. Leaves its own
    /// framebuffer and viewport bound. `width` and `height`: the area's
    /// pixels. `frozenTime`: a screenshot's moment, in seconds.
    func draw(_ settings: BackgroundSettings, header: String, width: Int, height: Int, frozenTime: Double?) -> GLFailure? {
        if let error = prepare(header: header, name: settings.name) { return error }
        let w = max(16, Int((Double(width) * settings.resolution).rounded()))
        let h = max(10, Int((Double(height) * settings.resolution).rounded()))
        if target?.width != w || target?.height != h {
            target?.delete()
            target = GLTarget(width: w, height: h)
        }
        guard let target else { return GLFailure(description: "no render target") }

        let now = g_get_monotonic_time()
        if settings != valuesSettings || frozenTime != nil || now - valuesMicros > 10_000_000 {
            values = Backgrounds.uniforms(settings.name, params: settings.params, hour: Backgrounds.hour(of: RenderClock.now()),
                                          artworkColors: settings.artworkColors)
            valuesSettings = settings
            // A screenshot's hour (`--at`) is for its frame only.
            valuesMicros = frozenTime == nil ? now : 0
        }
        if frozenTime == nil {
            if lastMicros != 0 { time += Double(now - lastMicros) / 1_000_000 * values.timeScale }
            lastMicros = now
        }

        func uniform(_ name: String) -> GLint { GLShader.location(program, name) }
        target.bind()
        epoxy_glUseProgram!(program)
        epoxy_glUniform2f!(uniform("resolution"), GLfloat(w), GLfloat(h))
        epoxy_glUniform1f!(uniform("time"), GLfloat(frozenTime ?? (settings.still ? Backgrounds.Uniforms.stillTime : time)))
        epoxy_glUniform4f!(uniform("p"), values.p[0], values.p[1], values.p[2], values.p[3])
        for (index, color) in values.colors.enumerated() {
            epoxy_glUniform3f!(uniform("c\(index)"), color[0], color[1], color[2])
        }
        epoxy_glDrawArrays!(GLenum(GL_TRIANGLES), 0, 3)
        return nil
    }

    /// Draws into the bound framebuffer, all of it: the background's last
    /// frame if `background`, over the texture `backdrop` (0: none).
    func composite(background: Bool, over backdrop: GLuint, tint: RGBA, cap: Double) {
        func uniform(_ name: String) -> GLint { GLShader.location(compositeProgram, name) }
        epoxy_glUseProgram!(compositeProgram)
        for (unit, name, texture) in [(0, "backdrop", backdrop), (1, "bgLayer", target?.texture ?? 0)] {
            epoxy_glActiveTexture!(GLenum(GL_TEXTURE0 + Int32(unit)))
            epoxy_glBindTexture!(GLenum(GL_TEXTURE_2D), texture)
            epoxy_glUniform1i!(uniform(name), GLint(unit))
        }
        epoxy_glUniform1f!(uniform("hasBackdrop"), backdrop != 0 ? 1 : 0)
        epoxy_glUniform1f!(uniform("hasLayer"), background ? 1 : 0)
        epoxy_glUniform4f!(uniform("tint"), GLfloat(tint.r), GLfloat(tint.g), GLfloat(tint.b), GLfloat(tint.a))
        epoxy_glUniform1f!(uniform("cap"), GLfloat(cap))
        epoxy_glDrawArrays!(GLenum(GL_TRIANGLES), 0, 3)
    }
}

// MARK: - Artwork colors

enum ArtworkPixels {
    /// The four colors of a picture (VestalCore tunes them), scaled down to
    /// 8x8. Nil when gdk-pixbuf can't read the file or it is too large.
    static func colors(_ path: String) -> [[Float]]? {
        let side = 8
        guard let size = TextureFiles.size(path), !size.isTooLarge,
              let pixbuf = gdk_pixbuf_new_from_file_at_scale(path, gint(side), gint(side), 0, nil) else { return nil }
        defer { g_object_unref(UnsafeMutableRawPointer(pixbuf)) }
        let pixels = gdk_pixbuf_read_pixels(pixbuf)!
        let row = Int(gdk_pixbuf_get_rowstride(pixbuf)), channels = Int(gdk_pixbuf_get_n_channels(pixbuf))
        var sample: [UInt8] = []
        for y in 0..<side {
            for x in 0..<side {
                let pixel = pixels + y * row + x * channels
                sample += [pixel[0], pixel[1], pixel[2], channels == 4 ? pixel[3] : 255]
            }
        }
        return Backgrounds.artworkColors(rgba: sample, width: side, height: side)
    }
}
#endif
