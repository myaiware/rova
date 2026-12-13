#pragma once

#include "core/arena.hpp"
#include "core/er_model.hpp"

#include <CoreGraphics/CoreGraphics.h>
#include <CoreText/CoreText.h>

#include <cstdint>

namespace rova {

enum class ErExportFormat : uint8_t { Png, Jpeg, Svg, Pdf };
enum class ErTheme : uint8_t { Dark, Light };
// Image scales; Largest is the biggest one up to 200% that stays within the image limits.
enum class ErImageSize : uint8_t { Double, Full, Half, Quarter, Largest };

inline constexpr uint32_t kErMaxImageSide = 16384;
inline constexpr uint64_t kErMaxImagePixels = uint64_t(64) << 20;
// Acrobat's page limit; a larger diagram is drawn smaller on the page.
inline constexpr double kErMaxPdfSide = 14400;

struct ErExportPlan {
    // Diagram points to output units: pixels of an image, points of a PDF page, 1 for SVG.
    double scale;
    // Pixels of an image, points otherwise.
    uint32_t width;
    uint32_t height;
    bool fits;
};

ErExportPlan er_export_plan(const ErDiagram& diagram, ErExportFormat format, ErImageSize size);
// "3776 × 4414 px", "1888 × 2207 pt, 1 page", or why the size does not fit.
uint32_t er_describe_plan(char* out, uint32_t cap, ErExportFormat format, const ErExportPlan& plan);

// The first of 200%, 100%, 50% and 25% within the image limits, else Largest.
ErImageSize er_default_image_size(const ErDiagram& diagram);

// By the extension: .png, .jpg, .jpeg, .svg or .pdf in any case.
bool er_format_of_path(const char* path, ErExportFormat* format);

struct ErPreview {
    // Pixels per diagram point.
    double scale;
    uint32_t width;
    uint32_t height;
    // Points on screen.
    double shown_width;
    double shown_height;
};

// The whole diagram fitted into a box of points, at most at its size, and for an image no sharper than its file.
ErPreview er_preview_plan(const ErDiagram& diagram, ErExportFormat format, const ErExportPlan& plan, double box_width,
                          double box_height, double backing_scale);

struct ErExportFonts {
    CTFontRef regular;
    CTFontRef bold;
};

struct ErBitmap {
    uint8_t* pixels;
    uint32_t width;
    uint32_t height;
    uint32_t stride;
};

// The strings drawn point into text_scratch, so it must outlive the context.
bool er_draw(CGContextRef ctx, double width, double height, const ErDiagram& diagram, ErTheme theme,
             const ErExportFonts& fonts, double scale, bool snap, double min_text_px, Arena& text_scratch);

// sRGB, premultiplied BGRA in pixels taken from memory, which must outlive every image made from them.
bool er_render_bitmap(const ErDiagram& diagram, ErTheme theme, const ErExportFonts& fonts, double scale, uint32_t width,
                      uint32_t height, Arena& memory, ErBitmap* out);

// False when the document would not fit the reservation of out.
bool er_write_svg(const ErDiagram& diagram, ErTheme theme, double font_size, Arena& out, StrView* svg);

bool er_write_pdf(const char* path, const ErDiagram& diagram, ErTheme theme, const ErExportFonts& fonts,
                  StrView title, const ErExportPlan& plan);

}  // namespace rova
