#pragma once

#import <AppKit/AppKit.h>
#import <Metal/Metal.h>

#include "render/metal_renderer.hpp"

namespace rova {

struct MetalContext {
    id<MTLDevice> device = nil;
    id<MTLLibrary> library = nil;
    NSFont* regular = nil;
    NSFont* bold = nil;
};

bool metal_context_init(MetalContext& ctx);
bool renderer_init(MetalContext& ctx, MetalRenderer& renderer, float scale);

}  // namespace rova
