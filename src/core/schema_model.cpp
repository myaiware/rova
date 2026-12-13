#include "core/schema_model.hpp"

#include <cstring>

namespace rova {

namespace {

constexpr StrView kTablesLabel = {"Tables", 6};
constexpr StrView kViewsLabel = {"Views", 5};
// A catalog this large would take seconds to draw a filter over; refuse it rather than stall.
constexpr uint64_t kMaxCatalogRows = 8u << 20;

bool same(StrView a, StrView b) {
    return a.len == b.len && (a.len == 0 || memcmp(a.ptr, b.ptr, a.len) == 0);
}

char fold(char c) {
    return (c >= 'A' && c <= 'Z') ? static_cast<char>(c - 'A' + 'a') : c;
}

bool contains_folded(StrView hay, const char* needle, uint32_t needle_len) {
    if (needle_len == 0) {
        return true;
    }
    if (hay.len < needle_len) {
        return false;
    }
    for (uint32_t start = 0; start + needle_len <= hay.len; ++start) {
        uint32_t i = 0;
        while (i < needle_len && fold(hay.ptr[start + i]) == fold(needle[i])) {
            ++i;
        }
        if (i == needle_len) {
            return true;
        }
    }
    return false;
}

uint32_t parse_u32(StrView text) {
    uint32_t value = 0;
    for (uint32_t i = 0; i < text.len; ++i) {
        const char c = text.ptr[i];
        if (c < '0' || c > '9') {
            break;
        }
        value = value * 10 + static_cast<uint32_t>(c - '0');
        if (value > 0xFFFF) {
            return 0xFFFF;
        }
    }
    return value;
}

bool is_object(SchemaNodeKind kind) {
    return kind == SchemaNodeKind::Table || kind == SchemaNodeKind::View || kind == SchemaNodeKind::MatView;
}

bool is_container(SchemaNodeKind kind) {
    return kind == SchemaNodeKind::Schema || kind == SchemaNodeKind::Tables || kind == SchemaNodeKind::Views;
}

SchemaNodeKind object_kind(Cell kind) {
    const StrView t = kind.text;
    if (t.len == 4 && memcmp(t.ptr, "view", 4) == 0) {
        return SchemaNodeKind::View;
    }
    if (t.len == 7 && memcmp(t.ptr, "matview", 7) == 0) {
        return SchemaNodeKind::MatView;
    }
    return SchemaNodeKind::Table;
}

struct Reader {
    TableStore& store;

    StrView text(uint64_t row, uint32_t col) const { return store.cell(row, col).text; }
    bool null(uint64_t row, uint32_t col) const { return store.cell(row, col).kind == CellKind::Null; }
    SchemaNodeKind kind(uint64_t row) const { return object_kind(store.cell(row, kCatalogKindCol)); }
    bool is_view_kind(uint64_t row) const { return kind(row) != SchemaNodeKind::Table; }
    // The end of the rows of the object that starts at row.
    uint64_t object_end(uint64_t row, uint64_t end) const {
        const StrView name = text(row, kCatalogObjectCol);
        uint64_t next = row + 1;
        while (next < end && !null(next, kCatalogObjectCol) && same(text(next, kCatalogObjectCol), name)) {
            ++next;
        }
        return next;
    }
};

}  // namespace

bool SchemaModel::build(TableStore& catalog, bool flat) {
    clear();
    const LoadState state = catalog.load_state();
    if (catalog.mode() != StoreMode::Materialized || catalog.column_count() < kCatalogColumns ||
        (state != LoadState::Done && state != LoadState::Truncated)) {
        return false;
    }
    const uint64_t rows = catalog.row_count();
    if (rows > kMaxCatalogRows) {
        return false;
    }
    Reader r{catalog};

    // First pass: count nodes, so one allocation holds them.
    uint64_t count = 0;
    uint64_t row = 0;
    while (row < rows) {
        const StrView schema = r.text(row, kCatalogSchemaCol);
        uint64_t end = row + 1;
        while (end < rows && same(r.text(end, kCatalogSchemaCol), schema)) {
            ++end;
        }
        count += flat ? 0 : 1;
        bool tables = false;
        bool views = false;
        for (uint64_t at = row; at < end;) {
            if (r.null(at, kCatalogObjectCol)) {
                ++at;
                continue;
            }
            const uint64_t next = r.object_end(at, end);
            (r.is_view_kind(at) ? views : tables) = true;
            count += 1;
            for (uint64_t c = at; c < next; ++c) {
                count += r.null(c, kCatalogColumnCol) ? 0 : 1;
            }
            at = next;
        }
        count += (tables ? 1 : 0) + (views ? 1 : 0);
        row = end;
    }
    if (count >= kNoNode) {
        return false;
    }
    const size_t n = static_cast<size_t>(count);
    const size_t bytes = n * (sizeof(SchemaNode) + 3 * sizeof(uint32_t) + 2) + 256;
    if (n > 0 && (!arena_.reserve(bytes) || (nodes_ = arena_.alloc_array<SchemaNode>(n)) == nullptr ||
                  (visible_ = arena_.alloc_array<uint32_t>(n)) == nullptr ||
                  (rows_ = arena_.alloc_array<uint32_t>(n)) == nullptr ||
                  (children_ = arena_.alloc_array<uint32_t>(n)) == nullptr ||
                  (expanded_ = arena_.alloc_array<uint8_t>(n)) == nullptr ||
                  (shown_ = arena_.alloc_array<uint8_t>(n)) == nullptr)) {
        clear();
        return false;
    }
    flat_ = flat;

    // Second pass: pre-order, tables before views within a schema.
    uint32_t at_node = 0;
    auto emit = [&](StrView label, SchemaNodeKind kind, uint32_t parent, uint8_t depth) {
        SchemaNode& node = nodes_[at_node];
        node = SchemaNode{label, {"", 0}, parent, 1, 0, depth, kind, false};
        expanded_[at_node] = 0;
        return at_node++;
    };
    uint32_t schema_count = 0;
    row = 0;
    while (row < rows) {
        const StrView schema = r.text(row, kCatalogSchemaCol);
        uint64_t end = row + 1;
        while (end < rows && same(r.text(end, kCatalogSchemaCol), schema)) {
            ++end;
        }
        uint32_t schema_node = kNoNode;
        uint8_t depth = 0;
        if (!flat) {
            schema_node = emit(schema, SchemaNodeKind::Schema, kNoNode, 0);
            expanded_[schema_node] = 1;
            depth = 1;
            ++schema_count;
        }
        for (int pass = 0; pass < 2; ++pass) {
            const bool views = pass == 1;
            uint32_t group = kNoNode;
            for (uint64_t at = row; at < end;) {
                if (r.null(at, kCatalogObjectCol)) {
                    ++at;
                    continue;
                }
                const uint64_t next = r.object_end(at, end);
                if (r.is_view_kind(at) != views) {
                    at = next;
                    continue;
                }
                if (group == kNoNode) {
                    group = emit(views ? kViewsLabel : kTablesLabel, views ? SchemaNodeKind::Views : SchemaNodeKind::Tables,
                                 schema_node, depth);
                }
                const uint32_t object =
                    emit(r.text(at, kCatalogObjectCol), r.kind(at), group, static_cast<uint8_t>(depth + 1));
                ++object_count_;
                for (uint64_t c = at; c < next; ++c) {
                    if (r.null(c, kCatalogColumnCol)) {
                        continue;
                    }
                    const uint32_t column = emit(r.text(c, kCatalogColumnCol), SchemaNodeKind::Column, object,
                                                 static_cast<uint8_t>(depth + 2));
                    SchemaNode& node = nodes_[column];
                    node.detail = r.text(c, kCatalogTypeCol);
                    node.not_null = parse_u32(r.text(c, kCatalogNotNullCol)) != 0;
                    node.pk_position =
                        r.null(c, kCatalogPkCol) ? 0 : static_cast<uint16_t>(parse_u32(r.text(c, kCatalogPkCol)));
                }
                nodes_[object].subtree = at_node - object;
                at = next;
            }
            if (group != kNoNode) {
                nodes_[group].subtree = at_node - group;
                if (flat) {
                    expanded_[group] = 1;
                }
            }
        }
        if (schema_node != kNoNode) {
            nodes_[schema_node].subtree = at_node - schema_node;
        }
        row = end;
    }
    node_count_ = at_node;
    memset(children_, 0, sizeof(uint32_t) * node_count_);
    for (uint32_t i = 0; i < node_count_; i++) {
        if (nodes_[i].parent != kNoNode) {
            ++children_[nodes_[i].parent];
        }
    }
    // With a single schema its groups open too, so the tables show at once.
    if (schema_count == 1) {
        for (uint32_t i = 1; i < node_count_ && nodes_[i].depth == 1; i += nodes_[i].subtree) {
            expanded_[i] = 1;
        }
    }
    rebuild_visible();
    return true;
}

void SchemaModel::clear() {
    arena_.release();
    nodes_ = nullptr;
    expanded_ = nullptr;
    shown_ = nullptr;
    visible_ = nullptr;
    rows_ = nullptr;
    children_ = nullptr;
    node_count_ = 0;
    object_count_ = 0;
    visible_count_ = 0;
    match_count_ = 0;
    flat_ = false;
}

bool SchemaModel::expanded(uint32_t index) const {
    if (index >= node_count_) {
        return false;
    }
    if (filter_len_ > 0 && is_container(nodes_[index].kind)) {
        return shown_[index] != 0;
    }
    return expanded_[index] != 0;
}

void SchemaModel::set_expanded(uint32_t index, bool expanded) {
    if (index >= node_count_ || !has_children(index) || (expanded_[index] != 0) == expanded) {
        return;
    }
    expanded_[index] = expanded ? 1 : 0;
    rebuild_visible();
}

uint32_t SchemaModel::row_of(uint32_t index) const {
    return index < node_count_ ? rows_[index] : kNoNode;
}

void SchemaModel::set_filter(StrView text) {
    uint32_t len = text.ptr == nullptr ? 0 : text.len;
    if (len > kMaxSchemaFilter) {
        len = kMaxSchemaFilter;
        // Never keep half of a UTF-8 sequence.
        while (len > 0 && (static_cast<uint8_t>(text.ptr[len]) & 0xC0) == 0x80) {
            --len;
        }
    }
    if (len == filter_len_ && (len == 0 || memcmp(filter_, text.ptr, len) == 0)) {
        return;
    }
    if (len > 0) {
        memcpy(filter_, text.ptr, len);
    }
    filter_len_ = len;
    rebuild_visible();
}

bool SchemaModel::node_matches(uint32_t index) const {
    return contains_folded(nodes_[index].label, filter_, filter_len_);
}

uint32_t SchemaModel::object_of(uint32_t index) const {
    if (index >= node_count_) {
        return kNoNode;
    }
    const SchemaNodeKind kind = nodes_[index].kind;
    if (is_object(kind)) {
        return index;
    }
    return kind == SchemaNodeKind::Column ? nodes_[index].parent : kNoNode;
}

StrView SchemaModel::schema_of(uint32_t index) const {
    if (flat_ || index >= node_count_) {
        return {"", 0};
    }
    for (uint32_t at = nodes_[index].parent; at != kNoNode; at = nodes_[at].parent) {
        if (nodes_[at].kind == SchemaNodeKind::Schema) {
            return nodes_[at].label;
        }
    }
    return {"", 0};
}

void SchemaModel::rebuild_visible() {
    const uint32_t n = node_count_;
    visible_count_ = 0;
    match_count_ = 0;
    if (n == 0) {
        return;
    }
    const bool filtering = filter_len_ > 0;
    if (filtering) {
        memset(shown_, 0, n);
        // Children follow their parent, so walking backwards settles every object before its ancestors.
        for (uint32_t i = n; i-- > 0;) {
            const SchemaNodeKind kind = nodes_[i].kind;
            if (is_object(kind) && node_matches(i)) {
                shown_[i] = 1;
                ++match_count_;
            }
            if (shown_[i] != 0 && kind != SchemaNodeKind::Column && nodes_[i].parent != kNoNode) {
                shown_[nodes_[i].parent] = 1;
            }
        }
        for (uint32_t i = 0; i < n; ++i) {
            if (nodes_[i].kind == SchemaNodeKind::Column) {
                shown_[i] = shown_[nodes_[i].parent];
            }
        }
    } else {
        match_count_ = object_count_;
    }
    for (uint32_t i = 0; i < n; ++i) {
        rows_[i] = kNoNode;
    }
    uint32_t i = 0;
    while (i < n) {
        const SchemaNode& node = nodes_[i];
        if (filtering && shown_[i] == 0) {
            i += node.subtree;
            continue;
        }
        rows_[i] = visible_count_;
        visible_[visible_count_++] = i;
        const bool open = (filtering && is_container(node.kind)) || expanded_[i] != 0;
        i += open ? 1 : node.subtree;
    }
}

}  // namespace rova
