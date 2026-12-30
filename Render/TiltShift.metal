#include <metal_stdlib>
using namespace metal;

struct Uniforms {
    float focusY;      // 0 = top, 1 = bottom
    float band;        // half-height of the sharp band (fraction of height)
    float feather;     // width of the blur ramp
    float maxBlur;     // pixels
    float saturation;
    float contrast;
    float vignette;
    float angle;       // radians, tilt of the band
    float aspect;      // width / height
    float mode;        // 0 band, 1 depth, 2 hybrid
    float focusDepth;  // metres
    float depthRange;  // metres
    float hybridMix;   // 0...1
    float2 texel;      // 1 / size
};

struct VOut { float4 pos [[position]]; float2 uv; };

vertex VOut tsVertex(uint vid [[vertex_id]]) {
    float2 p = float2((vid << 1) & 2, vid & 2);          // fullscreen triangle
    VOut o;
    o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);
    o.uv = float2(p.x, 1.0 - p.y);
    return o;
}

fragment float4 tsFragment(VOut in [[stage_in]],
                           texture2d<float> tex [[texture(0)]],
                           texture2d<float> depthTex [[texture(1)]],
                           constant Uniforms &u [[buffer(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    constexpr sampler ds(filter::nearest, address::clamp_to_edge);   // 32-bit float is not filterable everywhere
    float2 uv = in.uv;

    float px = (uv.x - 0.5) * u.aspect;
    float d = abs(-px * sin(u.angle) + (uv.y - u.focusY) * cos(u.angle));
    float rb = smoothstep(u.band, u.band + u.feather, d) * u.maxBlur;

    float dc = 0.0;
    bool valid = false;
    if (u.mode > 0.5) {
        dc = depthTex.sample(ds, uv).r;
        valid = isfinite(dc) && dc > 0.05;
    }
    float r = rb;
    if (valid) {
        float rd = clamp(abs(dc - u.focusDepth) / max(u.depthRange, 0.01), 0.0, 1.0) * u.maxBlur;
        r = u.mode > 1.5 ? max(rb, rd) * (0.5 + 0.5 * u.hybridMix) : rd;
    }
    // sharp pixel: don't let much nearer (foreground) taps bleed into it
    bool guardFg = valid && r < 0.3 * u.maxBlur;

    const int N = 40;
    float3 centre = tex.sample(s, uv).rgb;
    float3 acc = centre;
    float wsum = 1.0;
    for (int i = 0; i < N; i++) {
        float rr = sqrt((float(i) + 0.5) / float(N)) * r;
        float a = float(i) * 2.39996323;
        float2 o = float2(cos(a), sin(a)) * rr * u.texel;
        if (guardFg) {
            float dt = depthTex.sample(ds, uv + o).r;
            if (isfinite(dt) && dt > 0.05 && dt < dc - 0.5 * u.depthRange) { continue; }
        }
        float3 c = tex.sample(s, uv + o).rgb;
        float k = 1.0 + dot(c, float3(0.3)) * 1.5;        // favour highlights, bokeh-ish
        acc += c * k;
        wsum += k;
    }
    float3 col = acc / wsum;

    float g = dot(col, float3(0.299, 0.587, 0.114));
    col = mix(float3(g), col, u.saturation);
    col = (col - 0.5) * u.contrast + 0.5;
    float2 v = (uv - 0.5) * float2(u.aspect, 1.0);
    col *= 1.0 - u.vignette * smoothstep(0.35, 1.0, length(v));
    return float4(clamp(col, 0.0, 1.0), 1.0);
}
