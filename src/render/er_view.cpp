#include "render/er_view.hpp"

#include "render/text_run.hpp"

#include <algorithm>
#include <cmath>

namespace rova {

namespace {

constexpr uint32_t kBg = rgba(0x1E, 0x1F, 0x23);
constexpr uint32_t kBoxBg = rgba(0x26, 0x28, 0x2E);
constexpr uint32_t kHeaderBg = rgba(0x2F, 0x32, 0x39);
constexpr uint32_t kBorder = rgba(0x44, 0x48, 0x51);
constexpr uint32_t kSelected = rgba(0x4C, 0x8D, 0xF6);
constexpr uint32_t kTitle = rgba(0xF2, 0xF4, 0xF7);
constexpr uint32_t kText = rgba(0xD7, 0xDA, 0xE0);
constexpr uint32_t kDim = rgba(0x7A, 0x80, 0x8A);
constexpr uint32_t kKey = rgba(0xE6, 0xC0, 0x4E);
constexpr uint32_t kForeign = rgba(0x7F, 0xB0, 0xF5);
constexpr uint32_t kEdge = rgba(0x5F, 0x6F, 0x8C);
constexpr uint32_t kEdgeSelected = rgba(0x6F, 0xA6, 0xFF);

uint32_t text_color(ErTextStyle style) {
    switch (style) {
        case ErTextStyle::Title:
            return kTitle;
        case ErTextStyle::ExternalSchema:
        case ErTextStyle::Type:
            return kDim;
        case ErTextStyle::KeyColumn:
        case ErTextStyle::KeyForeignColumn:
            return kKey;
        case ErTextStyle::ForeignColumn:
            return kForeign;
        case ErTextStyle::Column:
            break;
    }
    return kText;
}

FontFace text_face(ErTextStyle style) {
    return style == ErTextStyle::Title || style == ErTextStyle::KeyColumn || style == ErTextStyle::KeyForeignColumn
               ? FontFace::Bold
               : FontFace::Regular;
}

}  // namespace

ErMetrics er_metrics(float advance_pt) {
    ErMetrics m;
    m.char_w = advance_pt;
    return m;
}

void ErView::set_viewport(const GridViewport& viewport) {
    viewport_ = viewport;
    if (diagram_ != nullptr) {
        clamp_scroll();
    }
}

// Without a diagram the scroll position stays, so a diagram laid out again opens where the old one was.
void ErView::set_diagram(const ErDiagram* diagram) {
    diagram_ = diagram;
    if (diagram_ != nullptr) {
        clamp_scroll();
    }
}

double ErView::max_scroll_x() const {
    return diagram_ != nullptr ? std::max(0.0, diagram_->width() - viewport_.width_pt) : 0.0;
}

double ErView::max_scroll_y() const {
    return diagram_ != nullptr ? std::max(0.0, diagram_->height() - viewport_.height_pt) : 0.0;
}

void ErView::clamp_scroll() {
    scroll_x_ = std::clamp(scroll_x_, 0.0, max_scroll_x());
    scroll_y_ = std::clamp(scroll_y_, 0.0, max_scroll_y());
}

void ErView::scroll_by(double dx_pt, double dy_pt) {
    scroll_x_ += dx_pt;
    scroll_y_ += dy_pt;
    clamp_scroll();
}

void ErView::scroll_to(double x_pt, double y_pt) {
    scroll_x_ = x_pt;
    scroll_y_ = y_pt;
    clamp_scroll();
}

void ErView::scroll_to_box(uint32_t box) {
    if (diagram_ == nullptr || box >= diagram_->box_count()) {
        return;
    }
    const ErBox& b = diagram_->box(box);
    const double margin = diagram_->metrics().box_gap / 2;
    auto reveal = [](double& scroll, double lo, double hi, double view) {
        if (hi - lo > view || lo < scroll) {
            scroll = lo;
        } else if (hi > scroll + view) {
            scroll = hi - view;
        }
    };
    reveal(scroll_x_, b.x - margin, b.x + b.w + margin, viewport_.width_pt);
    reveal(scroll_y_, b.y - margin, b.y + b.h + margin, viewport_.height_pt);
    clamp_scroll();
}

uint32_t ErView::box_at(float x_pt, float y_pt) const {
    if (diagram_ == nullptr || x_pt < 0 || y_pt < 0 || x_pt >= viewport_.width_pt || y_pt >= viewport_.height_pt) {
        return kNoBox;
    }
    return diagram_->box_at(scroll_x_ + x_pt, scroll_y_ + y_pt);
}

uint32_t ErView::build(GlyphAtlas& atlas, uint32_t selected, GpuQuad* out, uint32_t capacity) {
    using render_detail::collect_run;
    using render_detail::emit_run;
    using render_detail::Emitter;
    using render_detail::Run;

    Emitter em = {out, capacity, 0};
    const float scale = viewport_.scale;
    const float width_px = std::round(viewport_.width_pt * scale);
    const float height_px = std::round(viewport_.height_pt * scale);
    em.solid(0, 0, width_px, height_px, kBg);
    if (diagram_ == nullptr) {
        return em.count;
    }
    const ErDiagram& d = *diagram_;
    const ErMetrics& m = d.metrics();
    const double left = scroll_x_;
    const double top = scroll_y_;
    const double right = scroll_x_ + viewport_.width_pt;
    const double bottom = scroll_y_ + viewport_.height_pt;
    const float lw = std::max(1.0f, std::round(scale));
    const float half = lw * 0.5f;
    auto px_x = [&](double x) { return static_cast<float>((x - left) * scale); };
    auto px_y = [&](double y) { return static_cast<float>((y - top) * scale); };
    // Line centres on whole pixels for even widths and half pixels for odd ones, so strokes stay sharp.
    auto snap = [&](float v) { return std::round(v - half) + half; };

    auto draw_edge = [&](const ErEdge& e, uint32_t color) {
        if (e.x1 < left || e.x0 > right || e.y1 < top || e.y0 > bottom) {
            return;
        }
        for (uint32_t i = 0; i < e.segment_count; ++i) {
            const ErSegment& s = d.segment(e.first_segment + i);
            if (std::max(s.x0, s.x1) < left - 1 || std::min(s.x0, s.x1) > right + 1 ||
                std::max(s.y0, s.y1) < top - 1 || std::min(s.y0, s.y1) > bottom + 1) {
                continue;
            }
            const float x0 = snap(px_x(s.x0));
            const float y0 = snap(px_y(s.y0));
            const float x1 = snap(px_x(s.x1));
            const float y1 = snap(px_y(s.y1));
            if (s.y0 == s.y1) {
                em.solid_edges(std::min(x0, x1) - half, y0 - half, std::max(x0, x1) + half, y0 + half, color);
            } else if (s.x0 == s.x1) {
                em.solid_edges(x0 - half, std::min(y0, y1) - half, x0 + half, std::max(y0, y1) + half, color);
            } else {
                em.line(x0, y0, x1, y1, lw, color);
            }
        }
    };
    for (uint32_t i = 0; i < d.edge_count(); ++i) {
        const ErEdge& e = d.edge(i);
        if (e.child != selected && e.parent != selected) {
            draw_edge(e, kEdge);
        }
    }
    if (selected != kNoBox) {
        for (uint32_t i = 0; i < d.edge_count(); ++i) {
            const ErEdge& e = d.edge(i);
            if (e.child == selected || e.parent == selected) {
                draw_edge(e, kEdgeSelected);
            }
        }
    }

    const float line_h = atlas.line_height_px();
    const float row_px = static_cast<float>(m.row_h * scale);
    Run run;
    for (uint32_t i = 0; i < d.box_count() && !em.full(); ++i) {
        const ErBox& b = d.box(i);
        if (b.x + b.w < left || b.x > right || b.y + b.h < top || b.y > bottom) {
            continue;
        }
        const float x0 = std::round(px_x(b.x));
        const float y0 = std::round(px_y(b.y));
        const float x1 = std::round(px_x(b.x + b.w));
        const float y1 = std::round(px_y(b.y + b.h));
        const float header = std::round(px_y(b.y + m.header_h));
        const bool chosen = i == selected;
        const float border = chosen ? 2 * lw : lw;
        const uint32_t border_color = chosen ? kSelected : kBorder;
        em.solid_edges(x0, y0, x1, header, kHeaderBg);
        em.solid_edges(x0, header, x1, y1, kBoxBg);
        em.solid_edges(x0, header - lw, x1, header, kBorder);
        em.solid_edges(x0, y0, x1, y0 + border, border_color);
        em.solid_edges(x0, y1 - border, x1, y1, border_color);
        em.solid_edges(x0, y0, x0 + border, y1, border_color);
        em.solid_edges(x1 - border, y0, x1, y1, border_color);
        for (uint32_t t = 0; t < b.text_count; ++t) {
            const ErText& text = d.text(b.first_text + t);
            const float row_top = std::round(px_y(text.y));
            const float pen_x = std::round(px_x(text.x));
            if (row_top > height_px || row_top + row_px < 0 || pen_x > width_px) {
                continue;
            }
            collect_run(run, text.text.ptr, text.text.len, text.max_cells);
            const float line_top = row_top + std::round((row_px - line_h) * 0.5f);
            emit_run(em, atlas, run, text_face(text.style), text_color(text.style), pen_x, line_top);
        }
    }
    return em.count;
}

}  // namespace rova
