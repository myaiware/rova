#pragma once

#include "core/arena.hpp"
#include "core/table_store.hpp"

#include <cstdint>

namespace rova {

// Columns of a catalog result (src/db/catalog.cpp holds the SQL). One row per table column, one row with a NULL
// column for an object without columns and one row with a NULL object for a schema without objects. Rows of one
// schema, and of one object, are adjacent.
inline constexpr uint32_t kCatalogSchemaCol = 0;
inline constexpr uint32_t kCatalogObjectCol = 1;
// table, view or matview
inline constexpr uint32_t kCatalogKindCol = 2;
inline constexpr uint32_t kCatalogColumnCol = 3;
inline constexpr uint32_t kCatalogTypeCol = 4;
// 1 or 0
inline constexpr uint32_t kCatalogNotNullCol = 5;
// 1-based position in the primary key, NULL outside it
inline constexpr uint32_t kCatalogPkCol = 6;
inline constexpr uint32_t kCatalogColumns = 7;

inline constexpr uint32_t kNoNode = UINT32_MAX;
inline constexpr uint32_t kMaxSchemaFilter = 128;

enum class SchemaNodeKind : uint8_t { Schema, Tables, Views, Table, View, MatView, Column };

// Nodes are stored in pre-order: the subtree of a node follows it, so its next sibling is at index + subtree.
struct SchemaNode {
    StrView label;
    // The column type; empty for other kinds.
    StrView detail;
    uint32_t parent;
    uint32_t subtree;
    uint16_t pk_position;
    uint8_t depth;
    SchemaNodeKind kind;
    bool not_null;
};

class SchemaModel {
public:
    SchemaModel() = default;
    SchemaModel(const SchemaModel&) = delete;
    SchemaModel& operator=(const SchemaModel&) = delete;

    // Reads a finished catalog store: per schema a Tables group and a Views group (views and materialized views),
    // each left out when empty, holding the objects and their columns. flat leaves out the schema level, for
    // SQLite. Labels point into the store, so clear() before the store resets. Top level nodes start expanded, and
    // so do the groups of a single schema; the rest starts collapsed.
    bool build(TableStore& catalog, bool flat);
    void clear();
    bool empty() const { return node_count_ == 0; }

    uint32_t node_count() const { return node_count_; }
    const SchemaNode& node(uint32_t index) const { return nodes_[index]; }
    uint32_t object_count() const { return object_count_; }
    bool has_children(uint32_t index) const { return nodes_[index].subtree > 1; }
    uint32_t child_count(uint32_t index) const { return index < node_count_ ? children_[index] : 0; }
    bool expanded(uint32_t index) const;
    void set_expanded(uint32_t index, bool expanded);

    // Pre-order rows, skipping collapsed subtrees and, with a filter, everything that neither matches nor leads to a
    // match. Schemas and groups that lead to a match show expanded while the filter is set.
    uint32_t visible_count() const { return visible_count_; }
    uint32_t visible_node(uint32_t row) const { return visible_[row]; }
    // kNoNode when the node is hidden.
    uint32_t row_of(uint32_t index) const;

    // Case-insensitive (ASCII) substring match on table and view names; empty shows everything. Longer text is cut
    // to kMaxSchemaFilter bytes at a character boundary.
    void set_filter(StrView text);
    StrView filter() const { return {filter_, filter_len_}; }
    // Objects the filter matched, or all of them without a filter.
    uint32_t match_count() const { return match_count_; }

    // The table or view a node belongs to (itself for an object, its parent for a column), kNoNode otherwise.
    uint32_t object_of(uint32_t index) const;
    // The schema name of a node below a schema; empty in a flat model and for a schema node itself.
    StrView schema_of(uint32_t index) const;

private:
    void rebuild_visible();
    bool node_matches(uint32_t index) const;

    Arena arena_;
    SchemaNode* nodes_ = nullptr;
    uint8_t* expanded_ = nullptr;
    uint8_t* shown_ = nullptr;
    uint32_t* visible_ = nullptr;
    uint32_t* rows_ = nullptr;
    uint32_t* children_ = nullptr;
    uint32_t node_count_ = 0;
    uint32_t object_count_ = 0;
    uint32_t visible_count_ = 0;
    uint32_t match_count_ = 0;
    bool flat_ = false;
    char filter_[kMaxSchemaFilter] = {};
    uint32_t filter_len_ = 0;
};

}  // namespace rova
