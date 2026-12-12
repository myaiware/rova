#pragma once

#include "core/table_store.hpp"
#include "render/glyph_atlas.hpp"
#include "render/gpu_types.hpp"

#include <cstdint>

namespace rova {

inline constexpr float kHudWidthPt = 440.0f;
inline constexpr float kHudHeightPt = 20.0f;

uint64_t monotonic_ns();
double process_footprint_mb();
double process_resident_mb();

struct FrameStats {
    double frame_ms_ema = 0;
    double last_frame_ms = 0;
    double footprint_mb = 0;
    uint64_t last_footprint_sample_ns = 0;

    void add_frame(double ms);
    bool sample_footprint(uint64_t now_ns, uint64_t interval_ns);
};

uint32_t format_hud(char* out, uint32_t capacity, uint64_t rows, double footprint_mb, double frame_ms);
uint32_t build_hud(GlyphAtlas& atlas, StrView text, float width_px, float height_px, GpuQuad* out, uint32_t capacity);

}  // namespace rova
