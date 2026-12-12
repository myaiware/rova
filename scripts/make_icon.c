// Renders the Rova app icon iconset. Run through scripts/make_icon.sh.
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <ImageIO/ImageIO.h>
#include <math.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>

typedef struct {
    CGFloat r, g, b, a;
} Rgba;

static CGColorSpaceRef g_space;

static Rgba hex(unsigned v, CGFloat a) {
    return (Rgba){((v >> 16) & 0xFF) / 255.0, ((v >> 8) & 0xFF) / 255.0, (v & 0xFF) / 255.0, a};
}

static void set_fill(CGContextRef ctx, Rgba c) { CGContextSetRGBFillColor(ctx, c.r, c.g, c.b, c.a); }

static void linear(CGContextRef ctx, Rgba from, Rgba to, CGPoint p0, CGPoint p1) {
    const CGFloat comps[8] = {from.r, from.g, from.b, from.a, to.r, to.g, to.b, to.a};
    const CGFloat locs[2] = {0, 1};
    CGGradientRef g = CGGradientCreateWithColorComponents(g_space, comps, locs, 2);
    CGContextDrawLinearGradient(ctx, g, p0, p1, kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
    CGGradientRelease(g);
}

// Superellipse close to the macOS icon outline.
static CGPathRef squircle(CGRect r) {
    const double exponent = 5.0;
    const int steps = 1440;
    const double cx = CGRectGetMidX(r), cy = CGRectGetMidY(r), ax = r.size.width / 2, ay = r.size.height / 2;
    CGMutablePathRef path = CGPathCreateMutable();
    for (int i = 0; i < steps; i++) {
        const double t = 2 * M_PI * i / steps;
        const double c = cos(t), s = sin(t);
        const double x = cx + ax * copysign(pow(fabs(c), 2 / exponent), c);
        const double y = cy + ay * copysign(pow(fabs(s), 2 / exponent), s);
        if (i == 0) {
            CGPathMoveToPoint(path, NULL, x, y);
        } else {
            CGPathAddLineToPoint(path, NULL, x, y);
        }
    }
    CGPathCloseSubpath(path);
    return path;
}

static void add_pill(CGContextRef ctx, CGFloat x0, CGFloat y0, CGFloat x1, CGFloat y1, CGFloat radius) {
    CGPathRef p = CGPathCreateWithRoundedRect(CGRectMake(x0, y0, x1 - x0, y1 - y0), radius, radius, NULL);
    CGContextAddPath(ctx, p);
    CGPathRelease(p);
}

// Grid geometry in 1024-unit canvas coordinates, y down. Each size class sits on its own pixel grid.
typedef struct {
    int columns;
    CGFloat col_x[3][2];
    CGFloat header_y0, header_y1;
    int rows;
    CGFloat row_y0, row_h, row_pitch;
    int cursor_row;
    CGFloat radius;
    CGFloat glow;
    bool thumb;
    CGFloat header_alpha;
    CGFloat row_alpha[4];
} Layout;

static const Layout kLarge = {
    3, {{208, 320}, {352, 592}, {624, 816}}, 288, 336, 5, 368, 48, 80, 1, 12, 36, true, 0.30, {0.22, 0.16, 0.11, 0.07},
};
static const Layout kMedium = {
    2, {{224, 416}, {448, 800}, {0, 0}}, 288, 352, 4, 416, 64, 96, 0, 16, 0, false, 0.38, {0.28, 0.20, 0.13, 0},
};
static const Layout kSmall = {
    1, {{256, 768}, {0, 0}, {0, 0}}, 320, 384, 3, 448, 64, 128, 0, 0, 0, false, 0.45, {0.34, 0.22, 0, 0},
};

static void draw_cells(CGContextRef ctx, const Layout* l, int row) {
    const CGFloat y0 = l->row_y0 + row * l->row_pitch;
    for (int c = 0; c < l->columns; c++) {
        add_pill(ctx, l->col_x[c][0], y0, l->col_x[c][1], y0 + l->row_h, l->radius);
    }
}

static void draw_icon(CGContextRef ctx, int px) {
    const CGFloat s = px / 1024.0;
    const Layout* l = px <= 16 ? &kSmall : px <= 32 ? &kMedium : &kLarge;
    CGContextTranslateCTM(ctx, 0, px);
    CGContextScaleCTM(ctx, s, -s);

    const CGRect body = CGRectMake(100, 100, 824, 824);
    CGPathRef shape = squircle(body);

    // Shadow offsets and blur are in device pixels with y up.
    CGContextSaveGState(ctx);
    CGColorRef shadow = CGColorCreateSRGB(0, 0, 0, 0.32);
    CGContextSetShadowWithColor(ctx, CGSizeMake(0, -10 * s), 22 * s, shadow);
    CGColorRelease(shadow);
    set_fill(ctx, hex(0x1E1F23, 1));
    CGContextAddPath(ctx, shape);
    CGContextFillPath(ctx);
    CGContextRestoreGState(ctx);

    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, shape);
    CGContextClip(ctx);
    linear(ctx, hex(0x2E313A, 1), hex(0x16171B, 1), CGPointMake(0, 100), CGPointMake(0, 924));

    set_fill(ctx, hex(0xFFFFFF, l->header_alpha));
    add_pill(ctx, l->col_x[0][0], l->header_y0, l->col_x[l->columns - 1][1], l->header_y1, l->radius);
    CGContextFillPath(ctx);

    for (int row = 0; row < l->rows; row++) {
        if (row == l->cursor_row) {
            continue;
        }
        set_fill(ctx, hex(0xFFFFFF, l->row_alpha[row < l->cursor_row ? row : row - 1]));
        draw_cells(ctx, l, row);
        CGContextFillPath(ctx);
    }

    if (l->glow > 0) {
        CGContextSaveGState(ctx);
        CGColorRef glow = CGColorCreateSRGB(0x4C / 255.0, 0x8D / 255.0, 0xF6 / 255.0, 0.70);
        CGContextSetShadowWithColor(ctx, CGSizeMake(0, 0), l->glow * s, glow);
        CGColorRelease(glow);
        set_fill(ctx, hex(0x4C8DF6, 1));
        draw_cells(ctx, l, l->cursor_row);
        CGContextFillPath(ctx);
        CGContextRestoreGState(ctx);
    }
    CGContextSaveGState(ctx);
    draw_cells(ctx, l, l->cursor_row);
    CGContextClip(ctx);
    linear(ctx, hex(0x74B0FF, 1), hex(0x3F7CEF, 1), CGPointMake(l->col_x[0][0], 0),
           CGPointMake(l->col_x[l->columns - 1][1], 0));
    CGContextRestoreGState(ctx);

    if (l->thumb) {
        set_fill(ctx, hex(0xFFFFFF, 0.32));
        add_pill(ctx, 848, 304, 864, 464, 8);
        CGContextFillPath(ctx);
    }
    CGContextRestoreGState(ctx);

    // Inner rim, brighter at the top, so the dark tile still reads on a dark Dock.
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, shape);
    CGContextClip(ctx);
    CGContextAddPath(ctx, shape);
    CGContextSetLineWidth(ctx, 2 * fmax(1 / s, 4));
    CGContextReplacePathWithStrokedPath(ctx);
    CGContextClip(ctx);
    linear(ctx, hex(0xFFFFFF, 0.20), hex(0xFFFFFF, 0.04), CGPointMake(0, 100), CGPointMake(0, 924));
    CGContextRestoreGState(ctx);

    CGPathRelease(shape);
}

static bool write_png(const char* dir, const char* name, int px) {
    CGContextRef ctx = CGBitmapContextCreate(NULL, px, px, 8, 0, g_space,
                                             (CGBitmapInfo)kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    if (ctx == NULL) {
        return false;
    }
    CGContextSetShouldAntialias(ctx, true);
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    draw_icon(ctx, px);
    CGImageRef image = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);

    char path[1024];
    snprintf(path, sizeof path, "%s/%s", dir, name);
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8*)path, (CFIndex)strlen(path), false);
    CGImageDestinationRef dest = CGImageDestinationCreateWithURL(url, CFSTR("public.png"), 1, NULL);
    bool ok = dest != NULL;
    if (ok) {
        CGImageDestinationAddImage(dest, image, NULL);
        ok = CGImageDestinationFinalize(dest);
        CFRelease(dest);
    }
    CFRelease(url);
    CGImageRelease(image);
    return ok;
}

int main(int argc, char** argv) {
    if (argc != 2) {
        fprintf(stderr, "usage: make_icon OUT.iconset\n");
        return 2;
    }
    g_space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    static const struct {
        const char* name;
        int px;
    } kImages[] = {
        {"icon_16x16.png", 16},      {"icon_16x16@2x.png", 32},   {"icon_32x32.png", 32},
        {"icon_32x32@2x.png", 64},   {"icon_128x128.png", 128},   {"icon_128x128@2x.png", 256},
        {"icon_256x256.png", 256},   {"icon_256x256@2x.png", 512}, {"icon_512x512.png", 512},
        {"icon_512x512@2x.png", 1024},
    };
    for (size_t i = 0; i < sizeof kImages / sizeof kImages[0]; i++) {
        if (!write_png(argv[1], kImages[i].name, kImages[i].px)) {
            fprintf(stderr, "make_icon: cannot write %s\n", kImages[i].name);
            return 1;
        }
    }
    CGColorSpaceRelease(g_space);
    return 0;
}
