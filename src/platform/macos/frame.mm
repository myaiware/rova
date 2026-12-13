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

// Rows handed to the sidebar each frame; static so a frame allocates nothing.
static SidebarRow* session_sidebar_rows() {
    static SidebarRow rows[kMaxSidebarBuildRows];
    return rows;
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
    // One pass: the grid and the sidebar at their origins, then the chrome over anything they drew past their panes.
    const GridChrome no_chrome = {nullptr, 0, {nullptr, 0}};
    constexpr uint32_t kChromeQuads = 1024;
    constexpr uint32_t kSidebarQuads = 16384;
    const float scale = chrome.viewport().scale;
    const bool sidebar_shown = session.sidebar_shown() && layout.sidebar.w > 0;
    const uint32_t results_capacity = slot.capacity - kChromeQuads - (sidebar_shown ? kSidebarQuads : 0);
    uint32_t quads = 0;
    if (session.shows_grid()) {
        quads = grid.build(atlas, no_chrome, slot.quads, results_capacity);
    } else if (session.shows_diagram()) {
        const uint32_t active = session.active();
        quads = session.diagram_view(active).build(atlas, session.diagram_selection(active), slot.quads,
                                                   results_capacity);
    }
    offset_quads(slot.quads, quads, std::round(layout.results.x * scale), std::round(layout.results.y * scale));
    if (sidebar_shown) {
        SidebarView& sidebar = session.sidebar_view();
        SidebarRow* rows = session_sidebar_rows();
        const uint32_t count = session.sidebar_rows(rows, kMaxSidebarBuildRows);
        const uint32_t built = sidebar.build(atlas, session.sidebar_chrome(), rows, count, slot.quads + quads,
                                             slot.capacity - kChromeQuads - quads);
        offset_quads(slot.quads + quads, built, std::round(layout.sidebar.x * scale),
                     std::round(layout.sidebar.y * scale));
        quads += built;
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
