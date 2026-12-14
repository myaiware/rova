#pragma once

#include "core/arena.hpp"
#include "core/schema_model.hpp"
#include "core/table_store.hpp"

#include <cstdint>

namespace rova {

// Columns of a keys result: one row per foreign key column, the rows of a key adjacent and in key order.
inline constexpr uint32_t kKeysSchemaCol = 0;
inline constexpr uint32_t kKeysTableCol = 1;
inline constexpr uint32_t kKeysNameCol = 2;
// 1-based position in the key
inline constexpr uint32_t kKeysPositionCol = 3;
inline constexpr uint32_t kKeysColumnCol = 4;
inline constexpr uint32_t kKeysRefSchemaCol = 5;
inline constexpr uint32_t kKeysRefTableCol = 6;
// NULL when a SQLite key names only the parent table: its primary key column at that position.
inline constexpr uint32_t kKeysRefColumnCol = 7;
inline constexpr uint32_t kKeysColumns = 8;

inline constexpr uint32_t kNoEntity = UINT32_MAX;
inline constexpr uint32_t kNoColumn = UINT32_MAX;
inline constexpr uint32_t kNoBox = UINT32_MAX;

struct ErColumn {
    StrView name;
    StrView type;
    // 1-based position in the primary key, 0 outside it.
    uint16_t pk_position;
    bool not_null;
    // Part of a foreign key of its table.
    bool foreign;
};

struct ErEntity {
    StrView schema;
    StrView name;
    // SchemaModel object node
    uint32_t node;
    uint32_t first_column;
    uint32_t column_count;
    // A table of another schema that a key of the diagram's schema references.
    bool external;
};

struct ErPair {
    // Indexes into the model's columns; kNoColumn when the name matched no column.
    uint32_t child_column;
    uint32_t parent_column;
};

struct ErRelation {
    StrView name;
    uint32_t child;
    uint32_t parent;
    uint32_t first_pair;
    uint32_t pair_count;
    // A child column may be NULL, so a child row need not have a parent.
    bool optional;
    // The child columns are the child's whole primary key.
    bool one_to_one;
};

// Names point into the catalog and keys stores, so clear() before either of them resets.
class ErModel {
public:
    ErModel() = default;
    ErModel(const ErModel&) = delete;
    ErModel& operator=(const ErModel&) = delete;

    // fold_case falls back to an ASCII case-insensitive match, as SQLite and MySQL compare names.
    bool build(const SchemaModel& schema, TableStore* keys, StrView schema_name, bool flat, bool fold_case);
    void clear();
    // Also returns the memory.
    void release();
    bool empty() const { return entity_count_ == 0; }

    uint32_t entity_count() const { return entity_count_; }
    const ErEntity& entity(uint32_t index) const { return entities_[index]; }
    const ErColumn& column(uint32_t index) const { return columns_[index]; }
    uint32_t relation_count() const { return relation_count_; }
    const ErRelation& relation(uint32_t index) const { return relations_[index]; }
    const ErPair& pair(uint32_t index) const { return pairs_[index]; }
    // Keys to a table missing from the catalog, which SQLite allows; they are left out.
    uint32_t dangling_count() const { return dangling_count_; }
    uint32_t entity_of_node(uint32_t node) const;

private:
    Arena arena_;
    ErEntity* entities_ = nullptr;
    ErColumn* columns_ = nullptr;
    ErRelation* relations_ = nullptr;
    ErPair* pairs_ = nullptr;
    uint32_t* node_entity_ = nullptr;
    uint32_t node_count_ = 0;
    uint32_t entity_count_ = 0;
    uint32_t column_count_ = 0;
    uint32_t relation_count_ = 0;
    uint32_t pair_count_ = 0;
    uint32_t dangling_count_ = 0;
};

// Sizes of a diagram in points; char_w is the advance of the monospace font.
struct ErMetrics {
    double char_w = 7.2;
    double row_h = 20;
    double header_h = 26;
    double pad = 10;
    uint32_t gap_cells = 2;
    uint32_t max_name_cells = 40;
    uint32_t max_type_cells = 24;
    double layer_gap = 72;
    double box_gap = 32;
    double component_gap = 64;
    // Spacing of the vertical edge runs that share the gap between two layers.
    double track = 10;
    // Length of a crow's foot; bars and circles sit within 1.6 marks of the box.
    double mark = 12;
};

enum class ErTextStyle : uint8_t { Title, ExternalSchema, Column, KeyColumn, ForeignColumn, KeyForeignColumn, Type };

struct ErText {
    // Left edge and the top of the row the text is centred in.
    double x;
    double y;
    StrView text;
    // Longer text is cut with an ellipsis.
    uint32_t max_cells;
    ErTextStyle style;
};

struct ErBox {
    double x, y, w, h;
    uint32_t entity;
    uint32_t first_text;
    uint32_t text_count;
};

// Edges are runs of horizontal and vertical segments; crow's feet and circles add diagonal ones.
struct ErSegment {
    double x0, y0, x1, y1;
};

struct ErEdge {
    uint32_t relation;
    // Boxes of the referencing and the referenced table.
    uint32_t child;
    uint32_t parent;
    uint32_t first_segment;
    uint32_t segment_count;
    // Bounding box of its segments.
    double x0, y0, x1, y1;
};

// The display list in points, shared by the tab and the exporters so both draw the same picture.
class ErDiagram {
public:
    ErDiagram() = default;
    ErDiagram(const ErDiagram&) = delete;
    ErDiagram& operator=(const ErDiagram&) = delete;

    // Referenced tables left of referencing ones; the same model always gets the same layout.
    bool layout(const ErModel& model, const ErMetrics& metrics);
    void clear();
    // Also returns the memory.
    void release();

    const ErMetrics& metrics() const { return metrics_; }
    double width() const { return width_; }
    double height() const { return height_; }
    uint32_t box_count() const { return box_count_; }
    const ErBox& box(uint32_t index) const { return boxes_[index]; }
    const ErText& text(uint32_t index) const { return texts_[index]; }
    uint32_t edge_count() const { return edge_count_; }
    const ErEdge& edge(uint32_t index) const { return edges_[index]; }
    const ErSegment& segment(uint32_t index) const { return segments_[index]; }
    // Boxes follow the model's entities, so a box index is its entity index.
    uint32_t box_at(double x, double y) const;

private:
    Arena arena_;
    ErMetrics metrics_;
    ErBox* boxes_ = nullptr;
    ErText* texts_ = nullptr;
    ErEdge* edges_ = nullptr;
    ErSegment* segments_ = nullptr;
    uint32_t box_count_ = 0;
    uint32_t text_count_ = 0;
    uint32_t edge_count_ = 0;
    uint32_t segment_count_ = 0;
    double width_ = 0;
    double height_ = 0;
};

}  // namespace rova
