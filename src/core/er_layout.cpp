#include "core/er_model.hpp"
#include "core/text.h"

#include <algorithm>
#include <cmath>
#include <cstring>

namespace rova {

namespace {

// Committed only as far as a layout uses it.
constexpr size_t kErDiagramReserve = size_t(1) << 30;
constexpr uint32_t kSweeps = 4;
constexpr uint32_t kNone = UINT32_MAX;
constexpr StrView kDot = {".", 1};
// The circle of an optional parent, in marks from the box; the edge stops at it so it never runs through.
constexpr double kCircleCenter = 1.25;
constexpr double kCircleRadius = 0.3;

uint32_t cells(StrView text, uint32_t max_cells) {
    const uint32_t width = rova_utf8_display_width(text.ptr, text.len, max_cells);
    return width < max_cells ? width : max_cells;
}

template <class T>
T* zeroed(Arena& arena, size_t count) {
    T* out = arena.alloc_array<T>(count > 0 ? count : 1);
    if (out != nullptr) {
        memset(static_cast<void*>(out), 0, sizeof(T) * (count > 0 ? count : 1));
    }
    return out;
}

uint32_t find_root(uint32_t* parent, uint32_t x) {
    while (parent[x] != x) {
        parent[x] = parent[parent[x]];
        x = parent[x];
    }
    return x;
}

uint32_t first_child_column(const ErModel& model, const ErRelation& rel) {
    for (uint32_t i = 0; i < rel.pair_count; ++i) {
        if (model.pair(rel.first_pair + i).child_column != kNoColumn) {
            return model.pair(rel.first_pair + i).child_column;
        }
    }
    return kNoColumn;
}

uint32_t first_parent_column(const ErModel& model, const ErRelation& rel) {
    for (uint32_t i = 0; i < rel.pair_count; ++i) {
        if (model.pair(rel.first_pair + i).parent_column != kNoColumn) {
            return model.pair(rel.first_pair + i).parent_column;
        }
    }
    return kNoColumn;
}

// Collects segments, joining a segment to the one before it when both run along the same line.
struct SegmentSink {
    ErSegment* out;
    uint32_t count;

    void line(double x0, double y0, double x1, double y1) {
        if (x0 == x1 && y0 == y1) {
            return;
        }
        if (count > 0) {
            ErSegment& last = out[count - 1];
            const bool joins = last.x1 == x0 && last.y1 == y0;
            if (joins && y0 == y1 && last.y0 == last.y1 && (last.x1 - last.x0) * (x1 - x0) > 0) {
                last.x1 = x1;
                return;
            }
            if (joins && x0 == x1 && last.x0 == last.x1 && (last.y1 - last.y0) * (y1 - y0) > 0) {
                last.y1 = y1;
                return;
            }
        }
        out[count++] = {x0, y0, x1, y1};
    }
};

// IE notation at a port: dir is +1 when the edge leaves the box to the right, -1 to the left.
void child_mark(SegmentSink& sink, const ErMetrics& m, double px, double py, double dir, bool one) {
    const double s = m.mark * 0.5;
    if (one) {
        const double x = px + dir * m.mark * 0.6;
        sink.line(x, py - s, x, py + s);
        return;
    }
    const double tip = px + dir * m.mark;
    sink.line(tip, py, px, py - s);
    sink.line(tip, py, px, py + s);
}

void parent_mark(SegmentSink& sink, const ErMetrics& m, double px, double py, double dir, bool optional) {
    const double s = m.mark * 0.5;
    const double bar = px + dir * m.mark * 0.5;
    sink.line(bar, py - s, bar, py + s);
    if (!optional) {
        const double second = px + dir * m.mark * 0.9;
        sink.line(second, py - s, second, py + s);
        return;
    }
    const double cx = px + dir * kCircleCenter * m.mark;
    const double r = kCircleRadius * m.mark;
    double x0 = cx + r;
    double y0 = py;
    for (int i = 1; i <= 8; ++i) {
        const double a = static_cast<double>(i) * (3.14159265358979323846 / 4.0);
        const double x1 = cx + r * std::cos(a);
        const double y1 = py + r * std::sin(a);
        sink.line(x0, y0, x1, y1);
        x0 = x1;
        y0 = y1;
    }
}

struct Interval {
    double lo;
    double hi;
    // A virtual edge, or kLoopBit plus a relation for a self reference.
    uint32_t id;
};

constexpr uint32_t kLoopBit = 0x80000000u;

}  // namespace

bool ErDiagram::layout(const ErModel& model, const ErMetrics& m) {
    clear();
    metrics_ = m;
    if (!arena_.valid() && !arena_.reserve(kErDiagramReserve)) {
        return false;
    }
    const uint32_t entity_count = model.entity_count();
    const uint32_t relation_count = model.relation_count();
    if (entity_count == 0) {
        return true;
    }
    const double margin = m.box_gap;
    // Working arrays end with the layout; only the display list stays in arena_.
    Arena scratch;
    if (!scratch.reserve(kErDiagramReserve)) {
        return false;
    }
    Arena& a = scratch;

    // Box sizes, and the width of the name column that the types follow.
    double* bw = zeroed<double>(a, entity_count);
    double* bh = zeroed<double>(a, entity_count);
    uint32_t* name_cells = zeroed<uint32_t>(a, entity_count);
    uint32_t text_total = 0;
    if (bw == nullptr || bh == nullptr || name_cells == nullptr) {
        clear();
        return false;
    }
    for (uint32_t e = 0; e < entity_count; ++e) {
        const ErEntity& ent = model.entity(e);
        uint32_t title = cells(ent.name, m.max_name_cells);
        if (ent.external) {
            title += cells(ent.schema, m.max_name_cells) + 1;
        }
        uint32_t names = 0;
        uint32_t types = 0;
        for (uint32_t c = 0; c < ent.column_count; ++c) {
            const ErColumn& col = model.column(ent.first_column + c);
            names = std::max(names, cells(col.name, m.max_name_cells));
            types = std::max(types, cells(col.type, m.max_type_cells));
            text_total += col.type.len > 0 ? 2 : 1;
        }
        text_total += ent.external ? 3 : 1;
        const uint32_t content = std::max(title, names + (types > 0 ? m.gap_cells + types : 0));
        bw[e] = 2 * m.pad + content * m.char_w;
        bh[e] = m.header_h + std::max<uint32_t>(ent.column_count, 1) * m.row_h + m.pad / 2;
        name_cells[e] = names;
    }

    // Groups of tables joined by keys; a self reference joins nothing.
    uint32_t* root = zeroed<uint32_t>(a, entity_count);
    uint32_t* group_size = zeroed<uint32_t>(a, entity_count);
    uint32_t* loops = zeroed<uint32_t>(a, entity_count);
    if (root == nullptr || group_size == nullptr || loops == nullptr) {
        clear();
        return false;
    }
    for (uint32_t e = 0; e < entity_count; ++e) {
        root[e] = e;
    }
    for (uint32_t r = 0; r < relation_count; ++r) {
        const ErRelation& rel = model.relation(r);
        if (rel.child == rel.parent) {
            ++loops[rel.child];
            continue;
        }
        const uint32_t x = find_root(root, rel.child);
        const uint32_t y = find_root(root, rel.parent);
        if (x != y) {
            // The smaller index stays the root, so a group is named by its first table.
            root[std::max(x, y)] = std::min(x, y);
        }
    }
    for (uint32_t e = 0; e < entity_count; ++e) {
        ++group_size[find_root(root, e)];
    }
    uint32_t* comps = zeroed<uint32_t>(a, entity_count);
    uint32_t* comp_rank = zeroed<uint32_t>(a, entity_count);
    if (comps == nullptr || comp_rank == nullptr) {
        clear();
        return false;
    }
    uint32_t comp_count = 0;
    for (uint32_t e = 0; e < entity_count; ++e) {
        comp_rank[e] = kNone;
        if (root[e] == e && group_size[e] > 1) {
            comps[comp_count++] = e;
        }
    }
    std::sort(comps, comps + comp_count, [&](uint32_t x, uint32_t y) {
        return group_size[x] != group_size[y] ? group_size[x] > group_size[y] : x < y;
    });
    for (uint32_t i = 0; i < comp_count; ++i) {
        comp_rank[comps[i]] = i;
    }
    auto in_layers = [&](uint32_t e) { return group_size[find_root(root, e)] > 1; };

    // Keys out of each parent, for the depth first search that reverses the keys closing a cycle.
    uint32_t* out_start = zeroed<uint32_t>(a, entity_count + 1);
    uint32_t* out_rel = zeroed<uint32_t>(a, relation_count);
    uint8_t* reversed = zeroed<uint8_t>(a, relation_count);
    uint8_t* state = zeroed<uint8_t>(a, entity_count);
    uint32_t* stack_node = zeroed<uint32_t>(a, entity_count);
    uint32_t* stack_next = zeroed<uint32_t>(a, entity_count);
    if (out_start == nullptr || out_rel == nullptr || reversed == nullptr || state == nullptr ||
        stack_node == nullptr || stack_next == nullptr) {
        clear();
        return false;
    }
    for (uint32_t r = 0; r < relation_count; ++r) {
        const ErRelation& rel = model.relation(r);
        if (rel.child != rel.parent) {
            ++out_start[rel.parent + 1];
        }
    }
    for (uint32_t e = 0; e < entity_count; ++e) {
        out_start[e + 1] += out_start[e];
    }
    {
        uint32_t* fill = zeroed<uint32_t>(a, entity_count);
        if (fill == nullptr) {
            clear();
            return false;
        }
        for (uint32_t r = 0; r < relation_count; ++r) {
            const ErRelation& rel = model.relation(r);
            if (rel.child != rel.parent) {
                out_rel[out_start[rel.parent] + fill[rel.parent]++] = r;
            }
        }
    }
    for (uint32_t s = 0; s < entity_count; ++s) {
        if (state[s] != 0 || !in_layers(s)) {
            continue;
        }
        uint32_t depth = 0;
        stack_node[depth] = s;
        stack_next[depth] = out_start[s];
        ++depth;
        state[s] = 1;
        while (depth > 0) {
            const uint32_t n = stack_node[depth - 1];
            if (stack_next[depth - 1] < out_start[n + 1]) {
                const uint32_t r = out_rel[stack_next[depth - 1]++];
                const uint32_t c = model.relation(r).child;
                if (state[c] == 1) {
                    reversed[r] = 1;
                } else if (state[c] == 0) {
                    state[c] = 1;
                    stack_node[depth] = c;
                    stack_next[depth] = out_start[c];
                    ++depth;
                }
            } else {
                state[n] = 2;
                --depth;
            }
        }
    }
    auto from_of = [&](uint32_t r) {
        const ErRelation& rel = model.relation(r);
        return reversed[r] ? rel.child : rel.parent;
    };
    auto to_of = [&](uint32_t r) {
        const ErRelation& rel = model.relation(r);
        return reversed[r] ? rel.parent : rel.child;
    };

    // Longest path layers: a table sits one layer right of the furthest table it depends on.
    uint32_t* layer = zeroed<uint32_t>(a, entity_count);
    uint32_t* indegree = zeroed<uint32_t>(a, entity_count);
    uint32_t* dag_start = zeroed<uint32_t>(a, entity_count + 1);
    uint32_t* dag_rel = zeroed<uint32_t>(a, relation_count);
    uint32_t* queue = zeroed<uint32_t>(a, entity_count);
    if (layer == nullptr || indegree == nullptr || dag_start == nullptr || dag_rel == nullptr || queue == nullptr) {
        clear();
        return false;
    }
    for (uint32_t r = 0; r < relation_count; ++r) {
        const ErRelation& rel = model.relation(r);
        if (rel.child != rel.parent) {
            ++dag_start[from_of(r) + 1];
            ++indegree[to_of(r)];
        }
    }
    for (uint32_t e = 0; e < entity_count; ++e) {
        dag_start[e + 1] += dag_start[e];
    }
    {
        uint32_t* fill = zeroed<uint32_t>(a, entity_count);
        if (fill == nullptr) {
            clear();
            return false;
        }
        for (uint32_t r = 0; r < relation_count; ++r) {
            const ErRelation& rel = model.relation(r);
            if (rel.child != rel.parent) {
                const uint32_t f = from_of(r);
                dag_rel[dag_start[f] + fill[f]++] = r;
            }
        }
    }
    uint32_t head = 0;
    uint32_t tail = 0;
    for (uint32_t e = 0; e < entity_count; ++e) {
        if (in_layers(e) && indegree[e] == 0) {
            queue[tail++] = e;
        }
    }
    const uint32_t source_count = tail;
    while (head < tail) {
        const uint32_t n = queue[head++];
        for (uint32_t i = dag_start[n]; i < dag_start[n + 1]; ++i) {
            const uint32_t t = to_of(dag_rel[i]);
            layer[t] = std::max(layer[t], layer[n] + 1);
            if (--indegree[t] == 0) {
                queue[tail++] = t;
            }
        }
    }
    // A table no key points at moves right to just before its nearest child, so a lookup table sits by its users.
    for (uint32_t i = 0; i < source_count; ++i) {
        const uint32_t n = queue[i];
        uint32_t nearest = kNone;
        for (uint32_t k = dag_start[n]; k < dag_start[n + 1]; ++k) {
            nearest = std::min(nearest, layer[to_of(dag_rel[k])]);
        }
        if (nearest != kNone && nearest > 0) {
            layer[n] = nearest - 1;
        }
    }

    // A key that spans several layers passes each layer between its ends in a slot of its own (a dummy node).
    uint32_t dummies = 0;
    uint32_t virtual_edges = 0;
    for (uint32_t r = 0; r < relation_count; ++r) {
        const ErRelation& rel = model.relation(r);
        if (rel.child != rel.parent) {
            const uint32_t span = layer[to_of(r)] - layer[from_of(r)];
            dummies += span - 1;
            virtual_edges += span;
        }
    }
    const uint32_t node_count = entity_count + dummies;
    uint32_t* node_layer = zeroed<uint32_t>(a, node_count);
    uint32_t* node_comp = zeroed<uint32_t>(a, node_count);
    uint32_t* node_rel = zeroed<uint32_t>(a, node_count);
    double* node_h = zeroed<double>(a, node_count);
    double* node_y = zeroed<double>(a, node_count);
    double* key = zeroed<double>(a, node_count);
    uint32_t* pos = zeroed<uint32_t>(a, node_count);
    uint32_t* chain_start = zeroed<uint32_t>(a, relation_count + 1);
    uint32_t* chain = zeroed<uint32_t>(a, virtual_edges + relation_count);
    uint32_t* ve_start = zeroed<uint32_t>(a, relation_count + 1);
    if (node_layer == nullptr || node_comp == nullptr || node_rel == nullptr || node_h == nullptr ||
        node_y == nullptr || key == nullptr || pos == nullptr || chain_start == nullptr || chain == nullptr ||
        ve_start == nullptr) {
        clear();
        return false;
    }
    for (uint32_t e = 0; e < entity_count; ++e) {
        node_layer[e] = layer[e];
        node_comp[e] = in_layers(e) ? comp_rank[find_root(root, e)] : kNone;
        node_rel[e] = kNone;
        node_h[e] = bh[e];
        key[e] = 2.0 * e;
    }
    {
        uint32_t next_dummy = entity_count;
        uint32_t at = 0;
        uint32_t ve = 0;
        for (uint32_t r = 0; r < relation_count; ++r) {
            chain_start[r] = at;
            ve_start[r] = ve;
            const ErRelation& rel = model.relation(r);
            if (rel.child == rel.parent) {
                continue;
            }
            const uint32_t f = from_of(r);
            const uint32_t t = to_of(r);
            chain[at++] = f;
            for (uint32_t l = layer[f] + 1; l < layer[t]; ++l) {
                const uint32_t d = next_dummy++;
                node_layer[d] = l;
                node_comp[d] = node_comp[f];
                node_rel[d] = r;
                node_h[d] = m.row_h;
                key[d] = 2.0 * f + 1.0;
                chain[at++] = d;
            }
            chain[at++] = t;
            ve += layer[t] - layer[f];
        }
        chain_start[relation_count] = at;
        ve_start[relation_count] = ve;
    }

    // Nodes of the layered groups in order of group, then layer; each run of one group and layer is a column.
    uint32_t item_count = 0;
    for (uint32_t n = 0; n < node_count; ++n) {
        item_count += node_comp[n] != kNone ? 1 : 0;
    }
    uint32_t* items = zeroed<uint32_t>(a, item_count);
    uint32_t* item_column = zeroed<uint32_t>(a, node_count);
    if (items == nullptr || item_column == nullptr) {
        clear();
        return false;
    }
    {
        uint32_t at = 0;
        for (uint32_t n = 0; n < node_count; ++n) {
            if (node_comp[n] != kNone) {
                items[at++] = n;
            }
        }
    }
    std::sort(items, items + item_count, [&](uint32_t x, uint32_t y) {
        if (node_comp[x] != node_comp[y]) {
            return node_comp[x] < node_comp[y];
        }
        if (node_layer[x] != node_layer[y]) {
            return node_layer[x] < node_layer[y];
        }
        return key[x] != key[y] ? key[x] < key[y] : x < y;
    });
    uint32_t column_count = 0;
    for (uint32_t i = 0; i < item_count; ++i) {
        if (i == 0 || node_comp[items[i]] != node_comp[items[i - 1]] ||
            node_layer[items[i]] != node_layer[items[i - 1]]) {
            ++column_count;
        }
    }
    uint32_t* column_begin = zeroed<uint32_t>(a, column_count + 1);
    uint32_t* comp_first_column = zeroed<uint32_t>(a, comp_count + 1);
    if (column_begin == nullptr || comp_first_column == nullptr) {
        clear();
        return false;
    }
    {
        uint32_t col = 0;
        for (uint32_t i = 0; i < item_count; ++i) {
            const uint32_t n = items[i];
            if (i == 0 || node_comp[n] != node_comp[items[i - 1]] || node_layer[n] != node_layer[items[i - 1]]) {
                if (i == 0 || node_comp[n] != node_comp[items[i - 1]]) {
                    comp_first_column[node_comp[n]] = col;
                }
                column_begin[col++] = i;
            }
            item_column[n] = col - 1;
            pos[n] = i - column_begin[col - 1];
        }
        column_begin[column_count] = item_count;
        comp_first_column[comp_count] = column_count;
    }

    // Neighbours one layer up and down, through the virtual edges of the chains.
    uint32_t* up_start = zeroed<uint32_t>(a, node_count + 1);
    uint32_t* down_start = zeroed<uint32_t>(a, node_count + 1);
    uint32_t* up_edge = zeroed<uint32_t>(a, virtual_edges);
    uint32_t* down_edge = zeroed<uint32_t>(a, virtual_edges);
    uint32_t* ve_from = zeroed<uint32_t>(a, virtual_edges);
    uint32_t* ve_to = zeroed<uint32_t>(a, virtual_edges);
    uint32_t* ve_rel = zeroed<uint32_t>(a, virtual_edges);
    uint32_t* ve_track = zeroed<uint32_t>(a, virtual_edges);
    if (up_start == nullptr || down_start == nullptr || up_edge == nullptr || down_edge == nullptr ||
        ve_from == nullptr || ve_to == nullptr || ve_rel == nullptr || ve_track == nullptr) {
        clear();
        return false;
    }
    for (uint32_t r = 0; r < relation_count; ++r) {
        for (uint32_t i = chain_start[r]; i + 1 < chain_start[r + 1]; ++i) {
            const uint32_t ve = ve_start[r] + (i - chain_start[r]);
            ve_from[ve] = chain[i];
            ve_to[ve] = chain[i + 1];
            ve_rel[ve] = r;
            ve_track[ve] = kNone;
            ++down_start[chain[i] + 1];
            ++up_start[chain[i + 1] + 1];
        }
    }
    for (uint32_t n = 0; n < node_count; ++n) {
        up_start[n + 1] += up_start[n];
        down_start[n + 1] += down_start[n];
    }
    {
        uint32_t* up_fill = zeroed<uint32_t>(a, node_count);
        uint32_t* down_fill = zeroed<uint32_t>(a, node_count);
        if (up_fill == nullptr || down_fill == nullptr) {
            clear();
            return false;
        }
        for (uint32_t ve = 0; ve < virtual_edges; ++ve) {
            down_edge[down_start[ve_from[ve]] + down_fill[ve_from[ve]]++] = ve;
            up_edge[up_start[ve_to[ve]] + up_fill[ve_to[ve]]++] = ve;
        }
    }

    // Barycenter sweeps down, then up; ties keep the previous order, which starts as the model's.
    auto reorder = [&](uint32_t col, const uint32_t* start, const uint32_t* edges, bool up) {
        uint32_t* begin = items + column_begin[col];
        uint32_t* end = items + column_begin[col + 1];
        for (uint32_t* it = begin; it != end; ++it) {
            const uint32_t n = *it;
            const uint32_t count = start[n + 1] - start[n];
            if (count == 0) {
                key[n] = pos[n];
                continue;
            }
            double sum = 0;
            for (uint32_t i = start[n]; i < start[n + 1]; ++i) {
                const uint32_t ve = edges[i];
                sum += pos[up ? ve_from[ve] : ve_to[ve]];
            }
            key[n] = sum / count;
        }
        std::sort(begin, end, [&](uint32_t x, uint32_t y) {
            if (key[x] != key[y]) {
                return key[x] < key[y];
            }
            return pos[x] != pos[y] ? pos[x] < pos[y] : x < y;
        });
        for (uint32_t* it = begin; it != end; ++it) {
            pos[*it] = static_cast<uint32_t>(it - begin);
        }
    };
    for (uint32_t sweep = 0; sweep < kSweeps; ++sweep) {
        for (uint32_t c = 0; c < comp_count; ++c) {
            for (uint32_t col = comp_first_column[c] + 1; col < comp_first_column[c + 1]; ++col) {
                reorder(col, up_start, up_edge, true);
            }
        }
        for (uint32_t c = 0; c < comp_count; ++c) {
            for (uint32_t col = comp_first_column[c + 1] - 1; col > comp_first_column[c]; --col) {
                reorder(col - 1, down_start, down_edge, false);
            }
        }
    }

    // Where a key meets a node: the row of its first column on a table, the middle of a dummy's slot.
    auto port_offset = [&](uint32_t node, uint32_t r) {
        if (node >= entity_count) {
            return m.row_h / 2;
        }
        const ErRelation& rel = model.relation(r);
        const uint32_t column = node == rel.child ? first_child_column(model, rel) : first_parent_column(model, rel);
        if (column == kNoColumn) {
            return m.header_h / 2;
        }
        return m.header_h + (column - model.entity(node).first_column) * m.row_h + m.row_h / 2;
    };
    auto port_y = [&](uint32_t node, uint32_t r) { return node_y[node] + port_offset(node, r); };

    // Rows top to bottom in each column, each node pulled down to the median height its edges come in at.
    uint32_t max_up = 0;
    for (uint32_t n = 0; n < node_count; ++n) {
        max_up = std::max(max_up, up_start[n + 1] - up_start[n]);
    }
    double* wanted = zeroed<double>(a, max_up);
    if (wanted == nullptr) {
        clear();
        return false;
    }
    double* comp_top = zeroed<double>(a, comp_count);
    double* comp_bottom = zeroed<double>(a, comp_count);
    double* comp_right = zeroed<double>(a, comp_count);
    if (comp_top == nullptr || comp_bottom == nullptr || comp_right == nullptr) {
        clear();
        return false;
    }
    double top = margin;
    for (uint32_t c = 0; c < comp_count; ++c) {
        double bottom = top;
        comp_top[c] = top;
        for (uint32_t col = comp_first_column[c]; col < comp_first_column[c + 1]; ++col) {
            double next_top = top;
            uint32_t prev = kNone;
            for (uint32_t i = column_begin[col]; i < column_begin[col + 1]; ++i) {
                const uint32_t n = items[i];
                if (prev != kNone) {
                    const bool slot = n >= entity_count || prev >= entity_count;
                    next_top = node_y[prev] + node_h[prev] + (slot ? m.box_gap / 2 : m.box_gap);
                }
                double y = next_top;
                const uint32_t count = up_start[n + 1] - up_start[n];
                if (count > 0) {
                    for (uint32_t k = 0; k < count; ++k) {
                        const uint32_t ve = up_edge[up_start[n] + k];
                        wanted[k] = port_y(ve_from[ve], ve_rel[ve]) - port_offset(n, ve_rel[ve]);
                    }
                    std::sort(wanted, wanted + count);
                    y = std::max(y, wanted[(count - 1) / 2]);
                }
                node_y[n] = y;
                prev = n;
                bottom = std::max(bottom, y + node_h[n]);
            }
        }
        comp_bottom[c] = bottom;
        top = bottom + m.component_gap;
    }

    // Vertical runs of edges in the gap right of each column: overlapping runs get tracks of their own.
    uint32_t loop_total = 0;
    for (uint32_t e = 0; e < entity_count; ++e) {
        loop_total += loops[e];
    }
    Interval* intervals = zeroed<Interval>(a, virtual_edges + loop_total);
    double* track_end = zeroed<double>(a, virtual_edges + loop_total);
    uint32_t* loop_track = zeroed<uint32_t>(a, relation_count);
    uint32_t* column_tracks = zeroed<uint32_t>(a, column_count);
    if (intervals == nullptr || track_end == nullptr || loop_track == nullptr || column_tracks == nullptr) {
        clear();
        return false;
    }
    for (uint32_t col = 0; col < column_count; ++col) {
        uint32_t count = 0;
        for (uint32_t i = column_begin[col]; i < column_begin[col + 1]; ++i) {
            const uint32_t n = items[i];
            for (uint32_t k = down_start[n]; k < down_start[n + 1]; ++k) {
                const uint32_t ve = down_edge[k];
                const double y0 = port_y(n, ve_rel[ve]);
                const double y1 = port_y(ve_to[ve], ve_rel[ve]);
                if (y0 != y1) {
                    intervals[count++] = {std::min(y0, y1), std::max(y0, y1), ve};
                }
            }
            if (n < entity_count && loops[n] > 0) {
                for (uint32_t r = 0; r < relation_count; ++r) {
                    const ErRelation& rel = model.relation(r);
                    if (rel.child == n && rel.parent == n) {
                        const double y0 = node_y[n] + port_offset(n, r);
                        const double y1 = node_y[n] + (first_parent_column(model, rel) == kNoColumn
                                                           ? m.header_h / 2
                                                           : m.header_h +
                                                                 (first_parent_column(model, rel) -
                                                                  model.entity(n).first_column) *
                                                                     m.row_h +
                                                                 m.row_h / 2);
                        intervals[count++] = {std::min(y0, y1) - m.row_h / 4, std::max(y0, y1) + m.row_h / 4,
                                              kLoopBit | r};
                    }
                }
            }
        }
        std::sort(intervals, intervals + count, [](const Interval& x, const Interval& y) {
            if (x.lo != y.lo) {
                return x.lo < y.lo;
            }
            return x.hi != y.hi ? x.hi < y.hi : x.id < y.id;
        });
        uint32_t tracks = 0;
        for (uint32_t i = 0; i < count; ++i) {
            uint32_t t = 0;
            while (t < tracks && track_end[t] + m.row_h / 4 >= intervals[i].lo) {
                ++t;
            }
            if (t == tracks) {
                ++tracks;
            }
            track_end[t] = intervals[i].hi;
            if (intervals[i].id & kLoopBit) {
                loop_track[intervals[i].id & ~kLoopBit] = t;
            } else {
                ve_track[intervals[i].id] = t;
            }
        }
        column_tracks[col] = tracks;
    }

    // Columns left to right, each as wide as its widest table and followed by a gap wide enough for its tracks.
    double* column_x = zeroed<double>(a, column_count);
    double* gap_x = zeroed<double>(a, column_count);
    double* node_x = zeroed<double>(a, node_count);
    if (column_x == nullptr || gap_x == nullptr || node_x == nullptr) {
        clear();
        return false;
    }
    double max_right = margin;
    for (uint32_t c = 0; c < comp_count; ++c) {
        double x = margin;
        for (uint32_t col = comp_first_column[c]; col < comp_first_column[c + 1]; ++col) {
            double width = 0;
            for (uint32_t i = column_begin[col]; i < column_begin[col + 1]; ++i) {
                if (items[i] < entity_count) {
                    width = std::max(width, bw[items[i]]);
                }
            }
            column_x[col] = x;
            gap_x[col] = x + width;
            const uint32_t tracks = column_tracks[col];
            const double needed = tracks > 0 ? 4 * m.mark + (tracks - 1) * m.track : 0;
            const bool last = col + 1 == comp_first_column[c + 1];
            x = gap_x[col] + (last ? needed : std::max(m.layer_gap, needed));
            for (uint32_t i = column_begin[col]; i < column_begin[col + 1]; ++i) {
                node_x[items[i]] = column_x[col];
            }
        }
        comp_right[c] = x;
    }

    // Groups in rows, largest first, each row as wide as the widest group or wider when there are many.
    double comp_area = 0;
    double widest = 0;
    for (uint32_t c = 0; c < comp_count; ++c) {
        const double w = comp_right[c] - margin;
        const double h = comp_bottom[c] - comp_top[c];
        comp_area += (w + m.component_gap) * (h + m.component_gap);
        widest = std::max(widest, w);
    }
    const double shelf_width = std::max(widest, std::sqrt(comp_area) * 1.5);
    double shelf_x = margin;
    double shelf_y = margin;
    double shelf_h = 0;
    for (uint32_t c = 0; c < comp_count; ++c) {
        const double w = comp_right[c] - margin;
        const double h = comp_bottom[c] - comp_top[c];
        if (shelf_x > margin && shelf_x - margin + w > shelf_width) {
            shelf_y += shelf_h + m.component_gap;
            shelf_x = margin;
            shelf_h = 0;
        }
        const double dx = shelf_x - margin;
        const double dy = shelf_y - comp_top[c];
        for (uint32_t col = comp_first_column[c]; col < comp_first_column[c + 1]; ++col) {
            column_x[col] += dx;
            gap_x[col] += dx;
            for (uint32_t i = column_begin[col]; i < column_begin[col + 1]; ++i) {
                node_x[items[i]] += dx;
                node_y[items[i]] += dy;
            }
        }
        max_right = std::max(max_right, comp_right[c] + dx);
        shelf_x += w + m.component_gap;
        shelf_h = std::max(shelf_h, h);
    }
    if (comp_count > 0) {
        top = shelf_y + shelf_h + m.component_gap;
    }

    // Tables without keys to other tables, in rows under the groups.
    double area = 0;
    for (uint32_t e = 0; e < entity_count; ++e) {
        if (!in_layers(e)) {
            area += (bw[e] + m.box_gap) * (bh[e] + m.box_gap);
        }
    }
    const double row_width = std::max(max_right, std::sqrt(area) * 1.5);
    double x = margin;
    double row_top = comp_count > 0 ? top : margin;
    double row_height = 0;
    for (uint32_t e = 0; e < entity_count; ++e) {
        if (in_layers(e)) {
            continue;
        }
        const double loop_room = loops[e] > 0 ? 4 * m.mark + (loops[e] - 1) * m.track : 0;
        const double need = bw[e] + loop_room;
        if (x > margin && x + need > row_width) {
            row_top += row_height + m.box_gap;
            x = margin;
            row_height = 0;
        }
        node_x[e] = x;
        node_y[e] = row_top;
        x += need + m.box_gap;
        row_height = std::max(row_height, bh[e]);
    }
    if (loop_total > 0) {
        for (uint32_t e = 0; e < entity_count; ++e) {
            if (in_layers(e) || loops[e] == 0) {
                continue;
            }
            uint32_t t = 0;
            for (uint32_t r = 0; r < relation_count; ++r) {
                const ErRelation& rel = model.relation(r);
                if (rel.child == e && rel.parent == e) {
                    loop_track[r] = t++;
                }
            }
        }
    }

    // Boxes and their text.
    boxes_ = zeroed<ErBox>(arena_, entity_count);
    texts_ = zeroed<ErText>(arena_, text_total);
    if (boxes_ == nullptr || texts_ == nullptr) {
        clear();
        return false;
    }
    for (uint32_t e = 0; e < entity_count; ++e) {
        const ErEntity& ent = model.entity(e);
        ErBox& box = boxes_[e];
        box = {node_x[e], node_y[e], bw[e], bh[e], e, text_count_, 0};
        const double title_y = box.y + (m.header_h - m.row_h) / 2;
        double tx = box.x + m.pad;
        if (ent.external) {
            const uint32_t schema_cells = cells(ent.schema, m.max_name_cells);
            texts_[text_count_++] = {tx, title_y, ent.schema, m.max_name_cells, ErTextStyle::ExternalSchema};
            tx += schema_cells * m.char_w;
            texts_[text_count_++] = {tx, title_y, kDot, 1, ErTextStyle::ExternalSchema};
            tx += m.char_w;
        }
        texts_[text_count_++] = {tx, title_y, ent.name, m.max_name_cells, ErTextStyle::Title};
        const double type_x = box.x + m.pad + (name_cells[e] + m.gap_cells) * m.char_w;
        for (uint32_t c = 0; c < ent.column_count; ++c) {
            const ErColumn& col = model.column(ent.first_column + c);
            const double row_y = box.y + m.header_h + c * m.row_h;
            ErTextStyle style = ErTextStyle::Column;
            if (col.pk_position > 0) {
                style = col.foreign ? ErTextStyle::KeyForeignColumn : ErTextStyle::KeyColumn;
            } else if (col.foreign) {
                style = ErTextStyle::ForeignColumn;
            }
            texts_[text_count_++] = {box.x + m.pad, row_y, col.name, m.max_name_cells, style};
            if (col.type.len > 0) {
                texts_[text_count_++] = {type_x, row_y, col.type, m.max_type_cells, ErTextStyle::Type};
            }
        }
        box.text_count = text_count_ - box.first_text;
    }
    box_count_ = entity_count;

    // Edges: an orthogonal run from the parent's side to the child's, through the dummy slots, with its marks.
    uint64_t segment_cap = 0;
    for (uint32_t r = 0; r < relation_count; ++r) {
        const uint32_t span = chain_start[r + 1] - chain_start[r];
        segment_cap += (span > 0 ? 2 * static_cast<uint64_t>(span) + 2 : 4) + 13;
    }
    edges_ = zeroed<ErEdge>(arena_, relation_count);
    segments_ = zeroed<ErSegment>(arena_, segment_cap);
    if (edges_ == nullptr || segments_ == nullptr) {
        clear();
        return false;
    }
    SegmentSink sink{segments_, 0};
    const double circle_near = (kCircleCenter - kCircleRadius) * m.mark;
    const double circle_far = (kCircleCenter + kCircleRadius) * m.mark;
    for (uint32_t r = 0; r < relation_count; ++r) {
        const ErRelation& rel = model.relation(r);
        ErEdge& edge = edges_[edge_count_++];
        edge = {r, rel.child, rel.parent, sink.count, 0, 0, 0, 0, 0};
        if (rel.child == rel.parent) {
            const ErBox& box = boxes_[rel.child];
            const double right = box.x + box.w;
            double y0 = box.y + port_offset(rel.child, r);
            const uint32_t pc = first_parent_column(model, rel);
            double y1 = box.y + (pc == kNoColumn ? m.header_h / 2
                                                 : m.header_h + (pc - model.entity(rel.child).first_column) * m.row_h +
                                                       m.row_h / 2);
            if (y0 == y1) {
                y0 -= m.row_h / 4;
                y1 += m.row_h / 4;
            }
            const double base = in_layers(rel.child) ? gap_x[item_column[rel.child]] : right;
            const double lx = base + 2 * m.mark + loop_track[r] * m.track;
            sink.line(right, y0, lx, y0);
            sink.line(lx, y0, lx, y1);
            if (rel.optional) {
                sink.line(lx, y1, right + circle_far, y1);
                sink.line(right + circle_near, y1, right, y1);
            } else {
                sink.line(lx, y1, right, y1);
            }
            child_mark(sink, m, right, y0, 1, rel.one_to_one);
            parent_mark(sink, m, right, y1, 1, rel.optional);
        } else {
            const uint32_t first = chain[chain_start[r]];
            const uint32_t last = chain[chain_start[r + 1] - 1];
            const bool child_right = last == rel.child;
            const double start_x = node_x[first] + bw[first];
            const double start_y = port_y(first, r);
            double px = start_x;
            double py = start_y;
            if (rel.optional && child_right) {
                sink.line(start_x, start_y, start_x + circle_near, start_y);
                px = start_x + circle_far;
            }
            for (uint32_t i = chain_start[r]; i + 1 < chain_start[r + 1]; ++i) {
                const uint32_t ve = ve_start[r] + (i - chain_start[r]);
                const double y1 = port_y(chain[i + 1], r);
                if (ve_track[ve] != kNone && py != y1) {
                    const double tx = gap_x[item_column[chain[i]]] + 2 * m.mark + ve_track[ve] * m.track;
                    sink.line(px, py, tx, py);
                    sink.line(tx, py, tx, y1);
                    px = tx;
                    py = y1;
                }
            }
            const double end_x = node_x[last];
            const double end_y = port_y(last, r);
            if (rel.optional && !child_right) {
                sink.line(px, py, end_x - circle_far, end_y);
                sink.line(end_x - circle_near, end_y, end_x, end_y);
            } else {
                sink.line(px, py, end_x, end_y);
            }
            const double cx = child_right ? end_x : start_x;
            const double cy = child_right ? end_y : start_y;
            const double ox = child_right ? start_x : end_x;
            const double oy = child_right ? start_y : end_y;
            child_mark(sink, m, cx, cy, child_right ? -1 : 1, rel.one_to_one);
            parent_mark(sink, m, ox, oy, child_right ? 1 : -1, rel.optional);
        }
        edge.segment_count = sink.count - edge.first_segment;
        if (edge.segment_count > 0) {
            const ErSegment& s0 = segments_[edge.first_segment];
            edge.x0 = std::min(s0.x0, s0.x1);
            edge.x1 = std::max(s0.x0, s0.x1);
            edge.y0 = std::min(s0.y0, s0.y1);
            edge.y1 = std::max(s0.y0, s0.y1);
            for (uint32_t i = 1; i < edge.segment_count; ++i) {
                const ErSegment& s = segments_[edge.first_segment + i];
                edge.x0 = std::min(edge.x0, std::min(s.x0, s.x1));
                edge.x1 = std::max(edge.x1, std::max(s.x0, s.x1));
                edge.y0 = std::min(edge.y0, std::min(s.y0, s.y1));
                edge.y1 = std::max(edge.y1, std::max(s.y0, s.y1));
            }
        }
    }
    segment_count_ = sink.count;

    for (uint32_t e = 0; e < box_count_; ++e) {
        width_ = std::max(width_, boxes_[e].x + boxes_[e].w);
        height_ = std::max(height_, boxes_[e].y + boxes_[e].h);
    }
    for (uint32_t i = 0; i < edge_count_; ++i) {
        width_ = std::max(width_, edges_[i].x1);
        height_ = std::max(height_, edges_[i].y1);
    }
    width_ += margin;
    height_ += margin;
    return true;
}

void ErDiagram::release() {
    clear();
    arena_.release();
}

void ErDiagram::clear() {
    boxes_ = nullptr;
    texts_ = nullptr;
    edges_ = nullptr;
    segments_ = nullptr;
    box_count_ = 0;
    text_count_ = 0;
    edge_count_ = 0;
    segment_count_ = 0;
    width_ = 0;
    height_ = 0;
    arena_.reset();
}

uint32_t ErDiagram::box_at(double x, double y) const {
    for (uint32_t i = 0; i < box_count_; ++i) {
        const ErBox& b = boxes_[i];
        if (x >= b.x && x < b.x + b.w && y >= b.y && y < b.y + b.h) {
            return i;
        }
    }
    return kNoBox;
}

}  // namespace rova
