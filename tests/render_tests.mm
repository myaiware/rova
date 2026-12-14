#import <Metal/Metal.h>

#include "core/arena.hpp"
#include "core/er_model.hpp"
#include "core/schema_model.hpp"
#include "core/table_store.hpp"
#include "render/chrome_view.hpp"
#include "render/er_export.hpp"
#include "render/er_palette.hpp"
#include "render/glyph_atlas.hpp"
#include "render/grid_view.hpp"
#include "render/hud.hpp"
#include "render/er_view.hpp"
#include "render/metal_renderer.hpp"
#include "render/sidebar_view.hpp"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>

#include <dlfcn.h>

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

static bool fill_text_store(TableStore& store, uint64_t rows) {
    if (!store.begin_materialized(3)) {
        return false;
    }
    const char* names[3] = {"a", "b", "c"};
    for (uint32_t c = 0; c < 3; ++c) {
        if (!store.set_column(c, {names[c], 1}, CellKind::Text, 12)) {
            return false;
        }
    }
    store.publish_schema();
    for (uint64_t r = 0; r < rows; ++r) {
        CellSlice* row = store.append_row();
        if (!row) {
            return false;
        }
        for (uint32_t c = 0; c < 3; ++c) {
            uint32_t offset = 0;
            char* bytes = store.alloc_bytes(4, &offset);
            if (!bytes) {
                return false;
            }
            memcpy(bytes, "WWWW", 4);
            row[c] = make_cell(offset, 4, CellKind::Text);
        }
    }
    store.publish_rows();
    store.finish(LoadState::Done, {"", 0});
    return true;
}

static void test_cell_rect() {
    CTFontRef font = menlo();
    GlyphAtlas atlas;
    CHECK(atlas.init(font, nullptr, 12, 2, 16));
    CFRelease(font);
    const uint64_t counts[2] = {9999, 10000};
    const double scrolls[4] = {0.0, 22.0 * 4000, 22.0 * 4000 + 7.25, 1e9};
    uint32_t checks = 0;
    for (uint64_t rows : counts) {
        TableStore store;
        CHECK(fill_text_store(store, rows));
        GridView view;
        view.attach(&store);
        view.set_char_width(atlas.advance_pt());
        view.set_viewport({900, 600, 2, 28, 78, 0});
        CHECK(view.sync());
        RectPt rect = {};
        CHECK(!view.cell_rect(rows, 0, &rect) && !view.cell_rect(0, 3, &rect));
        for (double scroll : scrolls) {
            view.scroll_to_row(0);
            view.scroll_by(0, scroll);
            uint64_t first = view.first_visible_row();
            for (uint64_t r = first; r < first + 6 && r < rows; ++r) {
                for (uint32_t c = 0; c < 3; ++c) {
                    CHECK(view.cell_rect(r, c, &rect));
                    uint64_t hr = 0;
                    uint32_t hc = 0;
                    if (rect.y + rect.h * 0.5f < 28 + kHeaderHeightPt || rect.y + rect.h * 0.5f >= 600) {
                        continue;
                    }
                    CHECK(view.hit_test_cell(rect.x + rect.w * 0.5f, rect.y + rect.h * 0.5f, &hr, &hc));
                    CHECK(hr == r && hc == c);
                    ++checks;
                }
            }
        }
        view.scroll_to_row(0);
        view.scroll_by(50, 0);
        CHECK(view.cell_rect(0, 1, &rect));
        uint64_t hr = 0;
        uint32_t hc = 0;
        CHECK(view.hit_test_cell(rect.x + rect.w * 0.5f, rect.y + rect.h * 0.5f, &hr, &hc) && hr == 0 && hc == 1);
        store.release();
    }
    CHECK(checks > 30);
    printf("cell_rect ok: %u cells\n", checks);
}

struct QuadHit {
    uint32_t solids;
    uint32_t glyphs;
};

static QuadHit count_in_rect(const GpuQuad* q, uint32_t n, float x0, float y0, float x1, float y1, uint32_t color,
                             bool match_color) {
    QuadHit hit = {0, 0};
    for (uint32_t i = 0; i < n; ++i) {
        if (q[i].x < x0 - 0.5f || q[i].y < y0 - 0.5f || q[i].x + q[i].w > x1 + 0.5f || q[i].y + q[i].h > y1 + 0.5f) {
            continue;
        }
        if (q[i].flags == kQuadSolid) {
            hit.solids += (!match_color || q[i].color == color) ? 1 : 0;
        } else if (!match_color || q[i].color == color) {
            ++hit.glyphs;
        }
    }
    return hit;
}

static void test_grid_edits() {
    CTFontRef font = menlo();
    GlyphAtlas atlas;
    CHECK(atlas.init(font, nullptr, 12, 2, 16));
    CFRelease(font);
    TableStore store;
    CHECK(fill_text_store(store, 200));
    GridView view;
    view.attach(&store);
    view.set_char_width(atlas.advance_pt());
    view.set_viewport({900, 600, 2, 28, 78, 0});
    CHECK(view.sync());
    Arena arena;
    CHECK(arena.reserve(kMaxQuadsPerPass * sizeof(GpuQuad)));
    GpuQuad* quads = arena.alloc_array<GpuQuad>(kMaxQuadsPerPass);
    CHECK(quads);
    const GridChrome chrome = {nullptr, 0, {nullptr, 0}};
    const uint32_t tint = rgba(0x4A, 0x3B, 0x16);
    const uint32_t null_color = rgba(0x6B, 0x70, 0x79);
    const uint32_t text_color = rgba(0xD7, 0xDA, 0xE0);

    EditSet edits;
    CHECK(edits.set(3, 1, {"xy", 2}, false));
    CHECK(edits.set(5, 2, {nullptr, 0}, true));
    CHECK(edits.set(7, 0, {"gone", 4}, false));
    CHECK(edits.set(9000, 0, {"far", 3}, false));

    RectPt r31 = {}, r52 = {}, r70 = {};
    CHECK(view.cell_rect(3, 1, &r31) && view.cell_rect(5, 2, &r52) && view.cell_rect(7, 0, &r70));
    auto px = [](const RectPt& r, float* x0, float* y0, float* x1, float* y1) {
        *x0 = std::round(r.x * 2);
        *y0 = std::round(r.y * 2);
        *x1 = std::round((r.x + r.w) * 2);
        *y1 = std::round((r.y + r.h) * 2);
    };
    float x0, y0, x1, y1;
    px(r31, &x0, &y0, &x1, &y1);
    uint32_t n = view.build(atlas, chrome, quads, kMaxQuadsPerPass);
    QuadHit before = count_in_rect(quads, n, x0, y0, x1, y1, text_color, true);
    CHECK(before.glyphs == 4 && count_in_rect(quads, n, x0, y0, x1, y1, tint, true).solids == 0);
    GpuQuad w_glyph = {};
    for (uint32_t i = 0; i < n; ++i) {
        if (quads[i].flags == kQuadGlyph && quads[i].x >= x0 && quads[i].x < x1 && quads[i].y >= y0 &&
            quads[i].y < y1) {
            w_glyph = quads[i];
        }
    }
    CHECK(w_glyph.w != 0);

    view.clear_dirty();
    view.set_edits(&edits);
    CHECK(view.dirty());
    n = view.build(atlas, chrome, quads, kMaxQuadsPerPass);
    bool exact_tint = false;
    for (uint32_t i = 0; i < n; ++i) {
        exact_tint |= quads[i].flags == kQuadSolid && quads[i].color == tint && quads[i].x == x0 &&
                      quads[i].y == y0 && quads[i].w == x1 - x0 && quads[i].h == y1 - y0;
    }
    CHECK(exact_tint);
    QuadHit after = count_in_rect(quads, n, x0, y0, x1, y1, text_color, true);
    CHECK(after.glyphs == 2);
    for (uint32_t i = 0; i < n; ++i) {
        bool inside = quads[i].x >= x0 && quads[i].x < x1 && quads[i].y >= y0 && quads[i].y < y1;
        CHECK(!(inside && quads[i].flags == kQuadGlyph && quads[i].u == w_glyph.u && quads[i].v == w_glyph.v));
    }

    px(r52, &x0, &y0, &x1, &y1);
    CHECK(count_in_rect(quads, n, x0, y0, x1, y1, tint, true).solids == 1);
    CHECK(count_in_rect(quads, n, x0, y0, x1, y1, null_color, true).glyphs == 4);
    CHECK(count_in_rect(quads, n, x0, y0, x1, y1, text_color, true).glyphs == 0);

    px(r70, &x0, &y0, &x1, &y1);
    CHECK(count_in_rect(quads, n, x0, y0, x1, y1, text_color, true).glyphs == 4);

    view.set_cursor(7, 0);
    n = view.build(atlas, chrome, quads, kMaxQuadsPerPass);
    CHECK(view.cell_rect(7, 0, &r70));
    px(r70, &x0, &y0, &x1, &y1);
    uint32_t border = rgba(0x4C, 0x8D, 0xF6);
    bool border_seen = false;
    for (uint32_t i = 0; i < n; ++i) {
        border_seen |= quads[i].flags == kQuadSolid && quads[i].color == border && quads[i].x == x0 &&
                       quads[i].y == y0 && quads[i].w == x1 - x0;
    }
    CHECK(border_seen);

    uint32_t tiny = view.build(atlas, chrome, quads, 40);
    CHECK(tiny == 40);
    view.set_edits(nullptr);
    CHECK(view.build(atlas, chrome, quads, kMaxQuadsPerPass) > 0);
    edits.clear(false);
    store.release();
    printf("grid edits ok\n");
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

static void test_sidebar_layout() {
    ChromeView chrome;
    chrome.set_viewport({1280, 800, 2, 28, 78, 456});
    for (int editor = 0; editor < 2; ++editor) {
        WorkspaceLayout old = chrome.layout(editor, 300);
        WorkspaceLayout hidden = chrome.layout(editor, 300, 0);
        CHECK(memcmp(&old, &hidden, sizeof old) == 0);
        CHECK(hidden.sidebar.w == 0 && hidden.sidebar.x == 0 && hidden.sidebar_splitter.w == 0);
        CHECK(hidden.editor.x == 0 && hidden.results.x == 0 && hidden.results.w == 1280);
        CHECK(chrome.layout(editor, 300, -5).results.x == 0);
    }

    WorkspaceLayout shown = chrome.layout(true, 300, kSidebarDefaultWidthPt);
    CHECK(shown.sidebar.x == 0 && shown.sidebar.y == 28 && shown.sidebar.w == kSidebarDefaultWidthPt);
    CHECK(shown.sidebar.y + shown.sidebar.h == shown.status_bar.y);
    CHECK(shown.sidebar_splitter.x == shown.sidebar.w && shown.sidebar_splitter.w == kSidebarSplitterWidthPt);
    CHECK(shown.sidebar_splitter.y == 28 && shown.sidebar_splitter.h == shown.sidebar.h);
    const float left = shown.sidebar.w + shown.sidebar_splitter.w;
    CHECK(shown.editor.x == left && shown.splitter.x == left && shown.results.x == left);
    CHECK(shown.editor.w == 1280 - left && shown.splitter.w == shown.editor.w && shown.results.w == shown.editor.w);
    CHECK(shown.tab_bar.w == 1280 && shown.status_bar.w == 1280 && shown.tab_bar.x == 0);
    CHECK(shown.editor.h == 300 && shown.results.y + shown.results.h == shown.status_bar.y);
    WorkspaceLayout flat = chrome.layout(false, 300, kSidebarDefaultWidthPt);
    CHECK(flat.results.x == left && flat.results.y == 28 && flat.results.w == 1280 - left && flat.editor.h == 0);
    CHECK(chrome.results_viewport(shown).width_pt == 1280 - left);

    CHECK(chrome.layout(true, 300, 10).sidebar.w == kSidebarMinWidthPt);
    CHECK(chrome.layout(true, 300, 5000).sidebar.w == kSidebarMaxWidthPt);
    CHECK(chrome.layout(true, 300, 333).sidebar.w == 333);

    // Narrower than min sidebar + min main: the sidebar keeps its minimum and the main area shrinks.
    chrome.set_viewport({400, 300, 2, 28, 0, 0});
    WorkspaceLayout tight = chrome.layout(true, 100, 300);
    CHECK(tight.sidebar.w == kSidebarMinWidthPt);
    CHECK(tight.results.x == kSidebarMinWidthPt + kSidebarSplitterWidthPt && tight.results.w == 400 - tight.results.x);
    chrome.set_viewport({200, 300, 2, 28, 0, 0});
    WorkspaceLayout slim = chrome.layout(true, 100, 300);
    CHECK(slim.sidebar.w == kSidebarMinWidthPt && slim.results.w == 200 - slim.results.x && slim.results.w > 0);
    // Narrower than the minimum sidebar: the sidebar never grows past the window.
    chrome.set_viewport({100, 300, 2, 28, 0, 0});
    WorkspaceLayout tiny = chrome.layout(true, 100, 300);
    CHECK(tiny.sidebar.w + tiny.sidebar_splitter.w <= 100 && tiny.results.w >= 0 && tiny.editor.w >= 0);
    CHECK(tiny.results.x + tiny.results.w <= 100);

    chrome.set_viewport({800, 400, 2, 28, 0, 0});
    WorkspaceLayout clamped = chrome.layout(true, 100, 900);
    CHECK(clamped.sidebar.w == 800 - kMainMinWidthPt - 1 && clamped.results.w >= kMainMinWidthPt);

    const float scales[3] = {1, 1.5f, 2};
    for (float scale : scales) {
        chrome.set_viewport({1280.3f, 800.7f, scale, 27.9f, 10, 10});
        WorkspaceLayout odd = chrome.layout(true, 41.3f, 187.3f);
        CHECK(std::fabs(odd.sidebar.w - std::round(187.3f * scale) / scale) < 1e-3f);
        CHECK(snapped(odd.sidebar, scale) && snapped(odd.sidebar_splitter, scale) && snapped(odd.editor, scale));
        CHECK(snapped(odd.splitter, scale) && snapped(odd.results, scale));
        CHECK(on_pixels(odd.sidebar.w, scale) && on_pixels(odd.sidebar_splitter.x + odd.sidebar_splitter.w, scale));
        CHECK(on_pixels(odd.results.x, scale) && on_pixels(odd.results.x + odd.results.w, scale));
        CHECK(odd.sidebar_splitter.w * scale >= 1 - 1e-3f);
    }
    printf("sidebar layout ok\n");
}

static const float kSplitterSlopPt = 3.0f;

static void test_sidebar_chrome_hits() {
    CTFontRef font = menlo();
    GlyphAtlas atlas;
    CHECK(atlas.init(font, nullptr, 12, 2, 16));
    CFRelease(font);
    Arena arena;
    CHECK(arena.reserve(kMaxQuadsPerPass * sizeof(GpuQuad)));
    GpuQuad* quads = arena.alloc_array<GpuQuad>(kMaxQuadsPerPass);
    CHECK(quads);

    ChromeView chrome;
    chrome.set_viewport({1280, 800, 2, 28, 78, 456});
    WorkspaceLayout layout = chrome.layout(true, 300, 240);
    WorkspaceTab tabs[1] = {{{"Query 1", 7}, true, true, false}};
    WorkspaceChrome wc = {tabs, 1, true, {"ok", 2}, {nullptr, 0}};
    uint32_t n = chrome.build(atlas, wc, layout, quads, kMaxQuadsPerPass);
    CHECK(n > 0 && finite_quads(quads, n));
    const float line_x = layout.sidebar_splitter.x;
    uint32_t line_quads = 0;
    for (uint32_t i = 0; i < n; ++i) {
        line_quads += quads[i].flags == kQuadSolid && quads[i].x == line_x * 2 && quads[i].w == 2 &&
                      quads[i].y == 56 && quads[i].h == layout.sidebar_splitter.h * 2;
    }
    CHECK(line_quads == 1);
    const float mid = layout.sidebar_splitter.y + 100;
    CHECK(chrome.hit_test(line_x, mid).kind == ChromeHitKind::SidebarSplitter);
    CHECK(chrome.hit_test(line_x - kSplitterSlopPt + 0.5f, mid).kind == ChromeHitKind::SidebarSplitter);
    CHECK(chrome.hit_test(line_x + 1 + kSplitterSlopPt - 0.5f, mid).kind == ChromeHitKind::SidebarSplitter);
    CHECK(chrome.hit_test(line_x - kSplitterSlopPt - 1, mid).kind == ChromeHitKind::None);
    CHECK(chrome.hit_test(line_x + 1 + kSplitterSlopPt + 1, mid).kind == ChromeHitKind::None);
    CHECK(chrome.hit_test(line_x, layout.status_bar.y + 2).kind == ChromeHitKind::None);
    CHECK(chrome.hit_test(line_x, 20).kind != ChromeHitKind::SidebarSplitter);
    CHECK(chrome.hit_test(layout.results.x + 100, layout.splitter.y + 2).kind == ChromeHitKind::Splitter);

    // The splitter starts below the tab bar, which keeps its own hits.
    ChromeView overlap;
    overlap.set_viewport({1280, 800, 2, 28, 0, 0});
    WorkspaceLayout ol = overlap.layout(true, 300, 140);
    n = overlap.build(atlas, wc, ol, quads, kMaxQuadsPerPass);
    CHECK(overlap.hit_test(20, 14).kind == ChromeHitKind::Tab);
    CHECK(overlap.hit_test(ol.sidebar_splitter.x, ol.tab_bar.h - 0.5f).kind != ChromeHitKind::SidebarSplitter);

    n = chrome.build(atlas, wc, chrome.layout(true, 300, 0), quads, kMaxQuadsPerPass);
    CHECK(chrome.hit_test(line_x, mid).kind == ChromeHitKind::None);
    printf("sidebar chrome ok\n");
}

static void test_sidebar_view() {
    CTFontRef font = menlo();
    GlyphAtlas atlas;
    CHECK(atlas.init(font, nullptr, 12, 2, 16));
    CFRelease(font);
    Arena arena;
    CHECK(arena.reserve(kMaxQuadsPerPass * sizeof(GpuQuad)));
    GpuQuad* quads = arena.alloc_array<GpuQuad>(kMaxQuadsPerPass);
    CHECK(quads);

    SidebarView view;
    view.set_char_width(atlas.advance_pt());
    view.set_viewport({240, 326, 2, 0, 0, 0});
    const double rh = kSidebarRowHeightPt;
    const double area = 326 - kSidebarFilterHeightPt;
    CHECK(view.visible_row_capacity() == uint32_t(std::ceil(area / rh)) + 1);
    CHECK(view.page_rows() == uint32_t(std::floor(area / rh)));
    CHECK(view.max_scroll_y() == 0 && view.scroll_y() == 0 && view.first_visible_row() == 0);

    view.set_row_count(10);
    view.scroll_by(500);
    CHECK(view.scroll_y() == 0);
    view.set_row_count(1000);
    CHECK(view.max_scroll_y() == 1000 * rh - area);
    view.scroll_by(-30);
    CHECK(view.scroll_y() == 0);
    view.scroll_by(rh * 5 + 3);
    CHECK(view.first_visible_row() == 5 && view.scroll_y() == rh * 5 + 3);
    view.scroll_by(1e12);
    CHECK(view.scroll_y() == view.max_scroll_y());
    view.set_row_count(20);
    CHECK(view.scroll_y() == 20 * rh - area);
    view.set_viewport({240, 800, 2, 0, 0, 0});
    CHECK(view.scroll_y() == 0);
    view.set_viewport({240, 326, 2, 0, 0, 0});

    view.set_row_count(100);
    view.scroll_by(-1e9);
    view.scroll_to_row(5);
    CHECK(view.scroll_y() == 0);
    view.scroll_to_row(50);
    CHECK(view.scroll_y() == 51 * rh - area);
    double at = view.scroll_y();
    view.scroll_to_row(50);
    CHECK(view.scroll_y() == at);
    view.scroll_to_row(30);
    CHECK(view.scroll_y() == 30 * rh);
    view.scroll_to_row(31);
    CHECK(view.scroll_y() == 30 * rh);
    view.scroll_to_row(99);
    CHECK(view.scroll_y() == view.max_scroll_y());
    view.scroll_to_row(100000);
    CHECK(view.scroll_y() == view.max_scroll_y());

    // 10M rows: the offset stays exact in double.
    view.set_row_count(10000000);
    view.scroll_to_row(9999999);
    CHECK(view.scroll_y() == 1e7 * rh - area && view.first_visible_row() == 9999999 - view.page_rows());
    view.set_row_count(0);
    CHECK(view.scroll_y() == 0);

    view.set_viewport({240, 20, 2, 0, 0, 0});
    CHECK(view.page_rows() == 1 && view.visible_row_capacity() == 1);
    view.set_viewport({240, 326, 2, 0, 0, 0});

    SidebarRow rows[8];
    rows[0] = {{"public", 6}, {nullptr, 0}, 0, SidebarIcon::Schema, SidebarDisclosure::Expanded};
    rows[1] = {{"Tables", 6}, {"3", 1}, 1, SidebarIcon::Folder, SidebarDisclosure::Expanded};
    rows[2] = {{"users", 5}, {nullptr, 0}, 2, SidebarIcon::Table, SidebarDisclosure::Collapsed};
    rows[3] = {{"id", 2}, {"bigint", 6}, 3, SidebarIcon::KeyColumn, SidebarDisclosure::None};
    rows[4] = {{"name", 4}, {"text", 4}, 3, SidebarIcon::Column, SidebarDisclosure::None};
    rows[5] = {{"a_view_with_a_very_long_name_that_cannot_fit_in_the_pane", 53}, {"view", 4}, 2, SidebarIcon::View,
               SidebarDisclosure::Collapsed};
    rows[6] = {{"mv", 2}, {nullptr, 0}, 2, SidebarIcon::MatView, SidebarDisclosure::None};
    rows[7] = {{"deep", 4}, {"x", 1}, 200, SidebarIcon::Table, SidebarDisclosure::Collapsed};
    view.set_row_count(8);
    SidebarChrome sc = {{nullptr, 0}, {"Filter", 6}, {nullptr, 0}, 2, true};
    uint32_t n = view.build(atlas, sc, rows, 8, quads, kMaxQuadsPerPass);
    CHECK(n > 20 && finite_quads(quads, n));
    for (uint32_t cp : {0x25B8u, 0x25BEu}) {
        GlyphRef g = atlas.glyph(cp, FontFace::Regular);
        uint32_t lit = 0;
        for (uint32_t y = g.y; y < g.y + g.h; ++y) {
            for (uint32_t x = g.x; x < g.x + g.w; ++x) {
                lit += atlas.pixels().base()[size_t(y) * atlas.pitch() + x] > 0;
            }
        }
        CHECK(g.w > 0 && lit > 0);
    }
    const float pane_w = 240 * 2;
    for (uint32_t i = 0; i < n; ++i) {
        CHECK(quads[i].x >= 0 && quads[i].x + quads[i].w <= pane_w);
    }
    CHECK(quads[0].x == 0 && quads[0].y == 0 && quads[0].w == pane_w);
    const float selected_y = std::round((kSidebarFilterHeightPt + 2 * kSidebarRowHeightPt) * 2);
    auto selections = [&](uint32_t count) {
        uint32_t found = 0;
        for (uint32_t i = 0; i < count; ++i) {
            found += quads[i].flags == kQuadSolid && quads[i].x == 0 && quads[i].w == pane_w &&
                     quads[i].y == selected_y && quads[i].h == kSidebarRowHeightPt * 2;
        }
        return found;
    };
    CHECK(selections(n) == 1);
    sc.focused = false;
    uint32_t n_idle = view.build(atlas, sc, rows, 8, quads, kMaxQuadsPerPass);
    CHECK(selections(n_idle) == 1 && n_idle == n);
    sc.selected_row = kNoSidebarRow;
    CHECK(view.build(atlas, sc, rows, 8, quads, kMaxQuadsPerPass) == n - 1);
    sc.selected_row = 2;
    sc.focused = true;

    SidebarChrome msg = sc;
    msg.message = {"Loading", 7};
    uint32_t n_msg = view.build(atlas, msg, rows, 8, quads, kMaxQuadsPerPass);
    CHECK(n_msg > 0 && n_msg < n / 2 && selections(n_msg) == 0);
    CHECK(view.build(atlas, msg, nullptr, 0, quads, kMaxQuadsPerPass) == n_msg);

    // No write past the capacity.
    for (uint32_t cap = 0; cap < 40; ++cap) {
        for (uint32_t i = 0; i < 64; ++i) {
            quads[cap + i].w = -7;
        }
        uint32_t got = view.build(atlas, sc, rows, 8, quads, cap);
        CHECK(got == std::min(cap, n));
        CHECK(quads[cap].w == -7);
    }
    CHECK(view.build(atlas, sc, nullptr, 0, quads, kMaxQuadsPerPass) > 0);

    view.set_viewport({60, 326, 2, 0, 0, 0});
    n = view.build(atlas, sc, rows, 8, quads, kMaxQuadsPerPass);
    for (uint32_t i = 0; i < n; ++i) {
        CHECK(quads[i].x >= 0 && quads[i].x + quads[i].w <= 120);
    }
    view.set_viewport({240, 326, 2, 0, 0, 0});

    uint32_t row = 99;
    bool disclosure = true;
    n = view.build(atlas, sc, rows, 2, quads, kMaxQuadsPerPass);
    CHECK(!view.hit_test(10, 5, &row, &disclosure) && !disclosure && row == 99);
    CHECK(view.hit_filter(10, 5) && view.hit_filter(0, 0) && !view.hit_filter(10, kSidebarFilterHeightPt));
    CHECK(!view.hit_filter(240, 5) && !view.hit_filter(-1, 5));
    // Row 2 was not part of the last build: no disclosure.
    const float y2 = kSidebarFilterHeightPt + 2 * rh + 3;
    CHECK(view.hit_test(8 + 2 * kSidebarIndentPt + 2, y2, &row, &disclosure) && row == 2 && !disclosure);

    view.build(atlas, sc, rows, 8, quads, kMaxQuadsPerPass);
    const float row_y = kSidebarFilterHeightPt + 11;
    CHECK(view.hit_test(100, row_y, &row, &disclosure) && row == 0 && !disclosure);
    CHECK(view.hit_test(8 + 2, row_y, &row, &disclosure) && row == 0 && disclosure);
    CHECK(view.hit_test(2, row_y, &row, &disclosure) && row == 0 && !disclosure);
    const float slot = std::ceil(atlas.advance_pt() * 2);
    CHECK(view.hit_test(8 + slot - 0.5f, row_y, &row, &disclosure) && disclosure);
    CHECK(view.hit_test(8 + slot + 0.5f, row_y, &row, &disclosure) && !disclosure);
    CHECK(view.hit_test(8 + 2 * kSidebarIndentPt + 2, y2, &row, &disclosure) && row == 2 && disclosure);
    CHECK(view.hit_test(8 + 1 * kSidebarIndentPt + 2, y2, &row, &disclosure) && row == 2 && !disclosure);
    const float y3 = kSidebarFilterHeightPt + 3 * rh + 3;
    CHECK(view.hit_test(8 + 3 * kSidebarIndentPt + 2, y3, &row, &disclosure) && row == 3 && !disclosure);
    CHECK(view.hit_test(8 + 3 * kSidebarIndentPt + 2, y3, &row, nullptr) && row == 3);
    CHECK(!view.hit_test(100, kSidebarFilterHeightPt + 8 * rh + 1, &row, &disclosure) && !disclosure);
    CHECK(!view.hit_test(-1, row_y, &row, &disclosure) && !view.hit_test(240, row_y, &row, &disclosure));
    CHECK(!view.hit_test(100, 326, &row, &disclosure));

    view.set_row_count(100);
    view.scroll_by(rh * 10 + 5);
    CHECK(view.hit_test(10, kSidebarFilterHeightPt + 1, &row, &disclosure) && row == 10 && !disclosure);
    CHECK(view.hit_test(10, kSidebarFilterHeightPt + 15, &row, &disclosure) && row == 10);
    CHECK(view.hit_test(10, kSidebarFilterHeightPt + 17, &row, &disclosure) && row == 11);

    SidebarView tall;
    tall.set_char_width(atlas.advance_pt());
    tall.set_viewport({240, 1200, 2, 0, 0, 0});
    tall.set_row_count(100000);
    tall.scroll_by(1234.5);
    SidebarRow full[64];
    for (uint32_t i = 0; i < 64; ++i) {
        full[i] = rows[i % 7];
    }
    uint32_t visible = std::min(tall.visible_row_capacity(), 64u);
    CHECK(visible >= 50);
    uint64_t start = monotonic_ns();
    uint32_t sink = 0;
    for (int i = 0; i < 1000; ++i) {
        sink += tall.build(atlas, sc, full, visible, quads, kMaxQuadsPerPass);
    }
    double us = double(monotonic_ns() - start) / 1000.0 / 1000.0;
    printf("sidebar view ok: %u quads, %.1f us per build\n", sink / 1000, us);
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
    CHECK(arena.reserve(page_round_up(size_t(w) * h * 4 * 4)));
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

// Sidebar quads moved into place under the chrome in one pass; the image is written for a visual check.
static void test_sidebar_render(id<MTLDevice> device, id<MTLLibrary> library) {
    CTFontRef font = menlo();
    MetalRenderer renderer;
    CHECK(renderer.init(device, library, MTLPixelFormatBGRA8Unorm, font, nullptr, 12, 2));
    CFRelease(font);
    const float scale = 2;
    const uint32_t w = 1000, h = 660;
    ChromeView chrome;
    chrome.set_viewport({w / scale, h / scale, scale, 28, 78, 120});
    WorkspaceLayout layout = chrome.layout(true, 120, 240);

    SidebarView sidebar;
    sidebar.set_char_width(renderer.atlas().advance_pt());
    sidebar.set_viewport({layout.sidebar.w, layout.sidebar.h, scale, 0, 0, 0});
    SidebarRow rows[14];
    rows[0] = {{"public", 6}, {nullptr, 0}, 0, SidebarIcon::Schema, SidebarDisclosure::Expanded};
    rows[1] = {{"Tables", 6}, {"3", 1}, 1, SidebarIcon::Folder, SidebarDisclosure::Expanded};
    rows[2] = {{"users", 5}, {nullptr, 0}, 2, SidebarIcon::Table, SidebarDisclosure::Expanded};
    rows[3] = {{"id", 2}, {"bigint", 6}, 3, SidebarIcon::KeyColumn, SidebarDisclosure::None};
    rows[4] = {{"email", 5}, {"text", 4}, 3, SidebarIcon::Column, SidebarDisclosure::None};
    rows[5] = {{"orders_with_a_really_long_table_name_here", 40}, {"int4", 4}, 2, SidebarIcon::Table,
               SidebarDisclosure::Collapsed};
    rows[6] = {{"orders", 6}, {nullptr, 0}, 2, SidebarIcon::Table, SidebarDisclosure::Collapsed};
    rows[7] = {{"Views", 5}, {"2", 1}, 1, SidebarIcon::Folder, SidebarDisclosure::Expanded};
    rows[8] = {{"active_users", 12}, {nullptr, 0}, 2, SidebarIcon::View, SidebarDisclosure::Collapsed};
    rows[9] = {{"daily_totals", 12}, {nullptr, 0}, 2, SidebarIcon::MatView, SidebarDisclosure::Collapsed};
    rows[10] = {{"audit", 5}, {nullptr, 0}, 0, SidebarIcon::Schema, SidebarDisclosure::Collapsed};
    rows[11] = {{"\xe6\x9d\xb1\xe4\xba\xac", 6}, {nullptr, 0}, 0, SidebarIcon::Schema, SidebarDisclosure::Collapsed};
    rows[12] = {{"id", 2}, {"integer", 7}, 3, SidebarIcon::KeyColumn, SidebarDisclosure::None};
    rows[13] = {{"created_at", 10}, {"timestamptz", 11}, 3, SidebarIcon::Column, SidebarDisclosure::None};
    sidebar.set_row_count(14);
    SidebarChrome sc = {{nullptr, 0}, {"Filter", 6}, {nullptr, 0}, 3, true};

    WorkspaceTab tabs[1] = {{{"Query 1", 7}, true, true, false}};
    WorkspaceChrome wc = {tabs, 1, true, {"14 rows", 7}, {"Run a query", 11}};
    id<MTLTexture> target = make_target(device, w, h);
    Arena arena;
    CHECK(arena.reserve(page_round_up(size_t(w) * h * 4 * 4)));
    uint8_t* pixels = static_cast<uint8_t*>(arena.alloc(size_t(w) * h * 4));
    CHECK(pixels);

    PassSlot slot;
    CHECK(renderer.begin_pass(&slot));
    uint32_t n = sidebar.build(renderer.atlas(), sc, rows, 14, slot.quads, slot.capacity);
    offset_quads(slot.quads, n, std::round(layout.sidebar.x * scale), std::round(layout.sidebar.y * scale));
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
    [target getBytes:pixels bytesPerRow:w * 4 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];

    auto at = [&](uint32_t x, uint32_t y) { return pixels + (size_t(y) * w + x) * 4; };
    const uint8_t* inside = at(400, 400);
    CHECK(inside[2] == 0x1A && inside[1] == 0x1B && inside[0] == 0x1F);
    const uint32_t line_px = uint32_t(layout.sidebar_splitter.x * scale);
    const uint8_t* line = at(line_px, 400);
    CHECK(line[2] == 0x2A && line[1] == 0x2C && line[0] == 0x31);
    const uint8_t* main_area = at(line_px + 40, 560);
    CHECK(main_area[2] == 0x1E && main_area[1] == 0x1F && main_area[0] == 0x23);
    char path[256];
    snprintf(path, sizeof path, "%s/sidebar_test.png", output_dir());
    write_png(path, pixels, w * 4, 0, 0, w, h, arena);
    printf("sidebar render: %u quads, %s\n", n, path);
    renderer.shutdown();
}

// nullptr stands for SQL NULL.
static bool fill_rows(TableStore& store, uint32_t columns, const char* const* cells, uint32_t rows) {
    if (!store.begin_materialized(columns)) {
        return false;
    }
    for (uint32_t c = 0; c < columns; ++c) {
        if (!store.set_column(c, {"c", 1}, CellKind::Text, 8)) {
            return false;
        }
    }
    store.publish_schema();
    for (uint32_t r = 0; r < rows; ++r) {
        CellSlice* row = store.append_row();
        if (!row) {
            return false;
        }
        for (uint32_t c = 0; c < columns; ++c) {
            const char* text = cells[r * columns + c];
            if (text == nullptr) {
                row[c] = make_cell(0, 0, CellKind::Null);
                continue;
            }
            const uint32_t len = static_cast<uint32_t>(strlen(text));
            uint32_t offset = 0;
            char* bytes = store.alloc_bytes(len, &offset);
            if (!bytes) {
                return false;
            }
            memcpy(bytes, text, len);
            row[c] = make_cell(offset, len, CellKind::Text);
        }
    }
    store.publish_rows();
    store.finish(LoadState::Done, {"", 0});
    return true;
}

struct ErFixture {
    TableStore catalog;
    TableStore keys;
    SchemaModel schema;
    ErModel model;
    ErDiagram diagram;
};

// customers <- orders (optional) <- order_items (mandatory, part of its key), and a table without keys.
static void make_er_fixture(ErFixture& f, float advance_pt) {
    static const char* const catalog[] = {
        "public", "customers",   "table", "id",          "integer", "1", "1",
        "public", "customers",   "table", "name",        "text",    "0", nullptr,
        "public", "order_items", "table", "order_id",    "integer", "1", "1",
        "public", "order_items", "table", "line",        "integer", "1", "2",
        "public", "order_items", "table", "product",     "text",    "0", nullptr,
        "public", "orders",      "table", "id",          "integer", "1", "1",
        "public", "orders",      "table", "customer_id", "integer", "0", nullptr,
        "public", "settings",    "table", "name",        "text",    "1", "1",
    };
    static const char* const keys[] = {
        "public", "order_items", "items_order_fk",    "1", "order_id",    "public", "orders",    "id",
        "public", "orders",      "orders_customer_fk", "1", "customer_id", "public", "customers", "id",
    };
    CHECK(fill_rows(f.catalog, kCatalogColumns, catalog, 8));
    CHECK(fill_rows(f.keys, kKeysColumns, keys, 2));
    CHECK(f.schema.build(f.catalog, false));
    CHECK(f.model.build(f.schema, &f.keys, {"public", 6}, false, false));
    CHECK(f.model.entity_count() == 4 && f.model.relation_count() == 2);
    CHECK(f.diagram.layout(f.model, er_metrics(advance_pt)));
}

// Tables with keys to earlier tables, some to later ones (cycles) and some to themselves.
static void make_random_er(ErFixture& f, uint32_t tables, float advance_pt) {
    constexpr uint32_t kMaxTables = 400;
    static char names[kMaxTables][8];
    static char key_names[kMaxTables * 3][12];
    static const char* const columns[] = {"id", "customer_id", "status", "created_at", "amount", "note_text"};
    static const char* catalog[kMaxTables * 6 * kCatalogColumns];
    static const char* keys[kMaxTables * 3 * kKeysColumns];
    CHECK(tables <= kMaxTables);
    uint32_t cat_rows = 0;
    uint32_t key_rows = 0;
    uint32_t seed = 7;
    auto next = [&](uint32_t bound) {
        seed = seed * 1103515245u + 12345u;
        return (seed >> 16) % bound;
    };
    for (uint32_t t = 0; t < tables; ++t) {
        snprintf(names[t], sizeof names[t], "t%03u", t);
        for (uint32_t c = 0; c < 2 + t % 5; ++c) {
            const char** row = catalog + cat_rows++ * kCatalogColumns;
            row[0] = "public";
            row[1] = names[t];
            row[2] = "table";
            row[3] = columns[c];
            row[4] = c == 0 ? "bigint" : "character varying";
            row[5] = c % 2 == 0 ? "1" : "0";
            row[6] = c == 0 ? "1" : nullptr;
        }
    }
    for (uint32_t t = 1; t < tables; ++t) {
        for (uint32_t k = 0, count = 1 + next(3); k < count; ++k) {
            const uint32_t pick = next(20);
            const uint32_t parent = pick == 0 ? t : pick == 1 ? next(tables) : next(t);
            snprintf(key_names[key_rows], sizeof key_names[key_rows], "f%03u_%u", t, k);
            const char** row = keys + key_rows * kKeysColumns;
            row[0] = "public";
            row[1] = names[t];
            row[2] = key_names[key_rows];
            row[3] = "1";
            row[4] = columns[1 + next(1 + t % 5)];
            row[5] = "public";
            row[6] = names[parent];
            row[7] = "id";
            ++key_rows;
        }
    }
    CHECK(fill_rows(f.catalog, kCatalogColumns, catalog, cat_rows));
    CHECK(fill_rows(f.keys, kKeysColumns, keys, key_rows));
    CHECK(f.schema.build(f.catalog, false));
    CHECK(f.model.build(f.schema, &f.keys, {"public", 6}, false, false));
    CHECK(f.model.entity_count() == tables && f.model.relation_count() == key_rows);
    CHECK(f.diagram.layout(f.model, er_metrics(advance_pt)));
}

static uint32_t count_flags(const GpuQuad* q, uint32_t n, uint32_t flags) {
    uint32_t count = 0;
    for (uint32_t i = 0; i < n; ++i) {
        count += q[i].flags == flags ? 1 : 0;
    }
    return count;
}

static uint32_t count_color(const GpuQuad* q, uint32_t n, uint32_t color) {
    uint32_t count = 0;
    for (uint32_t i = 0; i < n; ++i) {
        count += q[i].color == color ? 1 : 0;
    }
    return count;
}

static void test_er_view() {
    CTFontRef font = menlo();
    GlyphAtlas atlas;
    CHECK(atlas.init(font, nullptr, 12, 2, 16));
    CFRelease(font);
    ErFixture f;
    make_er_fixture(f, atlas.advance_pt());
    const ErDiagram& d = f.diagram;

    Arena arena;
    CHECK(arena.reserve(kMaxQuadsPerPass * sizeof(GpuQuad)));
    GpuQuad* quads = arena.alloc_array<GpuQuad>(kMaxQuadsPerPass);
    CHECK(quads);

    ErView view;
    view.set_viewport({1280, 800, 2, 0, 0, 0});
    CHECK(view.build(atlas, kNoBox, quads, kMaxQuadsPerPass) == 1);
    view.set_diagram(&d);
    const uint32_t n = view.build(atlas, kNoBox, quads, kMaxQuadsPerPass);
    CHECK(n > 1 && finite_quads(quads, n));
    // Crow's feet and the optional parent's circle need diagonal lines.
    CHECK(count_flags(quads, n, kQuadLine) + count_flags(quads, n, kQuadLineRising) >= 10);
    CHECK(count_flags(quads, n, kQuadGlyph) > 40);
    CHECK(count_color(quads, n, rgba(0x4C, 0x8D, 0xF6)) == 0);

    // The selected table gets an accent border and both its keys the accent colour.
    const uint32_t orders = 2;
    CHECK(f.model.entity(orders).name.len == 6 && memcmp(f.model.entity(orders).name.ptr, "orders", 6) == 0);
    const uint32_t selected = view.build(atlas, orders, quads, kMaxQuadsPerPass);
    CHECK(count_color(quads, selected, rgba(0x4C, 0x8D, 0xF6)) == 4);
    CHECK(count_color(quads, selected, rgba(0x6F, 0xA6, 0xFF)) > 6);

    // The diagram fits, so it does not scroll; hits follow the boxes.
    view.scroll_by(1e6, 1e6);
    CHECK(view.scroll_x() == 0 && view.scroll_y() == 0);
    const ErBox& b = d.box(orders);
    CHECK(view.box_at(float(b.x + b.w / 2), float(b.y + b.h / 2)) == orders);
    CHECK(view.box_at(-1, 10) == kNoBox && view.box_at(float(d.width() + 1), 10) == kNoBox);

    // A small pane scrolls a box into view and draws less.
    view.set_viewport({160, 120, 2, 0, 0, 0});
    view.scroll_to_box(1);
    const ErBox& items = d.box(1);
    CHECK(view.box_at(float(items.x - view.scroll_x() + 4), float(items.y - view.scroll_y() + 4)) == 1);
    const uint32_t small = view.build(atlas, kNoBox, quads, kMaxQuadsPerPass);
    CHECK(small < n && finite_quads(quads, small));
    view.scroll_by(-1e6, -1e6);
    CHECK(view.scroll_x() == 0 && view.scroll_y() == 0);
    view.scroll_by(1e6, 1e6);
    CHECK(view.scroll_x() == view.max_scroll_x() && view.scroll_y() == view.max_scroll_y());
    CHECK(view.max_scroll_x() == d.width() - 160 && view.max_scroll_y() == d.height() - 120);

    // A dense diagram on a large display builds well under a millisecond and within the quads the frame leaves it.
    ErFixture big;
    make_random_er(big, 400, atlas.advance_pt());
    view.set_diagram(&big.diagram);
    view.set_viewport({2560, 1440, 2, 0, 0, 0});
    const uint32_t budget = kMaxQuadsPerPass - 1024 - 16384;
    uint32_t most = 0;
    uint64_t total = 0;
    const uint64_t start = monotonic_ns();
    const uint32_t kBuilds = big.diagram.box_count();
    for (uint32_t i = 0; i < kBuilds; ++i) {
        view.scroll_to(big.diagram.box(i).x - 40, big.diagram.box(i).y - 40);
        const uint32_t built = view.build(atlas, i, quads, budget);
        most = std::max(most, built);
        total += built;
    }
    const double us = double(monotonic_ns() - start) / 1000.0 / kBuilds;
    printf("er view ok: %u boxes, %u keys, %.0fx%.0f pt, %llu quads on average, %u at most, %.1f us per build\n",
           big.diagram.box_count(), big.diagram.edge_count(), big.diagram.width(), big.diagram.height(),
           (unsigned long long)(total / kBuilds), most, us);
    CHECK(most < budget);
    CHECK(us < 1000.0);
}

static void test_er_render(id<MTLDevice> device, id<MTLLibrary> library) {
    CTFontRef font = menlo();
    MetalRenderer renderer;
    CHECK(renderer.init(device, library, MTLPixelFormatBGRA8Unorm, font, nullptr, 12, 2));
    CFRelease(font);
    ErFixture f;
    make_er_fixture(f, renderer.atlas().advance_pt());
    const ErDiagram& d = f.diagram;
    const float scale = 2;
    const uint32_t w = uint32_t(std::ceil(d.width() * scale)), h = uint32_t(std::ceil(d.height() * scale));
    ErView view;
    view.set_viewport({w / scale, h / scale, scale, 0, 0, 0});
    view.set_diagram(&d);

    id<MTLTexture> target = make_target(device, w, h);
    Arena arena;
    CHECK(arena.reserve(page_round_up(size_t(w) * h * 4 * 4)));
    uint8_t* pixels = static_cast<uint8_t*>(arena.alloc(size_t(w) * h * 4));
    CHECK(pixels);
    PassSlot slot;
    CHECK(renderer.begin_pass(&slot));
    const uint32_t n = view.build(renderer.atlas(), 2, slot.quads, slot.capacity);
    PassTarget pt = {};
    pt.texture = target;
    pt.clear = true;
    pt.clear_rgba[3] = 1;
    pt.wait_until_completed = true;
    CHECK(renderer.end_pass(slot, n, pt));
    renderer.wait_idle();
    [target getBytes:pixels bytesPerRow:w * 4 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];

    auto at = [&](double x_pt, double y_pt) {
        const uint32_t x = uint32_t(std::floor(x_pt * scale)), y = uint32_t(std::floor(y_pt * scale));
        return pixels + (size_t(y) * w + x) * 4;
    };
    auto is = [](const uint8_t* p, uint32_t color) {
        return p[2] == (color & 0xFF) && p[1] == ((color >> 8) & 0xFF) && p[0] == ((color >> 16) & 0xFF);
    };
    const ErBox& customers = d.box(0);
    CHECK(is(at(customers.x + customers.w / 2, customers.y + customers.h - 3), rgba(0x26, 0x28, 0x2E)));
    CHECK(is(at(customers.x + customers.w - 3, customers.y + 3), rgba(0x2F, 0x32, 0x39)));
    CHECK(is(at(customers.x + 0.25, customers.y + customers.h / 2), rgba(0x44, 0x48, 0x51)));
    const ErBox& orders = d.box(2);
    CHECK(is(at(orders.x + 0.25, orders.y + orders.h / 2), rgba(0x4C, 0x8D, 0xF6)));
    CHECK(is(at(orders.x + 1.5, orders.y + orders.h / 2), rgba(0x4C, 0x8D, 0xF6)));
    CHECK(is(at(4, 4), rgba(0x1E, 0x1F, 0x23)));

    // The middle of every diagonal stroke is drawn, a few points beside it is not.
    uint32_t diagonals = 0;
    for (uint32_t i = 0; i < d.edge_count(); ++i) {
        const ErEdge& e = d.edge(i);
        for (uint32_t s = 0; s < e.segment_count; ++s) {
            const ErSegment& g = d.segment(e.first_segment + s);
            if (g.x0 == g.x1 || g.y0 == g.y1) {
                continue;
            }
            ++diagonals;
            const uint8_t* mid = at((g.x0 + g.x1) / 2, (g.y0 + g.y1) / 2);
            CHECK(mid[2] > 0x1E + 30 && mid[0] > 0x23 + 30);
        }
    }
    CHECK(diagonals >= 10);
    const ErBox& items = d.box(1);
    const double foot_x = items.x - d.metrics().mark / 2;
    const double foot_y = items.y + d.metrics().header_h + d.metrics().row_h / 2;
    CHECK(is(at(foot_x, foot_y - d.metrics().mark), rgba(0x1E, 0x1F, 0x23)));

    char path[256];
    snprintf(path, sizeof path, "%s/er_test.png", output_dir());
    write_png(path, pixels, w * 4, 0, 0, w, h, arena);
    printf("er render: %u quads, %u diagonal strokes, %s\n", n, diagonals, path);
    renderer.shutdown();
}

static bool bitmap_is(const ErBitmap& b, double scale, double x_pt, double y_pt, uint32_t color) {
    const uint32_t x = uint32_t(std::floor(x_pt * scale)), y = uint32_t(std::floor(y_pt * scale));
    const uint8_t* p = b.pixels + size_t(y) * b.stride + size_t(x) * 4;
    return p[2] == (color & 0xFF) && p[1] == ((color >> 8) & 0xFF) && p[0] == ((color >> 16) & 0xFF) && p[3] == 0xFF;
}

static void check_er_bitmap(const ErFixture& f, const ErBitmap& b, double scale, const ErPalette& p) {
    const ErDiagram& d = f.diagram;
    const ErBox& customers = d.box(0);
    CHECK(bitmap_is(b, scale, 4, 4, p.background));
    CHECK(bitmap_is(b, scale, customers.x + customers.w / 2, customers.y + customers.h - 3, p.box));
    CHECK(bitmap_is(b, scale, customers.x + customers.w - 3, customers.y + 3, p.header));
    CHECK(bitmap_is(b, scale, customers.x + 0.25, customers.y + customers.h / 2, p.border));
    // The title is drawn into the header in its own colour.
    const ErMetrics& m = d.metrics();
    uint32_t lit = 0;
    for (uint32_t y = uint32_t(customers.y * scale); y < uint32_t((customers.y + m.header_h) * scale); ++y) {
        for (uint32_t x = uint32_t((customers.x + m.pad) * scale); x < uint32_t((customers.x + m.pad + 9 * m.char_w) * scale);
             ++x) {
            const uint8_t* px = b.pixels + size_t(y) * b.stride + size_t(x) * 4;
            const int title_r = int(p.title & 0xFF), header_r = int(p.header & 0xFF);
            lit += std::abs(int(px[2]) - title_r) < std::abs(int(px[2]) - header_r) ? 1 : 0;
        }
    }
    CHECK(lit > 40);
    // The middle of every diagonal stroke is drawn, a few points beside it is not.
    uint32_t diagonals = 0;
    for (uint32_t i = 0; i < d.edge_count(); ++i) {
        const ErEdge& e = d.edge(i);
        for (uint32_t s = 0; s < e.segment_count; ++s) {
            const ErSegment& g = d.segment(e.first_segment + s);
            if (g.x0 == g.x1 || g.y0 == g.y1) {
                continue;
            }
            ++diagonals;
            const uint32_t mx = uint32_t(std::floor((g.x0 + g.x1) / 2 * scale));
            const uint32_t my = uint32_t(std::floor((g.y0 + g.y1) / 2 * scale));
            const uint8_t* mid = b.pixels + size_t(my) * b.stride + size_t(mx) * 4;
            const int bg_r = int(p.background & 0xFF), edge_r = int(p.edge & 0xFF);
            CHECK(std::abs(int(mid[2]) - edge_r) < std::abs(int(mid[2]) - bg_r));
        }
    }
    CHECK(diagonals >= 10);
    const ErBox& items = d.box(1);
    CHECK(bitmap_is(b, scale, items.x - m.mark / 2, items.y + m.header_h + m.row_h / 2 - m.mark, p.background));
}

static ErExportPlan check_plan(const ErDiagram& d, ErExportFormat format, ErImageSize size, const char* expected) {
    const ErExportPlan plan = er_export_plan(d, format, size);
    char text[160];
    er_describe_plan(text, sizeof text, format, plan);
    if (strcmp(text, expected) != 0) {
        fprintf(stderr, "plan text \"%s\", expected \"%s\"\n", text, expected);
        CHECK(false);
    }
    return plan;
}

static void test_er_export() {
    CTFontRef regular = menlo();
    CTFontRef bold = CTFontCreateCopyWithSymbolicTraits(regular, 0, nullptr, kCTFontBoldTrait, kCTFontBoldTrait);
    CHECK(bold);
    GlyphAtlas atlas;
    CHECK(atlas.init(regular, nullptr, 12, 1, 16));
    const ErExportFonts fonts = {regular, bold};
    ErFixture f;
    make_er_fixture(f, atlas.advance_pt());
    const ErDiagram& d = f.diagram;
    const uint32_t w1 = uint32_t(std::ceil(d.width())), h1 = uint32_t(std::ceil(d.height()));
    const uint32_t w2 = uint32_t(std::ceil(d.width() * 2)), h2 = uint32_t(std::ceil(d.height() * 2));
    char expected[160];

    ErDiagram empty;
    CHECK(!check_plan(empty, ErExportFormat::Png, ErImageSize::Full, "Nothing to export").fits);
    snprintf(expected, sizeof expected, "%u × %u px", w2, h2);
    const ErExportPlan png = check_plan(d, ErExportFormat::Png, ErImageSize::Double, expected);
    CHECK(png.fits && png.scale == 2 && png.width == w2 && png.height == h2);
    const ErExportPlan largest = check_plan(d, ErExportFormat::Jpeg, ErImageSize::Largest, expected);
    CHECK(largest.fits && largest.scale == 2);
    snprintf(expected, sizeof expected, "%u × %u pt, 1 page", w1, h1);
    CHECK(check_plan(d, ErExportFormat::Pdf, ErImageSize::Double, expected).scale == 1);
    snprintf(expected, sizeof expected, "%u × %u, scalable", w1, h1);
    CHECK(check_plan(d, ErExportFormat::Svg, ErImageSize::Quarter, expected).fits);

    // 25690 x 61454 pt: 200% passes the limits, Largest stays just within them, the page is drawn smaller.
    ErFixture big;
    make_random_er(big, 400, atlas.advance_pt());
    const ErDiagram& bd = big.diagram;
    const ErExportPlan big_double = er_export_plan(bd, ErExportFormat::Png, ErImageSize::Double);
    snprintf(expected, sizeof expected, "%u × %u px, over the limit of 16384 px a side and 64 megapixels",
             big_double.width, big_double.height);
    CHECK(!check_plan(bd, ErExportFormat::Png, ErImageSize::Double, expected).fits);
    const ErExportPlan big_largest = er_export_plan(bd, ErExportFormat::Png, ErImageSize::Largest);
    CHECK(big_largest.fits && big_largest.scale > 0.2 && big_largest.scale < 0.21);
    CHECK(uint64_t(big_largest.width) * big_largest.height <= kErMaxImagePixels);
    CHECK(uint64_t(big_largest.width + 4) * (big_largest.height + 4) > kErMaxImagePixels);
    const ErExportPlan big_pdf = er_export_plan(bd, ErExportFormat::Pdf, ErImageSize::Full);
    CHECK(big_pdf.fits && big_pdf.height == 14400 && big_pdf.width < 14400);
    snprintf(expected, sizeof expected, "%u × 14400 pt, 1 page, drawn at 23%%", big_pdf.width);
    check_plan(bd, ErExportFormat::Pdf, ErImageSize::Full, expected);

    CHECK(er_default_image_size(d) == ErImageSize::Double && er_default_image_size(bd) == ErImageSize::Largest);
    ErExportFormat format = ErExportFormat::Png;
    CHECK(er_format_of_path("/tmp/a.b/Diagram.JPEG", &format) && format == ErExportFormat::Jpeg);
    CHECK(er_format_of_path("x.svg", &format) && format == ErExportFormat::Svg);
    CHECK(!er_format_of_path("/tmp/a.png/file", &format) && !er_format_of_path("notes.txt", &format) &&
          !er_format_of_path(nullptr, &format));

    // The preview fits the diagram into its box, at most at its size, and no sharper than a 25% image.
    const ErPreview fitted = er_preview_plan(bd, ErExportFormat::Pdf, big_pdf, 680, 340, 2);
    CHECK(std::fabs(fitted.shown_height - 340) < 1e-6 && fitted.shown_width < 680 &&
          std::fabs(fitted.scale - 680 / bd.height()) < 1e-12 && fitted.height == 680);
    const ErPreview actual =
        er_preview_plan(d, ErExportFormat::Svg, er_export_plan(d, ErExportFormat::Svg, ErImageSize::Full), 4000, 4000, 2);
    CHECK(actual.shown_width == d.width() && actual.scale == 2 && actual.width == w2 && actual.height == h2);
    const ErPreview soft =
        er_preview_plan(d, ErExportFormat::Png, er_export_plan(d, ErExportFormat::Png, ErImageSize::Quarter), 4000, 4000, 2);
    CHECK(soft.scale == 0.25 && soft.shown_width == d.width());

    // Images: the tab's colours at 200%, and the light theme.
    Arena dark_pixels;
    ErBitmap dark = {};
    uint64_t start = monotonic_ns();
    CHECK(er_render_bitmap(d, ErTheme::Dark, fonts, png.scale, png.width, png.height, dark_pixels, &dark));
    const double bitmap_ms = double(monotonic_ns() - start) / 1e6;
    CHECK(dark.width == w2 && dark.height == h2 && dark.stride == w2 * 4);
    CHECK(reinterpret_cast<uintptr_t>(dark.pixels) % kPageSize == 0);
    check_er_bitmap(f, dark, png.scale, kErDark);
    Arena light_pixels;
    ErBitmap light = {};
    CHECK(er_render_bitmap(d, ErTheme::Light, fonts, png.scale, png.width, png.height, light_pixels, &light));
    check_er_bitmap(f, light, png.scale, kErLight);
    Arena small;
    ErBitmap none = {};
    CHECK(!er_render_bitmap(d, ErTheme::Dark, fonts, 2, kErMaxImageSide + 1, 1, small, &none));
    CHECK(!er_render_bitmap(d, ErTheme::Dark, fonts, 2, 8193, 8193, small, &none));
    CHECK(small.reserve(page_round_up(size_t(w2) * h2 * 16)));
    char path[512];
    snprintf(path, sizeof path, "%s/er_export_dark.png", output_dir());
    write_png(path, dark.pixels, dark.stride, 0, 0, dark.width, dark.height, small);
    snprintf(path, sizeof path, "%s/er_export_light.png", output_dir());
    write_png(path, light.pixels, light.stride, 0, 0, light.width, light.height, small);

    // SVG: one element per part, sizes in points.
    Arena svg_out;
    StrView svg = {};
    CHECK(er_write_svg(d, ErTheme::Light, 12, svg_out, &svg));
    CHECK(!er_write_svg(empty, ErTheme::Light, 12, svg_out, &svg) && svg.len == 0);
    CHECK(er_write_svg(d, ErTheme::Light, 12, svg_out, &svg));
    NSData* data = [NSData dataWithBytesNoCopy:const_cast<char*>(svg.ptr) length:svg.len freeWhenDone:NO];
    NSError* error = nil;
    NSXMLDocument* xml = [[NSXMLDocument alloc] initWithData:data options:0 error:&error];
    CHECK(xml != nil);
    NSString* svg_width = [NSString stringWithFormat:@"%u", w1];
    CHECK([[[xml rootElement] attributeForName:@"width"].stringValue isEqualToString:svg_width]);
    uint32_t runs = 0, edges = 0;
    for (uint32_t i = 0; i < d.box_count(); ++i) {
        runs += d.box(i).text_count;
    }
    for (uint32_t i = 0; i < d.edge_count(); ++i) {
        edges += d.edge(i).segment_count > 0 ? 1 : 0;
    }
    auto count = [&](NSString* name) {
        NSString* path = [NSString stringWithFormat:@"//*[local-name()='%@']", name];
        return uint32_t([xml nodesForXPath:path error:nil].count);
    };
    CHECK(count(@"rect") == 1 + 3 * d.box_count());
    CHECK(count(@"path") == edges + d.box_count());
    CHECK(count(@"text") == runs);
    snprintf(path, sizeof path, "%s/er_export.svg", output_dir());
    FILE* file = fopen(path, "wb");
    CHECK(file && fwrite(svg.ptr, 1, svg.len, file) == svg.len);
    fclose(file);

    // Markup in a name stays text; a control character shows as a space, as in the tab.
    ErFixture named;
    static const char* const catalog[] = {"public", "a&b<c>\"d\001e", "table", "id", "integer", "1", "1"};
    CHECK(fill_rows(named.catalog, kCatalogColumns, catalog, 1));
    CHECK(fill_rows(named.keys, kKeysColumns, nullptr, 0));
    CHECK(named.schema.build(named.catalog, false));
    CHECK(named.model.build(named.schema, &named.keys, {"public", 6}, false, false));
    CHECK(named.diagram.layout(named.model, er_metrics(atlas.advance_pt())));
    Arena named_out;
    CHECK(er_write_svg(named.diagram, ErTheme::Dark, 12, named_out, &svg));
    data = [NSData dataWithBytesNoCopy:const_cast<char*>(svg.ptr) length:svg.len freeWhenDone:NO];
    xml = [[NSXMLDocument alloc] initWithData:data options:0 error:&error];
    CHECK(xml != nil);
    NSArray* texts = [xml nodesForXPath:@"//*[local-name()='text']" error:nil];
    bool found = false;
    for (NSXMLNode* node in texts) {
        found = found || [node.stringValue isEqualToString:@"a&b<c>\"d e"];
    }
    CHECK(found);

    // PDF: one page of the plan's size whose names a reader can find and copy.
    snprintf(path, sizeof path, "%s/er_export.pdf", output_dir());
    const ErExportPlan pdf = er_export_plan(d, ErExportFormat::Pdf, ErImageSize::Full);
    CHECK(er_write_pdf(path, d, ErTheme::Light, fonts, {"public diagram", 14}, pdf));
    NSURL* url = [NSURL fileURLWithPath:@(path)];
    CGPDFDocumentRef doc = CGPDFDocumentCreateWithURL((__bridge CFURLRef)url);
    CHECK(doc && CGPDFDocumentGetNumberOfPages(doc) == 1);
    const CGRect media = CGPDFPageGetBoxRect(CGPDFDocumentGetPage(doc, 1), kCGPDFMediaBox);
    CHECK(media.size.width == pdf.width && media.size.height == pdf.height);
    CGPDFStringRef title = nullptr;
    CHECK(CGPDFDictionaryGetString(CGPDFDocumentGetInfo(doc), "Title", &title));
    CFStringRef title_text = CGPDFStringCopyTextString(title);
    CHECK(title_text && CFStringCompare(title_text, CFSTR("public diagram"), 0) == kCFCompareEqualTo);
    CFRelease(title_text);
    CGPDFDocumentRelease(doc);
    CHECK(dlopen("/System/Library/Frameworks/PDFKit.framework/PDFKit", RTLD_LAZY));
    Class reader_class = NSClassFromString(@"PDFDocument");
    CHECK(reader_class);
    id reader = [[reader_class alloc] initWithURL:url];
    NSString* page_text = [reader string];
    CHECK([page_text containsString:@"order_items"] && [page_text containsString:@"customer_id"]);

    snprintf(path, sizeof path, "%s/er_export_big.pdf", output_dir());
    start = monotonic_ns();
    CHECK(er_write_pdf(path, bd, ErTheme::Dark, fonts, {"big", 3}, big_pdf));
    const double big_pdf_ms = double(monotonic_ns() - start) / 1e6;
    Arena big_svg_out;
    CHECK(er_write_svg(bd, ErTheme::Dark, 12, big_svg_out, &svg));
    printf("er export ok: %ux%u px in %.1f ms, %u boxes as PDF in %.0f ms, SVG %u KB\n", dark.width, dark.height,
           bitmap_ms, bd.box_count(), big_pdf_ms, svg.len >> 10);
    CFRelease(bold);
    CFRelease(regular);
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
    test_cell_rect();
    test_grid_edits();
    test_chrome();
    test_sidebar_layout();
    test_sidebar_chrome_hits();
    test_sidebar_view();
    test_er_view();
    test_er_export();
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    CHECK(device);
    id<MTLLibrary> library = make_library(device);
    test_scale_switch(device, library);
    test_chrome_covers_grid(device, library);
    test_sidebar_render(device, library);
    test_er_render(device, library);
    test_metal(device, library);
    printf("render_tests passed\n");
    return 0;
}
