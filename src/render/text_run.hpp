#pragma once

#include "core/text.h"
#include "render/glyph_atlas.hpp"
#include "render/gpu_types.hpp"

#include <algorithm>
#include <cmath>
#include <cstdint>

namespace rova::render_detail {

inline constexpr uint32_t kEllipsis = 0x2026;
inline constexpr uint32_t kMaxRunCells = 256;

struct Emitter {
    GpuQuad* quads;
    uint32_t capacity;
    uint32_t count;

    bool full() const { return count >= capacity; }

    void solid(float x, float y, float w, float h, uint32_t color) {
        if (count < capacity && w > 0 && h > 0) {
            quads[count++] = {x, y, w, h, 0, 0, 0, 0, color, kQuadSolid};
        }
    }

    void solid_edges(float x0, float y0, float x1, float y1, uint32_t color) {
        solid(x0, y0, x1 - x0, y1 - y0, color);
    }

    // Anti-aliased, for strokes that are neither horizontal nor vertical.
    void line(float x0, float y0, float x1, float y1, float width, uint32_t color) {
        if (count >= capacity) {
            return;
        }
        const float inset = width * 0.5f + 1.0f;
        const uint32_t mode = (x1 - x0) * (y1 - y0) < 0 ? kQuadLineRising : kQuadLine;
        quads[count++] = {std::min(x0, x1) - inset,
                          std::min(y0, y1) - inset,
                          std::fabs(x1 - x0) + 2 * inset,
                          std::fabs(y1 - y0) + 2 * inset,
                          static_cast<uint16_t>(inset * 64),
                          static_cast<uint16_t>(width * 64),
                          0,
                          0,
                          color,
                          mode};
    }

    void glyph(const GlyphRef& g, float x, float y, uint32_t color) {
        if (count < capacity && g.w != 0) {
            quads[count++] = {x, y, static_cast<float>(g.w), static_cast<float>(g.h), g.x, g.y, g.w, g.h, color,
                              kQuadGlyph};
        }
    }
};

struct Run {
    uint32_t cps[kMaxRunCells];
    uint8_t cells[kMaxRunCells];
    uint32_t count;
    uint32_t width;
};

// Collects printable codepoints that fit in max_cells display cells, ending in an ellipsis when cut.
inline void collect_run(Run& run, const char* s, uint32_t len, uint32_t max_cells) {
    run.count = 0;
    run.width = 0;
    max_cells = std::min(max_cells, kMaxRunCells - 1);
    bool overflow = false;
    uint32_t pos = 0;
    while (pos < len) {
        uint32_t cp = 0;
        pos += rova_utf8_decode(s + pos, len - pos, &cp);
        uint32_t width = 1;
        if (cp == '\n') {
            cp = 0x21B5;
        } else if (cp < 0x20 || cp == 0x7F) {
            cp = ' ';
        } else if (cp >= 0x80) {
            width = rova_cp_width(cp);
            if (width == 0) {
                continue;
            }
        }
        if (run.width + width > max_cells) {
            overflow = true;
            break;
        }
        run.cps[run.count] = cp;
        run.cells[run.count] = static_cast<uint8_t>(width);
        ++run.count;
        run.width += width;
    }
    if (!overflow) {
        return;
    }
    while (run.count > 0 && run.width + 1 > max_cells) {
        --run.count;
        run.width -= run.cells[run.count];
    }
    if (max_cells > 0) {
        run.cps[run.count] = kEllipsis;
        run.cells[run.count] = 1;
        ++run.count;
        run.width += 1;
    }
}

inline void emit_run(Emitter& em, GlyphAtlas& atlas, const Run& run, FontFace face, uint32_t color, float pen_x,
                     float line_top) {
    float advance = atlas.advance_px();
    float guard = static_cast<float>(atlas.pad());
    float y = line_top - guard;
    float offset = 0;
    for (uint32_t i = 0; i < run.count && !em.full(); ++i) {
        GlyphRef g = atlas.glyph(run.cps[i], face);
        em.glyph(g, std::round(pen_x + offset) - guard, y, color);
        offset += static_cast<float>(run.cells[i]) * advance;
    }
}

}  // namespace rova::render_detail
