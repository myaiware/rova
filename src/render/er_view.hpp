#pragma once

#include "core/er_model.hpp"
#include "render/glyph_atlas.hpp"
#include "render/gpu_types.hpp"
#include "render/grid_view.hpp"

#include <cstdint>

namespace rova {

// Diagram metrics for a monospace font with this advance.
ErMetrics er_metrics(float advance_pt);

// The pane of a diagram tab, built at the origin and moved into place with offset_quads().
class ErView {
public:
    // Only width_pt, height_pt and scale are used.
    void set_viewport(const GridViewport& viewport);
    const GridViewport& viewport() const { return viewport_; }
    // The caller owns the diagram; nullptr draws an empty pane.
    void set_diagram(const ErDiagram* diagram);
    const ErDiagram* diagram() const { return diagram_; }

    void scroll_by(double dx_pt, double dy_pt);
    void scroll_to(double x_pt, double y_pt);
    // Scrolls as little as needed to show the box, or its top left corner when it does not fit.
    void scroll_to_box(uint32_t box);
    double scroll_x() const { return scroll_x_; }
    double scroll_y() const { return scroll_y_; }
    double max_scroll_x() const;
    double max_scroll_y() const;

    // A point of the pane; kNoBox off the boxes.
    uint32_t box_at(float x_pt, float y_pt) const;
    // The selected box and its keys are drawn in the accent colour; kNoBox selects nothing.
    uint32_t build(GlyphAtlas& atlas, uint32_t selected, GpuQuad* out, uint32_t capacity);

private:
    void clamp_scroll();

    GridViewport viewport_ = {0, 0, 1, 0, 0, 0};
    const ErDiagram* diagram_ = nullptr;
    double scroll_x_ = 0;
    double scroll_y_ = 0;
};

}  // namespace rova
