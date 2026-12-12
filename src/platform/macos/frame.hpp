#pragma once

#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

#include "render/metal_renderer.hpp"
#include "session.hpp"

namespace rova {

inline constexpr float kBackgroundRgba[4] = {30.0f / 255.0f, 31.0f / 255.0f, 35.0f / 255.0f, 1.0f};

struct GridFrameInfo {
    uint32_t quads;
    double cpu_ms;
};

bool render_grid_frame(MetalRenderer& renderer, Session& session, id<MTLTexture> texture,
                       id<CAMetalDrawable> drawable, uint32_t width_px, uint32_t height_px, bool wait,
                       GridFrameInfo* info);

bool render_hud_frame(MetalRenderer& renderer, StrView text, id<MTLTexture> texture, id<CAMetalDrawable> drawable,
                      const float viewport[4], bool clear, bool wait);

}  // namespace rova
