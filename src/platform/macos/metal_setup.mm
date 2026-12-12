#include "metal_setup.hpp"

#include "render/grid_view.hpp"

#include <cstdio>

namespace rova {

bool metal_context_init(MetalContext& ctx) {
    ctx.device = MTLCreateSystemDefaultDevice();
    if (!ctx.device) {
        fprintf(stderr, "rova: no Metal device available\n");
        return false;
    }

    NSBundle* bundle = [NSBundle mainBundle];
    NSError* error = nil;
    NSURL* metallib = [bundle URLForResource:@"default" withExtension:@"metallib"];
    if (metallib) {
        ctx.library = [ctx.device newLibraryWithURL:metallib error:&error];
    }
    if (!ctx.library) {
        NSURL* source_url = [bundle URLForResource:@"grid" withExtension:@"metal"];
        NSString* source = source_url ? [NSString stringWithContentsOfURL:source_url
                                                                 encoding:NSUTF8StringEncoding
                                                                    error:&error]
                                      : nil;
        if (source) {
            ctx.library = [ctx.device newLibraryWithSource:source options:nil error:&error];
        }
    }
    if (!ctx.library) {
        fprintf(stderr, "rova: could not load shaders (no default.metallib, grid.metal missing or failed to compile): %s\n",
                error ? error.localizedDescription.UTF8String : "grid.metal not found in the bundle Resources");
        return false;
    }

    ctx.regular = [NSFont monospacedSystemFontOfSize:kFontPointSize weight:NSFontWeightRegular];
    ctx.bold = [NSFont monospacedSystemFontOfSize:kFontPointSize weight:NSFontWeightSemibold];
    return true;
}

bool renderer_init(MetalContext& ctx, MetalRenderer& renderer, float scale) {
    if (!renderer.init(ctx.device, ctx.library, MTLPixelFormatBGRA8Unorm, (__bridge CTFontRef)ctx.regular,
                       (__bridge CTFontRef)ctx.bold, kFontPointSize, scale)) {
        fprintf(stderr, "rova: renderer initialisation failed\n");
        return false;
    }
    return true;
}

}  // namespace rova
