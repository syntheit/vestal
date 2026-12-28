/// The backgrounds as Metal source, for the macOS renderer: the GLSL of
/// Resources/shaders as it is, inside a struct whose members are the GLSL's
/// globals. Its functions become methods, so they read the uniforms by name.
public enum MetalSource {
    public static let vertexName = "bg_vertex"
    public static let fragmentName = "bg_fragment"

    /// The library source of background `name`, nil when it has no shader.
    public static func background(_ name: String) -> String? {
        guard let common = EmbeddedShaders.sources["common"],
              let body = EmbeddedShaders.sources[Backgrounds.shaderName(name)]
        else { return nil }
        return prelude + common + body + entry
    }

    private static let prelude = """
    #include <metal_stdlib>
    using namespace metal;

    struct Uniforms {
        float2 resolution;
        float time;
        float4 p;
        float3 c0, c1, c2, c3;
    };

    struct VOut {
        float4 position [[position]];
        float2 uv;
    };

    // Single oversized triangle covers the viewport with no vertex buffer.
    vertex VOut bg_vertex(uint vid [[vertex_id]]) {
        float2 pos = float2(
            (vid == 1) ? 3.0 : -1.0,
            (vid == 2) ? 3.0 : -1.0
        );
        VOut o;
        o.position = float4(pos, 0.0, 1.0);
        o.uv = pos * 0.5 + 0.5;
        return o;
    }

    static float glmod(float x, float y) { return x - y * floor(x / y); }

    #define vec2 float2
    #define vec3 float3
    #define vec4 float4
    #define mod glmod
    #define uniform
    #define in

    struct Background {
    // The pixel. Unlike in GL, y is down.
    vec4 gl_FragCoord;

    """

    private static let entry = """
    };

    #undef in
    #undef uniform

    fragment float4 bg_fragment(VOut in [[stage_in]], constant Uniforms &u [[buffer(0)]]) {
        Background b;
        b.gl_FragCoord = in.position;
        b.uv = in.uv;
        b.resolution = u.resolution;
        b.time = u.time;
        b.p = u.p;
        b.c0 = u.c0;
        b.c1 = u.c1;
        b.c2 = u.c2;
        b.c3 = u.c3;
        return b.background();
    }
    """
}
