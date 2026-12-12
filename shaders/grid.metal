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
    float2 texel;
    half4 color;
    uint flags [[flat]];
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
    out.texel = float2(q.uv.xy) + corner * float2(q.uv.zw);
    out.color = unpack_unorm4x8_to_half(q.color);
    out.flags = q.flags;
    return out;
}

fragment half4 grid_fs(VertexOut in [[stage_in]],
                       texture2d<half, access::read> atlas [[texture(0)]]) {
    if (in.flags == 0u) {
        return in.color;
    }
    half coverage = atlas.read(uint2(in.texel)).r;
    return half4(in.color.rgb, in.color.a * coverage);
}
