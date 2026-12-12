#include "render/metal_renderer.hpp"

#include <cstdio>

namespace rova {

namespace {

bool fail(const char* what) {
    fprintf(stderr, "rova: metal renderer: %s\n", what);
    return false;
}

}  // namespace

MetalRenderer::~MetalRenderer() {
    if (ready_) {
        shutdown();
    }
}

bool MetalRenderer::init(id<MTLDevice> device, id<MTLLibrary> library, MTLPixelFormat color_format,
                         CTFontRef regular, CTFontRef bold, float point_size, float scale) {
    if (ready_) {
        shutdown();
    }
    if (!device || !library) {
        return fail("missing device or library");
    }
    device_ = device;
    queue_ = [device newCommandQueue];
    if (!queue_) {
        shutdown();
        return fail("command queue");
    }

    id<MTLFunction> vertex = [library newFunctionWithName:@"grid_vs"];
    id<MTLFunction> fragment = [library newFunctionWithName:@"grid_fs"];
    if (!vertex || !fragment) {
        shutdown();
        return fail("shader functions grid_vs/grid_fs not found");
    }
    MTLRenderPipelineDescriptor* descriptor = [[MTLRenderPipelineDescriptor alloc] init];
    descriptor.vertexFunction = vertex;
    descriptor.fragmentFunction = fragment;
    MTLRenderPipelineColorAttachmentDescriptor* color = descriptor.colorAttachments[0];
    color.pixelFormat = color_format;
    color.blendingEnabled = YES;
    color.rgbBlendOperation = MTLBlendOperationAdd;
    color.alphaBlendOperation = MTLBlendOperationAdd;
    color.sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
    color.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    color.sourceAlphaBlendFactor = MTLBlendFactorOne;
    color.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    NSError* error = nil;
    pipeline_ = [device newRenderPipelineStateWithDescriptor:descriptor error:&error];
    if (!pipeline_) {
        shutdown();
        return fail(error ? error.localizedDescription.UTF8String : "pipeline state");
    }

    constexpr size_t kQuadBytes = kMaxQuadsPerPass * sizeof(GpuQuad);
    if (!ring_.reserve(kRingSlots * kQuadBytes)) {
        shutdown();
        return fail("ring reserve");
    }
    ring_buffer_ = [device newBufferWithBytesNoCopy:ring_.base()
                                             length:ring_.capacity()
                                            options:MTLResourceStorageModeShared
                                        deallocator:nil];
    if (!ring_buffer_) {
        shutdown();
        return fail("ring buffer");
    }

    NSUInteger alignment = [device minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatR8Unorm];
    if (!atlas_.init(regular, bold, point_size, scale, static_cast<uint32_t>(alignment))) {
        shutdown();
        return fail("glyph atlas");
    }
    atlas_buffer_ = [device newBufferWithBytesNoCopy:atlas_.pixels().base()
                                              length:atlas_.pixels().capacity()
                                             options:MTLResourceStorageModeShared
                                         deallocator:nil];
    if (!atlas_buffer_) {
        shutdown();
        return fail("atlas buffer");
    }
    MTLTextureDescriptor* texture_descriptor =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                           width:kAtlasWidth
                                                          height:kAtlasHeight
                                                       mipmapped:NO];
    texture_descriptor.storageMode = MTLStorageModeShared;
    texture_descriptor.usage = MTLTextureUsageShaderRead;
    atlas_texture_ = [atlas_buffer_ newTextureWithDescriptor:texture_descriptor offset:0 bytesPerRow:atlas_.pitch()];
    if (!atlas_texture_) {
        shutdown();
        return fail("atlas texture");
    }

    inflight_ = dispatch_semaphore_create(kRingSlots);
    next_slot_ = 0;
    ready_ = true;
    return true;
}

void MetalRenderer::wait_idle() {
    if (!inflight_) {
        return;
    }
    for (uint32_t i = 0; i < kRingSlots; ++i) {
        dispatch_semaphore_wait(inflight_, DISPATCH_TIME_FOREVER);
    }
    for (uint32_t i = 0; i < kRingSlots; ++i) {
        dispatch_semaphore_signal(inflight_);
    }
}

void MetalRenderer::shutdown() {
    wait_idle();
    ready_ = false;
    atlas_texture_ = nil;
    atlas_buffer_ = nil;
    ring_buffer_ = nil;
    pipeline_ = nil;
    queue_ = nil;
    inflight_ = nil;
    device_ = nil;
    atlas_.shutdown();
    ring_.release();
}

bool MetalRenderer::set_scale(float scale) {
    wait_idle();
    return atlas_.set_scale(scale);
}

bool MetalRenderer::begin_pass(PassSlot* slot) {
    if (!ready_) {
        return false;
    }
    dispatch_semaphore_wait(inflight_, DISPATCH_TIME_FOREVER);
    uint32_t index = next_slot_ % kRingSlots;
    next_slot_ = (index + 1) % kRingSlots;
    slot->quads = reinterpret_cast<GpuQuad*>(ring_.base()) + static_cast<size_t>(index) * kMaxQuadsPerPass;
    slot->capacity = kMaxQuadsPerPass;
    slot->index = index;
    return true;
}

bool MetalRenderer::end_pass(const PassSlot& slot, uint32_t quad_count, const PassTarget& target) {
    // An abandoned slot goes back to the ring, otherwise the next pass could take a slot the GPU still reads.
    auto abandon = [&] {
        next_slot_ = slot.index;
        dispatch_semaphore_signal(inflight_);
        return false;
    };
    @autoreleasepool {
        id<MTLCommandBuffer> command = target.texture ? [queue_ commandBuffer] : nil;
        if (!command) {
            return abandon();
        }
        MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
        MTLRenderPassColorAttachmentDescriptor* attachment = pass.colorAttachments[0];
        attachment.texture = target.texture;
        attachment.storeAction = MTLStoreActionStore;
        if (target.clear) {
            attachment.loadAction = MTLLoadActionClear;
            attachment.clearColor = MTLClearColorMake(target.clear_rgba[0], target.clear_rgba[1],
                                                      target.clear_rgba[2], target.clear_rgba[3]);
        } else {
            attachment.loadAction = MTLLoadActionLoad;
        }
        id<MTLRenderCommandEncoder> encoder = [command renderCommandEncoderWithDescriptor:pass];
        if (!encoder) {
            return abandon();
        }
        GpuUniforms uniforms = {static_cast<float>(target.texture.width), static_cast<float>(target.texture.height),
                                static_cast<float>(kAtlasWidth), static_cast<float>(kAtlasHeight)};
        if (target.viewport[2] > 0) {
            MTLViewport viewport = {target.viewport[0], target.viewport[1], target.viewport[2], target.viewport[3],
                                    0.0, 1.0};
            [encoder setViewport:viewport];
            uniforms.viewport_w = target.viewport[2];
            uniforms.viewport_h = target.viewport[3];
        }
        if (quad_count > 0) {
            [encoder setRenderPipelineState:pipeline_];
            [encoder setVertexBuffer:ring_buffer_
                              offset:static_cast<NSUInteger>(slot.index) * kMaxQuadsPerPass * sizeof(GpuQuad)
                             atIndex:0];
            [encoder setVertexBytes:&uniforms length:sizeof uniforms atIndex:1];
            [encoder setFragmentTexture:atlas_texture_ atIndex:0];
            [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:quad_count];
        }
        [encoder endEncoding];
        if (target.drawable) {
            [command presentDrawable:target.drawable];
        }
        dispatch_semaphore_t inflight = inflight_;
        std::atomic<uint64_t>* gpu_ns = &last_gpu_ns_;
        [command addCompletedHandler:^(id<MTLCommandBuffer> finished) {
            double seconds = finished.GPUEndTime - finished.GPUStartTime;
            if (seconds > 0) {
                gpu_ns->store(static_cast<uint64_t>(seconds * 1e9), std::memory_order_relaxed);
            }
            dispatch_semaphore_signal(inflight);
        }];
        [command commit];
        if (target.wait_until_completed) {
            [command waitUntilCompleted];
        }
    }
    return true;
}

double MetalRenderer::last_gpu_ms() const {
    return static_cast<double>(last_gpu_ns_.load(std::memory_order_relaxed)) / 1e6;
}

}  // namespace rova
