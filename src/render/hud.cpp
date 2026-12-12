#include "render/hud.hpp"

#include "core/text.h"

#include <cmath>
#include <cstdio>
#include <mach/mach.h>
#include <mach/mach_time.h>

namespace rova {

namespace {

constexpr uint32_t kHudPadPt = 8;

mach_timebase_info_data_t timebase() {
    static mach_timebase_info_data_t info = {0, 0};
    if (info.denom == 0) {
        mach_timebase_info(&info);
    }
    return info;
}

double round_tenth(double value) {
    return std::round(value * 10.0) / 10.0;
}

}  // namespace

uint64_t monotonic_ns() {
    mach_timebase_info_data_t info = timebase();
    return mach_absolute_time() * info.numer / info.denom;
}

double process_footprint_mb() {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, reinterpret_cast<task_info_t>(&info), &count) != KERN_SUCCESS) {
        return 0;
    }
    return static_cast<double>(info.phys_footprint) / 1048576.0;
}

double process_resident_mb() {
    mach_task_basic_info_data_t info;
    mach_msg_type_number_t count = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, reinterpret_cast<task_info_t>(&info), &count) !=
        KERN_SUCCESS) {
        return 0;
    }
    return static_cast<double>(info.resident_size) / 1048576.0;
}

void FrameStats::add_frame(double ms) {
    last_frame_ms = ms;
    frame_ms_ema = frame_ms_ema == 0 ? ms : frame_ms_ema + 0.1 * (ms - frame_ms_ema);
}

bool FrameStats::sample_footprint(uint64_t now_ns, uint64_t interval_ns) {
    if (last_footprint_sample_ns != 0 && now_ns - last_footprint_sample_ns < interval_ns) {
        return false;
    }
    last_footprint_sample_ns = now_ns;
    double previous = footprint_mb;
    footprint_mb = process_footprint_mb();
    return round_tenth(previous) != round_tenth(footprint_mb);
}

uint32_t format_hud(char* out, uint32_t capacity, uint64_t rows, double footprint_mb, double frame_ms) {
    if (capacity == 0) {
        return 0;
    }
    char grouped[32];
    uint32_t grouped_len = rova_format_u64_grouped(rows, grouped, sizeof grouped - 1);
    grouped[grouped_len] = '\0';
    int written = snprintf(out, capacity, "Rows: %s | RAM RSS: %.1f MB | Frame: %.2f ms", grouped, footprint_mb, frame_ms);
    if (written < 0) {
        out[0] = '\0';
        return 0;
    }
    return static_cast<uint32_t>(written) < capacity ? static_cast<uint32_t>(written) : capacity - 1;
}

uint32_t build_hud(GlyphAtlas& atlas, StrView text, float width_px, float height_px, GpuQuad* out, uint32_t capacity) {
    uint32_t n = 0;
    if (capacity == 0) {
        return 0;
    }
    out[n++] = {0, 0, width_px, height_px, 0, 0, 0, 0, rgba(0, 0, 0, 140), kQuadSolid};

    float advance = atlas.advance_px();
    float pad_px = std::round(kHudPadPt * atlas.scale());
    float pen = std::round(width_px - pad_px - static_cast<float>(text.len) * advance);
    float line_top = std::round((height_px - atlas.line_height_px()) * 0.5f);
    float guard = static_cast<float>(atlas.pad());
    for (uint32_t i = 0; i < text.len && n < capacity; ++i) {
        uint32_t cp = static_cast<uint8_t>(text.ptr[i]);
        GlyphRef g = atlas.glyph(cp < 0x20 || cp > 0x7E ? ' ' : cp, FontFace::Regular);
        if (g.w != 0) {
            float x = std::round(pen + static_cast<float>(i) * advance) - guard;
            out[n++] = {x, line_top - guard, static_cast<float>(g.w), static_cast<float>(g.h), g.x, g.y, g.w, g.h,
                        rgba(0x7C, 0xFC, 0x9A), kQuadGlyph};
        }
    }
    return n;
}

}  // namespace rova
