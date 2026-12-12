#include "render/glyph_atlas.hpp"

#include "core/text.h"

#include <algorithm>
#include <cmath>
#include <cstring>

namespace rova {

namespace {

constexpr uint32_t kBmpSize = 65536;
constexpr bool kSmoothFonts = true;

CTFontRef copy_at_size(CTFontRef base, CGFloat size) {
    return CTFontCreateCopyWithAttributes(base, size, nullptr, nullptr);
}

}  // namespace

GlyphAtlas::~GlyphAtlas() {
    shutdown();
}

bool GlyphAtlas::create_fonts() {
    for (int i = 0; i < 2; ++i) {
        if (fonts_[i]) {
            CFRelease(fonts_[i]);
            fonts_[i] = nullptr;
        }
        fonts_[i] = copy_at_size(base_fonts_[i], point_size_ * scale_);
        if (!fonts_[i]) {
            return false;
        }
    }
    CTFontRef font = fonts_[0];
    CGGlyph glyph = 0;
    UniChar m = 'M';
    CTFontGetGlyphsForCharacters(font, &m, &glyph, 1);
    CGSize advance = {0, 0};
    CTFontGetAdvancesForGlyphs(font, kCTFontOrientationHorizontal, &glyph, &advance, 1);
    advance_px_ = static_cast<float>(advance.width);
    ascent_px_ = std::ceil(static_cast<float>(CTFontGetAscent(font)));
    float descent = std::ceil(static_cast<float>(CTFontGetDescent(font)));
    line_height_px_ = ascent_px_ + descent;
    baseline_offset_ = pad_ + static_cast<uint32_t>(ascent_px_);
    slot_height_ = static_cast<uint32_t>(line_height_px_) + 2 * pad_;
    cell_width_px_ = static_cast<uint32_t>(std::ceil(advance_px_));
    return advance_px_ > 0 && slot_height_ <= kAtlasHeight;
}

void GlyphAtlas::carve_tables() {
    tables_.purge();
    tables_.reset();
    lut_[0] = tables_.alloc_array<uint16_t>(kBmpSize);
    lut_[1] = tables_.alloc_array<uint16_t>(kBmpSize);
    glyphs_ = tables_.alloc_array<GlyphRef>(kMaxAtlasGlyphs);
    glyph_count_ = 0;
    shelf_x_ = 0;
    shelf_y_ = 0;
    full_ = false;
}

void GlyphAtlas::rasterize_ascii() {
    for (int f = 0; f < 2; ++f) {
        FontFace face = static_cast<FontFace>(f);
        for (uint32_t cp = 0x20; cp <= 0x7E; ++cp) {
            glyph(cp, face);
        }
        glyph(ROVA_REPLACEMENT_CHAR, face);
    }
}

bool GlyphAtlas::init(CTFontRef regular, CTFontRef bold, float point_size, float scale, uint32_t row_alignment) {
    shutdown();
    point_size_ = point_size;
    scale_ = scale;

    if (regular) {
        CFRetain(regular);
    } else {
        regular = CTFontCreateWithName(CFSTR("SF Mono"), point_size, nullptr);
        if (regular && !(CTFontGetSymbolicTraits(regular) & kCTFontTraitMonoSpace)) {
            CFRelease(regular);
            regular = nullptr;
        }
        if (!regular) {
            regular = CTFontCreateWithName(CFSTR("Menlo"), point_size, nullptr);
        }
    }
    if (!regular) {
        return false;
    }
    base_fonts_[0] = regular;
    if (bold) {
        CFRetain(bold);
    } else {
        bold = CTFontCreateCopyWithSymbolicTraits(regular, 0, nullptr, kCTFontTraitBold, kCTFontTraitBold);
        if (!bold) {
            bold = static_cast<CTFontRef>(CFRetain(regular));
        }
    }
    base_fonts_[1] = bold;

    if (!create_fonts()) {
        shutdown();
        return false;
    }

    if (row_alignment == 0) {
        row_alignment = 1;
    }
    pitch_ = (kAtlasWidth + row_alignment - 1) / row_alignment * row_alignment;
    if (!pixels_.reserve(page_round_up(static_cast<size_t>(pitch_) * kAtlasHeight)) ||
        !pixels_.alloc(pixels_.capacity(), kPageSize) ||
        !tables_.reserve(page_round_up(2 * kBmpSize * sizeof(uint16_t) + kMaxAtlasGlyphs * sizeof(GlyphRef)))) {
        shutdown();
        return false;
    }

    CGColorSpaceRef gray = CGColorSpaceCreateDeviceGray();
    context_ = CGBitmapContextCreate(pixels_.base(), kAtlasWidth, kAtlasHeight, 8, pitch_, gray, kCGImageAlphaNone);
    CGColorSpaceRelease(gray);
    if (!context_) {
        shutdown();
        return false;
    }
    CGContextSetAllowsAntialiasing(context_, true);
    CGContextSetShouldAntialias(context_, true);
    CGContextSetAllowsFontSmoothing(context_, kSmoothFonts);
    CGContextSetShouldSmoothFonts(context_, kSmoothFonts);
    CGContextSetAllowsFontSubpixelPositioning(context_, false);
    CGContextSetShouldSubpixelPositionFonts(context_, false);
    CGContextSetAllowsFontSubpixelQuantization(context_, false);
    CGContextSetShouldSubpixelQuantizeFonts(context_, false);
    CGContextSetGrayFillColor(context_, 1.0, 1.0);

    carve_tables();
    rasterize_ascii();
    return true;
}

void GlyphAtlas::shutdown() {
    if (context_) {
        CGContextRelease(context_);
        context_ = nullptr;
    }
    for (int i = 0; i < 2; ++i) {
        if (fonts_[i]) {
            CFRelease(fonts_[i]);
            fonts_[i] = nullptr;
        }
        if (base_fonts_[i]) {
            CFRelease(base_fonts_[i]);
            base_fonts_[i] = nullptr;
        }
        lut_[i] = nullptr;
    }
    glyphs_ = nullptr;
    glyph_count_ = 0;
    pixels_.release();
    tables_.release();
}

bool GlyphAtlas::set_scale(float scale) {
    if (!context_ || scale == scale_) {
        return context_ != nullptr;
    }
    const uint32_t used_rows = std::min(kAtlasHeight, shelf_y_ + slot_height_);
    const float previous = scale_;
    scale_ = scale;
    if (!create_fonts()) {
        scale_ = previous;
        create_fonts();
        return false;
    }
    // The texture aliases these pages through a NoCopy buffer, so clear them in place; a remap would detach them.
    memset(pixels_.base(), 0, static_cast<size_t>(used_rows) * pitch_);
    carve_tables();
    rasterize_ascii();
    return true;
}

GlyphRef GlyphAtlas::replacement(FontFace face) const {
    uint16_t index = lut_[static_cast<int>(face)][ROVA_REPLACEMENT_CHAR];
    if (!index) {
        index = lut_[static_cast<int>(face)]['?'];
    }
    return index ? glyphs_[index - 1] : GlyphRef{0, 0, 0, 0, 1};
}

void GlyphAtlas::draw_glyph(CTFontRef font, CGGlyph glyph, const GlyphRef& slot) {
    CGFloat dx = 0;
    if (slot.cells == 2) {
        CGSize advance = {0, 0};
        CTFontGetAdvancesForGlyphs(font, kCTFontOrientationHorizontal, &glyph, &advance, 1);
        dx = std::max<CGFloat>(0, std::round((2 * cell_width_px_ - advance.width) / 2));
    }
    CGContextSaveGState(context_);
    CGContextClipToRect(context_, CGRectMake(slot.x, kAtlasHeight - (slot.y + slot.h), slot.w, slot.h));
    CGPoint position = CGPointMake(slot.x + pad_ + dx, kAtlasHeight - (slot.y + baseline_offset_));
    CTFontDrawGlyphs(font, &glyph, &position, 1, context_);
    CGContextRestoreGState(context_);
}

GlyphRef GlyphAtlas::glyph(uint32_t codepoint, FontFace face) {
    if (!context_) {
        return {0, 0, 0, 0, 1};
    }
    if (codepoint > 0xFFFF || (codepoint >= 0xD800 && codepoint <= 0xDFFF)) {
        codepoint = ROVA_REPLACEMENT_CHAR;
    }
    uint16_t index = lut_[static_cast<int>(face)][codepoint];
    if (index) {
        return glyphs_[index - 1];
    }
    return rasterize(codepoint, face);
}

GlyphRef GlyphAtlas::rasterize(uint32_t codepoint, FontFace face) {
    if (full_ || glyph_count_ >= kMaxAtlasGlyphs) {
        full_ = true;
        return replacement(face);
    }
    uint8_t cells = rova_cp_width(codepoint) == 2 ? 2 : 1;
    uint32_t slot_w = cell_width_px_ * cells + 2 * pad_;
    if (shelf_x_ + slot_w > kAtlasWidth) {
        shelf_x_ = 0;
        shelf_y_ += slot_height_;
    }
    if (shelf_y_ + slot_height_ > kAtlasHeight) {
        full_ = true;
        return replacement(face);
    }
    GlyphRef slot = {static_cast<uint16_t>(shelf_x_), static_cast<uint16_t>(shelf_y_), static_cast<uint16_t>(slot_w),
                     static_cast<uint16_t>(slot_height_), cells};
    shelf_x_ += slot_w;

    CTFontRef font = fonts_[static_cast<int>(face)];
    UniChar unit = static_cast<UniChar>(codepoint);
    CGGlyph glyph_id = 0;
    if (CTFontGetGlyphsForCharacters(font, &unit, &glyph_id, 1) && glyph_id) {
        draw_glyph(font, glyph_id, slot);
    } else {
        CFStringRef text = CFStringCreateWithCharactersNoCopy(kCFAllocatorDefault, &unit, 1, kCFAllocatorNull);
        CTFontRef fallback = text ? CTFontCreateForString(font, text, CFRangeMake(0, 1)) : nullptr;
        if (text) {
            CFRelease(text);
        }
        bool drawn = false;
        if (fallback) {
            drawn = CTFontGetGlyphsForCharacters(fallback, &unit, &glyph_id, 1) && glyph_id;
            if (drawn) {
                draw_glyph(fallback, glyph_id, slot);
            }
            CFRelease(fallback);
        }
        if (!drawn) {
            const UniChar substitutes[2] = {ROVA_REPLACEMENT_CHAR, '?'};
            for (UniChar substitute : substitutes) {
                if (CTFontGetGlyphsForCharacters(font, &substitute, &glyph_id, 1) && glyph_id) {
                    draw_glyph(font, glyph_id, slot);
                    break;
                }
            }
        }
    }

    glyphs_[glyph_count_++] = slot;
    lut_[static_cast<int>(face)][codepoint] = static_cast<uint16_t>(glyph_count_);
    return slot;
}

}  // namespace rova
