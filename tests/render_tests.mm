#import <Metal/Metal.h>

#include "core/arena.hpp"
#include "core/table_store.hpp"
#include "render/chrome_view.hpp"
#include "render/glyph_atlas.hpp"
#include "render/grid_view.hpp"
#include "render/hud.hpp"
#include "render/metal_renderer.hpp"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>

#define CHECK(cond)                                                                \
    do {                                                                           \
        if (!(cond)) {                                                             \
            fprintf(stderr, "CHECK failed %s:%d: %s\n", __FILE__, __LINE__, #cond); \
            exit(1);                                                               \
        }                                                                          \
    } while (0)

using namespace rova;

static const char* output_dir() {
    const char* tmp = getenv("TMPDIR");
    return tmp && *tmp ? tmp : "/tmp";
}

static uint32_t crc_table[256];

static uint32_t crc32_update(uint32_t crc, const uint8_t* data, size_t len) {
    for (size_t i = 0; i < len; ++i) {
        crc = crc_table[(crc ^ data[i]) & 0xFF] ^ (crc >> 8);
    }
    return crc;
}

static void put_be32(uint8_t* p, uint32_t v) {
    p[0] = uint8_t(v >> 24);
    p[1] = uint8_t(v >> 16);
    p[2] = uint8_t(v >> 8);
    p[3] = uint8_t(v);
}

static void write_chunk(FILE* f, const char* type, const uint8_t* data, uint32_t len) {
    uint8_t head[8];
    put_be32(head, len);
    memcpy(head + 4, type, 4);
    fwrite(head, 1, 8, f);
    uint32_t crc = crc32_update(0xFFFFFFFFu, reinterpret_cast<const uint8_t*>(type), 4);
    if (len) {
        fwrite(data, 1, len, f);
        crc = crc32_update(crc, data, len);
    }
    uint8_t tail[4];
    put_be32(tail, ~crc);
    fwrite(tail, 1, 4, f);
}

// Stored-deflate PNG writer (no compression) so the test needs no extra framework.
static void write_png(const char* path, const uint8_t* bgra, uint32_t stride, uint32_t x0, uint32_t y0, uint32_t w,
                      uint32_t h, Arena& scratch) {
    for (uint32_t n = 0; n < 256; ++n) {
        uint32_t c = n;
        for (int k = 0; k < 8; ++k) {
            c = (c & 1) ? 0xEDB88320u ^ (c >> 1) : c >> 1;
        }
        crc_table[n] = c;
    }
    size_t row = 1 + size_t(w) * 3;
    size_t raw_len = row * h;
    uint8_t* raw = static_cast<uint8_t*>(scratch.alloc(raw_len));
    CHECK(raw);
    for (uint32_t y = 0; y < h; ++y) {
        uint8_t* dst = raw + y * row;
        dst[0] = 0;
        const uint8_t* src = bgra + size_t(y0 + y) * stride + size_t(x0) * 4;
        for (uint32_t x = 0; x < w; ++x) {
            dst[1 + x * 3] = src[x * 4 + 2];
            dst[2 + x * 3] = src[x * 4 + 1];
            dst[3 + x * 3] = src[x * 4];
        }
    }
    size_t blocks = (raw_len + 65534) / 65535;
    size_t z_len = 2 + raw_len + blocks * 5 + 4;
    uint8_t* z = static_cast<uint8_t*>(scratch.alloc(z_len));
    CHECK(z);
    size_t zp = 0;
    z[zp++] = 0x78;
    z[zp++] = 0x01;
    uint32_t a = 1, b = 0;
    for (size_t off = 0; off < raw_len; off += 65535) {
        size_t n = raw_len - off < 65535 ? raw_len - off : 65535;
        z[zp++] = (off + n == raw_len) ? 1 : 0;
        z[zp++] = uint8_t(n);
        z[zp++] = uint8_t(n >> 8);
        z[zp++] = uint8_t(~n);
        z[zp++] = uint8_t(~n >> 8);
        memcpy(z + zp, raw + off, n);
        zp += n;
        for (size_t i = 0; i < n; ++i) {
            a = (a + raw[off + i]) % 65521;
            b = (b + a) % 65521;
        }
    }
    put_be32(z + zp, (b << 16) | a);
    zp += 4;
    FILE* f = fopen(path, "wb");
    CHECK(f);
    static const uint8_t sig[8] = {0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A};
    fwrite(sig, 1, 8, f);
    uint8_t ihdr[13];
    put_be32(ihdr, w);
    put_be32(ihdr + 4, h);
    ihdr[8] = 8;
    ihdr[9] = 2;
    ihdr[10] = ihdr[11] = ihdr[12] = 0;
    write_chunk(f, "IHDR", ihdr, 13);
    write_chunk(f, "IDAT", z, uint32_t(zp));
    write_chunk(f, "IEND", nullptr, 0);
    fclose(f);
}

static CTFontRef menlo() {
    return CTFontCreateWithName(CFSTR("Menlo"), 12, nullptr);
}

static void test_atlas() {
    CTFontRef font = menlo();
    GlyphAtlas atlas;
    CHECK(atlas.init(font, nullptr, 12, 1, 16));
    CFRelease(font);
    CHECK(atlas.advance_px() > 0);
    GlyphRef a = atlas.glyph('A', FontFace::Regular);
    CHECK(a.w > 0 && a.h > 0);
    CHECK(a.x + a.w <= atlas.width() && a.y + a.h <= atlas.height());
    GlyphRef again = atlas.glyph('A', FontFace::Regular);
    CHECK(a.x == again.x && a.y == again.y && a.w == again.w && a.h == again.h);
    uint32_t lit = 0;
    const uint8_t* px = atlas.pixels().base();
    for (uint32_t y = a.y; y < a.y + a.h; ++y) {
        for (uint32_t x = a.x; x < a.x + a.w; ++x) {
            lit += px[size_t(y) * atlas.pitch() + x] > 0;
        }
    }
    CHECK(lit > 0);
    CHECK(atlas.glyph(0x6771, FontFace::Regular).cells == 2);
    CHECK(atlas.glyph('A', FontFace::Bold).w > 0);
    CHECK(atlas.glyph(0x1F600, FontFace::Regular).w > 0);
    float before = atlas.advance_px();
    CHECK(atlas.set_scale(2));
    CHECK(atlas.advance_px() > before * 1.8f && atlas.advance_px() < before * 2.2f);
    GlyphRef b = atlas.glyph('A', FontFace::Regular);
    CHECK(b.w > 0);
    CHECK(atlas.set_scale(1));
    CHECK(atlas.set_scale(2));
    CHECK(atlas.glyph('A', FontFace::Regular).w > 0);
    printf("atlas ok: advance 1x %.2f px, glyphs %u\n", before, atlas.glyph_count());
}

static bool finite_quads(const GpuQuad* q, uint32_t n) {
    for (uint32_t i = 0; i < n; ++i) {
        if (!std::isfinite(q[i].x) || !std::isfinite(q[i].y) || !std::isfinite(q[i].w) || !std::isfinite(q[i].h)) {
            return false;
        }
    }
    return true;
}

static bool overlaps_viewport(const GpuQuad* q, uint32_t n, float w, float h) {
    for (uint32_t i = 0; i < n; ++i) {
        if (q[i].x + q[i].w <= 0 || q[i].y + q[i].h <= 0 || q[i].x >= w || q[i].y >= h) {
            fprintf(stderr, "quad %u outside: %g %g %g %g flags %u\n", i, q[i].x, q[i].y, q[i].w, q[i].h, q[i].flags);
            return false;
        }
    }
    return true;
}

static void test_grid() {
    TableStore store;
    CHECK(store.init_procedural(kBenchmarkRows));
    CTFontRef font = menlo();
    GlyphAtlas atlas;
    CHECK(atlas.init(font, nullptr, 12, 2, 16));
    CFRelease(font);

    GridView view;
    view.attach(&store);
    view.set_char_width(atlas.advance_pt());
    GridViewport vp = {1280, 800, 2, 28, 78, 456};
    view.set_viewport(vp);
    CHECK(view.sync());

    Arena arena;
    CHECK(arena.reserve(kMaxQuadsPerPass * sizeof(GpuQuad)));
    GpuQuad* quads = arena.alloc_array<GpuQuad>(kMaxQuadsPerPass);
    CHECK(quads);

    ChromeTab tab = {{"Procedural", 10}, true};
    GridChrome chrome = {&tab, 1, {"10,000,000 rows", 15}};
    uint32_t n = view.build(atlas, chrome, quads, kMaxQuadsPerPass);
    CHECK(n > 0 && n < kMaxQuadsPerPass);
    CHECK(finite_quads(quads, n));
    CHECK(overlaps_viewport(quads, n, 2560, 1600));
    CHECK(view.hit_test_tab(100, 14) == 0);
    CHECK(view.hit_test_tab(5, 14) == -1);

    view.scroll_to_row(9999990);
    n = view.build(atlas, chrome, quads, kMaxQuadsPerPass);
    CHECK(n > 0 && finite_quads(quads, n) && overlaps_viewport(quads, n, 2560, 1600));
    CHECK(view.scroll_y() == view.max_scroll_y() && view.first_visible_row() >= 9999960);

    view.cursor_to_last_row();
    CHECK(view.cursor_row() == 9999999);
    CHECK(view.scroll_y() == view.max_scroll_y());
    n = view.build(atlas, chrome, quads, kMaxQuadsPerPass);
    CHECK(n > 0 && finite_quads(quads, n));

    view.cursor_to_first_row();
    CHECK(view.cursor_row() == 0 && view.scroll_y() == 0);
    view.page(1);
    uint64_t paged = view.cursor_row();
    CHECK(paged > 1);
    view.page(-1);
    CHECK(view.cursor_row() == 0);
    view.move_cursor(0, 1000);
    CHECK(view.cursor_col() == kProceduralColumns - 1);
    view.cursor_to_first_col();
    CHECK(view.cursor_col() == 0 && view.scroll_x() == 0);

    uint64_t row = 0;
    uint32_t col = 0;
    CHECK(view.hit_test_cell(300, 200, &row, &col));
    CHECK(row < kBenchmarkRows && col < kProceduralColumns);
    CHECK(!view.hit_test_cell(300, 10, &row, &col));

    uint32_t tiny = view.build(atlas, chrome, quads, 100);
    CHECK(tiny == 100);

    uint64_t start = monotonic_ns();
    uint32_t sink = 0;
    for (int i = 0; i < 1000; ++i) {
        sink += view.build(atlas, chrome, quads, kMaxQuadsPerPass);
    }
    double us = double(monotonic_ns() - start) / 1000.0 / 1000.0;
    printf("grid ok: %u quads, %.1f us per build\n", sink / 1000, us);
    CHECK(us < 1000.0);
}

static bool on_pixels(float pt, float scale) {
    float px = pt * scale;
    return std::fabs(px - std::round(px)) < 1e-3f;
}

static bool snapped(const RectPt& r, float scale) {
    return on_pixels(r.x, scale) && on_pixels(r.y, scale) && on_pixels(r.y + r.h, scale) && r.w >= 0 && r.h >= 0;
}

static void test_chrome() {
    CTFontRef font = menlo();
    GlyphAtlas atlas;
    CHECK(atlas.init(font, nullptr, 12, 2, 16));
    CFRelease(font);

    ChromeView chrome;
    chrome.set_viewport({1280, 800, 2, 28, 78, 456});
    WorkspaceLayout plain = chrome.layout(false, 300);
    CHECK(plain.tab_bar.h == 28 && plain.results.y == 28 && plain.editor.h == 0 && plain.splitter.h == 0);
    CHECK(plain.status_bar.y == 800 - kStatusBarHeightPt && plain.results.y + plain.results.h == plain.status_bar.y);
    WorkspaceLayout split = chrome.layout(true, 300);
    CHECK(split.editor.y == 28 && split.editor.h == 300 && split.splitter.y == 328);
    CHECK(split.splitter.h == kSplitterHeightPt && split.results.y == 328 + kSplitterHeightPt);
    CHECK(split.results.y + split.results.h == split.status_bar.y);
    CHECK(chrome.layout(true, 10000).results.h == kResultsMinHeightPt);
    CHECK(chrome.layout(true, 0).editor.h == kEditorMinHeightPt);
    GridViewport results = chrome.results_viewport(split);
    CHECK(results.width_pt == 1280 && results.height_pt == split.results.h && results.top_inset_pt == 0);

    chrome.set_viewport({333.3f, 150.7f, 1.5f, 27.9f, 10, 10});
    WorkspaceLayout odd = chrome.layout(true, 41.3f);
    CHECK(snapped(odd.tab_bar, 1.5f) && snapped(odd.editor, 1.5f) && snapped(odd.splitter, 1.5f));
    CHECK(snapped(odd.results, 1.5f) && snapped(odd.status_bar, 1.5f));
    CHECK(odd.results.h >= 0 && odd.results.y + odd.results.h <= 150.7f + 0.5f);
    chrome.set_viewport({200, 40, 2, 28, 0, 0});
    WorkspaceLayout cramped = chrome.layout(true, 100);
    CHECK(cramped.editor.h >= 0 && cramped.results.h >= 0 && cramped.splitter.h >= 0);

    Arena arena;
    CHECK(arena.reserve(kMaxQuadsPerPass * sizeof(GpuQuad)));
    GpuQuad* quads = arena.alloc_array<GpuQuad>(kMaxQuadsPerPass);
    CHECK(quads);

    chrome.set_viewport({1280, 800, 2, 28, 78, 456});
    WorkspaceTab tabs[3] = {{{"Benchmark", 9}, false, false, false},
                            {{"Query 1", 7}, true, true, false},
                            {{"Query 2", 7}, false, true, true}};
    WorkspaceChrome wc = {tabs, 3, true, {"3 rows", 6}, {"Run a query", 11}};
    uint32_t n = chrome.build(atlas, wc, split, quads, kMaxQuadsPerPass);
    CHECK(n > 0 && finite_quads(quads, n) && overlaps_viewport(quads, n, 2560, 1600));
    CHECK(chrome.hit_test(5, 5).kind == ChromeHitKind::None);
    float x = 78 + 20;
    ChromeHit first = chrome.hit_test(x, 14);
    CHECK(first.kind == ChromeHitKind::Tab && first.tab == 0);
    uint32_t seen = 0;
    ChromeHit close = {ChromeHitKind::None, 0};
    ChromeHit add = {ChromeHitKind::None, 0};
    for (float probe = 78; probe < 1280 - 456; probe += 1) {
        ChromeHit hit = chrome.hit_test(probe, 14);
        if (hit.kind == ChromeHitKind::Tab) {
            seen |= 1u << hit.tab;
        } else if (hit.kind == ChromeHitKind::CloseTab && close.kind == ChromeHitKind::None) {
            close = hit;
        } else if (hit.kind == ChromeHitKind::AddTab) {
            add = hit;
        }
    }
    CHECK(seen == 7 && close.kind == ChromeHitKind::CloseTab && close.tab == 1 && add.kind == ChromeHitKind::AddTab);
    CHECK(chrome.hit_test(640, split.splitter.y + 1).kind == ChromeHitKind::Splitter);
    CHECK(chrome.hit_test(640, split.splitter.y - 2).kind == ChromeHitKind::Splitter);
    CHECK(chrome.hit_test(640, split.results.y + 20).kind == ChromeHitKind::None);
    n = chrome.build(atlas, wc, plain, quads, kMaxQuadsPerPass);
    CHECK(chrome.hit_test(640, plain.results.y + 1).kind == ChromeHitKind::None);

    WorkspaceTab many[kMaxWorkspaceTabs + 4];
    for (uint32_t i = 0; i < kMaxWorkspaceTabs + 4; ++i) {
        many[i] = {{"Query", 5}, i == 33, true, false};
    }
    WorkspaceChrome crowded = {many, kMaxWorkspaceTabs + 4, true, {nullptr, 0}, {nullptr, 0}};
    n = chrome.build(atlas, crowded, plain, quads, kMaxQuadsPerPass);
    CHECK(n > 0 && overlaps_viewport(quads, n, 2560, 1600));
    bool active_drawn = false;
    uint32_t lowest = UINT32_MAX;
    for (float probe = 78; probe < 1280 - 456; probe += 1) {
        ChromeHit hit = chrome.hit_test(probe, 14);
        if (hit.kind == ChromeHitKind::Tab) {
            active_drawn |= hit.tab == 33;
            lowest = std::min(lowest, hit.tab);
        }
    }
    CHECK(active_drawn && lowest > 0);

    CHECK(chrome.build(atlas, wc, split, quads, 7) == 7);
    GpuQuad moved = quads[0];
    offset_quads(quads, 1, 3, 5);
    CHECK(quads[0].x == moved.x + 3 && quads[0].y == moved.y + 5 && quads[0].w == moved.w);
    printf("chrome ok\n");
}

static void test_hud() {
    char buf[96];
    uint32_t len = format_hud(buf, sizeof buf, 10000000, 34.5, 0.21);
    CHECK(strcmp(buf, "Rows: 10,000,000 | RAM RSS: 34.5 MB | Frame: 0.21 ms") == 0);
    CHECK(len == strlen(buf));
    FrameStats stats;
    stats.add_frame(2.0);
    CHECK(stats.frame_ms_ema == 2.0);
    stats.add_frame(1.0);
    CHECK(std::fabs(stats.frame_ms_ema - 1.9) < 1e-9);
    CHECK(process_footprint_mb() > 0 && process_resident_mb() > 0);
    CHECK(stats.sample_footprint(monotonic_ns(), 1000000000ull));
    CHECK(!stats.sample_footprint(monotonic_ns(), 1000000000ull));
    printf("hud ok: %s\n", buf);
}

static id<MTLLibrary> make_library(id<MTLDevice> device) {
    char shader_path[1024];
    snprintf(shader_path, sizeof shader_path, "%s", __FILE__);
    char* slash = strrchr(shader_path, '/');
    CHECK(slash);
    strcpy(slash, "/../shaders/grid.metal");
    NSString* source = [NSString stringWithContentsOfFile:[NSString stringWithUTF8String:shader_path]
                                                 encoding:NSUTF8StringEncoding
                                                    error:nil];
    CHECK(source);
    NSError* error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:source options:nil error:&error];
    if (!library) {
        fprintf(stderr, "library: %s\n", error.localizedDescription.UTF8String);
    }
    CHECK(library);
    return library;
}

static id<MTLTexture> make_target(id<MTLDevice> device, uint32_t w, uint32_t h) {
    MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                  width:w
                                                                                 height:h
                                                                              mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> target = [device newTextureWithDescriptor:td];
    CHECK(target);
    return target;
}

static void render_grid_to(MetalRenderer& renderer, TableStore& store, float scale, id<MTLTexture> target,
                           uint8_t* out) {
    GridView view;
    view.attach(&store);
    view.set_char_width(renderer.atlas().advance_pt());
    view.set_viewport({static_cast<float>(target.width) / scale, static_cast<float>(target.height) / scale, scale, 28,
                       78, 0});
    CHECK(view.sync());
    PassSlot slot;
    CHECK(renderer.begin_pass(&slot));
    ChromeTab tabs[1] = {{{"Procedural", 10}, true}};
    GridChrome chrome = {tabs, 1, {"status", 6}};
    uint32_t n = view.build(renderer.atlas(), chrome, slot.quads, slot.capacity);
    CHECK(n > 0);
    PassTarget pt = {};
    pt.texture = target;
    pt.clear = true;
    pt.clear_rgba[3] = 1;
    pt.wait_until_completed = true;
    CHECK(renderer.end_pass(slot, n, pt));
    renderer.wait_idle();
    if (out) {
        [target getBytes:out
             bytesPerRow:target.width * 4
              fromRegion:MTLRegionMake2D(0, 0, target.width, target.height)
             mipmapLevel:0];
    }
}

// A renderer moved from a 2x to a 1x display must draw exactly what a renderer created at 1x draws.
static void test_scale_switch(id<MTLDevice> device, id<MTLLibrary> library) {
    TableStore store;
    CHECK(store.init_procedural(kBenchmarkRows));
    const uint32_t w = 640, h = 400;
    id<MTLTexture> retina = make_target(device, w * 2, h * 2);
    id<MTLTexture> target = make_target(device, w, h);
    Arena arena;
    CHECK(arena.reserve(page_round_up(size_t(w) * h * 4 * 2)));
    uint8_t* switched = static_cast<uint8_t*>(arena.alloc(size_t(w) * h * 4));
    uint8_t* fresh = static_cast<uint8_t*>(arena.alloc(size_t(w) * h * 4));
    CHECK(switched && fresh);

    CTFontRef font = menlo();
    MetalRenderer moved;
    CHECK(moved.init(device, library, MTLPixelFormatBGRA8Unorm, font, nullptr, 12, 2));
    render_grid_to(moved, store, 2, retina, nullptr);
    CHECK(moved.set_scale(1));
    render_grid_to(moved, store, 1, target, switched);
    MetalRenderer created;
    CHECK(created.init(device, library, MTLPixelFormatBGRA8Unorm, font, nullptr, 12, 1));
    render_grid_to(created, store, 1, target, fresh);
    CFRelease(font);

    uint32_t differing = 0;
    for (size_t i = 0; i < size_t(w) * h * 4; i += 4) {
        differing += memcmp(switched + i, fresh + i, 4) != 0;
    }
    printf("scale switch: %u of %u pixels differ\n", differing, w * h);
    CHECK(differing == 0);
    moved.shutdown();
    created.shutdown();
}

// Grid quads that reach past the results area must end up under the chrome, so the bars look the same with and
// without a grid in the frame.
static void test_chrome_covers_grid(id<MTLDevice> device, id<MTLLibrary> library) {
    CTFontRef font = menlo();
    MetalRenderer renderer;
    CHECK(renderer.init(device, library, MTLPixelFormatBGRA8Unorm, font, nullptr, 12, 2));
    CFRelease(font);
    const float scale = 2;
    const uint32_t w = 1280, h = 840;
    ChromeView chrome;
    chrome.set_viewport({w / scale, h / scale, scale, 28, 78, 120});
    WorkspaceLayout layout = chrome.layout(true, 133.3f);

    TableStore store;
    CHECK(store.init_procedural(kBenchmarkRows));
    GridView grid;
    grid.attach(&store);
    grid.set_char_width(renderer.atlas().advance_pt());
    grid.set_viewport(chrome.results_viewport(layout));
    CHECK(grid.sync());
    grid.scroll_by(37.5, 11.25);

    WorkspaceTab tabs[2] = {{{"Benchmark", 9}, false, false, false}, {{"Query 1", 7}, true, true, true}};
    WorkspaceChrome wc = {tabs, 2, true, {"status", 6}, {nullptr, 0}};
    const GridChrome none = {nullptr, 0, {nullptr, 0}};
    id<MTLTexture> target = make_target(device, w, h);
    Arena arena;
    CHECK(arena.reserve(page_round_up(size_t(w) * h * 4 * 4)));
    uint8_t* with_grid = static_cast<uint8_t*>(arena.alloc(size_t(w) * h * 4));
    uint8_t* chrome_only = static_cast<uint8_t*>(arena.alloc(size_t(w) * h * 4));
    CHECK(with_grid && chrome_only);

    const float rx0 = std::round(layout.results.x * scale);
    const float ry0 = std::round(layout.results.y * scale);
    const float ry1 = std::round((layout.results.y + layout.results.h) * scale);
    uint32_t overflow = 0;
    for (int pass = 0; pass < 2; ++pass) {
        PassSlot slot;
        CHECK(renderer.begin_pass(&slot));
        uint32_t n = 0;
        if (pass == 0) {
            n = grid.build(renderer.atlas(), none, slot.quads, slot.capacity);
            offset_quads(slot.quads, n, rx0, ry0);
            for (uint32_t i = 0; i < n; ++i) {
                overflow += slot.quads[i].y < ry0 || slot.quads[i].y + slot.quads[i].h > ry1;
            }
        }
        n += chrome.build(renderer.atlas(), wc, layout, slot.quads + n, slot.capacity - n);
        PassTarget pt = {};
        pt.texture = target;
        pt.clear = true;
        pt.clear_rgba[0] = 0x1E / 255.0f;
        pt.clear_rgba[1] = 0x1F / 255.0f;
        pt.clear_rgba[2] = 0x23 / 255.0f;
        pt.clear_rgba[3] = 1;
        pt.wait_until_completed = true;
        CHECK(renderer.end_pass(slot, n, pt));
        renderer.wait_idle();
        [target getBytes:pass == 0 ? with_grid : chrome_only
             bytesPerRow:w * 4
              fromRegion:MTLRegionMake2D(0, 0, w, h)
             mipmapLevel:0];
    }
    uint32_t outside_diff = 0;
    uint32_t inside_diff = 0;
    for (uint32_t y = 0; y < h; ++y) {
        bool in_results = y >= ry0 && y < ry1;
        for (uint32_t x = 0; x < w; ++x) {
            size_t i = (size_t(y) * w + x) * 4;
            bool differs = memcmp(with_grid + i, chrome_only + i, 4) != 0;
            if (in_results) {
                inside_diff += differs;
            } else {
                outside_diff += differs;
            }
        }
    }
    char path[256];
    snprintf(path, sizeof path, "%s/chrome_test.png", output_dir());
    write_png(path, with_grid, w * 4, 0, 0, w, h, arena);
    printf("chrome cover: %u grid quads past the results area, %u pixels differ outside it, %u inside\n", overflow,
           outside_diff, inside_diff);
    CHECK(overflow > 0 && outside_diff == 0 && inside_diff > 0);
    renderer.shutdown();
}

static void test_metal(id<MTLDevice> device, id<MTLLibrary> library) {
    CTFontRef font = menlo();
    MetalRenderer renderer;
    CHECK(renderer.init(device, library, MTLPixelFormatBGRA8Unorm, font, nullptr, 12, 2));
    CFRelease(font);

    TableStore store;
    CHECK(store.init_procedural(kBenchmarkRows));
    GridView view;
    view.attach(&store);
    view.set_char_width(renderer.atlas().advance_pt());
    view.set_viewport({1280, 800, 2, 28, 78, 456});
    CHECK(view.sync());
    view.set_cursor(3, 2);

    const uint32_t w = 2560, h = 1600;
    MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                  width:w
                                                                                 height:h
                                                                              mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> target = [device newTextureWithDescriptor:td];
    CHECK(target);

    PassSlot slot;
    CHECK(renderer.begin_pass(&slot));
    ChromeTab tabs[2] = {{{"Procedural", 10}, true}, {{"orders", 6}, false}};
    GridChrome chrome = {tabs, 2, {"10,000,000 rows  ·  8 columns", 31}};
    uint32_t n = view.build(renderer.atlas(), chrome, slot.quads, slot.capacity);
    CHECK(n > 0);

    PassTarget pt = {};
    pt.texture = target;
    pt.clear = true;
    pt.clear_rgba[0] = 0x1E / 255.0f;
    pt.clear_rgba[1] = 0x1F / 255.0f;
    pt.clear_rgba[2] = 0x23 / 255.0f;
    pt.clear_rgba[3] = 1;
    pt.wait_until_completed = true;
    CHECK(renderer.end_pass(slot, n, pt));

    char hud_text[96];
    uint32_t hud_len = format_hud(hud_text, sizeof hud_text, kBenchmarkRows, 34.5, 0.21);
    CHECK(renderer.begin_pass(&slot));
    uint32_t hud_quads = build_hud(renderer.atlas(), {hud_text, hud_len}, kHudWidthPt * 2, kHudHeightPt * 2,
                                   slot.quads, slot.capacity);
    PassTarget hud_target = pt;
    hud_target.clear = false;
    hud_target.viewport[0] = w - kHudWidthPt * 2 - 24;
    hud_target.viewport[1] = h - kHudHeightPt * 2 - 24;
    hud_target.viewport[2] = kHudWidthPt * 2;
    hud_target.viewport[3] = kHudHeightPt * 2;
    CHECK(renderer.end_pass(slot, hud_quads, hud_target));
    renderer.wait_idle();

    Arena arena;
    CHECK(arena.reserve(size_t(w) * h * 4 * 4));
    uint8_t* pixels = static_cast<uint8_t*>(arena.alloc(size_t(w) * h * 4));
    [target getBytes:pixels bytesPerRow:w * 4 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
    CHECK(pixels[0] == 0x1B && pixels[1] == 0x18 && pixels[2] == 0x17);

    uint32_t differing = 0;
    for (size_t i = 0; i < size_t(w) * h; ++i) {
        uint32_t px;
        memcpy(&px, pixels + i * 4, 4);
        differing += (px & 0xFFFFFF) != 0x231F1E;
    }
    CHECK(differing > 0);

    uint32_t header_text = 0;
    uint32_t y0 = 56 * 2 + 10, y1 = 56 * 2 + 40;
    for (uint32_t y = y0; y < y1; ++y) {
        for (uint32_t x = 160; x < 1200; ++x) {
            const uint8_t* p = pixels + (size_t(y) * w + x) * 4;
            header_text += p[0] > 0xA0 && p[1] > 0xA0 && p[2] > 0xA0;
        }
    }
    CHECK(header_text > 50);

    char path[256];
    snprintf(path, sizeof path, "%s/render_test.png", output_dir());
    write_png(path, pixels, w * 4, 0, 0, w, h, arena);
    arena.reset();
    pixels = static_cast<uint8_t*>(arena.alloc(size_t(w) * h * 4));
    [target getBytes:pixels bytesPerRow:w * 4 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
    snprintf(path, sizeof path, "%s/render_test_crop.png", output_dir());
    write_png(path, pixels, w * 4, 0, 0, 1400, 500, arena);

    printf("metal ok: %u quads, gpu %.3f ms, header text pixels %u\n", n, renderer.last_gpu_ms(), header_text);

    // Failed passes must return both the semaphore permit and the ring slot, or the seventh would block.
    PassTarget no_texture = {};
    PassSlot abandoned;
    for (int i = 0; i < 10; ++i) {
        CHECK(renderer.begin_pass(&abandoned));
        CHECK(!renderer.end_pass(abandoned, 0, no_texture));
    }
    PassSlot reused;
    CHECK(renderer.begin_pass(&reused));
    CHECK(reused.index == abandoned.index);
    CHECK(renderer.end_pass(reused, 0, pt));

    CHECK(renderer.set_scale(1));
    CHECK(renderer.begin_pass(&slot));
    CHECK(renderer.end_pass(slot, 0, pt));
    renderer.wait_idle();
    renderer.shutdown();
}

int main() {
    test_atlas();
    test_hud();
    test_grid();
    test_chrome();
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    CHECK(device);
    id<MTLLibrary> library = make_library(device);
    test_scale_switch(device, library);
    test_chrome_covers_grid(device, library);
    test_metal(device, library);
    printf("render_tests passed\n");
    return 0;
}
