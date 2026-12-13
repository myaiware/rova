#include "render/sidebar_view.hpp"

#include "core/text.h"
#include "render/text_run.hpp"

#include <algorithm>
#include <cmath>

namespace rova {

namespace {

constexpr uint32_t kBg = rgba(0x1A, 0x1B, 0x1F);
constexpr uint32_t kFilterBg = rgba(0x20, 0x21, 0x26);
constexpr uint32_t kBorder = rgba(0x2A, 0x2C, 0x31);
constexpr uint32_t kText = rgba(0xD7, 0xDA, 0xE0);
constexpr uint32_t kSelectedText = rgba(0xF2, 0xF4, 0xF7);
constexpr uint32_t kDim = rgba(0x6B, 0x70, 0x79);
constexpr uint32_t kDetailSelected = rgba(0x9A, 0xA3, 0xB2);
constexpr uint32_t kDisclosure = rgba(0x8A, 0x8F, 0x98);
constexpr uint32_t kSelectionFocused = rgba(0x2F, 0x4A, 0x73);
constexpr uint32_t kSelectionIdle = rgba(0x34, 0x37, 0x3E);
constexpr uint32_t kBlue = rgba(0x4C, 0x8D, 0xF6);
constexpr uint32_t kPurple = rgba(0xB0, 0x8B, 0xF0);
constexpr uint32_t kTeal = rgba(0x3F, 0xC1, 0xB0);
constexpr uint32_t kAmber = rgba(0xD9, 0xA4, 0x41);
constexpr uint32_t kNeutral = rgba(0x8A, 0x8F, 0x98);
constexpr uint32_t kGrey = rgba(0x6B, 0x70, 0x79);
constexpr uint32_t kGold = rgba(0xE6, 0xC0, 0x4E);

constexpr float kPadPt = 8.0f;
constexpr float kIconSlotPt = 16.0f;
constexpr float kIconSizePt = 10.0f;
constexpr float kLabelGapPt = 2.0f;
constexpr uint32_t kDetailGapCells = 2;
constexpr uint32_t kDetailMinCells = 3;
constexpr uint32_t kTriRight = 0x25B8;
constexpr uint32_t kTriDown = 0x25BE;

}  // namespace

void SidebarView::set_viewport(const GridViewport& viewport) {
    viewport_ = viewport;
    clamp_scroll();
}

void SidebarView::set_char_width(float advance_pt) {
    char_w_pt_ = advance_pt;
}

float SidebarView::disclosure_slot_pt() const {
    return std::ceil(char_w_pt_ * 2);
}

double SidebarView::rows_height_pt() const {
    return static_cast<double>(row_count_) * kSidebarRowHeightPt;
}

double SidebarView::rows_area_pt() const {
    return std::max(0.0, static_cast<double>(viewport_.height_pt) - kSidebarFilterHeightPt);
}

double SidebarView::max_scroll_y() const {
    return std::max(0.0, rows_height_pt() - rows_area_pt());
}

void SidebarView::clamp_scroll() {
    scroll_y_ = std::clamp(scroll_y_, 0.0, max_scroll_y());
}

void SidebarView::set_row_count(uint32_t rows) {
    row_count_ = rows;
    clamp_scroll();
}

void SidebarView::scroll_by(double dy_pt) {
    scroll_y_ += dy_pt;
    clamp_scroll();
}

void SidebarView::scroll_to_row(uint32_t row) {
    if (row_count_ == 0) {
        return;
    }
    row = std::min(row, row_count_ - 1);
    const double top = static_cast<double>(row) * kSidebarRowHeightPt;
    const double bottom = top + kSidebarRowHeightPt;
    if (top < scroll_y_) {
        scroll_y_ = top;
    } else if (bottom > scroll_y_ + rows_area_pt()) {
        scroll_y_ = bottom - rows_area_pt();
    }
    clamp_scroll();
}

uint32_t SidebarView::page_rows() const {
    return std::max(1u, static_cast<uint32_t>(std::floor(rows_area_pt() / kSidebarRowHeightPt)));
}

uint32_t SidebarView::first_visible_row() const {
    return static_cast<uint32_t>(std::floor(scroll_y_ / kSidebarRowHeightPt));
}

uint32_t SidebarView::visible_row_capacity() const {
    return static_cast<uint32_t>(std::ceil(rows_area_pt() / kSidebarRowHeightPt)) + 1;
}

uint32_t SidebarView::build(GlyphAtlas& atlas, const SidebarChrome& chrome, const SidebarRow* rows, uint32_t count,
                            GpuQuad* out, uint32_t capacity) {
    using render_detail::collect_run;
    using render_detail::emit_run;
    using render_detail::Emitter;
    using render_detail::Run;

    Emitter em = {out, capacity, 0};
    const float scale = viewport_.scale;
    const float adv = atlas.advance_px();
    const float line_h = atlas.line_height_px();
    const float width_px = std::round(viewport_.width_pt * scale);
    const float height_px = std::round(viewport_.height_pt * scale);
    const float filter_px = std::round(kSidebarFilterHeightPt * scale);
    const float right_px = width_px - std::round(kPadPt * scale);
    Run label;
    Run detail;

    auto px = [&](float pt) { return std::round(pt * scale); };
    auto cells_between = [&](float x0_px, float x1_px) {
        return x1_px > x0_px ? static_cast<uint32_t>(std::floor((x1_px - x0_px) / adv)) : 0u;
    };
    auto line_top = [&](float top_px, float bottom_px) {
        return top_px + std::round((bottom_px - top_px - line_h) * 0.5f);
    };

    built_first_ = 0;
    built_count_ = 0;
    em.solid(0, 0, width_px, height_px, kBg);

    const uint32_t first = first_visible_row();
    if (chrome.message.len > 0) {
        collect_run(label, chrome.message.ptr, chrome.message.len, cells_between(px(kPadPt), right_px));
        emit_run(em, atlas, label, FontFace::Regular, kDim, px(kPadPt),
                 line_top(filter_px, filter_px + px(kSidebarRowHeightPt)));
    } else if (rows) {
        const uint32_t n = std::min({count, row_count_ > first ? row_count_ - first : 0u, kMaxHitRows});
        built_first_ = first;
        built_count_ = n;
        for (uint32_t i = 0; i < n; ++i) {
            const SidebarRow& row = rows[i];
            const uint32_t r = first + i;
            const double top_pt = kSidebarFilterHeightPt + static_cast<double>(r) * kSidebarRowHeightPt - scroll_y_;
            const float y0 = std::round(static_cast<float>(top_pt * scale));
            const float y1 = std::round(static_cast<float>((top_pt + kSidebarRowHeightPt) * scale));
            built_depth_[i] = row.depth;
            built_disclosure_[i] = static_cast<uint8_t>(row.disclosure);
            if (y0 >= height_px) {
                built_count_ = i;
                break;
            }
            const bool selected = r == chrome.selected_row;
            if (selected) {
                em.solid_edges(0, y0, width_px, y1, chrome.focused ? kSelectionFocused : kSelectionIdle);
            }
            const bool bright = selected && chrome.focused;
            const float slot = px(disclosure_slot_pt());
            const float x_disc = px(kPadPt + static_cast<float>(row.depth) * kSidebarIndentPt);
            const float x_icon = x_disc + slot;
            const float x_label = x_icon + px(kIconSlotPt + kLabelGapPt);
            if (row.disclosure != SidebarDisclosure::None && x_icon <= right_px) {
                label.cps[0] = row.disclosure == SidebarDisclosure::Expanded ? kTriDown : kTriRight;
                label.cells[0] = 1;
                label.count = 1;
                label.width = 1;
                emit_run(em, atlas, label, FontFace::Regular, kDisclosure, x_disc + std::round((slot - adv) * 0.5f),
                         line_top(y0, y1));
            }
            if (row.icon != SidebarIcon::None && x_icon + px(kIconSlotPt) <= right_px) {
                const float s = px(kIconSizePt);
                const float ix = x_icon + std::round((px(kIconSlotPt) - s) * 0.5f);
                const float iy = y0 + std::round((y1 - y0 - s) * 0.5f);
                auto q = [&](float ax, float ay, float aw, float ah, uint32_t color) {
                    em.solid_edges(ix + px(ax), iy + px(ay), ix + px(ax + aw), iy + px(ay + ah), color);
                };
                switch (row.icon) {
                    case SidebarIcon::Table:
                        q(0, 1, 10, 8, kBlue);
                        q(0, 3.5f, 10, 1, kBg);
                        q(3.5f, 3.5f, 1, 5.5f, kBg);
                        break;
                    case SidebarIcon::View:
                        q(0, 1, 10, 8, kPurple);
                        q(1, 2, 8, 6, kBg);
                        q(3.5f, 3.5f, 3, 3, kPurple);
                        break;
                    case SidebarIcon::MatView:
                        q(4, 0, 2, 1.5f, kTeal);
                        q(3, 1.5f, 4, 1.5f, kTeal);
                        q(1.5f, 3, 7, 1.5f, kTeal);
                        q(0, 4.5f, 10, 1.5f, kTeal);
                        q(1.5f, 6, 7, 1.5f, kTeal);
                        q(3, 7.5f, 4, 1.5f, kTeal);
                        q(4, 9, 2, 1, kTeal);
                        break;
                    case SidebarIcon::Schema:
                        q(1, 0.5f, 8, 2.5f, kNeutral);
                        q(1, 3.75f, 8, 2.5f, kNeutral);
                        q(1, 7, 8, 2.5f, kNeutral);
                        break;
                    case SidebarIcon::Folder:
                        q(0, 1.5f, 4.5f, 2, kAmber);
                        q(0, 3, 10, 6, kAmber);
                        break;
                    case SidebarIcon::Column:
                        q(3.5f, 1, 3, 8, kGrey);
                        break;
                    case SidebarIcon::KeyColumn:
                        q(0, 2.5f, 4.5f, 4.5f, kGold);
                        q(1.5f, 4, 1.5f, 1.5f, kBg);
                        q(4.5f, 4, 5.5f, 1.5f, kGold);
                        q(7, 5.5f, 1.5f, 2.5f, kGold);
                        break;
                    case SidebarIcon::None:
                        break;
                }
            }
            const uint32_t avail = cells_between(x_label, right_px);
            collect_run(label, row.label.ptr, row.label.len, avail);
            emit_run(em, atlas, label, FontFace::Regular, bright ? kSelectedText : kText, x_label, line_top(y0, y1));
            if (row.detail.len > 0 && label.width > 0 && label.width + kDetailGapCells + kDetailMinCells <= avail) {
                collect_run(detail, row.detail.ptr, row.detail.len, avail - label.width - kDetailGapCells);
                emit_run(em, atlas, detail, FontFace::Regular, bright ? kDetailSelected : kDim,
                         x_label + static_cast<float>(label.width + kDetailGapCells) * adv, line_top(y0, y1));
            }
        }
    }

    // Drawn last so a row scrolled under the filter line is covered.
    em.solid(0, 0, width_px, filter_px, kFilterBg);
    em.solid(0, filter_px - 1, width_px, 1, kBorder);
    const bool placeholder = chrome.filter.len == 0;
    const StrView text = placeholder ? chrome.placeholder : chrome.filter;
    collect_run(label, text.ptr, text.len, cells_between(px(kPadPt), right_px));
    emit_run(em, atlas, label, FontFace::Regular, placeholder ? kDim : kText, px(kPadPt), line_top(0, filter_px));
    return em.count;
}

bool SidebarView::hit_test(float x_pt, float y_pt, uint32_t* row, bool* on_disclosure) const {
    if (on_disclosure) {
        *on_disclosure = false;
    }
    if (x_pt < 0 || x_pt >= viewport_.width_pt || y_pt < kSidebarFilterHeightPt || y_pt >= viewport_.height_pt) {
        return false;
    }
    const double r = std::floor((scroll_y_ + static_cast<double>(y_pt) - kSidebarFilterHeightPt) / kSidebarRowHeightPt);
    if (r < 0 || r >= static_cast<double>(row_count_)) {
        return false;
    }
    const uint32_t index = static_cast<uint32_t>(r);
    if (row) {
        *row = index;
    }
    if (on_disclosure && index >= built_first_ && index - built_first_ < built_count_) {
        const uint32_t i = index - built_first_;
        if (built_disclosure_[i] != static_cast<uint8_t>(SidebarDisclosure::None)) {
            const float x0 = kPadPt + static_cast<float>(built_depth_[i]) * kSidebarIndentPt;
            *on_disclosure = x_pt >= x0 && x_pt < x0 + disclosure_slot_pt();
        }
    }
    return true;
}

bool SidebarView::hit_filter(float x_pt, float y_pt) const {
    return x_pt >= 0 && x_pt < viewport_.width_pt && y_pt >= 0 && y_pt < kSidebarFilterHeightPt;
}

}  // namespace rova
