#pragma once

#include "core/arena.hpp"

#include <atomic>
#include <cstdint>

namespace rova {

struct StrView {
    const char* ptr;
    uint32_t len;
};

struct CellSlice {
    uint32_t offset;
    uint32_t len;
};

enum class CellKind : uint8_t { Null = 0, Text = 1, Integer = 2, Real = 3, Blob = 4 };

// CellSlice.len keeps the byte length in the low 29 bits and the CellKind in the top 3.
inline constexpr uint32_t kCellLengthBits = 29;
inline constexpr uint32_t kCellLengthMask = (1u << kCellLengthBits) - 1;

constexpr CellSlice make_cell(uint32_t offset, uint32_t length, CellKind kind) {
    return {offset, (static_cast<uint32_t>(kind) << kCellLengthBits) | (length & kCellLengthMask)};
}
constexpr CellKind cell_kind(CellSlice cell) { return static_cast<CellKind>(cell.len >> kCellLengthBits); }
constexpr uint32_t cell_length(CellSlice cell) { return cell.len & kCellLengthMask; }

struct Cell {
    StrView text;
    CellKind kind;
};

enum class ColumnAlign : uint8_t { Left = 0, Right = 1 };

struct ColumnInfo {
    StrView name;
    CellKind kind;
    ColumnAlign align;
    uint16_t width_chars;
};

enum class StoreMode : uint8_t { Empty = 0, Procedural = 1, Materialized = 2 };

enum class LoadState : uint8_t { Idle = 0, Loading = 1, Done = 2, Truncated = 3, Failed = 4, Cancelled = 5 };

inline constexpr uint32_t kMaxColumns = 2000;
inline constexpr uint16_t kMinColumnChars = 4;
inline constexpr uint16_t kMaxColumnChars = 60;
inline constexpr uint64_t kBenchmarkRows = 10'000'000;
inline constexpr uint32_t kProceduralColumns = 8;
inline constexpr uint32_t kProceduralPageRows = 64;
inline constexpr uint32_t kProceduralCacheSlots = 64;
inline constexpr size_t kCellsReserveBytes = size_t(2) << 30;
inline constexpr size_t kHeapReserveBytes = size_t(4) << 30;

class TableStore {
public:
    TableStore() = default;
    ~TableStore();
    TableStore(const TableStore&) = delete;
    TableStore& operator=(const TableStore&) = delete;

    bool init_procedural(uint64_t rows);

    bool begin_materialized(uint32_t columns);
    bool set_column(uint32_t col, StrView name, CellKind kind, uint16_t width_chars);
    CellSlice* append_row();
    char* alloc_bytes(uint32_t len, uint32_t* out_offset);
    void publish_schema();
    void publish_rows();
    void finish(LoadState state, StrView message);

    StoreMode mode() const { return mode_; }
    uint32_t generation() const;
    bool schema_ready() const;
    uint64_t row_count() const;
    uint64_t rows_appended() const;
    uint32_t column_count() const { return columns_; }
    const ColumnInfo& column(uint32_t col) const;
    // Procedural views stay valid only until a later cell() call evicts that page.
    Cell cell(uint64_t row, uint32_t col);
    LoadState load_state() const;
    StrView status_message() const;

    void reset();
    void release();
    size_t resident_bytes() const;

private:
    StoreMode mode_ = StoreMode::Empty;
    uint32_t columns_ = 0;
    uint64_t appended_rows_ = 0;
    std::atomic<uint32_t> generation_{0};
    std::atomic<bool> schema_ready_{false};
    std::atomic<uint64_t> published_rows_{0};
    std::atomic<uint8_t> load_state_{static_cast<uint8_t>(LoadState::Idle)};

    Arena meta_;
    Arena cells_;
    Arena heap_;
    ColumnInfo* column_info_ = nullptr;
    StrView message_ = {nullptr, 0};

    Arena proc_;
    uint64_t* proc_tags_ = nullptr;
    uint64_t* proc_masks_ = nullptr;
    CellSlice* proc_cells_ = nullptr;
    char* proc_bytes_ = nullptr;
    uint64_t proc_rows_ = 0;

    void fill_procedural_row(uint64_t row, uint32_t slot);
};

}  // namespace rova
