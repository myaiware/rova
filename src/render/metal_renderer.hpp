#pragma once

#ifndef __OBJC__
#error "metal_renderer.hpp is Objective-C++ only"
#endif

#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

#include "core/arena.hpp"
#include "render/glyph_atlas.hpp"
#include "render/gpu_types.hpp"

#include <atomic>
#include <cstdint>

namespace rova {

inline constexpr uint32_t kRingSlots = 6;
inline constexpr uint32_t kMaxQuadsPerPass = 65536;

struct PassSlot {
    GpuQuad* quads;
    uint32_t capacity;
    uint32_t index;
};

struct PassTarget {
    id<MTLTexture> texture;
    id<CAMetalDrawable> drawable;
    float clear_rgba[4];
    bool clear;
    float viewport[4];
    bool wait_until_completed;
};

class MetalRenderer {
public:
    MetalRenderer() = default;
    ~MetalRenderer();
    MetalRenderer(const MetalRenderer&) = delete;
    MetalRenderer& operator=(const MetalRenderer&) = delete;

    bool init(id<MTLDevice> device, id<MTLLibrary> library, MTLPixelFormat color_format,
              CTFontRef regular, CTFontRef bold, float point_size, float scale);
    void shutdown();
    bool set_scale(float scale);
    void wait_idle();

    GlyphAtlas& atlas() { return atlas_; }
    id<MTLDevice> device() const { return device_; }

    bool begin_pass(PassSlot* slot);
    bool end_pass(const PassSlot& slot, uint32_t quad_count, const PassTarget& target);

    double last_gpu_ms() const;

private:
    id<MTLDevice> device_ = nil;
    id<MTLCommandQueue> queue_ = nil;
    id<MTLRenderPipelineState> pipeline_ = nil;
    id<MTLBuffer> ring_buffer_ = nil;
    id<MTLBuffer> atlas_buffer_ = nil;
    id<MTLTexture> atlas_texture_ = nil;
    dispatch_semaphore_t inflight_ = nil;
    Arena ring_;
    GlyphAtlas atlas_;
    uint32_t next_slot_ = 0;
    std::atomic<uint64_t> last_gpu_ns_{0};
    bool ready_ = false;
};

}  // namespace rova
