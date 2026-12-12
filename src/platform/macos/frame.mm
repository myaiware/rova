#include "frame.hpp"

#include "render/hud.hpp"

#include <cmath>
#include <cstring>

namespace rova {

static PassTarget make_target(id<MTLTexture> texture, id<CAMetalDrawable> drawable, const float viewport[4],
                              bool clear, bool wait) {
    PassTarget target{};
    target.texture = drawable ? drawable.texture : texture;
    target.drawable = drawable;
    memcpy(target.clear_rgba, kBackgroundRgba, sizeof(kBackgroundRgba));
    target.clear = clear;
    memcpy(target.viewport, viewport, sizeof(target.viewport));
    target.wait_until_completed = wait;
    return target;
}

bool render_grid_frame(MetalRenderer& renderer, Session& session, id<MTLTexture> texture,
                       id<CAMetalDrawable> drawable, uint32_t width_px, uint32_t height_px, bool wait,
                       GridFrameInfo* info) {
    uint64_t start = monotonic_ns();
    PassSlot slot;
    if (!renderer.begin_pass(&slot)) {
        return false;
    }
    GlyphAtlas& atlas = renderer.atlas();
    ChromeView& chrome = session.chrome_view();
    WorkspaceLayout layout = session.layout();
    GridView& grid = session.active_grid();
    // One pass: the grid at the results origin, then the chrome over anything the grid drew past it.
    const GridChrome no_chrome = {nullptr, 0, {nullptr, 0}};
    constexpr uint32_t kChromeQuads = 1024;
    uint32_t quads = 0;
    if (session.shows_grid()) {
        quads = grid.build(atlas, no_chrome, slot.quads, slot.capacity - kChromeQuads);
        const float scale = chrome.viewport().scale;
        offset_quads(slot.quads, quads, std::round(layout.results.x * scale), std::round(layout.results.y * scale));
    }
    quads += chrome.build(atlas, session.workspace_chrome(), layout, slot.quads + quads, slot.capacity - quads);
    const float viewport[4] = {0, 0, static_cast<float>(width_px), static_cast<float>(height_px)};
    bool ok = renderer.end_pass(slot, quads, make_target(texture, drawable, viewport, true, wait));
    grid.clear_dirty();
    if (info) {
        info->quads = quads;
        info->cpu_ms = static_cast<double>(monotonic_ns() - start) / 1e6;
    }
    return ok;
}

bool render_hud_frame(MetalRenderer& renderer, StrView text, id<MTLTexture> texture, id<CAMetalDrawable> drawable,
                      const float viewport[4], bool clear, bool wait) {
    PassSlot slot;
    if (!renderer.begin_pass(&slot)) {
        return false;
    }
    uint32_t quads = build_hud(renderer.atlas(), text, viewport[2], viewport[3], slot.quads, slot.capacity);
    return renderer.end_pass(slot, quads, make_target(texture, drawable, viewport, clear, wait));
}

}  // namespace rova
