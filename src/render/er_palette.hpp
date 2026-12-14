#pragma once

#include "core/er_model.hpp"
#include "render/gpu_types.hpp"

#include <cstdint>

namespace rova {

struct ErPalette {
    uint32_t background;
    uint32_t box;
    uint32_t header;
    uint32_t border;
    uint32_t selected;
    uint32_t title;
    uint32_t text;
    uint32_t dim;
    uint32_t key;
    uint32_t foreign;
    uint32_t edge;
    uint32_t edge_selected;
};

// The colours of a diagram tab.
inline constexpr ErPalette kErDark = {
    rgba(0x1E, 0x1F, 0x23), rgba(0x26, 0x28, 0x2E), rgba(0x2F, 0x32, 0x39), rgba(0x44, 0x48, 0x51),
    rgba(0x4C, 0x8D, 0xF6), rgba(0xF2, 0xF4, 0xF7), rgba(0xD7, 0xDA, 0xE0), rgba(0x7A, 0x80, 0x8A),
    rgba(0xE6, 0xC0, 0x4E), rgba(0x7F, 0xB0, 0xF5), rgba(0x5F, 0x6F, 0x8C), rgba(0x6F, 0xA6, 0xFF),
};

// For print: dark text on white, the key and foreign colours darkened to keep their contrast.
inline constexpr ErPalette kErLight = {
    rgba(0xFF, 0xFF, 0xFF), rgba(0xFF, 0xFF, 0xFF), rgba(0xEE, 0xF1, 0xF5), rgba(0x9A, 0xA3, 0xAF),
    rgba(0x25, 0x63, 0xEB), rgba(0x11, 0x18, 0x27), rgba(0x1F, 0x29, 0x37), rgba(0x6B, 0x72, 0x80),
    rgba(0x92, 0x40, 0x0E), rgba(0x1D, 0x4E, 0xD8), rgba(0x64, 0x74, 0x8B), rgba(0x25, 0x63, 0xEB),
};

inline uint32_t er_text_color(const ErPalette& p, ErTextStyle style) {
    switch (style) {
        case ErTextStyle::Title:
            return p.title;
        case ErTextStyle::ExternalSchema:
        case ErTextStyle::Type:
            return p.dim;
        case ErTextStyle::KeyColumn:
        case ErTextStyle::KeyForeignColumn:
            return p.key;
        case ErTextStyle::ForeignColumn:
            return p.foreign;
        case ErTextStyle::Column:
            break;
    }
    return p.text;
}

inline bool er_text_bold(ErTextStyle style) {
    return style == ErTextStyle::Title || style == ErTextStyle::KeyColumn || style == ErTextStyle::KeyForeignColumn;
}

}  // namespace rova
