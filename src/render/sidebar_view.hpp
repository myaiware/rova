#pragma once

#include "core/table_store.hpp"
#include "render/glyph_atlas.hpp"
#include "render/gpu_types.hpp"
#include "render/grid_view.hpp"

#include <cstdint>

namespace rova {

inline constexpr float kSidebarRowHeightPt = 22.0f;
// The filter line at the top of the pane, above the rows.
inline constexpr float kSidebarFilterHeightPt = 26.0f;
inline constexpr float kSidebarIndentPt = 14.0f;
inline constexpr uint32_t kNoSidebarRow = UINT32_MAX;

enum class SidebarIcon : uint8_t { None, Schema, Folder, Table, View, MatView, Column, KeyColumn };
enum class SidebarDisclosure : uint8_t { None, Collapsed, Expanded };

struct SidebarRow {
    StrView label;
    // Drawn dimmed after the label, such as a column type.
    StrView detail;
    uint8_t depth;
    SidebarIcon icon;
    SidebarDisclosure disclosure;
};

struct SidebarChrome {
    // The type-to-filter text; placeholder is drawn dimmed while it is empty.
    StrView filter;
    StrView placeholder;
    // Drawn in the rows area instead of rows when not empty, such as a load in progress or an error.
    StrView message;
    // A visible row, or kNoSidebarRow.
    uint32_t selected_row;
    // The selection uses the accent colour while the sidebar has the keyboard, grey otherwise.
    bool focused;
};

// The schema browser pane, built at the origin like the grid and moved into place with offset_quads().
class SidebarView {
public:
    // Only width_pt, height_pt and scale are used.
    void set_viewport(const GridViewport& viewport);
    const GridViewport& viewport() const { return viewport_; }
    void set_char_width(float advance_pt);

    // The model's visible row count; the scroll offset is clamped to it.
    void set_row_count(uint32_t rows);
    uint32_t row_count() const { return row_count_; }
    void scroll_by(double dy_pt);
    // Scrolls as little as needed to show the whole row.
    void scroll_to_row(uint32_t row);
    double scroll_y() const { return scroll_y_; }
    double max_scroll_y() const;
    // Whole rows that fit in the rows area, for Page Up and Page Down.
    uint32_t page_rows() const;

    // build() draws rows[0, count) as the rows from first_visible_row() on; count need not exceed
    // visible_row_capacity().
    uint32_t first_visible_row() const;
    uint32_t visible_row_capacity() const;
    uint32_t build(GlyphAtlas& atlas, const SidebarChrome& chrome, const SidebarRow* rows, uint32_t count,
                   GpuQuad* out, uint32_t capacity);

    // The row under a point of the pane, and whether the point is on its disclosure triangle; false on the filter
    // line and below the last row.
    bool hit_test(float x_pt, float y_pt, uint32_t* row, bool* on_disclosure) const;
    // True on the filter line.
    bool hit_filter(float x_pt, float y_pt) const;

private:
    static constexpr uint32_t kMaxHitRows = 1024;

    double rows_height_pt() const;
    double rows_area_pt() const;
    void clamp_scroll();
    float disclosure_slot_pt() const;

    GridViewport viewport_ = {0, 0, 1, 0, 0, 0};
    float char_w_pt_ = 7.2f;
    uint32_t row_count_ = 0;
    double scroll_y_ = 0;
    // Depth and disclosure of the rows of the last build, for hit_test.
    uint8_t built_depth_[kMaxHitRows] = {};
    uint8_t built_disclosure_[kMaxHitRows] = {};
    uint32_t built_first_ = 0;
    uint32_t built_count_ = 0;
};

}  // namespace rova
