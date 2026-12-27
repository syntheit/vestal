#if os(Linux)
import CGtk4
import Foundation
import VestalCore

// MARK: - Background library (GL)
//
// The shader backgrounds of `theme.background` besides the aurora, in
// AuroraArea's GL context: the GLSL of Resources/shaders (embedded as
// EmbeddedShaders) renders into a texture at `theme.backgroundResolution` of
// the area's pixels, and a second pass scales it up with linear filtering
// into the area, over the self backdrop when there is one (the same vibrancy,
// tint and dither as the aurora's pass). The uniforms are VestalCore's
// (`Backgrounds.uniforms`), the same the macOS renderer takes.

/// What the area draws for a background of the library.
struct LibrarySettings: Equatable {
    var name: String
    var params: RenderBackground?
    var fps: Int
    var resolution: Double
    /// Reduced motion: one still frame.
    var still: Bool

    init?(_ theme: RenderTheme, still: Bool) {
        guard Backgrounds.isLibrary(theme.background) else { return nil }
        name = theme.background
        params = theme.backgroundParams
        fps = theme.backgroundFPS ?? Backgrounds.defaultFPS
        resolution = theme.backgroundResolution ?? Backgrounds.defaultResolution(theme.background)
        self.still = still
    }
}

final class LibraryPass {
    private var name = ""
    private var program: GLuint = 0
    private var composite: GLuint = 0
    private var framebuffer: GLuint = 0
    private var texture: GLuint = 0
    private var size = (width: 0, height: 0)
    private var time = Backgrounds.Uniforms.stillTime
    private var lastMicros = 0
    private var hour = 0.0
    private var hourMicros = -60_000_000
    private var artworkPath: String?
    private var artworkChecked: String?
    private var artworkColors: [[Float]]?
    /// The uniform values of the current parameters and hour: they change
    /// far less often than a frame.
    private var values: Backgrounds.Uniforms?
    private var valuesKey: (name: String, params: RenderBackground?, hour: Double)?
    /// Uniform locations, looked up when a program is built, not per frame.
    private var locations = Locations()

    private struct Locations {
        var resolution: GLint = -1, time: GLint = -1, p: GLint = -1
        var colours: [GLint] = []
        var backdrop: GLint = -1, bgLayer: GLint = -1, hasBackdrop: GLint = -1, tint: GLint = -1, cap: GLint = -1
    }

    /// The library's fragment shader for `name`: the shared header, the
    /// background's body and an entry point.
    static func fragment(_ name: String) -> String? {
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
    uniform vec4 tint;
    uniform float cap;
    in vec2 uv;
    out vec4 fragColor;
    void main() {
        vec4 b = texture(bgLayer, uv);
        float alpha = min(b.a, 1.0);
        vec3 rgb = min(b.rgb, vec3(alpha));
        if (hasBackdrop < 0.5) {
            fragColor = vec4(rgb, alpha);
            return;
        }
        // As the aurora's pass: the blurred desktop with the material's
        // vibrancy, `bg` at `dim`, no brighter than `cap`, the background over
        // it, a little noise.
        vec2 p = vec2(uv.x, 1.0 - uv.y);
        vec3 base = texture(backdrop, p).rgb;
        float luma = dot(base, vec3(0.2126, 0.7152, 0.0722));
        base = clamp(mix(vec3(luma), base, 1.4), 0.0, 1.0) * 0.92;
        base = mix(base, tint.rgb, tint.a);
        base *= min(1.0, cap / max(dot(base, vec3(0.2126, 0.7152, 0.0722)), 0.001));
        float noise = fract(sin(dot(gl_FragCoord.xy, vec2(12.9898, 78.233))) * 43758.5453) - 0.5;
        fragColor = vec4(rgb + (1.0 - alpha) * base + noise / 255.0, 1.0);
    }
    """

    /// Compiles `name`'s program (and the composite) when it isn't the one
    /// built. Context current.
    func prepare(header: String, name: String) -> GLFailure? {
        if name == self.name, program != 0, composite != 0 { return nil }
        releasePrograms()
        guard let fragment = Self.fragment(name) else { return GLFailure(description: "no shader for \(name)") }
        switch GLShader.program(header: header, vertex: GLShader.fullscreenVertex, fragment: fragment) {
        case .success(let p): program = p
        case .failure(let error): return error
        }
        switch GLShader.program(header: header, vertex: GLShader.fullscreenVertex, fragment: Self.compositeSource) {
        case .success(let p): composite = p
        case .failure(let error):
            releasePrograms()
            return error
        }
        self.name = name
        time = Backgrounds.Uniforms.stillTime
        lastMicros = 0
        values = nil
        func location(_ program: GLuint, _ name: String) -> GLint { epoxy_glGetUniformLocation!(program, name) }
        locations = Locations(
            resolution: location(program, "resolution"), time: location(program, "time"), p: location(program, "p"),
            colours: (0..<4).map { location(program, "c\($0)") },
            backdrop: location(composite, "backdrop"), bgLayer: location(composite, "bgLayer"),
            hasBackdrop: location(composite, "hasBackdrop"), tint: location(composite, "tint"),
            cap: location(composite, "cap"))
        return nil
    }

    private func releasePrograms() {
        if program != 0 { epoxy_glDeleteProgram!(program); program = 0 }
        if composite != 0 { epoxy_glDeleteProgram!(composite); composite = 0 }
        name = ""
    }

    /// Deletes everything. Context current.
    func destroy() {
        releasePrograms()
        releaseTarget()
    }

    private func releaseTarget() {
        if framebuffer != 0 { epoxy_glDeleteFramebuffers!(1, &framebuffer); framebuffer = 0 }
        if texture != 0 { epoxy_glDeleteTextures!(1, &texture); texture = 0 }
        size = (0, 0)
    }

    /// Draws a frame into the area's framebuffer (bound on entry): the
    /// background at reduced size, then scaled up over `backdrop` (0: none).
    /// `frozenTime`: a screenshot's moment, in seconds. Returns false when GL
    /// refuses the target.
    func draw(_ settings: LibrarySettings, vao: GLuint, width: Int, height: Int, backdrop: GLuint, tint: RGBA, cap: Double,
              frozenTime: Double?) -> Bool {
        guard program != 0, composite != 0, width > 0, height > 0 else { return false }
        let w = max(16, Int((Double(width) * settings.resolution).rounded()))
        let h = max(10, Int((Double(height) * settings.resolution).rounded()))
        guard ensureTarget(width: w, height: h) else { return false }

        var saved: GLint = 0
        epoxy_glGetIntegerv!(GLenum(GL_FRAMEBUFFER_BINDING), &saved)
        var viewport = [GLint](repeating: 0, count: 4)
        epoxy_glGetIntegerv!(GLenum(GL_VIEWPORT), &viewport)

        if settings.params?.artwork != artworkPath {
            artworkPath = settings.params?.artwork
            artworkColors = artworkPath.flatMap(ArtworkPixels.colors)
        }
        let now = g_get_monotonic_time()
        if frozenTime != nil || now - hourMicros > 10_000_000 {
            // A screenshot's hour (`--at`) is for its frame only.
            hourMicros = frozenTime == nil ? now : -60_000_000
            hour = Backgrounds.hour(of: RenderClock.now())
        }
        let values: Backgrounds.Uniforms
        if let cached = self.values, let key = valuesKey, key.name == settings.name, key.params == settings.params,
           key.hour == hour, artworkChecked == artworkPath {
            values = cached
        } else {
            values = Backgrounds.uniforms(settings.name, params: settings.params, hour: hour, artworkColors: artworkColors)
            self.values = values
            valuesKey = (settings.name, settings.params, hour)
            artworkChecked = artworkPath
        }
        if settings.still {
            time = Backgrounds.Uniforms.stillTime
        } else {
            // A pause is not time passing: the step is capped.
            let step = lastMicros == 0 ? 0 : min(Double(now - lastMicros) / 1_000_000, 0.1)
            time += step * values.timeScale
        }
        lastMicros = now

        // Pass 1: the background, at the reduced size.
        epoxy_glBindFramebuffer!(GLenum(GL_FRAMEBUFFER), framebuffer)
        epoxy_glViewport!(0, 0, GLsizei(w), GLsizei(h))
        epoxy_glClearColor!(0, 0, 0, 0)
        epoxy_glClear!(GLbitfield(GL_COLOR_BUFFER_BIT))
        epoxy_glDisable!(GLenum(GL_BLEND))
        epoxy_glUseProgram!(program)
        epoxy_glUniform2f!(locations.resolution, GLfloat(w), GLfloat(h))
        epoxy_glUniform1f!(locations.time, GLfloat(frozenTime ?? time))
        epoxy_glUniform4f!(locations.p, values.p[0], values.p[1], values.p[2], values.p[3])
        for (index, colour) in values.colors.enumerated() where index < locations.colours.count {
            epoxy_glUniform3f!(locations.colours[index], colour[0], colour[1], colour[2])
        }
        epoxy_glBindVertexArray!(vao)
        epoxy_glDrawArrays!(GLenum(GL_TRIANGLES), 0, 3)

        // Pass 2: up into the area.
        epoxy_glBindFramebuffer!(GLenum(GL_FRAMEBUFFER), GLuint(saved))
        epoxy_glViewport!(viewport[0], viewport[1], viewport[2], viewport[3])
        epoxy_glClearColor!(0, 0, 0, 0)
        epoxy_glClear!(GLbitfield(GL_COLOR_BUFFER_BIT))
        epoxy_glUseProgram!(composite)
        epoxy_glActiveTexture!(GLenum(GL_TEXTURE0))
        epoxy_glBindTexture!(GLenum(GL_TEXTURE_2D), backdrop)
        epoxy_glUniform1i!(locations.backdrop, 0)
        epoxy_glActiveTexture!(GLenum(GL_TEXTURE1))
        epoxy_glBindTexture!(GLenum(GL_TEXTURE_2D), texture)
        epoxy_glUniform1i!(locations.bgLayer, 1)
        epoxy_glUniform1f!(locations.hasBackdrop, backdrop != 0 ? 1 : 0)
        epoxy_glUniform4f!(locations.tint, GLfloat(tint.r), GLfloat(tint.g), GLfloat(tint.b), GLfloat(tint.a))
        epoxy_glUniform1f!(locations.cap, GLfloat(cap))
        epoxy_glDrawArrays!(GLenum(GL_TRIANGLES), 0, 3)
        epoxy_glBindVertexArray!(0)
        epoxy_glBindTexture!(GLenum(GL_TEXTURE_2D), 0)
        epoxy_glActiveTexture!(GLenum(GL_TEXTURE0))
        epoxy_glBindTexture!(GLenum(GL_TEXTURE_2D), 0)
        epoxy_glUseProgram!(0)
        return true
    }

    /// The texture the background renders into, `width` x `height`.
    private func ensureTarget(width: Int, height: Int) -> Bool {
        if framebuffer != 0, size.width == width, size.height == height { return true }
        releaseTarget()
        epoxy_glGenTextures!(1, &texture)
        epoxy_glBindTexture!(GLenum(GL_TEXTURE_2D), texture)
        epoxy_glTexParameteri!(GLenum(GL_TEXTURE_2D), GLenum(GL_TEXTURE_MIN_FILTER), GL_LINEAR)
        epoxy_glTexParameteri!(GLenum(GL_TEXTURE_2D), GLenum(GL_TEXTURE_MAG_FILTER), GL_LINEAR)
        epoxy_glTexParameteri!(GLenum(GL_TEXTURE_2D), GLenum(GL_TEXTURE_WRAP_S), GL_CLAMP_TO_EDGE)
        epoxy_glTexParameteri!(GLenum(GL_TEXTURE_2D), GLenum(GL_TEXTURE_WRAP_T), GL_CLAMP_TO_EDGE)
        epoxy_glTexImage2D!(GLenum(GL_TEXTURE_2D), 0, GLint(GL_RGBA8), GLsizei(width), GLsizei(height), 0,
                            GLenum(GL_RGBA), GLenum(GL_UNSIGNED_BYTE), nil)
        var saved: GLint = 0
        epoxy_glGetIntegerv!(GLenum(GL_FRAMEBUFFER_BINDING), &saved)
        epoxy_glGenFramebuffers!(1, &framebuffer)
        epoxy_glBindFramebuffer!(GLenum(GL_FRAMEBUFFER), framebuffer)
        epoxy_glFramebufferTexture2D!(GLenum(GL_FRAMEBUFFER), GLenum(GL_COLOR_ATTACHMENT0), GLenum(GL_TEXTURE_2D), texture, 0)
        let status = epoxy_glCheckFramebufferStatus!(GLenum(GL_FRAMEBUFFER))
        epoxy_glBindFramebuffer!(GLenum(GL_FRAMEBUFFER), GLuint(saved))
        epoxy_glBindTexture!(GLenum(GL_TEXTURE_2D), 0)
        guard status == GLenum(GL_FRAMEBUFFER_COMPLETE) else {
            releaseTarget()
            return false
        }
        size = (width, height)
        return true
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
