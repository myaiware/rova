#include <metal_stdlib>
using namespace metal;

// Mirrors src/render/gpu_types.hpp; keep both in sync.
struct GpuQuad {
    float4 rect;
    ushort4 uv;
    uint color;
    uint flags;
};

struct GpuUniforms {
    float2 viewport;
    float2 atlas_size;
};

struct VertexOut {
    float4 position [[position]];
    // Atlas texel of a glyph.
    float2 texel;
    half4 color;
    uint flags [[flat]];
    // Pixels across and along a line from its start; apart from texel, so glyphs never interpolate it (0.04 ms a frame).
    float2 stroke;
    // Length and half width of a line in pixels.
    float2 line [[flat]];
};

vertex VertexOut grid_vs(uint vid [[vertex_id]],
                         uint iid [[instance_id]],
                         const device GpuQuad* quads [[buffer(0)]],
                         constant GpuUniforms& uniforms [[buffer(1)]]) {
    GpuQuad q = quads[iid];
    float2 corner = float2(float(vid & 1u), float(vid >> 1u));
    float2 p = q.rect.xy + corner * q.rect.zw;

    VertexOut out;
    out.position = float4(p.x / uniforms.viewport.x * 2.0 - 1.0,
                          1.0 - p.y / uniforms.viewport.y * 2.0,
                          0.0, 1.0);
    if (q.flags >= 2u) {
        float inset = float(q.uv.x) / 64.0;
        float2 a = float2(inset, q.flags == 2u ? inset : q.rect.w - inset);
        float2 b = float2(q.rect.z - inset, q.flags == 2u ? q.rect.w - inset : inset);
        float length_px = length(b - a);
        float2 along = length_px > 1e-3 ? (b - a) / length_px : float2(1.0, 0.0);
        float2 to = corner * q.rect.zw - a;
        out.texel = float2(0.0);
        out.stroke = float2(along.x * to.y - along.y * to.x, dot(along, to));
        out.line = float2(length_px, float(q.uv.y) / 128.0);
    } else {
        out.texel = float2(q.uv.xy) + corner * float2(q.uv.zw);
        out.stroke = float2(0.0);
        out.line = float2(0.0);
    }
    out.color = unpack_unorm4x8_to_half(q.color);
    out.flags = q.flags;
    return out;
}

fragment half4 grid_fs(VertexOut in [[stage_in]],
                       texture2d<half, access::read> atlas [[texture(0)]]) {
    if (in.flags == 0u) {
        return in.color;
    }
    if (in.flags == 1u) {
        half coverage = atlas.read(uint2(in.texel)).r;
        return half4(in.color.rgb, in.color.a * coverage);
    }
    float beyond = max(max(-in.stroke.y, in.stroke.y - in.line.x), 0.0);
    half coverage = half(saturate(in.line.y + 0.5 - length(float2(in.stroke.x, beyond))));
    return half4(in.color.rgb, in.color.a * coverage);
}
