#include "render/grid_view.hpp"

#include "core/text.h"

#include <algorithm>
#include <cmath>

namespace rova {

namespace {

constexpr uint32_t kStripe = rgba(0x22, 0x23, 0x28);
constexpr uint32_t kCursorRow = rgba(0x26, 0x30, 0x42);
constexpr uint32_t kCursorCell = rgba(0x2F, 0x4A, 0x73);
constexpr uint32_t kCursorBorder = rgba(0x4C, 0x8D, 0xF6);
constexpr uint32_t kTextColor = rgba(0xD7, 0xDA, 0xE0);
constexpr uint32_t kNumberColor = rgba(0xB5, 0xCE, 0xA8);
constexpr uint32_t kNullColor = rgba(0x6B, 0x70, 0x79);
constexpr uint32_t kBlobColor = rgba(0xC3, 0xA6, 0xFF);
constexpr uint32_t kBodySeparator = rgba(0x2A, 0x2C, 0x31);
constexpr uint32_t kGutterBg = rgba(0x1B, 0x1C, 0x20);
constexpr uint32_t kGutterText = rgba(0x5F, 0x65, 0x70);
constexpr uint32_t kGutterCursorText = rgba(0xC9, 0xD1, 0xD9);
constexpr uint32_t kGutterBorder = rgba(0x34, 0x37, 0x3E);
constexpr uint32_t kHeaderBg = rgba(0x25, 0x27, 0x2C);
constexpr uint32_t kHeaderText = rgba(0xDA, 0xDD, 0xE3);
constexpr uint32_t kHeaderSeparator = rgba(0x34, 0x37, 0x3E);
constexpr uint32_t kHeaderBorder = rgba(0x3A, 0x3D, 0x44);
constexpr uint32_t kTopBarBg = rgba(0x17, 0x18, 0x1B);
constexpr uint32_t kTopBarBorder = rgba(0x2A, 0x2C, 0x31);
constexpr uint32_t kTabActiveBg = rgba(0x2E, 0x31, 0x38);
constexpr uint32_t kTabActiveText = rgba(0xE8, 0xE8, 0xE8);
constexpr uint32_t kStatusText = rgba(0x8A, 0x8F, 0x98);
constexpr uint32_t kThumb = rgba(255, 255, 255, 56);

constexpr float kTabHeightPt = 20.0f;
constexpr float kTabPadPt = 10.0f;
constexpr float kTabGapPt = 6.0f;
constexpr float kTabStartPt = 8.0f;
constexpr float kStatusGapPt = 12.0f;
constexpr float kThumbWidthPt = 4.0f;
constexpr float kThumbInsetPt = 2.0f;
constexpr float kThumbMinPt = 24.0f;
constexpr uint32_t kEllipsis = 0x2026;
constexpr uint32_t kMaxRunCells = 256;
constexpr uint32_t kBlobPreviewBytes = 16;

struct Emitter {
    GpuQuad* quads;
    uint32_t capacity;
    uint32_t count;

    bool full() const { return count >= capacity; }

    void solid(float x, float y, float w, float h, uint32_t color) {
        if (count < capacity && w > 0 && h > 0) {
            quads[count++] = {x, y, w, h, 0, 0, 0, 0, color, kQuadSolid};
        }
    }

    void solid_edges(float x0, float y0, float x1, float y1, uint32_t color) {
        solid(x0, y0, x1 - x0, y1 - y0, color);
    }

    void glyph(const GlyphRef& g, float x, float y, uint32_t color) {
        if (count < capacity && g.w != 0) {
            quads[count++] = {x, y, static_cast<float>(g.w), static_cast<float>(g.h), g.x, g.y, g.w, g.h, color,
                              kQuadGlyph};
        }
    }
};

struct Run {
    uint32_t cps[kMaxRunCells];
    uint8_t cells[kMaxRunCells];
    uint32_t count;
    uint32_t width;
};

// Collects printable codepoints that fit in max_cells display cells, ending in an ellipsis when cut.
void collect_run(Run& run, const char* s, uint32_t len, uint32_t max_cells) {
    run.count = 0;
    run.width = 0;
    max_cells = std::min(max_cells, kMaxRunCells - 1);
    bool overflow = false;
    uint32_t pos = 0;
    while (pos < len) {
        uint32_t cp = 0;
        pos += rova_utf8_decode(s + pos, len - pos, &cp);
        uint32_t width = 1;
        if (cp == '\n') {
            cp = 0x21B5;
        } else if (cp < 0x20 || cp == 0x7F) {
            cp = ' ';
        } else if (cp >= 0x80) {
            width = rova_cp_width(cp);
            if (width == 0) {
                continue;
            }
        }
        if (run.width + width > max_cells) {
            overflow = true;
            break;
        }
        run.cps[run.count] = cp;
        run.cells[run.count] = static_cast<uint8_t>(width);
        ++run.count;
        run.width += width;
    }
    if (!overflow) {
        return;
    }
    while (run.count > 0 && run.width + 1 > max_cells) {
        --run.count;
        run.width -= run.cells[run.count];
    }
    if (max_cells > 0) {
        run.cps[run.count] = kEllipsis;
        run.cells[run.count] = 1;
        ++run.count;
        run.width += 1;
    }
}

void emit_run(Emitter& em, GlyphAtlas& atlas, const Run& run, FontFace face, uint32_t color, float pen_x,
              float line_top) {
    float advance = atlas.advance_px();
    float guard = static_cast<float>(atlas.pad());
    float y = line_top - guard;
    float offset = 0;
    for (uint32_t i = 0; i < run.count && !em.full(); ++i) {
        GlyphRef g = atlas.glyph(run.cps[i], face);
        em.glyph(g, std::round(pen_x + offset) - guard, y, color);
        offset += static_cast<float>(run.cells[i]) * advance;
    }
}

}  // namespace

GridView::~GridView() {
    layout_.release();
}

float GridView::body_top_pt() const {
    return viewport_.top_inset_pt + kHeaderHeightPt;
}

float GridView::body_height_pt() const {
    return std::max(0.0f, viewport_.height_pt - body_top_pt());
}

float GridView::data_width_pt() const {
    return std::max(0.0f, viewport_.width_pt - gutter_w_pt_);
}

double GridView::max_scroll_y() const {
    double rows = layout_ready_ ? static_cast<double>(known_rows_) : 0.0;
    return std::max(0.0, rows * kRowHeightPt - static_cast<double>(body_height_pt()));
}

double GridView::max_scroll_x() const {
    return std::max(0.0, static_cast<double>(content_w_pt_) - static_cast<double>(data_width_pt()));
}

void GridView::clamp_scroll() {
    scroll_y_ = std::clamp(scroll_y_, 0.0, max_scroll_y());
    scroll_x_ = std::clamp(scroll_x_, 0.0, max_scroll_x());
}

uint64_t GridView::first_visible_row() const {
    if (!layout_ready_ || known_rows_ == 0) {
        return 0;
    }
    uint64_t first = static_cast<uint64_t>(std::floor(scroll_y_ / kRowHeightPt));
    return std::min(first, known_rows_ - 1);
}

uint32_t GridView::visible_row_count() const {
    if (!layout_ready_ || known_rows_ == 0) {
        return 0;
    }
    uint64_t want = static_cast<uint64_t>(std::ceil(body_height_pt() / kRowHeightPt)) + 1;
    return static_cast<uint32_t>(std::min<uint64_t>(want, known_rows_ - first_visible_row()));
}

uint32_t GridView::first_visible_col() const {
    // Largest c with col_x[c] <= scroll_x.
    uint32_t lo = 0;
    uint32_t hi = col_count_;
    while (lo + 1 < hi) {
        uint32_t mid = (lo + hi) / 2;
        if (static_cast<double>(col_x_pt_[mid]) <= scroll_x_) {
            lo = mid;
        } else {
            hi = mid;
        }
    }
    return lo;
}

void GridView::attach(TableStore* store) {
    store_ = store;
    scroll_x_ = 0;
    scroll_y_ = 0;
    cursor_row_ = 0;
    cursor_col_ = 0;
    known_rows_ = 0;
    known_generation_ = UINT32_MAX;
    layout_ready_ = false;
    dirty_ = true;
}

bool GridView::build_layout() {
    uint32_t columns = store_->column_count();
    if (!layout_.valid() && !layout_.reserve(page_round_up((kMaxColumns + 1) * sizeof(float)))) {
        return false;
    }
    layout_.purge();
    layout_.reset();
    columns = std::min(columns, kMaxColumns);
    col_x_pt_ = layout_.alloc_array<float>(columns + 1);
    if (!col_x_pt_) {
        return false;
    }
    col_count_ = columns;
    float x = 0;
    col_x_pt_[0] = 0;
    for (uint32_t c = 0; c < columns; ++c) {
        x += static_cast<float>(store_->column(c).width_chars) * char_w_pt_ + 2 * kCellPadPt;
        col_x_pt_[c + 1] = x;
    }
    content_w_pt_ = x;
    layout_ready_ = true;
    refresh_rows(store_->row_count());
    return true;
}

void GridView::refresh_rows(uint64_t rows) {
    known_rows_ = rows;
    uint32_t digits = 1;
    for (uint64_t v = rows; v >= 10; v /= 10) {
        ++digits;
    }
    gutter_w_pt_ = static_cast<float>(std::max(4u, digits) + 2) * char_w_pt_;
    if (rows > 0) {
        cursor_row_ = std::min(cursor_row_, rows - 1);
    }
    clamp_scroll();
    dirty_ = true;
}

bool GridView::sync() {
    if (!store_) {
        return false;
    }
    uint32_t generation = store_->generation();
    if (generation != known_generation_) {
        known_generation_ = generation;
        layout_ready_ = false;
        scroll_x_ = 0;
        scroll_y_ = 0;
        cursor_row_ = 0;
        cursor_col_ = 0;
        known_rows_ = 0;
        dirty_ = true;
    }
    if (!layout_ready_ && store_->schema_ready()) {
        build_layout();
        dirty_ = true;
    }
    if (layout_ready_) {
        uint64_t rows = store_->row_count();
        if (rows != known_rows_) {
            refresh_rows(rows);
        }
    }
    return dirty_;
}

void GridView::set_viewport(const GridViewport& viewport) {
    viewport_ = viewport;
    clamp_scroll();
    dirty_ = true;
}

void GridView::set_char_width(float advance_pt) {
    char_w_pt_ = advance_pt;
    layout_ready_ = false;
    dirty_ = true;
}

void GridView::ensure_cursor_visible() {
    double body_h = body_height_pt();
    double top = static_cast<double>(cursor_row_) * kRowHeightPt;
    if (top < scroll_y_) {
        scroll_y_ = top;
    } else if (top + kRowHeightPt > scroll_y_ + body_h) {
        scroll_y_ = top + kRowHeightPt - body_h;
    }
    if (col_x_pt_ && cursor_col_ < col_count_) {
        double data_w = data_width_pt();
        double x0 = col_x_pt_[cursor_col_];
        double x1 = col_x_pt_[cursor_col_ + 1];
        if (x1 - x0 > data_w || x0 < scroll_x_) {
            scroll_x_ = x0;
        } else if (x1 > scroll_x_ + data_w) {
            scroll_x_ = x1 - data_w;
        }
    }
    clamp_scroll();
    dirty_ = true;
}

namespace {

uint64_t add_clamped(uint64_t value, int64_t delta, uint64_t max_value) {
    if (delta < 0) {
        uint64_t down = static_cast<uint64_t>(-(delta + 1)) + 1;
        return down > value ? 0 : value - down;
    }
    uint64_t up = static_cast<uint64_t>(delta);
    return up > max_value - value ? max_value : value + up;
}

}  // namespace

void GridView::move_cursor(int64_t drow, int64_t dcol) {
    if (!layout_ready_ || known_rows_ == 0 || col_count_ == 0) {
        return;
    }
    cursor_row_ = add_clamped(cursor_row_, drow, known_rows_ - 1);
    cursor_col_ = static_cast<uint32_t>(add_clamped(cursor_col_, dcol, col_count_ - 1));
    ensure_cursor_visible();
}

void GridView::set_cursor(uint64_t row, uint32_t col) {
    if (!layout_ready_ || known_rows_ == 0 || col_count_ == 0) {
        return;
    }
    cursor_row_ = std::min(row, known_rows_ - 1);
    cursor_col_ = std::min(col, col_count_ - 1);
    ensure_cursor_visible();
}

void GridView::page(int direction) {
    if (!layout_ready_ || known_rows_ == 0 || direction == 0) {
        return;
    }
    int64_t full_rows = static_cast<int64_t>(std::floor(body_height_pt() / kRowHeightPt));
    int64_t step = std::max<int64_t>(1, full_rows - 1) * (direction < 0 ? -1 : 1);
    cursor_row_ = add_clamped(cursor_row_, step, known_rows_ - 1);
    scroll_y_ += static_cast<double>(step) * kRowHeightPt;
    ensure_cursor_visible();
}

void GridView::cursor_to_first_row() {
    set_cursor(0, cursor_col_);
}

void GridView::cursor_to_last_row() {
    set_cursor(known_rows_ ? known_rows_ - 1 : 0, cursor_col_);
}

void GridView::cursor_to_first_col() {
    set_cursor(cursor_row_, 0);
}

void GridView::cursor_to_last_col() {
    set_cursor(cursor_row_, col_count_ ? col_count_ - 1 : 0);
}

void GridView::scroll_by(double dx_pt, double dy_pt) {
    scroll_x_ += dx_pt;
    scroll_y_ += dy_pt;
    clamp_scroll();
    dirty_ = true;
}

void GridView::scroll_to_row(uint64_t row) {
    if (known_rows_ > 0) {
        row = std::min(row, known_rows_ - 1);
    }
    scroll_y_ = static_cast<double>(row) * kRowHeightPt;
    clamp_scroll();
    dirty_ = true;
}

bool GridView::hit_test_cell(float x_pt, float y_pt, uint64_t* row, uint32_t* col) const {
    if (!layout_ready_ || col_count_ == 0) {
        return false;
    }
    float body_top = body_top_pt();
    if (y_pt < body_top || y_pt >= viewport_.height_pt || x_pt < gutter_w_pt_ || x_pt >= viewport_.width_pt) {
        return false;
    }
    double r = std::floor((scroll_y_ + static_cast<double>(y_pt - body_top)) / kRowHeightPt);
    double x = scroll_x_ + static_cast<double>(x_pt - gutter_w_pt_);
    if (r < 0 || r >= static_cast<double>(known_rows_) || x >= static_cast<double>(content_w_pt_)) {
        return false;
    }
    uint32_t lo = 0;
    uint32_t hi = col_count_;
    while (lo + 1 < hi) {
        uint32_t mid = (lo + hi) / 2;
        if (static_cast<double>(col_x_pt_[mid]) <= x) {
            lo = mid;
        } else {
            hi = mid;
        }
    }
    *row = static_cast<uint64_t>(r);
    *col = lo;
    return true;
}

int32_t GridView::hit_test_tab(float x_pt, float y_pt) const {
    for (uint32_t i = 0; i < tab_rect_count_; ++i) {
        const RectPt& r = tab_rects_[i];
        if (x_pt >= r.x && x_pt < r.x + r.w && y_pt >= r.y && y_pt < r.y + r.h) {
            return static_cast<int32_t>(i);
        }
    }
    return -1;
}

uint32_t GridView::build(GlyphAtlas& atlas, const GridChrome& chrome, GpuQuad* out, uint32_t capacity) {
    Emitter em = {out, capacity, 0};
    const float scale = viewport_.scale;
    const float adv = atlas.advance_px();
    const float line_h = atlas.line_height_px();
    const float width_px = std::round(viewport_.width_pt * scale);
    const float height_px = std::round(viewport_.height_pt * scale);
    const float top_px = std::round(viewport_.top_inset_pt * scale);
    const float header_h_px = std::round(kHeaderHeightPt * scale);
    const float body_top_px = top_px + header_h_px;
    const float row_h_px = std::round(kRowHeightPt * scale);
    const float pad_px = std::round(kCellPadPt * scale);
    const float hair = 1.0f;
    Run run;

    auto center_top = [&](float top, float height) { return top + std::round((height - line_h) * 0.5f); };
    auto draw_text = [&](const char* s, uint32_t len, uint32_t max_cells, FontFace face, uint32_t color, float x,
                         float top, float height, bool right_aligned) {
        collect_run(run, s, len, max_cells);
        float pen = right_aligned ? x - static_cast<float>(run.width) * adv : x;
        emit_run(em, atlas, run, face, color, pen, center_top(top, height));
    };

    auto draw_top_bar = [&]() {
        em.solid(0, 0, width_px, top_px, kTopBarBg);
        em.solid(0, top_px - hair, width_px, hair, kTopBarBorder);
        float tab_h_px = std::round(kTabHeightPt * scale);
        float tab_y = std::round((top_px - tab_h_px) * 0.5f);
        float limit_pt = viewport_.width_pt - viewport_.right_inset_pt;
        float x_pt = viewport_.left_inset_pt + kTabStartPt;
        tab_rect_count_ = 0;
        uint32_t tabs = std::min(chrome.tab_count, kMaxChromeTabs);
        for (uint32_t i = 0; i < tabs && chrome.tabs; ++i) {
            const ChromeTab& tab = chrome.tabs[i];
            float label_pt = static_cast<float>(rova_utf8_display_width(tab.label.ptr, tab.label.len, kMaxRunCells)) *
                             atlas.advance_pt();
            float w_pt = label_pt + 2 * kTabPadPt;
            if (x_pt + w_pt > limit_pt) {
                break;
            }
            float x0 = std::round(x_pt * scale);
            float x1 = std::round((x_pt + w_pt) * scale);
            if (tab.active) {
                em.solid_edges(x0, tab_y, x1, tab_y + tab_h_px, kTabActiveBg);
            }
            draw_text(tab.label.ptr, tab.label.len, kMaxRunCells - 1, FontFace::Regular,
                      tab.active ? kTabActiveText : kStatusText, x0 + std::round(kTabPadPt * scale), tab_y, tab_h_px,
                      false);
            tab_rects_[tab_rect_count_++] = {x_pt, tab_y / scale, w_pt, kTabHeightPt};
            x_pt += w_pt + kTabGapPt;
        }
        float status_x = std::round((x_pt + (tab_rect_count_ ? kStatusGapPt - kTabGapPt : 0)) * scale);
        float status_limit = std::round(limit_pt * scale);
        if (status_limit > status_x && chrome.status.len > 0) {
            uint32_t cells = static_cast<uint32_t>(std::floor((status_limit - status_x) / adv));
            draw_text(chrome.status.ptr, chrome.status.len, cells, FontFace::Regular, kStatusText, status_x, 0, top_px,
                      false);
        }
    };

    if (!store_ || !layout_ready_ || !store_->schema_ready()) {
        draw_top_bar();
        StrView message = {"Loading\xE2\x80\xA6", sizeof("Loading\xE2\x80\xA6") - 1};
        if (store_ && store_->status_message().len > 0) {
            message = store_->status_message();
        }
        collect_run(run, message.ptr, message.len, static_cast<uint32_t>(width_px / adv));
        float pen = std::round((width_px - static_cast<float>(run.width) * adv) * 0.5f);
        float area_h = height_px - top_px;
        emit_run(em, atlas, run, FontFace::Regular, kStatusText, pen, center_top(top_px, area_h));
        return em.count;
    }

    const float body_h_px = std::max(0.0f, height_px - body_top_px);
    const float gutter_px = std::round(gutter_w_pt_ * scale);
    const double body_top_d = static_cast<double>(body_top_pt());
    const double gutter_d = static_cast<double>(gutter_w_pt_);
    const uint64_t first = first_visible_row();
    uint32_t row_count = visible_row_count();
    const uint32_t c0 = first_visible_col();
    uint32_t c1 = c0;
    while (c1 < col_count_ && gutter_d + static_cast<double>(col_x_pt_[c1]) - scroll_x_ < viewport_.width_pt) {
        ++c1;
    }
    float edges[kMaxColumns + 1];
    for (uint32_t c = c0; c <= c1; ++c) {
        edges[c - c0] = static_cast<float>(
            std::round((gutter_d + static_cast<double>(col_x_pt_[c]) - scroll_x_) * static_cast<double>(scale)));
    }
    auto row_top = [&](uint64_t r) {
        double offset = static_cast<double>(r) * kRowHeightPt - scroll_y_;
        return static_cast<float>(std::round((body_top_d + offset) * static_cast<double>(scale)));
    };
    while (row_count > 0 && row_top(first + row_count - 1) >= height_px) {
        --row_count;
    }
    const float data_x = gutter_px;
    const float data_w_px = std::max(0.0f, width_px - gutter_px);

    for (uint32_t i = 0; i < row_count; ++i) {
        uint64_t r = first + i;
        float top = row_top(r);
        if (r & 1) {
            em.solid(data_x, top, data_w_px, row_h_px, kStripe);
        }
        if (r == cursor_row_) {
            em.solid(data_x, top, data_w_px, row_h_px, kCursorRow);
            if (cursor_col_ >= c0 && cursor_col_ < c1) {
                float x0 = edges[cursor_col_ - c0];
                float x1 = edges[cursor_col_ - c0 + 1];
                em.solid_edges(x0, top, x1, top + row_h_px, kCursorBorder);
                em.solid_edges(x0 + hair, top + hair, x1 - hair, top + row_h_px - hair, kCursorCell);
            }
        }
    }

    for (uint32_t i = 0; i < row_count && !em.full(); ++i) {
        uint64_t r = first + i;
        float top = row_top(r);
        for (uint32_t c = c0; c < c1 && !em.full(); ++c) {
            Cell cell = store_->cell(r, c);
            uint32_t max_cells = store_->column(c).width_chars;
            float left = edges[c - c0] + pad_px;
            float right = edges[c - c0 + 1] - pad_px;
            switch (cell.kind) {
            case CellKind::Null:
                draw_text("NULL", 4, max_cells, FontFace::Regular, kNullColor, left, top, row_h_px, false);
                break;
            case CellKind::Integer:
            case CellKind::Real:
                draw_text(cell.text.ptr, cell.text.len, max_cells, FontFace::Regular, kNumberColor, right, top,
                          row_h_px, true);
                break;
            case CellKind::Blob: {
                char hex[2 + 2 * kBlobPreviewBytes + 3] = {'0', 'x'};
                uint32_t n = 2;
                uint32_t bytes = std::min(cell.text.len, kBlobPreviewBytes);
                for (uint32_t b = 0; b < bytes; ++b) {
                    uint8_t v = static_cast<uint8_t>(cell.text.ptr[b]);
                    hex[n++] = "0123456789abcdef"[v >> 4];
                    hex[n++] = "0123456789abcdef"[v & 15];
                }
                if (cell.text.len > kBlobPreviewBytes) {
                    hex[n++] = '\xE2';
                    hex[n++] = '\x80';
                    hex[n++] = '\xA6';
                }
                draw_text(hex, n, max_cells, FontFace::Regular, kBlobColor, left, top, row_h_px, false);
                break;
            }
            default:
                draw_text(cell.text.ptr, cell.text.len, max_cells, FontFace::Regular, kTextColor, left, top,
                          row_h_px, false);
                break;
            }
        }
    }

    for (uint32_t c = c0; c < c1; ++c) {
        if (edges[c - c0 + 1] <= width_px) {
            em.solid(edges[c - c0 + 1] - hair, body_top_px, hair, body_h_px, kBodySeparator);
        }
    }

    em.solid(0, body_top_px, gutter_px, body_h_px, kGutterBg);
    const float number_right = gutter_px - std::round(char_w_pt_ * scale);
    for (uint32_t i = 0; i < row_count && !em.full(); ++i) {
        uint64_t r = first + i;
        char digits[24];
        uint32_t n = rova_format_i64(static_cast<int64_t>(r + 1), digits, sizeof digits);
        draw_text(digits, n, 20, FontFace::Regular, r == cursor_row_ ? kGutterCursorText : kGutterText, number_right,
                  row_top(r), row_h_px, true);
    }
    em.solid(gutter_px - hair, body_top_px, hair, body_h_px, kGutterBorder);

    em.solid(data_x, top_px, data_w_px, header_h_px, kHeaderBg);
    for (uint32_t c = c0; c < c1 && !em.full(); ++c) {
        const ColumnInfo& info = store_->column(c);
        draw_text(info.name.ptr, info.name.len, info.width_chars, FontFace::Bold, kHeaderText,
                  edges[c - c0] + pad_px, top_px, header_h_px, false);
    }
    for (uint32_t c = c0; c < c1; ++c) {
        if (edges[c - c0 + 1] <= width_px) {
            em.solid(edges[c - c0 + 1] - hair, top_px, hair, header_h_px, kHeaderSeparator);
        }
    }
    em.solid(0, top_px, gutter_px, header_h_px, kHeaderBg);
    em.solid(0, body_top_px - hair, width_px, hair, kHeaderBorder);

    draw_top_bar();

    auto thumb = [&](float x_pt, float y_pt, float w_pt, float h_pt) {
        em.solid_edges(std::round(x_pt * scale), std::round(y_pt * scale), std::round((x_pt + w_pt) * scale),
                       std::round((y_pt + h_pt) * scale), kThumb);
    };
    const double body_h = static_cast<double>(body_height_pt());
    const double content_h = static_cast<double>(known_rows_) * kRowHeightPt;
    if (body_h > 0 && content_h > body_h) {
        double h = std::min(body_h, std::max(static_cast<double>(kThumbMinPt), body_h * body_h / content_h));
        double travel = max_scroll_y() > 0 ? scroll_y_ / max_scroll_y() * (body_h - h) : 0.0;
        thumb(viewport_.width_pt - kThumbInsetPt - kThumbWidthPt, static_cast<float>(body_top_d + travel),
              kThumbWidthPt, static_cast<float>(h));
    }
    const double data_w = static_cast<double>(data_width_pt());
    const double content_w = static_cast<double>(content_w_pt_);
    if (data_w > 0 && content_w > data_w) {
        double w = std::min(data_w, std::max(static_cast<double>(kThumbMinPt), data_w * data_w / content_w));
        double travel = max_scroll_x() > 0 ? scroll_x_ / max_scroll_x() * (data_w - w) : 0.0;
        thumb(static_cast<float>(gutter_d + travel), viewport_.height_pt - kThumbInsetPt - kThumbWidthPt,
              static_cast<float>(w), kThumbWidthPt);
    }
    return em.count;
}

}  // namespace rova
