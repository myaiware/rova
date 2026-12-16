#pragma once

#include "core/arena.hpp"
#include "core/table_store.hpp"

#include <cstdint>

namespace rova {

inline constexpr uint32_t kMaxDesignColumns = 1000;
inline constexpr size_t kDesignBytesReserve = size_t(64) << 20;

enum class DesignText : uint8_t { Name, Type, Default, Comment };

// The texts point into the design's bytes and are followed by a NUL.
struct DesignColumn {
    StrView name;
    StrView type;
    StrView default_sql;
    StrView comment;
    // Position in the primary key from 1, or 0.
    uint32_t key;
    bool not_null;
    bool auto_increment;
};

enum class DesignRefusal : uint8_t { None, Full, NulByte };

// The name and columns of a new table as typed. Typed bytes are copied once per change and kept until reset().
class TableDesign {
public:
    TableDesign() = default;
    TableDesign(const TableDesign&) = delete;
    TableDesign& operator=(const TableDesign&) = delete;

    // An unnamed table with one column id of the given type, NOT NULL, key 1, auto increment as given.
    bool reset(StrView id_type, bool auto_increment);
    void release();

    // False, with refusal(), when the bytes are full or the text holds a NUL byte.
    bool set_name(StrView name);
    bool set_text(uint32_t col, DesignText field, StrView text);
    void toggle_not_null(uint32_t col);
    // Appends the column to the key, or takes it out and closes the gap. A column joining the key becomes NOT NULL.
    void toggle_key(uint32_t col);
    // A column that starts to auto increment becomes NOT NULL.
    void toggle_auto_increment(uint32_t col);
    // A column without a name, of the given type.
    bool insert_column(uint32_t at, StrView type);
    bool remove_column(uint32_t at);
    bool move_column(uint32_t from, uint32_t to);

    StrView name() const { return name_; }
    uint32_t column_count() const { return count_; }
    const DesignColumn& column(uint32_t i) const { return columns_[i]; }
    uint32_t key_count() const;
    // The column at a key position from 1, or column_count().
    uint32_t key_column(uint32_t position) const;
    DesignRefusal refusal() const { return refusal_; }
    // Changes with every edit, so a view built from the design knows when it is stale.
    uint64_t revision() const { return revision_; }
    bool ready() const { return columns_ != nullptr; }

private:
    bool copy(StrView text, StrView* out);

    Arena columns_arena_;
    Arena bytes_;
    DesignColumn* columns_ = nullptr;
    uint32_t count_ = 0;
    StrView name_ = {"", 0};
    DesignRefusal refusal_ = DesignRefusal::None;
    uint64_t revision_ = 0;
};

}  // namespace rova
