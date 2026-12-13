#include "render/chrome_view.hpp"

#include "core/text.h"
#include "render/text_run.hpp"

#include <algorithm>
#include <cmath>

namespace rova {

namespace {

constexpr uint32_t kBarBg = rgba(0x17, 0x18, 0x1B);
constexpr uint32_t kBarBorder = rgba(0x2A, 0x2C, 0x31);
constexpr uint32_t kTabActiveBg = rgba(0x2E, 0x31, 0x38);
constexpr uint32_t kTabActiveText = rgba(0xE8, 0xE8, 0xE8);
constexpr uint32_t kTabText = rgba(0x8A, 0x8F, 0x98);
constexpr uint32_t kTabSeparator = rgba(0x2A, 0x2C, 0x31);
constexpr uint32_t kCloseText = rgba(0x6B, 0x70, 0x79);
constexpr uint32_t kCloseActiveText = rgba(0xB0, 0xB4, 0xBC);
constexpr uint32_t kBusyDot = rgba(0x4C, 0x8D, 0xF6);
constexpr uint32_t kEditorBg = rgba(0x1E, 0x1F, 0x23);
constexpr uint32_t kGrip = rgba(0x4A, 0x4E, 0x57);
constexpr uint32_t kStatusText = rgba(0x8A, 0x8F, 0x98);

constexpr float kTabHeightPt = 20.0f;
constexpr float kTabPadPt = 10.0f;
constexpr float kTabGapPt = 4.0f;
constexpr float kTabStartPt = 8.0f;
constexpr float kTabMinPt = 64.0f;
constexpr float kTabMaxPt = 220.0f;
constexpr float kCloseSizePt = 16.0f;
constexpr float kCloseGapPt = 4.0f;
constexpr float kCloseMarginPt = 3.0f;
constexpr float kAddSizePt = 20.0f;
constexpr float kSeparatorPt = 12.0f;
constexpr float kStatusPadPt = 12.0f;
constexpr float kGripWidthPt = 28.0f;
constexpr float kSplitterSlopPt = 3.0f;
constexpr uint32_t kBullet = 0x2022;
constexpr uint32_t kTimes = 0x00D7;

bool inside(const RectPt& r, float x, float y) {
    return x >= r.x && x < r.x + r.w && y >= r.y && y < r.y + r.h;
}

}  // namespace

float ChromeView::snap(float pt) const {
    return std::round(pt * viewport_.scale) / viewport_.scale;
}

WorkspaceLayout ChromeView::layout(bool editor, float editor_height_pt, float sidebar_width_pt) const {
    const float w = snap(viewport_.width_pt);
    const float h = snap(viewport_.height_pt);
    const float top = std::min(snap(viewport_.top_inset_pt), h);
    const float status_y = std::max(top, snap(h - kStatusBarHeightPt));
    WorkspaceLayout out;
    out.tab_bar = {0, 0, w, top};
    out.status_bar = {0, status_y, w, h - status_y};
    out.sidebar = {0, top, 0, status_y - top};
    out.sidebar_splitter = {0, top, 0, status_y - top};
    float left = 0;
    if (sidebar_width_pt > 0) {
        const float line = snap(std::max(kSidebarSplitterWidthPt, 1.0f / viewport_.scale));
        // In a window too narrow for both minimums the sidebar keeps its minimum and the main area shrinks.
        const float most = std::max(kSidebarMinWidthPt, std::min(kSidebarMaxWidthPt, w - kMainMinWidthPt - line));
        const float sw = std::min(snap(std::clamp(sidebar_width_pt, kSidebarMinWidthPt, most)), std::max(0.0f, w - line));
        out.sidebar = {0, top, sw, status_y - top};
        out.sidebar_splitter = {sw, top, line, status_y - top};
        left = snap(sw + line);
    }
    const float mw = std::max(0.0f, w - left);
    if (!editor) {
        out.editor = {left, top, mw, 0};
        out.splitter = {left, top, mw, 0};
        out.results = {left, top, mw, status_y - top};
        return out;
    }
    const float room = std::max(0.0f, status_y - top - kSplitterHeightPt);
    const float most = std::max(0.0f, room - kResultsMinHeightPt);
    const float least = std::min(kEditorMinHeightPt, most);
    const float editor_bottom = snap(top + std::clamp(editor_height_pt, least, most));
    const float splitter_bottom = std::min(status_y, snap(editor_bottom + kSplitterHeightPt));
    out.editor = {left, top, mw, editor_bottom - top};
    out.splitter = {left, editor_bottom, mw, splitter_bottom - editor_bottom};
    out.results = {left, splitter_bottom, mw, status_y - splitter_bottom};
    return out;
}

GridViewport ChromeView::results_viewport(const WorkspaceLayout& layout) const {
    return GridViewport{layout.results.w, layout.results.h, viewport_.scale, 0, 0, 0};
}

uint32_t ChromeView::build(GlyphAtlas& atlas, const WorkspaceChrome& chrome, const WorkspaceLayout& layout,
                           GpuQuad* out, uint32_t capacity) {
    using render_detail::collect_run;
    using render_detail::emit_run;
    using render_detail::Emitter;
    using render_detail::Run;

    Emitter em = {out, capacity, 0};
    const float scale = viewport_.scale;
    const float adv = atlas.advance_px();
    const float adv_pt = atlas.advance_pt();
    const float line_h = atlas.line_height_px();
    const float hair = 1.0f;
    Run run;

    auto px = [&](float pt) { return std::round(pt * scale); };
    auto fill = [&](const RectPt& r, uint32_t color) {
        em.solid_edges(px(r.x), px(r.y), px(r.x + r.w), px(r.y + r.h), color);
    };
    auto line_top = [&](float top_px, float height_px) { return top_px + std::round((height_px - line_h) * 0.5f); };
    auto cells_between = [&](float x0_px, float x1_px) {
        return x1_px > x0_px ? static_cast<uint32_t>(std::floor((x1_px - x0_px) / adv)) : 0u;
    };
    auto glyph_at = [&](uint32_t cp, uint32_t color, float x_px, float top_px, float height_px) {
        run.cps[0] = cp;
        run.cells[0] = 1;
        run.count = 1;
        run.width = 1;
        emit_run(em, atlas, run, FontFace::Regular, color, x_px, line_top(top_px, height_px));
    };

    // Opaque bars come first in the chrome and after the grid in the frame, so they cover grid overflow.
    const float width_px = px(viewport_.width_pt);
    fill(layout.tab_bar, kBarBg);
    em.solid(0, px(layout.tab_bar.y + layout.tab_bar.h) - hair, width_px, hair, kBarBorder);
    if (layout.editor.h > 0) {
        fill(layout.editor, kEditorBg);
    }
    splitter_rect_ = layout.splitter;
    if (layout.splitter.h > 0) {
        fill(layout.splitter, kBarBg);
        const float x0 = px(layout.splitter.x);
        const float x1 = px(layout.splitter.x + layout.splitter.w);
        const float y0 = px(layout.splitter.y);
        const float y1 = px(layout.splitter.y + layout.splitter.h);
        em.solid(x0, y0, x1 - x0, hair, kBarBorder);
        em.solid(x0, y1 - hair, x1 - x0, hair, kBarBorder);
        const float grip_w = px(kGripWidthPt);
        em.solid(std::round((x0 + x1 - grip_w) * 0.5f), std::round((y0 + y1) * 0.5f) - hair, grip_w, 2 * hair, kGrip);
    }
    sidebar_splitter_rect_ = layout.sidebar_splitter;
    if (layout.sidebar_splitter.w > 0) {
        fill(layout.sidebar_splitter, kBarBorder);
    }
    fill(layout.status_bar, kBarBg);
    em.solid(0, px(layout.status_bar.y), width_px, hair, kBarBorder);

    drawn_tabs_ = 0;
    add_rect_ = {0, 0, 0, 0};
    const uint32_t n = std::min(chrome.tab_count, kMaxWorkspaceTabs);
    const float bar_h = layout.tab_bar.h;
    const float tab_h = std::min(kTabHeightPt, bar_h);
    const float tab_y = snap((bar_h - tab_h) * 0.5f);
    const float left = viewport_.left_inset_pt + kTabStartPt;
    const float right = viewport_.width_pt - viewport_.right_inset_pt - (chrome.can_add_tab ? kAddSizePt + kTabGapPt : 0);
    const float room = std::max(0.0f, right - left);

    float natural[kMaxWorkspaceTabs];
    float total = 0;
    uint32_t active = 0;
    for (uint32_t i = 0; i < n && chrome.tabs; ++i) {
        const WorkspaceTab& tab = chrome.tabs[i];
        uint32_t cells = rova_utf8_display_width(tab.label.ptr, tab.label.len, render_detail::kMaxRunCells);
        // One point of slack absorbs the pixel rounding of both tab edges.
        float w = std::ceil(static_cast<float>(cells) * adv_pt) + 1 + kTabPadPt +
                  (tab.closable ? kCloseGapPt + kCloseSizePt + kCloseMarginPt : kTabPadPt) +
                  (tab.busy ? 2 * adv_pt : 0);
        natural[i] = std::clamp(w, kTabMinPt, kTabMaxPt);
        total += natural[i] + (i ? kTabGapPt : 0);
        active = tab.active ? i : active;
    }
    uint32_t first = 0;
    uint32_t count = chrome.tabs ? n : 0;
    float equal = 0;
    if (count > 0 && total > room) {
        equal = (room - kTabGapPt * static_cast<float>(count - 1)) / static_cast<float>(count);
        if (equal < kTabMinPt) {
            count = std::clamp(static_cast<uint32_t>((room + kTabGapPt) / (kTabMinPt + kTabGapPt)), 1u, n);
            first = active >= count ? active - count + 1 : 0;
            equal = (room - kTabGapPt * static_cast<float>(count - 1)) / static_cast<float>(count);
        }
    }

    const float y0 = px(tab_y);
    const float y1 = px(tab_y + tab_h);
    float x = left;
    for (uint32_t i = first; i < first + count; ++i) {
        const WorkspaceTab& tab = chrome.tabs[i];
        const float w = equal > 0 ? equal : natural[i];
        if (w < 2 * kTabPadPt) {
            break;
        }
        const float x0 = px(x);
        const float x1 = px(x + w);
        if (tab.active) {
            em.solid_edges(x0, y0, x1, y1, kTabActiveBg);
        } else if (i + 1 < first + count && !chrome.tabs[i + 1].active) {
            const float sep_h = px(kSeparatorPt);
            em.solid(x1 + std::round(px(kTabGapPt) * 0.5f), std::round((y0 + y1 - sep_h) * 0.5f), hair, sep_h,
                     kTabSeparator);
        }
        RectPt close = {0, 0, 0, 0};
        float label_end = x1 - px(kTabPadPt);
        if (tab.closable) {
            close = {x + w - kCloseMarginPt - kCloseSizePt, tab_y + (tab_h - kCloseSizePt) * 0.5f, kCloseSizePt,
                     kCloseSizePt};
            const float close_x = px(close.x);
            label_end = close_x - px(kCloseGapPt);
            const float glyph_x = close_x + std::round((px(kCloseSizePt) - adv) * 0.5f);
            glyph_at(kTimes, tab.active ? kCloseActiveText : kCloseText, glyph_x, y0, y1 - y0);
        }
        float pen = x0 + px(kTabPadPt);
        if (tab.busy) {
            glyph_at(kBullet, kBusyDot, pen, y0, y1 - y0);
            pen += 2 * adv;
        }
        collect_run(run, tab.label.ptr, tab.label.len, cells_between(pen, label_end));
        emit_run(em, atlas, run, FontFace::Regular, tab.active ? kTabActiveText : kTabText, pen, line_top(y0, y1 - y0));

        tab_rects_[drawn_tabs_] = {x, 0, w, bar_h};
        close_rects_[drawn_tabs_] = close;
        tab_positions_[drawn_tabs_] = i;
        ++drawn_tabs_;
        x += w + kTabGapPt;
    }
    if (chrome.can_add_tab && x + kAddSizePt <= viewport_.width_pt - viewport_.right_inset_pt) {
        add_rect_ = {x, tab_y, kAddSizePt, tab_h};
        glyph_at('+', kTabText, px(x) + std::round((px(kAddSizePt) - adv) * 0.5f), y0, y1 - y0);
    }

    if (chrome.placeholder.len > 0 && layout.results.h > 0) {
        const float rx0 = px(layout.results.x);
        const float rx1 = px(layout.results.x + layout.results.w);
        const float ry0 = px(layout.results.y);
        collect_run(run, chrome.placeholder.ptr, chrome.placeholder.len, cells_between(rx0, rx1));
        const float pen = std::round(rx0 + (rx1 - rx0 - static_cast<float>(run.width) * adv) * 0.5f);
        emit_run(em, atlas, run, FontFace::Regular, kStatusText, pen,
                 line_top(ry0, px(layout.results.y + layout.results.h) - ry0));
    }

    if (chrome.status.len > 0 && layout.status_bar.h > 0) {
        const float sx0 = px(kStatusPadPt);
        const float sy0 = px(layout.status_bar.y);
        collect_run(run, chrome.status.ptr, chrome.status.len, cells_between(sx0, width_px - px(kStatusPadPt)));
        emit_run(em, atlas, run, FontFace::Regular, kStatusText, sx0,
                 line_top(sy0, px(layout.status_bar.y + layout.status_bar.h) - sy0));
    }
    return em.count;
}

ChromeHit ChromeView::hit_test(float x_pt, float y_pt) const {
    for (uint32_t i = 0; i < drawn_tabs_; ++i) {
        if (inside(close_rects_[i], x_pt, y_pt)) {
            return {ChromeHitKind::CloseTab, tab_positions_[i]};
        }
        if (inside(tab_rects_[i], x_pt, y_pt)) {
            return {ChromeHitKind::Tab, tab_positions_[i]};
        }
    }
    if (inside(add_rect_, x_pt, y_pt)) {
        return {ChromeHitKind::AddTab, 0};
    }
    if (splitter_rect_.h > 0) {
        RectPt grab = {splitter_rect_.x, splitter_rect_.y - kSplitterSlopPt, splitter_rect_.w,
                       splitter_rect_.h + 2 * kSplitterSlopPt};
        if (inside(grab, x_pt, y_pt)) {
            return {ChromeHitKind::Splitter, 0};
        }
    }
    if (sidebar_splitter_rect_.w > 0 && sidebar_splitter_rect_.h > 0) {
        RectPt grab = {sidebar_splitter_rect_.x - kSplitterSlopPt, sidebar_splitter_rect_.y,
                       sidebar_splitter_rect_.w + 2 * kSplitterSlopPt, sidebar_splitter_rect_.h};
        if (inside(grab, x_pt, y_pt)) {
            return {ChromeHitKind::SidebarSplitter, 0};
        }
    }
    return {ChromeHitKind::None, 0};
}

void offset_quads(GpuQuad* quads, uint32_t count, float dx_px, float dy_px) {
    if (dx_px == 0 && dy_px == 0) {
        return;
    }
    for (uint32_t i = 0; i < count; ++i) {
        quads[i].x += dx_px;
        quads[i].y += dy_px;
    }
}

}  // namespace rova
