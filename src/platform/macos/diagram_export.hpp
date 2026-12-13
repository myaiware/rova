#pragma once

#include "render/er_export.hpp"

#include <CoreGraphics/CoreGraphics.h>

#include <cstdint>

namespace rova {

ErExportFonts diagram_fonts();

// The image owns its pixels, which go with its last reference.
CGImageRef make_diagram_image(const ErDiagram& diagram, ErTheme theme, double scale, uint32_t width, uint32_t height);

bool write_diagram_file(const char* path, const ErDiagram& diagram, ErExportFormat format, ErImageSize size,
                        ErTheme theme, StrView title, char* error, uint32_t error_cap);

}  // namespace rova
