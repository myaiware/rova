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
    // Atlas texel of a glyph, the position inside the quad of a line.
    float2 texel;
    half4 color;
    uint flags [[flat]];
    // Size, inset and half width of a line in pixels.
    float4 line [[flat]];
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
        out.texel = corner * q.rect.zw;
        out.line = float4(q.rect.zw, float(q.uv.x) / 64.0, float(q.uv.y) / 128.0);
    } else {
        out.texel = float2(q.uv.xy) + corner * float2(q.uv.zw);
        out.line = float4(0.0);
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
    float inset = in.line.z;
    float2 a = float2(inset, in.flags == 2u ? inset : in.line.y - inset);
    float2 b = float2(in.line.x - inset, in.flags == 2u ? in.line.y - inset : inset);
    float2 ab = b - a;
    float t = clamp(dot(in.texel - a, ab) / max(dot(ab, ab), 1e-4), 0.0, 1.0);
    float d = distance(in.texel, a + t * ab);
    half coverage = half(saturate(in.line.w + 0.5 - d));
    return half4(in.color.rgb, in.color.a * coverage);
}
