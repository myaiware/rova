#pragma once

#include "core/arena.hpp"
#include "core/edit_set.hpp"
#include "core/table_store.hpp"
#include "render/glyph_atlas.hpp"
#include "render/gpu_types.hpp"

#include <cstdint>

namespace rova {

inline constexpr float kFontPointSize = 12.0f;
inline constexpr float kRowHeightPt = 22.0f;
inline constexpr float kHeaderHeightPt = 26.0f;
inline constexpr float kCellPadPt = 8.0f;
inline constexpr float kDefaultTopInsetPt = 28.0f;
inline constexpr float kDefaultLeftInsetPt = 78.0f;
inline constexpr uint32_t kMaxChromeTabs = 8;

// Sizes are in points with a top-left origin; scale converts points to drawable pixels.
struct GridViewport {
    float width_pt;
    float height_pt;
    float scale;
    float top_inset_pt;
    float left_inset_pt;
    float right_inset_pt;
};

struct ChromeTab {
    StrView label;
    bool active;
};

struct GridChrome {
    const ChromeTab* tabs;
    uint32_t tab_count;
    StrView status;
};

struct RectPt {
    float x, y, w, h;
};

class GridView {
public:
    GridView() = default;
    ~GridView();
    GridView(const GridView&) = delete;
    GridView& operator=(const GridView&) = delete;

    void attach(TableStore* store);
    TableStore* store() const { return store_; }
    bool sync();

    void set_viewport(const GridViewport& viewport);
    const GridViewport& viewport() const { return viewport_; }
    void set_char_width(float advance_pt);

    void scroll_by(double dx_pt, double dy_pt);
    void scroll_to_row(uint64_t row);
    void move_cursor(int64_t drow, int64_t dcol);
    void set_cursor(uint64_t row, uint32_t col);
    void page(int direction);
    void cursor_to_first_row();
    void cursor_to_last_row();
    void cursor_to_first_col();
    void cursor_to_last_col();

    bool hit_test_cell(float x_pt, float y_pt, uint64_t* row, uint32_t* col) const;
    int32_t hit_test_tab(float x_pt, float y_pt) const;
    bool cell_rect(uint64_t row, uint32_t col, RectPt* out) const;
    void set_edits(const EditSet* edits);

    uint64_t cursor_row() const { return cursor_row_; }
    uint32_t cursor_col() const { return cursor_col_; }
    double scroll_x() const { return scroll_x_; }
    double scroll_y() const { return scroll_y_; }
    double max_scroll_y() const;
    uint64_t first_visible_row() const;
    uint32_t visible_row_count() const;

    bool dirty() const { return dirty_; }
    void mark_dirty() { dirty_ = true; }
    void clear_dirty() { dirty_ = false; }

    uint32_t build(GlyphAtlas& atlas, const GridChrome& chrome, GpuQuad* out, uint32_t capacity);

private:
    bool build_layout();
    void refresh_rows(uint64_t rows);
    float body_top_pt() const;
    float body_height_pt() const;
    float data_width_pt() const;
    double max_scroll_x() const;
    void clamp_scroll();
    void ensure_cursor_visible();
    uint32_t first_visible_col() const;

    TableStore* store_ = nullptr;
    GridViewport viewport_ = {0, 0, 1, kDefaultTopInsetPt, kDefaultLeftInsetPt, 0};
    float char_w_pt_ = 7.2f;
    double scroll_x_ = 0;
    double scroll_y_ = 0;
    uint64_t cursor_row_ = 0;
    uint32_t cursor_col_ = 0;
    uint64_t known_rows_ = 0;
    uint32_t known_generation_ = UINT32_MAX;
    bool layout_ready_ = false;
    bool dirty_ = true;
    const EditSet* edits_ = nullptr;

    Arena layout_;
    float* col_x_pt_ = nullptr;
    uint32_t col_count_ = 0;
    float content_w_pt_ = 0;
    float gutter_w_pt_ = 0;

    RectPt tab_rects_[kMaxChromeTabs] = {};
    uint32_t tab_rect_count_ = 0;
};

}  // namespace rova
