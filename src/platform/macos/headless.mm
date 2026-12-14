#include "headless.hpp"

#import <Cocoa/Cocoa.h>
#import <ImageIO/ImageIO.h>

#import "connections.hpp"

#include <mach/mach.h>

#include "app_state.hpp"
#include "diagram_export.hpp"
#include "frame.hpp"
#include "render/hud.hpp"

#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <unistd.h>

namespace rova {

namespace {

// Longer than the 30 s connect deadline of the loaders, so a silent server still gets its image.
constexpr uint64_t kLoadTimeoutNs = 35'000'000'000ull;
constexpr uint64_t kObjectsTimeoutNs = 5'000'000'000ull;
constexpr float kHudMarginPt = 8;

int compare_double(const void* a, const void* b) {
    double x = *static_cast<const double*>(a);
    double y = *static_cast<const double*>(b);
    return (x > y) - (x < y);
}

double percentile(const double* sorted, uint32_t n, double p) {
    return n ? sorted[static_cast<uint32_t>(p * (n - 1) + 0.5)] : 0.0;
}

GridViewport headless_viewport(const Options& options) {
    return GridViewport{options.width, options.height, options.scale, kDefaultTopInsetPt, kDefaultLeftInsetPt,
                        kHudWidthPt + 16};
}

bool prepare(const Options& options) {
    App& a = app();
    if (!metal_context_init(a.metal)) {
        return false;
    }
    Session& session = a.session;
    if (!session.init_benchmark()) {
        fprintf(stderr, "rova: %s\n", session.error());
        return false;
    }
    bool database = false;
    if (options.connection) {
        database = true;
        NSString* name = [NSString stringWithUTF8String:options.connection] ?: @"";
        NSString* error = nil;
        RovaConnection* c = [[RovaConnectionStore shared] connectionNamed:name error:&error];
        if (c && !RovaOpenConnection(c, nil, options.sql ? [NSString stringWithUTF8String:options.sql] : nil, options.table,
                                     &error)) {
            error = error ?: @"Could not open the connection";
        }
        if (error) {
            fprintf(stderr, "rova: %s\n", error.UTF8String);
            return false;
        }
    } else if (options.pg_conninfo || options.mysql_url) {
        database = true;
        bool opened = options.mysql_url ? session.open_mysql(options.mysql_url, options.sql)
                                        : session.open_postgres(options.pg_conninfo, options.sql);
        if (!opened) {
            fprintf(stderr, "rova: %s\n", session.error());
            return false;
        }
    } else if (options.path) {
        database = true;
        if (!session.open_sqlite(options.path, options.table)) {
            fprintf(stderr, "rova: %s\n", session.error());
            return false;
        }
    }
    if (!renderer_init(a.metal, a.renderer, options.scale)) {
        return false;
    }
    session.set_window(headless_viewport(options));
    session.set_char_width_all(a.renderer.atlas().advance_pt());
    if (options.diagram && session.open_diagram(StrView{options.diagram, static_cast<uint32_t>(strlen(options.diagram))},
                                                StrView{nullptr, 0}) < 0) {
        fprintf(stderr, "rova: %s\n", session.error());
        return false;
    }

    if (database) {
        uint64_t start = monotonic_ns();
        while (session.rows_loading()) {
            if (monotonic_ns() - start > kLoadTimeoutNs) {
                fprintf(stderr, "rova: database load timed out after 35 s\n");
                return false;
            }
            usleep(1000);
            session.refresh();
        }
        // refresh() finishes the objects for the sidebar, which may load them a second time; slow ones show as loading.
        start = monotonic_ns();
        while ((session.busy() || session.schema_loading()) && monotonic_ns() - start < kObjectsTimeoutNs) {
            usleep(1000);
            session.refresh();
        }
    }
    session.refresh();
    return true;
}

id<MTLTexture> make_target(id<MTLDevice> device, uint32_t width, uint32_t height) {
    constexpr uint32_t kMaxTexturePx = 16384;
    if (width > kMaxTexturePx || height > kMaxTexturePx) {
        fprintf(stderr, "rova: --size times --scale exceeds %u pixels\n", kMaxTexturePx);
        return nil;
    }
    MTLTextureDescriptor* desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                    width:width
                                                                                   height:height
                                                                                mipmapped:NO];
    desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    desc.storageMode = MTLStorageModeShared;
    return [device newTextureWithDescriptor:desc];
}

bool write_png(const char* path, const uint8_t* pixels, uint32_t width, uint32_t height) {
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGDataProviderRef provider = CGDataProviderCreateWithData(nullptr, pixels, static_cast<size_t>(width) * height * 4, nullptr);
    CGImageRef image = CGImageCreate(width, height, 8, 32, static_cast<size_t>(width) * 4, space,
                                     static_cast<CGBitmapInfo>(kCGImageAlphaPremultipliedFirst) | kCGBitmapByteOrder32Little,
                                     provider, nullptr,
                                     false, kCGRenderingIntentDefault);
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(nullptr, reinterpret_cast<const UInt8*>(path), static_cast<CFIndex>(strlen(path)), false);
    bool ok = false;
    if (image && url) {
        CGImageDestinationRef dest = CGImageDestinationCreateWithURL(url, CFSTR("public.png"), 1, nullptr);
        if (dest) {
            CGImageDestinationAddImage(dest, image, nullptr);
            ok = CGImageDestinationFinalize(dest);
            CFRelease(dest);
        }
    }
    if (url) {
        CFRelease(url);
    }
    if (image) {
        CGImageRelease(image);
    }
    CGDataProviderRelease(provider);
    CGColorSpaceRelease(space);
    return ok;
}

double peak_footprint_mb() {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, reinterpret_cast<task_info_t>(&info), &count) != KERN_SUCCESS) {
        return 0;
    }
    return static_cast<double>(info.ledger_phys_footprint_peak) / 1048576.0;
}

void apply_navigation(const Options& options, Session& session) {
    GridView& grid = session.active_grid();
    if (options.cursor_row >= 0) {
        grid.set_cursor(static_cast<uint64_t>(options.cursor_row), 0);
    }
    if (options.scroll_row >= 0) {
        grid.scroll_to_row(static_cast<uint64_t>(options.scroll_row));
    }
    session.refresh();
}

}  // namespace

int run_snapshot(const Options& options) {
    @autoreleasepool {
        if (!prepare(options)) {
            return 1;
        }
        App& a = app();
        Session& session = a.session;
        if (!options.diagram) {
            session.select_tab(session.db_kind() != DbKind::None ? kDatabaseTab : kBenchmarkTab);
        }
        apply_navigation(options, session);

        uint32_t width = static_cast<uint32_t>(std::lround(options.width * options.scale));
        uint32_t height = static_cast<uint32_t>(std::lround(options.height * options.scale));
        id<MTLTexture> texture = make_target(a.metal.device, width, height);
        if (!texture) {
            fprintf(stderr, "rova: could not create the offscreen texture\n");
            return 1;
        }

        GridFrameInfo info{};
        if (!render_grid_frame(a.renderer, session, texture, nil, width, height, false, &info)) {
            fprintf(stderr, "rova: grid pass failed\n");
            return 1;
        }

        FrameStats stats;
        stats.add_frame(info.cpu_ms);
        char text[160];
        uint32_t len = format_hud(text, sizeof(text), session.active_tab().store.row_count(), process_footprint_mb(),
                                  stats.frame_ms_ema);
        const float scale = options.scale;
        const float hud[4] = {(options.width - kHudMarginPt - kHudWidthPt) * scale,
                              ((kDefaultTopInsetPt - kHudHeightPt) / 2) * scale, kHudWidthPt * scale,
                              kHudHeightPt * scale};
        if (!render_hud_frame(a.renderer, StrView{text, len}, texture, nil, hud, false, true)) {
            fprintf(stderr, "rova: HUD pass failed\n");
            return 1;
        }
        a.renderer.wait_idle();

        Arena pixels;
        size_t bytes = static_cast<size_t>(width) * height * 4;
        if (!pixels.reserve(page_round_up(bytes))) {
            fprintf(stderr, "rova: could not reserve the readback buffer\n");
            return 1;
        }
        uint8_t* readback = static_cast<uint8_t*>(pixels.alloc(bytes, 16));
        [texture getBytes:readback bytesPerRow:static_cast<NSUInteger>(width) * 4
               fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
        if (!write_png(options.snapshot, readback, width, height)) {
            fprintf(stderr, "rova: could not write %s\n", options.snapshot);
            return 1;
        }
        if (options.diagram) {
            const ErModel* model = session.diagram_model(session.active());
            printf("snapshot %s %ux%u footprint %.1f MB tables %u keys %u\n", options.snapshot, width, height,
                   process_footprint_mb(), model ? model->entity_count() : 0, model ? model->relation_count() : 0);
            if (!model) {
                const StrView why = session.workspace_chrome().placeholder;
                fprintf(stderr, "rova: %.*s\n", static_cast<int>(why.len), why.ptr);
                return 1;
            }
            return 0;
        }
        TableStore& store = session.active_tab().store;
        printf("snapshot %s %ux%u footprint %.1f MB rows %llu\n", options.snapshot, width, height,
               process_footprint_mb(), static_cast<unsigned long long>(store.row_count()));
        // The image still shows the error, but scripts need the exit status to see a failed query.
        if (store.load_state() == LoadState::Failed) {
            const StrView message = store.status_message();
            fprintf(stderr, "rova: %.*s\n", static_cast<int>(message.len), message.ptr);
            return 1;
        }
        return 0;
    }
}

int run_export(const Options& options) {
    @autoreleasepool {
        ErExportFormat format = ErExportFormat::Png;
        if (!er_format_of_path(options.export_path, &format)) {
            fprintf(stderr, "rova: --export writes .png, .jpg, .jpeg, .svg or .pdf files\n");
            return 2;
        }
        if (!prepare(options)) {
            return 1;
        }
        Session& session = app().session;
        uint64_t generation = 0;
        const ErDiagram* diagram = session.drawn_diagram(session.active(), &generation);
        if (diagram == nullptr) {
            const StrView why = session.workspace_chrome().placeholder;
            fprintf(stderr, "rova: %.*s\n", static_cast<int>(why.len), why.len ? why.ptr : "no diagram to export");
            return 1;
        }
        char title[320];
        const uint32_t title_len = session.diagram_title(session.active(), title, sizeof(title));
        const ErImageSize size = options.export_size_set ? options.export_size : er_default_image_size(*diagram);
        const double before_mb = process_footprint_mb();
        char error[256];
        const uint64_t start = monotonic_ns();
        if (!write_diagram_file(options.export_path, *diagram, format, size, options.export_theme,
                                StrView{title, title_len}, error, sizeof(error))) {
            fprintf(stderr, "rova: %s\n", error);
            return 1;
        }
        const double ms = static_cast<double>(monotonic_ns() - start) / 1e6;
        char plan[160];
        er_describe_plan(plan, sizeof(plan), format, er_export_plan(*diagram, format, size));
        printf("export %s %s in %.0f ms, footprint %.1f MB before, %.1f MB after, %.1f MB at most\n",
               options.export_path, plan, ms, before_mb, process_footprint_mb(), peak_footprint_mb());
        return 0;
    }
}

int run_bench(const Options& options) {
    @autoreleasepool {
        if (!prepare(options)) {
            return 1;
        }
        App& a = app();
        Session& session = a.session;
        if (!options.diagram) {
            session.select_tab(session.db_kind() != DbKind::None ? kDatabaseTab : kBenchmarkTab);
        }
        session.refresh();
        ErView* diagram = session.shows_diagram() ? &session.diagram_view(session.active()) : nullptr;

        uint32_t width = static_cast<uint32_t>(std::lround(options.width * options.scale));
        uint32_t height = static_cast<uint32_t>(std::lround(options.height * options.scale));
        id<MTLTexture> texture = make_target(a.metal.device, width, height);
        if (!texture) {
            fprintf(stderr, "rova: could not create the offscreen texture\n");
            return 1;
        }

        uint64_t frames = static_cast<uint64_t>(options.bench_frames);
        Arena samples;
        if (!samples.reserve(page_round_up(frames * sizeof(double) * 3 + 64))) {
            fprintf(stderr, "rova: could not reserve sample memory\n");
            return 1;
        }
        double* cpu = samples.alloc_array<double>(frames);
        double* gpu = samples.alloc_array<double>(frames);
        double* quads = samples.alloc_array<double>(frames);
        uint32_t gpu_count = 0;
        double last_gpu = -1;

        double footprint_before = process_footprint_mb();
        double resident_before = process_resident_mb();
        GridView& grid = session.active_grid();
        uint32_t failed = 0;
        uint64_t rendered = 0;
        for (uint64_t i = 0; i < frames; i++) {
            @autoreleasepool {
                double progress = frames > 1 ? static_cast<double>(i) / static_cast<double>(frames - 1) : 0.0;
                if (diagram) {
                    diagram->scroll_to(progress * diagram->max_scroll_x(), progress * diagram->max_scroll_y());
                } else {
                    grid.scroll_by(0, progress * grid.max_scroll_y() - grid.scroll_y());
                }
                session.refresh();
                GridFrameInfo info{};
                if (!render_grid_frame(a.renderer, session, texture, nil, width, height, false, &info)) {
                    failed++;
                    continue;
                }
                cpu[rendered] = info.cpu_ms;
                quads[rendered] = info.quads;
                rendered++;
                double g = a.renderer.last_gpu_ms();
                if (g > 0 && g != last_gpu) {
                    gpu[gpu_count++] = g;
                    last_gpu = g;
                }
            }
        }
        a.renderer.wait_idle();
        double g = a.renderer.last_gpu_ms();
        if (g > 0 && g != last_gpu) {
            gpu[gpu_count++] = g;
        }

        double quad_sum = 0;
        double quad_max = 0;
        for (uint64_t i = 0; i < rendered; i++) {
            quad_sum += quads[i];
            quad_max = std::fmax(quad_max, quads[i]);
        }
        qsort(cpu, rendered, sizeof(double), compare_double);
        qsort(gpu, gpu_count, sizeof(double), compare_double);

        printf("bench frames %llu rendered %llu failed %u rows %llu\n", static_cast<unsigned long long>(frames),
               static_cast<unsigned long long>(rendered), failed,
               static_cast<unsigned long long>(session.active_tab().store.row_count()));
        printf("cpu-ms min %.3f p50 %.3f p99 %.3f max %.3f\n", rendered ? cpu[0] : 0.0, percentile(cpu, static_cast<uint32_t>(rendered), 0.5),
               percentile(cpu, static_cast<uint32_t>(rendered), 0.99), rendered ? cpu[rendered - 1] : 0.0);
        printf("gpu-ms p50 %.3f p99 %.3f max %.3f (%u distinct samples)\n", percentile(gpu, gpu_count, 0.5),
               percentile(gpu, gpu_count, 0.99), gpu_count ? gpu[gpu_count - 1] : 0.0, gpu_count);
        printf("quads-per-frame avg %.0f max %.0f\n", rendered ? quad_sum / static_cast<double>(rendered) : 0.0, quad_max);
        printf("footprint-mb before %.1f after %.1f (resident before %.1f after %.1f)\n", footprint_before,
               process_footprint_mb(), resident_before, process_resident_mb());
        return 0;
    }
}

}  // namespace rova
