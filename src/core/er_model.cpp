#include "core/er_model.hpp"

#include <cstring>

namespace rova {

namespace {

// Committed only as far as a model uses it.
constexpr size_t kErModelReserve = size_t(1) << 30;

char fold(char c) {
    return (c >= 'A' && c <= 'Z') ? static_cast<char>(c - 'A' + 'a') : c;
}

bool same(StrView a, StrView b) {
    return a.len == b.len && (a.len == 0 || memcmp(a.ptr, b.ptr, a.len) == 0);
}

bool same_folded(StrView a, StrView b) {
    if (a.len != b.len) {
        return false;
    }
    for (uint32_t i = 0; i < a.len; ++i) {
        if (fold(a.ptr[i]) != fold(b.ptr[i])) {
            return false;
        }
    }
    return true;
}

uint32_t hash_folded(StrView text, uint32_t hash) {
    for (uint32_t i = 0; i < text.len; ++i) {
        hash = (hash ^ static_cast<uint8_t>(fold(text.ptr[i]))) * 16777619u;
    }
    return hash;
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

// Table nodes by schema and name, hashed on folded bytes so a folded match lands in the same probe chain.
struct TableIndex {
    const SchemaModel* model;
    uint32_t* slots;
    uint32_t mask;
    bool flat;

    uint32_t hash(StrView schema, StrView name) const {
        const uint32_t seed = 2166136261u;
        return hash_folded(name, flat ? seed : hash_folded(schema, seed) * 31u);
    }

    void insert(uint32_t node) {
        const SchemaNode& n = model->node(node);
        uint32_t at = hash(model->schema_of(node), n.label) & mask;
        while (slots[at] != kNoNode) {
            at = (at + 1) & mask;
        }
        slots[at] = node;
    }

    // An exact match first; with fold_case, the first match that differs only in ASCII case.
    uint32_t find(StrView schema, StrView name, bool fold_case) const {
        uint32_t folded = kNoNode;
        for (uint32_t at = hash(schema, name) & mask; slots[at] != kNoNode; at = (at + 1) & mask) {
            const uint32_t node = slots[at];
            const StrView label = model->node(node).label;
            const StrView node_schema = model->schema_of(node);
            if (same(label, name) && (flat || same(node_schema, schema))) {
                return node;
            }
            if (fold_case && folded == kNoNode && same_folded(label, name) &&
                (flat || same_folded(node_schema, schema))) {
                folded = node;
            }
        }
        return folded;
    }
};

struct KeysReader {
    TableStore* store;

    StrView text(uint64_t row, uint32_t col) const { return store->cell(row, col).text; }
    bool null(uint64_t row, uint32_t col) const { return store->cell(row, col).kind == CellKind::Null; }
    // The end of the rows of the key that starts at row.
    uint64_t key_end(uint64_t row, uint64_t rows) const {
        const StrView schema = text(row, kKeysSchemaCol);
        const StrView table = text(row, kKeysTableCol);
        const StrView name = text(row, kKeysNameCol);
        uint64_t next = row + 1;
        while (next < rows && same(text(next, kKeysNameCol), name) && same(text(next, kKeysTableCol), table) &&
               same(text(next, kKeysSchemaCol), schema)) {
            ++next;
        }
        return next;
    }
};

bool keys_ready(TableStore* keys) {
    if (keys == nullptr || keys->mode() != StoreMode::Materialized || keys->column_count() < kKeysColumns) {
        return false;
    }
    const LoadState state = keys->load_state();
    return state == LoadState::Done || state == LoadState::Truncated;
}

uint32_t find_column(const ErColumn* columns, const ErEntity& entity, StrView name, bool fold_case) {
    uint32_t folded = kNoColumn;
    for (uint32_t i = 0; i < entity.column_count; ++i) {
        const StrView column = columns[entity.first_column + i].name;
        if (same(column, name)) {
            return entity.first_column + i;
        }
        if (fold_case && folded == kNoColumn && same_folded(column, name)) {
            folded = entity.first_column + i;
        }
    }
    return folded;
}

uint32_t find_pk_column(const ErColumn* columns, const ErEntity& entity, uint32_t position) {
    for (uint32_t i = 0; i < entity.column_count; ++i) {
        if (columns[entity.first_column + i].pk_position == position) {
            return entity.first_column + i;
        }
    }
    return kNoColumn;
}

}  // namespace

bool ErModel::build(const SchemaModel& schema, TableStore* keys, StrView schema_name, bool flat, bool fold_case) {
    clear();
    if (!arena_.valid() && !arena_.reserve(kErModelReserve)) {
        return false;
    }
    const uint32_t nodes = schema.node_count();
    uint32_t tables = 0;
    for (uint32_t i = 0; i < nodes; ++i) {
        tables += schema.node(i).kind == SchemaNodeKind::Table ? 1 : 0;
    }
    uint32_t slot_count = 16;
    while (slot_count < tables * 2 + 1) {
        slot_count *= 2;
    }
    node_entity_ = arena_.alloc_array<uint32_t>(nodes > 0 ? nodes : 1);
    uint32_t* slots = arena_.alloc_array<uint32_t>(slot_count);
    uint32_t* entity_node = arena_.alloc_array<uint32_t>(nodes > 0 ? nodes : 1);
    if (node_entity_ == nullptr || slots == nullptr || entity_node == nullptr) {
        clear();
        return false;
    }
    node_count_ = nodes;
    for (uint32_t i = 0; i < nodes; ++i) {
        node_entity_[i] = kNoEntity;
    }
    for (uint32_t i = 0; i < slot_count; ++i) {
        slots[i] = kNoNode;
    }
    TableIndex index{&schema, slots, slot_count - 1, flat};
    uint32_t entities = 0;
    for (uint32_t i = 0; i < nodes; ++i) {
        if (schema.node(i).kind != SchemaNodeKind::Table) {
            continue;
        }
        index.insert(i);
        if (flat || same(schema.schema_of(i), schema_name)) {
            node_entity_[i] = entities;
            entity_node[entities++] = i;
        }
    }
    const uint32_t internal = entities;

    // Keys of the schema's tables, with the tables of other schemas they reference added as external entities.
    const bool with_keys = keys_ready(keys);
    const uint64_t key_rows = with_keys ? keys->row_count() : 0;
    KeysReader r{keys};
    uint32_t relations = 0;
    uint32_t pairs = 0;
    for (uint64_t row = 0; row < key_rows;) {
        const uint64_t end = r.key_end(row, key_rows);
        const uint32_t child =
            index.find(r.text(row, kKeysSchemaCol), r.text(row, kKeysTableCol), fold_case);
        if (child != kNoNode && node_entity_[child] < internal) {
            const uint32_t parent =
                index.find(r.text(row, kKeysRefSchemaCol), r.text(row, kKeysRefTableCol), fold_case);
            if (parent == kNoNode) {
                ++dangling_count_;
            } else {
                if (node_entity_[parent] == kNoEntity) {
                    node_entity_[parent] = entities;
                    entity_node[entities++] = parent;
                }
                ++relations;
                pairs += static_cast<uint32_t>(end - row);
            }
        }
        row = end;
    }

    uint32_t columns = 0;
    for (uint32_t e = 0; e < entities; ++e) {
        const uint32_t node = entity_node[e];
        const uint32_t end = node + schema.node(node).subtree;
        for (uint32_t c = node + 1; c < end; ++c) {
            columns += schema.node(c).kind == SchemaNodeKind::Column ? 1 : 0;
        }
    }
    entities_ = arena_.alloc_array<ErEntity>(entities > 0 ? entities : 1);
    columns_ = arena_.alloc_array<ErColumn>(columns > 0 ? columns : 1);
    relations_ = arena_.alloc_array<ErRelation>(relations > 0 ? relations : 1);
    pairs_ = arena_.alloc_array<ErPair>(pairs > 0 ? pairs : 1);
    if (entities_ == nullptr || columns_ == nullptr || relations_ == nullptr || pairs_ == nullptr) {
        clear();
        return false;
    }
    for (uint32_t e = 0; e < entities; ++e) {
        const uint32_t node = entity_node[e];
        const SchemaNode& object = schema.node(node);
        ErEntity& entity = entities_[e];
        entity = {schema.schema_of(node), object.label, node, column_count_, 0, e >= internal};
        const uint32_t end = node + object.subtree;
        for (uint32_t c = node + 1; c < end; ++c) {
            const SchemaNode& col = schema.node(c);
            if (col.kind == SchemaNodeKind::Column) {
                columns_[column_count_++] = {col.label, col.detail, col.pk_position, col.not_null, false};
                ++entity.column_count;
            }
        }
    }
    entity_count_ = entities;

    for (uint64_t row = 0; row < key_rows;) {
        const uint64_t end = r.key_end(row, key_rows);
        const uint32_t child_node =
            index.find(r.text(row, kKeysSchemaCol), r.text(row, kKeysTableCol), fold_case);
        const uint32_t parent_node =
            child_node != kNoNode && node_entity_[child_node] < internal
                ? index.find(r.text(row, kKeysRefSchemaCol), r.text(row, kKeysRefTableCol), fold_case)
                : kNoNode;
        if (parent_node == kNoNode) {
            row = end;
            continue;
        }
        ErRelation& rel = relations_[relation_count_++];
        rel = {r.text(row, kKeysNameCol), node_entity_[child_node], node_entity_[parent_node], pair_count_, 0, false,
               false};
        const ErEntity& child = entities_[rel.child];
        const ErEntity& parent = entities_[rel.parent];
        uint32_t child_pk = 0;
        bool all_pk = true;
        for (uint64_t k = row; k < end; ++k) {
            ErPair& pair = pairs_[pair_count_++];
            ++rel.pair_count;
            pair.child_column = find_column(columns_, child, r.text(k, kKeysColumnCol), fold_case);
            pair.parent_column =
                r.null(k, kKeysRefColumnCol)
                    ? find_pk_column(columns_, parent, parse_u32(r.text(k, kKeysPositionCol)))
                    : find_column(columns_, parent, r.text(k, kKeysRefColumnCol), fold_case);
            if (pair.child_column == kNoColumn) {
                all_pk = false;
                continue;
            }
            ErColumn& column = columns_[pair.child_column];
            column.foreign = true;
            rel.optional = rel.optional || !column.not_null;
            all_pk = all_pk && column.pk_position > 0;
        }
        for (uint32_t i = 0; i < child.column_count; ++i) {
            child_pk += columns_[child.first_column + i].pk_position > 0 ? 1 : 0;
        }
        rel.one_to_one = all_pk && child_pk == rel.pair_count;
        row = end;
    }
    return true;
}

void ErModel::release() {
    clear();
    arena_.release();
}

void ErModel::clear() {
    entities_ = nullptr;
    columns_ = nullptr;
    relations_ = nullptr;
    pairs_ = nullptr;
    node_entity_ = nullptr;
    node_count_ = 0;
    entity_count_ = 0;
    column_count_ = 0;
    relation_count_ = 0;
    pair_count_ = 0;
    dangling_count_ = 0;
    arena_.reset();
}

uint32_t ErModel::entity_of_node(uint32_t node) const {
    return node < node_count_ ? node_entity_[node] : kNoEntity;
}

}  // namespace rova
