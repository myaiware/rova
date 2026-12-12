#pragma once

#include "core/arena.hpp"

#include <CoreGraphics/CoreGraphics.h>
#include <CoreText/CoreText.h>
#include <cstdint>

namespace rova {

enum class FontFace : uint8_t { Regular = 0, Bold = 1 };

// Texel rect of one glyph slot. The pen position (baseline, left edge) maps to
// (x + pad, y + baseline_offset) inside the slot, identical for every slot.
struct GlyphRef {
    uint16_t x, y, w, h;
    uint8_t cells;
};

inline constexpr uint32_t kAtlasWidth = 2048;
inline constexpr uint32_t kAtlasHeight = 1024;
inline constexpr uint32_t kMaxAtlasGlyphs = 8192;

class GlyphAtlas {
public:
    GlyphAtlas() = default;
    ~GlyphAtlas();
    GlyphAtlas(const GlyphAtlas&) = delete;
    GlyphAtlas& operator=(const GlyphAtlas&) = delete;

    bool init(CTFontRef regular, CTFontRef bold, float point_size, float scale, uint32_t row_alignment);
    void shutdown();
    bool set_scale(float scale);

    GlyphRef glyph(uint32_t codepoint, FontFace face);

    float scale() const { return scale_; }
    float point_size() const { return point_size_; }
    float advance_px() const { return advance_px_; }
    float advance_pt() const { return advance_px_ / scale_; }
    float line_height_px() const { return line_height_px_; }
    float ascent_px() const { return ascent_px_; }
    uint32_t pad() const { return pad_; }
    uint32_t baseline_offset() const { return baseline_offset_; }
    uint32_t width() const { return kAtlasWidth; }
    uint32_t height() const { return kAtlasHeight; }
    uint32_t pitch() const { return pitch_; }
    const Arena& pixels() const { return pixels_; }
    uint32_t glyph_count() const { return glyph_count_; }
    bool full() const { return full_; }

private:
    bool create_fonts();
    void carve_tables();
    void rasterize_ascii();
    GlyphRef rasterize(uint32_t codepoint, FontFace face);
    GlyphRef replacement(FontFace face) const;
    void draw_glyph(CTFontRef font, CGGlyph glyph, const GlyphRef& slot);

    Arena pixels_;
    Arena tables_;
    CTFontRef base_fonts_[2] = {nullptr, nullptr};
    CTFontRef fonts_[2] = {nullptr, nullptr};
    CGContextRef context_ = nullptr;
    uint16_t* lut_[2] = {nullptr, nullptr};
    GlyphRef* glyphs_ = nullptr;
    uint32_t glyph_count_ = 0;
    float point_size_ = 0;
    float scale_ = 1;
    float advance_px_ = 0;
    float line_height_px_ = 0;
    float ascent_px_ = 0;
    uint32_t pad_ = 2;
    uint32_t baseline_offset_ = 0;
    uint32_t pitch_ = 0;
    uint32_t shelf_x_ = 0;
    uint32_t shelf_y_ = 0;
    uint32_t slot_height_ = 0;
    uint32_t cell_width_px_ = 0;
    bool full_ = false;
};

}  // namespace rova
