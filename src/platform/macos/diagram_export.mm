#include "diagram_export.hpp"

#import <Cocoa/Cocoa.h>
#import <ImageIO/ImageIO.h>

#include "app_state.hpp"
#include "render/grid_view.hpp"

#include <algorithm>
#include <cerrno>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <unistd.h>

// Owns the pixels of one image; the image's data provider holds it.
@interface RovaPixels : NSObject {
  @public
    rova::Arena arena;
}
@end

@implementation RovaPixels
@end

namespace rova {

namespace {

void release_pixels(void* info, const void*, size_t) { CFBridgingRelease(info); }

void fail(char* error, uint32_t cap, const char* what) {
    if (cap > 0) {
        snprintf(error, cap, "%s", what);
    }
}

void fail_errno(char* error, uint32_t cap, const char* what, int code) {
    if (cap > 0) {
        snprintf(error, cap, "%s: %s", what, strerror(code));
    }
}

// Written beside the target and renamed over it, so a failed export keeps the old file.
bool temp_path_of(const char* path, char* out, size_t cap) {
    const char* slash = strrchr(path, '/');
    const size_t dir = slash ? static_cast<size_t>(slash - path + 1) : 0;
    const int n = snprintf(out, cap, "%.*s.%s.rova-export", static_cast<int>(dir), path, path + dir);
    return n > 0 && static_cast<size_t>(n) < cap;
}

CFURLRef url_of(const char* path) {
    return CFURLCreateFromFileSystemRepresentation(kCFAllocatorDefault, reinterpret_cast<const UInt8*>(path),
                                                   static_cast<CFIndex>(strlen(path)), false);
}

bool write_bytes(const char* path, StrView bytes) {
    const int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0666);
    if (fd < 0) {
        return false;
    }
    const char* p = bytes.ptr;
    size_t left = bytes.len;
    while (left > 0) {
        const ssize_t n = write(fd, p, left);
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n <= 0) {
            const int code = errno;
            close(fd);
            errno = code;
            return false;
        }
        p += n;
        left -= static_cast<size_t>(n);
    }
    return close(fd) == 0;
}

bool write_image(const char* path, const ErDiagram& diagram, ErExportFormat format, const ErExportPlan& plan,
                 ErTheme theme) {
    CGImageRef image = make_diagram_image(diagram, theme, plan.scale, plan.width, plan.height);
    if (image == nullptr) {
        return false;
    }
    CFURLRef url = url_of(path);
    const CFStringRef type = format == ErExportFormat::Jpeg ? CFSTR("public.jpeg") : CFSTR("public.png");
    CGImageDestinationRef dest = url ? CGImageDestinationCreateWithURL(url, type, 1, nullptr) : nullptr;
    bool ok = false;
    if (dest != nullptr) {
        // 144 dpi opens a 200% image at the diagram's size in points.
        const double dpi = 72.0 * std::max(1.0, plan.scale);
        NSDictionary* properties = @{
            (__bridge NSString*)kCGImagePropertyDPIWidth : @(dpi),
            (__bridge NSString*)kCGImagePropertyDPIHeight : @(dpi),
            (__bridge NSString*)kCGImageDestinationLossyCompressionQuality : @0.9,
        };
        CGImageDestinationAddImage(dest, image, (__bridge CFDictionaryRef)properties);
        ok = CGImageDestinationFinalize(dest);
        CFRelease(dest);
    }
    if (url != nullptr) {
        CFRelease(url);
    }
    CGImageRelease(image);
    return ok;
}

}  // namespace

ErExportFonts diagram_fonts() {
    const MetalContext& metal = app().metal;
    return {(__bridge CTFontRef)metal.regular, (__bridge CTFontRef)metal.bold};
}

CGImageRef make_diagram_image(const ErDiagram& diagram, ErTheme theme, double scale, uint32_t width, uint32_t height) {
    RovaPixels* owner = [[RovaPixels alloc] init];
    ErBitmap bitmap = {};
    if (!er_render_bitmap(diagram, theme, diagram_fonts(), scale, width, height, owner->arena, &bitmap)) {
        return nullptr;
    }
    void* info = (__bridge_retained void*)owner;
    CGDataProviderRef provider = CGDataProviderCreateWithData(
        info, bitmap.pixels, static_cast<size_t>(bitmap.stride) * bitmap.height, release_pixels);
    if (provider == nullptr) {
        CFBridgingRelease(info);
        return nullptr;
    }
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGImageRef image = CGImageCreate(bitmap.width, bitmap.height, 8, 32, bitmap.stride, space,
                                     static_cast<CGBitmapInfo>(kCGImageAlphaNoneSkipFirst) | kCGBitmapByteOrder32Little,
                                     provider, nullptr, false, kCGRenderingIntentDefault);
    CGColorSpaceRelease(space);
    CGDataProviderRelease(provider);
    return image;
}

bool write_diagram_file(const char* path, const ErDiagram& diagram, ErExportFormat format, ErImageSize size,
                        ErTheme theme, StrView title, char* error, uint32_t error_cap) {
    const ErExportPlan plan = er_export_plan(diagram, format, size);
    if (!plan.fits) {
        er_describe_plan(error, error_cap, format, plan);
        return false;
    }
    char temp[PATH_MAX + 32];
    if (path == nullptr || !temp_path_of(path, temp, sizeof(temp))) {
        fail(error, error_cap, "The file name is too long");
        return false;
    }
    // ImageIO and the PDF context give no reason when they cannot write, so the file is made here first.
    const int fd = open(temp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0666);
    if (fd < 0) {
        fail_errno(error, error_cap, "Could not write the file", errno);
        return false;
    }
    close(fd);
    bool ok = false;
    int code = 0;
    switch (format) {
        case ErExportFormat::Png:
        case ErExportFormat::Jpeg:
            ok = write_image(temp, diagram, format, plan, theme);
            if (!ok) {
                fail(error, error_cap, "Could not write the image");
            }
            break;
        case ErExportFormat::Svg: {
            Arena out;
            StrView svg = {};
            if (!er_write_svg(diagram, theme, kFontPointSize, out, &svg)) {
                fail(error, error_cap, "The diagram is too large for an SVG file");
                break;
            }
            ok = write_bytes(temp, svg);
            code = errno;
            if (!ok) {
                fail_errno(error, error_cap, "Could not write the file", code);
            }
            break;
        }
        case ErExportFormat::Pdf:
            ok = er_write_pdf(temp, diagram, theme, diagram_fonts(), title, plan);
            if (!ok) {
                fail(error, error_cap, "Could not write the PDF");
            }
            break;
    }
    if (ok && rename(temp, path) != 0) {
        code = errno;
        ok = false;
        fail_errno(error, error_cap, "Could not save the file", code);
    }
    if (!ok) {
        unlink(temp);
    }
    return ok;
}

}  // namespace rova
