#include "render/er_export.hpp"

#include "render/er_palette.hpp"
#include "render/text_run.hpp"

#include <strings.h>
#include <sys/stat.h>

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>

namespace rova {

namespace {

using render_detail::collect_run;
using render_detail::Run;

constexpr size_t kTextScratchReserve = size_t(256) << 20;
constexpr size_t kSvgReserve = size_t(1) << 30;
// Text smaller than this is a smudge in an image, so images leave it out.
constexpr double kMinImageTextPx = 2;
constexpr uint32_t kStyleCount = 7;

const ErPalette& palette_of(ErTheme theme) { return theme == ErTheme::Light ? kErLight : kErDark; }

double channel(uint32_t color, uint32_t shift) { return static_cast<double>((color >> shift) & 0xFF) / 255.0; }

CGColorRef make_color(uint32_t color) {
    return CGColorCreateSRGB(channel(color, 0), channel(color, 8), channel(color, 16), channel(color, 24));
}

// The colours of one export, made once rather than per box or run.
struct Colors {
    CGColorRef background;
    CGColorRef box;
    CGColorRef header;
    CGColorRef border;
    CGColorRef edge;
    CGColorRef text[kStyleCount];

    explicit Colors(const ErPalette& p)
        : background(make_color(p.background)),
          box(make_color(p.box)),
          header(make_color(p.header)),
          border(make_color(p.border)),
          edge(make_color(p.edge)),
          text() {
        for (uint32_t i = 0; i < kStyleCount; i++) {
            text[i] = make_color(er_text_color(p, static_cast<ErTextStyle>(i)));
        }
    }
    ~Colors() {
        CGColorRef all[] = {background, box, header, border, edge};
        for (CGColorRef c : all) {
            CGColorRelease(c);
        }
        for (CGColorRef c : text) {
            CGColorRelease(c);
        }
    }
    Colors(const Colors&) = delete;
    Colors& operator=(const Colors&) = delete;
};

// Made once per export rather than per run.
struct Faces {
    CTFontRef font[2] = {nullptr, nullptr};
    CFDictionaryRef attributes[2] = {nullptr, nullptr};

    Faces(const ErExportFonts& fonts, double scale) {
        const CTFontRef base[2] = {fonts.regular, fonts.bold};
        for (uint32_t i = 0; i < 2; i++) {
            font[i] = CTFontCreateCopyWithAttributes(base[i], CTFontGetSize(base[i]) * scale, nullptr, nullptr);
            if (font[i] == nullptr) {
                continue;
            }
            const void* keys[] = {kCTFontAttributeName, kCTForegroundColorFromContextAttributeName};
            const void* values[] = {font[i], kCFBooleanTrue};
            attributes[i] = CFDictionaryCreate(kCFAllocatorDefault, keys, values, 2, &kCFTypeDictionaryKeyCallBacks,
                                               &kCFTypeDictionaryValueCallBacks);
        }
    }
    ~Faces() {
        for (uint32_t i = 0; i < 2; i++) {
            if (attributes[i] != nullptr) {
                CFRelease(attributes[i]);
            }
            if (font[i] != nullptr) {
                CFRelease(font[i]);
            }
        }
    }
    Faces(const Faces&) = delete;
    Faces& operator=(const Faces&) = delete;

    bool valid() const { return attributes[0] != nullptr && attributes[1] != nullptr; }
};

CFIndex utf16_of(const Run& run, Arena& scratch, const UniChar** out) {
    UniChar* units = scratch.alloc_array<UniChar>(static_cast<size_t>(run.count) * 2);
    if (units == nullptr) {
        return 0;
    }
    CFIndex n = 0;
    for (uint32_t i = 0; i < run.count; i++) {
        uint32_t cp = run.cps[i];
        if (cp > 0xFFFF) {
            cp -= 0x10000;
            units[n++] = static_cast<UniChar>(0xD800 + (cp >> 10));
            units[n++] = static_cast<UniChar>(0xDC00 + (cp & 0x3FF));
        } else {
            units[n++] = static_cast<UniChar>(cp);
        }
    }
    *out = units;
    return n;
}

bool draw_text(CGContextRef ctx, const Faces& faces, CGColorRef color, bool bold, const Run& run, double x,
               double baseline, Arena& scratch) {
    const UniChar* units = nullptr;
    const CFIndex n = utf16_of(run, scratch, &units);
    if (n == 0) {
        return false;
    }
    // The units stay in the scratch arena until the context is done, whatever CoreText keeps of the string.
    CFStringRef string = CFStringCreateWithCharactersNoCopy(kCFAllocatorDefault, units, n, kCFAllocatorNull);
    if (string == nullptr) {
        return false;
    }
    CFAttributedStringRef text = CFAttributedStringCreate(kCFAllocatorDefault, string, faces.attributes[bold ? 1 : 0]);
    CFRelease(string);
    if (text == nullptr) {
        return false;
    }
    CTLineRef line = CTLineCreateWithAttributedString(text);
    CFRelease(text);
    if (line == nullptr) {
        return false;
    }
    CGContextSetFillColorWithColor(ctx, color);
    CGContextSetTextPosition(ctx, x, baseline);
    CTLineDraw(line, ctx);
    CFRelease(line);
    return true;
}

// A side scaled to exactly a limit may come out a hair over it.
uint32_t clamp_units(double v) {
    return v >= 4294967295.0 ? UINT32_MAX : static_cast<uint32_t>(std::max(0.0, std::ceil(v - 1e-6)));
}

}  // namespace

ErExportPlan er_export_plan(const ErDiagram& diagram, ErExportFormat format, ErImageSize size) {
    ErExportPlan plan = {1.0, 0, 0, false};
    const double w = diagram.width();
    const double h = diagram.height();
    if (diagram.box_count() == 0 || !(w > 0) || !(h > 0)) {
        return plan;
    }
    auto apply = [&](double scale) {
        plan.scale = scale;
        plan.width = clamp_units(w * scale);
        plan.height = clamp_units(h * scale);
    };
    auto image_fits = [&]() {
        return plan.width >= 1 && plan.height >= 1 && plan.width <= kErMaxImageSide && plan.height <= kErMaxImageSide &&
               uint64_t(plan.width) * plan.height <= kErMaxImagePixels;
    };
    switch (format) {
        case ErExportFormat::Svg:
            apply(1.0);
            plan.fits = true;
            return plan;
        case ErExportFormat::Pdf:
            apply(std::min(1.0, kErMaxPdfSide / std::max(w, h)));
            plan.fits = plan.width >= 1 && plan.height >= 1;
            return plan;
        case ErExportFormat::Png:
        case ErExportFormat::Jpeg:
            break;
    }
    switch (size) {
        case ErImageSize::Double:
            apply(2.0);
            break;
        case ErImageSize::Full:
            apply(1.0);
            break;
        case ErImageSize::Half:
            apply(0.5);
            break;
        case ErImageSize::Quarter:
            apply(0.25);
            break;
        case ErImageSize::Largest: {
            // The sides round up, so the pixels are at most (w s + 1)(h s + 1).
            const double pixels = static_cast<double>(kErMaxImagePixels);
            const double by_pixels = (std::sqrt((w + h) * (w + h) + 4 * w * h * (pixels - 1)) - (w + h)) / (2 * w * h);
            double scale = std::min({2.0, kErMaxImageSide / std::max(w, h), by_pixels});
            apply(scale);
            for (uint32_t i = 0; i < 16 && !image_fits(); i++) {
                scale *= 0.9999;
                apply(scale);
            }
            break;
        }
    }
    plan.fits = image_fits();
    return plan;
}

uint32_t er_describe_plan(char* out, uint32_t cap, ErExportFormat format, const ErExportPlan& plan) {
    if (cap == 0) {
        return 0;
    }
    const bool image = format == ErExportFormat::Png || format == ErExportFormat::Jpeg;
    int n = 0;
    if (plan.width == 0 || plan.height == 0) {
        n = snprintf(out, cap, "Nothing to export");
    } else if (image && !plan.fits) {
        n = snprintf(out, cap, "%u × %u px, over the limit of %u px a side and %llu megapixels", plan.width,
                     plan.height, kErMaxImageSide, static_cast<unsigned long long>(kErMaxImagePixels >> 20));
    } else if (image) {
        n = snprintf(out, cap, "%u × %u px", plan.width, plan.height);
    } else if (format == ErExportFormat::Pdf && plan.scale < 1) {
        const double percent = plan.scale * 100;
        n = snprintf(out, cap, percent < 10 ? "%u × %u pt, 1 page, drawn at %.1f%%" : "%u × %u pt, 1 page, drawn at %.0f%%",
                     plan.width, plan.height, percent);
    } else if (format == ErExportFormat::Pdf) {
        n = snprintf(out, cap, "%u × %u pt, 1 page", plan.width, plan.height);
    } else {
        n = snprintf(out, cap, "%u × %u, scalable", plan.width, plan.height);
    }
    if (n < 0) {
        out[0] = 0;
        return 0;
    }
    return static_cast<uint32_t>(std::min<int>(n, static_cast<int>(cap) - 1));
}

ErImageSize er_default_image_size(const ErDiagram& diagram) {
    const ErImageSize sizes[] = {ErImageSize::Double, ErImageSize::Full, ErImageSize::Half, ErImageSize::Quarter};
    for (ErImageSize size : sizes) {
        if (er_export_plan(diagram, ErExportFormat::Png, size).fits) {
            return size;
        }
    }
    return ErImageSize::Largest;
}

bool er_format_of_path(const char* path, ErExportFormat* format) {
    const char* dot = path != nullptr ? strrchr(path, '.') : nullptr;
    if (dot == nullptr || strchr(dot, '/') != nullptr) {
        return false;
    }
    if (strcasecmp(dot, ".png") == 0) {
        *format = ErExportFormat::Png;
    } else if (strcasecmp(dot, ".jpg") == 0 || strcasecmp(dot, ".jpeg") == 0) {
        *format = ErExportFormat::Jpeg;
    } else if (strcasecmp(dot, ".svg") == 0) {
        *format = ErExportFormat::Svg;
    } else if (strcasecmp(dot, ".pdf") == 0) {
        *format = ErExportFormat::Pdf;
    } else {
        return false;
    }
    return true;
}

ErPreview er_preview_plan(const ErDiagram& diagram, ErExportFormat format, const ErExportPlan& plan, double box_width,
                          double box_height, double backing_scale) {
    ErPreview preview = {0, 0, 0, 0, 0};
    const double w = diagram.width();
    const double h = diagram.height();
    if (!(w > 0) || !(h > 0) || !(box_width > 0) || !(box_height > 0) || !(backing_scale > 0)) {
        return preview;
    }
    const double fit = std::min({1.0, box_width / w, box_height / h});
    preview.scale = fit * backing_scale;
    if ((format == ErExportFormat::Png || format == ErExportFormat::Jpeg) && plan.fits) {
        preview.scale = std::min(preview.scale, plan.scale);
    }
    preview.width = static_cast<uint32_t>(std::max(1.0, std::ceil(w * preview.scale)));
    preview.height = static_cast<uint32_t>(std::max(1.0, std::ceil(h * preview.scale)));
    preview.shown_width = std::max(1.0, w * fit);
    preview.shown_height = std::max(1.0, h * fit);
    return preview;
}

bool er_draw(CGContextRef ctx, double width, double height, const ErDiagram& diagram, ErTheme theme,
             const ErExportFonts& fonts, double scale, bool snap, double min_text_px, Arena& text_scratch) {
    if (ctx == nullptr || fonts.regular == nullptr || fonts.bold == nullptr || !(scale > 0)) {
        return false;
    }
    if (!text_scratch.valid() && !text_scratch.reserve(kTextScratchReserve)) {
        return false;
    }
    const ErMetrics& m = diagram.metrics();
    const Colors colors(palette_of(theme));
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, 0, height);
    CGContextScaleCTM(ctx, 1, -1);
    CGContextSetTextMatrix(ctx, CGAffineTransformMakeScale(1, -1));
    CGContextSetShouldSmoothFonts(ctx, false);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);
    CGContextSetFillColorWithColor(ctx, colors.background);
    CGContextFillRect(ctx, CGRectMake(0, 0, width, height));

    // As in the tab: one pixel lines, centred on pixels so they stay sharp; a vector page keeps the exact points.
    const double lw = snap ? std::max(1.0, std::round(scale)) : scale;
    const double half = lw * 0.5;
    auto line_at = [&](double v) {
        const double u = v * scale;
        return snap ? std::round(u - half) + half : u;
    };
    auto edge_at = [&](double v) {
        const double u = v * scale;
        return snap ? std::round(u) : u;
    };

    CGContextSetStrokeColorWithColor(ctx, colors.edge);
    CGContextSetLineWidth(ctx, lw);
    // A path is rasterized over its whole bounding box, so one path per edge of a large diagram cost seconds.
    for (uint32_t i = 0; i < diagram.edge_count(); ++i) {
        const ErEdge& e = diagram.edge(i);
        for (uint32_t s = 0; s < e.segment_count; ++s) {
            const ErSegment& g = diagram.segment(e.first_segment + s);
            CGContextBeginPath(ctx);
            CGContextMoveToPoint(ctx, line_at(g.x0), line_at(g.y0));
            CGContextAddLineToPoint(ctx, line_at(g.x1), line_at(g.y1));
            CGContextStrokePath(ctx);
        }
    }

    for (uint32_t i = 0; i < diagram.box_count(); ++i) {
        const ErBox& b = diagram.box(i);
        const double x0 = edge_at(b.x);
        const double y0 = edge_at(b.y);
        const double x1 = edge_at(b.x + b.w);
        const double y1 = edge_at(b.y + b.h);
        const double header = edge_at(b.y + m.header_h);
        CGContextSetFillColorWithColor(ctx, colors.header);
        CGContextFillRect(ctx, CGRectMake(x0, y0, x1 - x0, header - y0));
        CGContextSetFillColorWithColor(ctx, colors.box);
        CGContextFillRect(ctx, CGRectMake(x0, header, x1 - x0, y1 - header));
        CGContextSetFillColorWithColor(ctx, colors.border);
        const CGRect border[] = {
            CGRectMake(x0, header - lw, x1 - x0, lw), CGRectMake(x0, y0, x1 - x0, lw), CGRectMake(x0, y1 - lw, x1 - x0, lw),
            CGRectMake(x0, y0, lw, y1 - y0),          CGRectMake(x1 - lw, y0, lw, y1 - y0),
        };
        CGContextFillRects(ctx, border, 5);
    }

    bool ok = true;
    const double font_units = CTFontGetSize(fonts.regular) * scale;
    if (font_units >= min_text_px && font_units > 0.01) {
        const Faces faces(fonts, scale);
        if (!faces.valid()) {
            CGContextRestoreGState(ctx);
            return false;
        }
        const double ascent = CTFontGetAscent(faces.font[0]);
        const double descent = CTFontGetDescent(faces.font[0]);
        const double row = m.row_h * scale;
        Run run;
        for (uint32_t i = 0; i < diagram.box_count() && ok; ++i) {
            const ErBox& b = diagram.box(i);
            for (uint32_t t = 0; t < b.text_count; ++t) {
                const ErText& text = diagram.text(b.first_text + t);
                collect_run(run, text.text.ptr, text.text.len, text.max_cells);
                if (run.count == 0) {
                    continue;
                }
                double x = text.x * scale;
                double baseline = 0;
                if (snap) {
                    // The tab's rounding: the line box centred in the row on whole pixels.
                    const double row_top = std::round(text.y * scale);
                    const double ascent_px = std::ceil(ascent);
                    baseline = row_top + std::round((row - (ascent_px + std::ceil(descent))) * 0.5) + ascent_px;
                    x = std::round(x);
                } else {
                    baseline = text.y * scale + (row - (ascent + descent)) * 0.5 + ascent;
                }
                const uint32_t style = static_cast<uint32_t>(text.style);
                if (!draw_text(ctx, faces, colors.text[style < kStyleCount ? style : 0], er_text_bold(text.style), run, x,
                               baseline, text_scratch)) {
                    ok = false;
                    break;
                }
            }
        }
    }
    CGContextRestoreGState(ctx);
    return ok;
}

bool er_render_bitmap(const ErDiagram& diagram, ErTheme theme, const ErExportFonts& fonts, double scale, uint32_t width,
                      uint32_t height, Arena& memory, ErBitmap* out) {
    if (width == 0 || height == 0 || width > kErMaxImageSide || height > kErMaxImageSide ||
        uint64_t(width) * height > kErMaxImagePixels) {
        return false;
    }
    const uint32_t stride = width * 4;
    const size_t bytes = size_t(stride) * height;
    if (!memory.valid() && !memory.reserve(page_round_up(bytes))) {
        return false;
    }
    uint8_t* pixels = static_cast<uint8_t*>(memory.alloc(bytes, kPageSize));
    if (pixels == nullptr) {
        return false;
    }
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(pixels, width, height, 8, stride, space,
                                             static_cast<CGBitmapInfo>(kCGImageAlphaPremultipliedFirst) |
                                                 kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(space);
    if (ctx == nullptr) {
        return false;
    }
    Arena text;
    const bool ok = er_draw(ctx, width, height, diagram, theme, fonts, scale, true, kMinImageTextPx, text);
    CGContextRelease(ctx);
    *out = {pixels, width, height, stride};
    return ok;
}

namespace {

// Appends to an arena, which keeps the document in one piece since every piece is aligned to 1.
struct SvgOut {
    Arena& arena;
    bool ok = true;

    void put(const char* s, size_t n) {
        if (!ok || n == 0) {
            return;
        }
        char* dst = static_cast<char*>(arena.alloc(n, 1));
        if (dst == nullptr) {
            ok = false;
            return;
        }
        memcpy(dst, s, n);
    }
    void put(const char* s) { put(s, strlen(s)); }

    void num(double v) {
        char buf[48];
        int n = snprintf(buf, sizeof(buf), "%.2f", v);
        if (n <= 0 || n >= static_cast<int>(sizeof(buf))) {
            ok = false;
            return;
        }
        while (n > 0 && buf[n - 1] == '0') {
            n--;
        }
        if (n > 0 && buf[n - 1] == '.') {
            n--;
        }
        if (n == 2 && buf[0] == '-' && buf[1] == '0') {
            put("0", 1);
            return;
        }
        put(buf, static_cast<size_t>(n));
    }

    void color(uint32_t c) {
        char buf[8];
        snprintf(buf, sizeof(buf), "#%02X%02X%02X", c & 0xFF, (c >> 8) & 0xFF, (c >> 16) & 0xFF);
        put(buf, 7);
    }

    void attr(const char* name, double v) {
        put(" ");
        put(name);
        put("=\"");
        num(v);
        put("\"");
    }

    void codepoint(uint32_t cp) {
        switch (cp) {
            case '&':
                put("&amp;");
                return;
            case '<':
                put("&lt;");
                return;
            case '>':
                put("&gt;");
                return;
            case '"':
                put("&quot;");
                return;
            default:
                break;
        }
        // Characters XML 1.0 does not allow.
        if ((cp < 0x20 && cp != '\t') || (cp >= 0xD800 && cp <= 0xDFFF) || cp == 0xFFFE || cp == 0xFFFF ||
            cp > 0x10FFFF) {
            cp = 0xFFFD;
        }
        char buf[4];
        size_t n = 0;
        if (cp < 0x80) {
            buf[n++] = static_cast<char>(cp);
        } else if (cp < 0x800) {
            buf[n++] = static_cast<char>(0xC0 | (cp >> 6));
            buf[n++] = static_cast<char>(0x80 | (cp & 0x3F));
        } else if (cp < 0x10000) {
            buf[n++] = static_cast<char>(0xE0 | (cp >> 12));
            buf[n++] = static_cast<char>(0x80 | ((cp >> 6) & 0x3F));
            buf[n++] = static_cast<char>(0x80 | (cp & 0x3F));
        } else {
            buf[n++] = static_cast<char>(0xF0 | (cp >> 18));
            buf[n++] = static_cast<char>(0x80 | ((cp >> 12) & 0x3F));
            buf[n++] = static_cast<char>(0x80 | ((cp >> 6) & 0x3F));
            buf[n++] = static_cast<char>(0x80 | (cp & 0x3F));
        }
        put(buf, n);
    }
};

const char* svg_class(ErTextStyle style) {
    switch (style) {
        case ErTextStyle::Title:
            return "t b";
        case ErTextStyle::ExternalSchema:
        case ErTextStyle::Type:
            return "d";
        case ErTextStyle::KeyColumn:
        case ErTextStyle::KeyForeignColumn:
            return "k b";
        case ErTextStyle::ForeignColumn:
            return "f";
        case ErTextStyle::Column:
            break;
    }
    return "c";
}

}  // namespace

bool er_write_svg(const ErDiagram& diagram, ErTheme theme, double font_size, Arena& out, StrView* svg) {
    *svg = {nullptr, 0};
    if (diagram.box_count() == 0) {
        return false;
    }
    if (!out.valid() && !out.reserve(kSvgReserve)) {
        return false;
    }
    const size_t start = out.used();
    const ErPalette& p = palette_of(theme);
    const ErMetrics& m = diagram.metrics();
    const double w = std::ceil(diagram.width());
    const double h = std::ceil(diagram.height());
    SvgOut o{out};
    o.put("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<svg xmlns=\"http://www.w3.org/2000/svg\"");
    o.attr("width", w);
    o.attr("height", h);
    o.put(" viewBox=\"0 0 ");
    o.num(w);
    o.put(" ");
    o.num(h);
    o.put("\">\n<style>\ntext{font-family:ui-monospace,SFMono-Regular,\"SF Mono\",Menlo,Consolas,monospace;font-size:");
    o.num(font_size);
    o.put("px;dominant-baseline:central;white-space:pre}\n.b{font-weight:600}\n.t{fill:");
    o.color(p.title);
    o.put("}\n.c{fill:");
    o.color(p.text);
    o.put("}\n.d{fill:");
    o.color(p.dim);
    o.put("}\n.k{fill:");
    o.color(p.key);
    o.put("}\n.f{fill:");
    o.color(p.foreign);
    o.put("}\n.e{fill:none;stroke:");
    o.color(p.edge);
    o.put(";stroke-width:1;stroke-linecap:round;stroke-linejoin:round}\n.x{fill:");
    o.color(p.box);
    o.put("}\n.h{fill:");
    o.color(p.header);
    o.put("}\n.o{fill:none;stroke:");
    o.color(p.border);
    o.put(";stroke-width:1}\n</style>\n<rect width=\"100%\" height=\"100%\" fill=\"");
    o.color(p.background);
    o.put("\"/>\n");

    for (uint32_t i = 0; i < diagram.edge_count() && o.ok; ++i) {
        const ErEdge& e = diagram.edge(i);
        if (e.segment_count == 0) {
            continue;
        }
        o.put("<path class=\"e\" d=\"");
        for (uint32_t s = 0; s < e.segment_count; ++s) {
            const ErSegment& g = diagram.segment(e.first_segment + s);
            o.put("M");
            o.num(g.x0);
            o.put(" ");
            o.num(g.y0);
            o.put("L");
            o.num(g.x1);
            o.put(" ");
            o.num(g.y1);
        }
        o.put("\"/>\n");
    }

    Run run;
    for (uint32_t i = 0; i < diagram.box_count() && o.ok; ++i) {
        const ErBox& b = diagram.box(i);
        o.put("<rect class=\"x\"");
        o.attr("x", b.x);
        o.attr("y", b.y);
        o.attr("width", b.w);
        o.attr("height", b.h);
        o.put("/>\n<rect class=\"h\"");
        o.attr("x", b.x);
        o.attr("y", b.y);
        o.attr("width", b.w);
        o.attr("height", m.header_h);
        o.put("/>\n<path class=\"o\" d=\"M");
        o.num(b.x);
        o.put(" ");
        o.num(b.y + m.header_h - 0.5);
        o.put("H");
        o.num(b.x + b.w);
        o.put("\"/>\n<rect class=\"o\"");
        o.attr("x", b.x + 0.5);
        o.attr("y", b.y + 0.5);
        o.attr("width", std::max(0.0, b.w - 1));
        o.attr("height", std::max(0.0, b.h - 1));
        o.put("/>\n");
        for (uint32_t t = 0; t < b.text_count && o.ok; ++t) {
            const ErText& text = diagram.text(b.first_text + t);
            collect_run(run, text.text.ptr, text.text.len, text.max_cells);
            if (run.count == 0) {
                continue;
            }
            o.put("<text class=\"");
            o.put(svg_class(text.style));
            o.put("\"");
            o.attr("x", text.x);
            o.attr("y", text.y + m.row_h * 0.5);
            // Keeps the cells of the tab whatever monospace font the viewer has.
            o.attr("textLength", run.width * m.char_w);
            o.put(" lengthAdjust=\"spacingAndGlyphs\">");
            for (uint32_t c = 0; c < run.count; ++c) {
                o.codepoint(run.cps[c]);
            }
            o.put("</text>\n");
        }
    }
    o.put("</svg>\n");
    if (!o.ok) {
        return false;
    }
    *svg = {reinterpret_cast<const char*>(out.base() + start), static_cast<uint32_t>(out.used() - start)};
    return true;
}

bool er_write_pdf(const char* path, const ErDiagram& diagram, ErTheme theme, const ErExportFonts& fonts,
                  StrView title, const ErExportPlan& plan) {
    if (path == nullptr || !plan.fits || plan.width == 0 || plan.height == 0) {
        return false;
    }
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(kCFAllocatorDefault, reinterpret_cast<const UInt8*>(path),
                                                           static_cast<CFIndex>(strlen(path)), false);
    if (url == nullptr) {
        return false;
    }
    CFStringRef name = CFStringCreateWithBytes(kCFAllocatorDefault, reinterpret_cast<const UInt8*>(title.ptr),
                                               static_cast<CFIndex>(title.len), kCFStringEncodingUTF8, false);
    const void* keys[] = {kCGPDFContextCreator, kCGPDFContextTitle};
    const void* values[] = {CFSTR("Rova"), name != nullptr ? name : CFSTR("")};
    CFDictionaryRef info = CFDictionaryCreate(kCFAllocatorDefault, keys, values, 2, &kCFTypeDictionaryKeyCallBacks,
                                              &kCFTypeDictionaryValueCallBacks);
    if (name != nullptr) {
        CFRelease(name);
    }
    const CGRect media = CGRectMake(0, 0, plan.width, plan.height);
    CGContextRef ctx = CGPDFContextCreateWithURL(url, &media, info);
    CFRelease(url);
    if (info != nullptr) {
        CFRelease(info);
    }
    if (ctx == nullptr) {
        return false;
    }
    Arena text;
    CGPDFContextBeginPage(ctx, nullptr);
    const bool ok = er_draw(ctx, plan.width, plan.height, diagram, theme, fonts, plan.scale, false, 0, text);
    CGPDFContextEndPage(ctx);
    CGPDFContextClose(ctx);
    CGContextRelease(ctx);
    struct stat written = {};
    return ok && stat(path, &written) == 0 && written.st_size > 0;
}

}  // namespace rova
