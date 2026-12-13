#pragma once

#include "core/arena.hpp"
#include "core/table_store.hpp"

#include <cstdint>

namespace rova {

inline constexpr uint32_t kMaxPendingEdits = 65536;
inline constexpr size_t kEditBytesReserve = size_t(256) << 20;

// A value given to a cell of a shown result and not applied yet. kind is Null for NULL and Text otherwise; value
// points into the set's bytes and is followed by a NUL, so libpq can take it as a text parameter.
struct PendingEdit {
    uint64_t row;
    const char* value;
    uint32_t len;
    uint32_t col;
    CellKind kind;
};

enum class EditRefusal : uint8_t { None, Full, NulByte };

// Pending edits of one result, sorted by row and column. The bytes the user typed are the only bytes it copies; they
// stay where they are until clear(), so a batch built from the set may point into it while it applies.
class EditSet {
public:
    EditSet() = default;
    ~EditSet();
    EditSet(const EditSet&) = delete;
    EditSet& operator=(const EditSet&) = delete;

    // Adds or replaces the edit of a cell. False, with refusal() saying why, when the set is full or the value holds a
    // NUL byte, which a PostgreSQL text value cannot carry.
    bool set(uint64_t row, uint32_t col, StrView value, bool null);
    // False when the cell had no edit.
    bool remove(uint64_t row, uint32_t col);
    const PendingEdit* find(uint64_t row, uint32_t col) const;
    // The first edit at or after a row; count() when there is none.
    uint32_t lower_bound(uint64_t row) const;
    uint32_t count() const { return count_; }
    const PendingEdit& edit(uint32_t index) const { return entries_[index]; }
    // Rows with at least one edit.
    uint32_t row_count() const;
    EditRefusal refusal() const { return refusal_; }
    // Drops every edit. purge also gives the pages back; neither may run while a batch built from the set applies.
    void clear(bool purge);

private:
    bool ensure_reserved();
    uint32_t position(uint64_t row, uint32_t col) const;

    Arena entries_arena_;
    Arena bytes_;
    PendingEdit* entries_ = nullptr;
    uint32_t count_ = 0;
    EditRefusal refusal_ = EditRefusal::None;
};

}  // namespace rova
