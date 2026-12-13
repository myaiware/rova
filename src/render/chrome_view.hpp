#pragma once

#include "core/table_store.hpp"
#include "render/glyph_atlas.hpp"
#include "render/gpu_types.hpp"
#include "render/grid_view.hpp"

#include <cstdint>

namespace rova {

inline constexpr float kStatusBarHeightPt = 22.0f;
inline constexpr float kSplitterHeightPt = 6.0f;
inline constexpr float kEditorMinHeightPt = 60.0f;
inline constexpr float kResultsMinHeightPt = 90.0f;
inline constexpr uint32_t kMaxWorkspaceTabs = 40;
inline constexpr float kSidebarDefaultWidthPt = 240.0f;
inline constexpr float kSidebarMinWidthPt = 140.0f;
inline constexpr float kSidebarMaxWidthPt = 640.0f;
// The editor and results keep at least this width while the sidebar is shown.
inline constexpr float kMainMinWidthPt = 280.0f;
// The line between the sidebar and the rest; its hit area is wider.
inline constexpr float kSidebarSplitterWidthPt = 1.0f;

struct WorkspaceTab {
    StrView label;
    bool active;
    bool closable;
    bool busy;
};

struct WorkspaceChrome {
    const WorkspaceTab* tabs;
    uint32_t tab_count;
    bool can_add_tab;
    StrView status;
    // Drawn in the middle of the results area when not empty, for a pane that has no grid to show.
    StrView placeholder;
};

// Rectangles in points with a top-left origin; every edge falls on a whole drawable pixel.
struct WorkspaceLayout {
    RectPt tab_bar;
    // Both have zero width while the sidebar is hidden.
    RectPt sidebar;
    RectPt sidebar_splitter;
    RectPt editor;
    RectPt splitter;
    RectPt results;
    RectPt status_bar;
};

enum class ChromeHitKind : uint8_t { None, Tab, CloseTab, AddTab, Splitter, SidebarSplitter };

struct ChromeHit {
    ChromeHitKind kind;
    // Position in WorkspaceChrome::tabs for Tab and CloseTab.
    uint32_t tab;
};

class ChromeView {
public:
    // The whole content view: top_inset_pt is the tab bar height, the side insets keep tabs clear of the window
    // buttons on the left and the HUD on the right.
    void set_viewport(const GridViewport& viewport) { viewport_ = viewport; }
    const GridViewport& viewport() const { return viewport_; }

    // The editor keeps at least kEditorMinHeightPt and the results kResultsMinHeightPt while the window allows it.
    // A sidebar width of 0 hides it; otherwise it spans from the tab bar to the status bar on the left, clamped to
    // kSidebarMinWidthPt and kSidebarMaxWidthPt while leaving kMainMinWidthPt, and the editor, splitter and results
    // move right of it.
    WorkspaceLayout layout(bool editor, float editor_height_pt, float sidebar_width_pt = 0) const;
    GridViewport results_viewport(const WorkspaceLayout& layout) const;

    // Hit rectangles come from the last build.
    uint32_t build(GlyphAtlas& atlas, const WorkspaceChrome& chrome, const WorkspaceLayout& layout, GpuQuad* out,
                   uint32_t capacity);
    ChromeHit hit_test(float x_pt, float y_pt) const;

private:
    float snap(float pt) const;

    GridViewport viewport_ = {0, 0, 1, kDefaultTopInsetPt, kDefaultLeftInsetPt, 0};
    RectPt tab_rects_[kMaxWorkspaceTabs] = {};
    RectPt close_rects_[kMaxWorkspaceTabs] = {};
    uint32_t tab_positions_[kMaxWorkspaceTabs] = {};
    uint32_t drawn_tabs_ = 0;
    RectPt add_rect_ = {};
    RectPt splitter_rect_ = {};
    RectPt sidebar_splitter_rect_ = {};
};

// Moves quads built for a pane at the origin to the pane's place in the drawable.
void offset_quads(GpuQuad* quads, uint32_t count, float dx_px, float dy_px);

}  // namespace rova
