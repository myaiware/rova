#pragma once

#include <cstddef>
#include <cstdint>

namespace rova {

// Mirrors struct GpuQuad / GpuUniforms in shaders/grid.metal; keep both in sync.
// A line quad runs corner to corner, inset by u / 64 px and v / 64 px wide; kQuadLineRising goes up to the right.
enum : uint32_t { kQuadSolid = 0, kQuadGlyph = 1, kQuadLine = 2, kQuadLineRising = 3 };

struct alignas(16) GpuQuad {
    float x, y, w, h;
    uint16_t u, v, uw, vh;
    uint32_t color;
    uint32_t flags;
};

struct GpuUniforms {
    float viewport_w, viewport_h;
    float atlas_w, atlas_h;
};

static_assert(sizeof(GpuQuad) == 32);
static_assert(alignof(GpuQuad) == 16);
static_assert(offsetof(GpuQuad, x) == 0);
static_assert(offsetof(GpuQuad, w) == 8);
static_assert(offsetof(GpuQuad, u) == 16);
static_assert(offsetof(GpuQuad, uw) == 20);
static_assert(offsetof(GpuQuad, color) == 24);
static_assert(offsetof(GpuQuad, flags) == 28);
static_assert(sizeof(GpuUniforms) == 16);
static_assert(offsetof(GpuUniforms, atlas_w) == 8);

constexpr uint32_t rgba(uint8_t r, uint8_t g, uint8_t b, uint8_t a = 255) {
    return uint32_t(r) | (uint32_t(g) << 8) | (uint32_t(b) << 16) | (uint32_t(a) << 24);
}

}  // namespace rova
