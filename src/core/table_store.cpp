#include "core/table_store.hpp"

#include "core/text.h"

#include <cstring>

namespace rova {

namespace {

constexpr size_t kMetaReserveBytes = size_t(4) << 20;
constexpr size_t kProceduralRowBytes = 320;
constexpr size_t kProceduralCacheReserveBytes = size_t(4) << 20;
constexpr size_t kMessageMax = 1023;
constexpr size_t kColumnNameMax = 255;
constexpr uint64_t kEmptyTag = UINT64_MAX;

ColumnInfo g_procedural_columns[kProceduralColumns] = {
    {{"id", 2}, CellKind::Integer, ColumnAlign::Right, 9},
    {{"uuid", 4}, CellKind::Text, ColumnAlign::Left, 36},
    {{"full_name", 9}, CellKind::Text, ColumnAlign::Left, 22},
    {{"email", 5}, CellKind::Text, ColumnAlign::Left, 34},
    {{"amount", 6}, CellKind::Real, ColumnAlign::Right, 12},
    {{"created_at", 10}, CellKind::Text, ColumnAlign::Left, 19},
    {{"status", 6}, CellKind::Text, ColumnAlign::Left, 9},
    {{"city", 4}, CellKind::Text, ColumnAlign::Left, 14},
};

const ColumnInfo kEmptyColumn = {{nullptr, 0}, CellKind::Text, ColumnAlign::Left, kMinColumnChars};

constexpr const char* kFirstNames[32] = {
    "Alice", "Bruno", "Chloe", "Dmitri", "Elena", "Farid", "Greta", "Hassan",
    "Ingrid", "Jamal", "Katja", "Liam", "Mina", "Nikolai", "Olga", "Pedro",
    "Quinn", "Rosa", "Sven", "Tariq", "Uma", "Viktor", "Wanda", "Xavier",
    "Yusuf", "Zoe", "Aiden", "Bianca", "Carlos", "Dana", "Emil", "Fiona",
};
constexpr const char* kLastNames[32] = {
    "Anderson", "Bauer", "Carter", "Dubois", "Evans", "Fischer", "Garcia", "Hughes",
    "Ivanov", "Jensen", "Kowalski", "Larsen", "Martin", "Nguyen", "Olsen", "Petrov",
    "Quintero", "Rossi", "Schmidt", "Tanaka", "Ueda", "Vargas", "Weber", "Xu",
    "Yilmaz", "Zimmer", "Abbott", "Berg", "Costa", "Duarte", "Ekstrom", "Foster",
};
constexpr const char* kDomains[8] = {
    "example.com", "mail.test", "corp.example", "inbox.dev",
    "post.example", "fastmail.test", "hosting.example", "demo.org",
};
constexpr const char* kStatuses[5] = {"active", "pending", "trial", "suspended", "archived"};
constexpr const char* kCities[24] = {
    "Zürich", "São Paulo", "Kraków", "Malmö", "Hà Nội", "Москва",
    "Αθήνα", "東京", "서울", "Reykjavík", "İstanbul", "Montréal",
    "Berlin", "Paris", "Lisbon", "Oslo", "Austin", "Toronto",
    "Sydney", "Cape Town", "Lima", "Dublin", "Prague", "Vienna",
};

uint64_t splitmix64(uint64_t x) {
    uint64_t z = x + 0x9E3779B97F4A7C15ull;
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBull;
    return z ^ (z >> 31);
}

uint64_t cell_hash(uint64_t row, uint32_t salt) { return splitmix64(row * 8 + salt); }

struct RowWriter {
    char* base;
    size_t pos;
    size_t cap;

    char* begin() { return base + pos; }
    void put(const char* s, size_t n) {
        if (n > cap - pos) {
            n = cap - pos;
        }
        memcpy(base + pos, s, n);
        pos += n;
    }
    void put(const char* s) { put(s, strlen(s)); }
    void put_lower(const char* s) {
        for (; *s != '\0' && pos < cap; s++) {
            const char c = *s;
            base[pos++] = (c >= 'A' && c <= 'Z') ? static_cast<char>(c + 32) : c;
        }
    }
    void put_u64(uint64_t v, uint32_t min_digits = 1) {
        char tmp[20];
        uint32_t n = 0;
        do {
            tmp[n++] = static_cast<char>('0' + v % 10);
            v /= 10;
        } while (v != 0);
        while (n < min_digits) {
            tmp[n++] = '0';
        }
        while (n > 0 && pos < cap) {
            base[pos++] = tmp[--n];
        }
    }
};

void civil_from_days(int64_t z, int64_t* y, uint32_t* m, uint32_t* d) {
    z += 719468;
    const int64_t era = (z >= 0 ? z : z - 146096) / 146097;
    const uint32_t doe = static_cast<uint32_t>(z - era * 146097);
    const uint32_t yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const int64_t yr = static_cast<int64_t>(yoe) + era * 400;
    const uint32_t doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const uint32_t mp = (5 * doy + 2) / 153;
    *d = doy - (153 * mp + 2) / 5 + 1;
    *m = mp < 10 ? mp + 3 : mp - 9;
    *y = yr + (*m <= 2 ? 1 : 0);
}

constexpr int64_t kEpoch2015Days = 16436;

}  // namespace

TableStore::~TableStore() { release(); }

uint32_t TableStore::generation() const { return generation_.load(std::memory_order_acquire); }
bool TableStore::schema_ready() const { return schema_ready_.load(std::memory_order_acquire); }
uint64_t TableStore::row_count() const { return published_rows_.load(std::memory_order_acquire); }
uint64_t TableStore::rows_appended() const { return appended_rows_; }
LoadState TableStore::load_state() const {
    return static_cast<LoadState>(load_state_.load(std::memory_order_acquire));
}

StrView TableStore::status_message() const {
    const LoadState st = load_state();
    if (st == LoadState::Idle || st == LoadState::Loading) {
        return {nullptr, 0};
    }
    return message_;
}

const ColumnInfo& TableStore::column(uint32_t col) const {
    if (column_info_ == nullptr || col >= columns_) {
        return kEmptyColumn;
    }
    return column_info_[col];
}

bool TableStore::init_procedural(uint64_t rows) {
    reset();
    if (!proc_.valid() && !proc_.reserve(kProceduralCacheReserveBytes)) {
        return false;
    }
    const size_t slots = kProceduralCacheSlots;
    proc_tags_ = proc_.alloc_array<uint64_t>(slots);
    proc_masks_ = proc_.alloc_array<uint64_t>(slots);
    proc_cells_ = proc_.alloc_array<CellSlice>(slots * kProceduralPageRows * kProceduralColumns);
    proc_bytes_ = static_cast<char*>(proc_.alloc(slots * kProceduralPageRows * kProceduralRowBytes, 64));
    if (!proc_tags_ || !proc_masks_ || !proc_cells_ || !proc_bytes_) {
        proc_.purge();
        proc_tags_ = proc_masks_ = nullptr;
        proc_cells_ = nullptr;
        proc_bytes_ = nullptr;
        return false;
    }
    for (size_t i = 0; i < slots; i++) {
        proc_tags_[i] = kEmptyTag;
        proc_masks_[i] = 0;
    }
    proc_rows_ = rows;
    mode_ = StoreMode::Procedural;
    columns_ = kProceduralColumns;
    column_info_ = g_procedural_columns;
    appended_rows_ = rows;
    published_rows_.store(rows, std::memory_order_release);
    load_state_.store(static_cast<uint8_t>(LoadState::Done), std::memory_order_release);
    generation_.fetch_add(1, std::memory_order_release);
    schema_ready_.store(true, std::memory_order_release);
    return true;
}

void TableStore::fill_procedural_row(uint64_t row, uint32_t slot) {
    const uint32_t in_page = static_cast<uint32_t>(row % kProceduralPageRows);
    char* region = proc_bytes_ + (static_cast<size_t>(slot) * kProceduralPageRows + in_page) * kProceduralRowBytes;
    CellSlice* out = proc_cells_ + (static_cast<size_t>(slot) * kProceduralPageRows + in_page) * kProceduralColumns;
    RowWriter w{region, 0, kProceduralRowBytes};
    auto end_col = [&](uint32_t col, size_t start) {
        out[col] = {static_cast<uint32_t>(start), static_cast<uint32_t>(w.pos - start)};
    };

    size_t start = w.pos;
    w.put_u64(row + 1);
    end_col(0, start);

    start = w.pos;
    {
        uint64_t a = cell_hash(row, 1);
        uint64_t b = cell_hash(row, 2);
        char hex[32];
        static constexpr char kHex[] = "0123456789abcdef";
        for (int i = 0; i < 16; i++) {
            hex[i] = kHex[(a >> (60 - 4 * i)) & 0xF];
            hex[16 + i] = kHex[(b >> (60 - 4 * i)) & 0xF];
        }
        hex[12] = '4';
        hex[16] = kHex[8 + (b >> 60 & 3)];
        w.put(hex, 8);
        w.put("-", 1);
        w.put(hex + 8, 4);
        w.put("-", 1);
        w.put(hex + 12, 4);
        w.put("-", 1);
        w.put(hex + 16, 4);
        w.put("-", 1);
        w.put(hex + 20, 12);
    }
    end_col(1, start);

    const uint64_t hn = cell_hash(row, 3);
    const char* first = kFirstNames[hn & 31];
    const char* last = kLastNames[(hn >> 8) & 31];
    start = w.pos;
    w.put(first);
    w.put(" ", 1);
    w.put(last);
    end_col(2, start);

    start = w.pos;
    w.put_lower(first);
    w.put(".", 1);
    w.put_lower(last);
    w.put_u64(row % 97);
    w.put("@", 1);
    w.put(kDomains[(hn >> 16) & 7]);
    end_col(3, start);

    start = w.pos;
    {
        const uint64_t cents = cell_hash(row, 4) % 100000000ull;
        w.put_u64(cents / 100);
        w.put(".", 1);
        w.put_u64(cents % 100, 2);
    }
    end_col(4, start);

    start = w.pos;
    {
        const uint64_t secs = row * 31 + cell_hash(row, 5) % 29;
        int64_t y;
        uint32_t mo, d;
        civil_from_days(kEpoch2015Days + static_cast<int64_t>(secs / 86400), &y, &mo, &d);
        const uint32_t sod = static_cast<uint32_t>(secs % 86400);
        w.put_u64(static_cast<uint64_t>(y), 4);
        w.put("-", 1);
        w.put_u64(mo, 2);
        w.put("-", 1);
        w.put_u64(d, 2);
        w.put(" ", 1);
        w.put_u64(sod / 3600, 2);
        w.put(":", 1);
        w.put_u64(sod / 60 % 60, 2);
        w.put(":", 1);
        w.put_u64(sod % 60, 2);
    }
    end_col(5, start);

    start = w.pos;
    w.put(kStatuses[cell_hash(row, 6) % 5]);
    end_col(6, start);

    start = w.pos;
    w.put(kCities[cell_hash(row, 7) % 24]);
    end_col(7, start);
}

Cell TableStore::cell(uint64_t row, uint32_t col) {
    if (mode_ == StoreMode::Procedural) {
        if (row >= proc_rows_ || col >= kProceduralColumns) {
            return {{nullptr, 0}, CellKind::Text};
        }
        const uint64_t page = row / kProceduralPageRows;
        const uint32_t slot = static_cast<uint32_t>(page % kProceduralCacheSlots);
        if (proc_tags_[slot] != page) {
            proc_tags_[slot] = page;
            proc_masks_[slot] = 0;
        }
        const uint32_t in_page = static_cast<uint32_t>(row % kProceduralPageRows);
        const uint64_t bit = uint64_t(1) << in_page;
        if ((proc_masks_[slot] & bit) == 0) {
            fill_procedural_row(row, slot);
            proc_masks_[slot] |= bit;
        }
        const size_t row_index = static_cast<size_t>(slot) * kProceduralPageRows + in_page;
        const CellSlice cs = proc_cells_[row_index * kProceduralColumns + col];
        return {{proc_bytes_ + row_index * kProceduralRowBytes + cs.offset, cs.len},
                g_procedural_columns[col].kind};
    }
    if (mode_ != StoreMode::Materialized || col >= columns_ ||
        row >= published_rows_.load(std::memory_order_acquire)) {
        return {{nullptr, 0}, CellKind::Text};
    }
    const CellSlice cs = reinterpret_cast<const CellSlice*>(cells_.base())[row * columns_ + col];
    const CellKind kind = cell_kind(cs);
    if (kind == CellKind::Null) {
        return {{nullptr, 0}, CellKind::Null};
    }
    return {{reinterpret_cast<const char*>(heap_.base()) + cs.offset, cell_length(cs)}, kind};
}

bool TableStore::begin_materialized(uint32_t columns) {
    if (columns > kMaxColumns) {
        return false;
    }
    if (!meta_.valid() && !meta_.reserve(kMetaReserveBytes)) {
        return false;
    }
    if (!cells_.valid() && !cells_.reserve(kCellsReserveBytes)) {
        return false;
    }
    if (!heap_.valid() && !heap_.reserve(kHeapReserveBytes)) {
        return false;
    }
    ColumnInfo* info = meta_.alloc_array<ColumnInfo>(columns);
    if (info == nullptr) {
        return false;
    }
    for (uint32_t i = 0; i < columns; i++) {
        info[i] = kEmptyColumn;
    }
    column_info_ = info;
    columns_ = columns;
    appended_rows_ = 0;
    message_ = {nullptr, 0};
    published_rows_.store(0, std::memory_order_release);
    schema_ready_.store(false, std::memory_order_release);
    load_state_.store(static_cast<uint8_t>(LoadState::Loading), std::memory_order_release);
    mode_ = StoreMode::Materialized;
    return true;
}

bool TableStore::set_column(uint32_t col, StrView name, CellKind kind, uint16_t width_chars) {
    if (mode_ != StoreMode::Materialized || col >= columns_) {
        return false;
    }
    uint32_t len = name.len > kColumnNameMax ? kColumnNameMax : name.len;
    char* copy = static_cast<char*>(meta_.alloc(len + 1, 1));
    if (copy == nullptr) {
        return false;
    }
    if (len > 0) {
        memcpy(copy, name.ptr, len);
    }
    copy[len] = '\0';
    uint16_t w = width_chars;
    if (w < kMinColumnChars) {
        w = kMinColumnChars;
    }
    if (w > kMaxColumnChars) {
        w = kMaxColumnChars;
    }
    column_info_[col] = {{copy, len},
                         kind,
                         (kind == CellKind::Integer || kind == CellKind::Real) ? ColumnAlign::Right : ColumnAlign::Left,
                         w};
    return true;
}

CellSlice* TableStore::append_row() {
    if (columns_ == 0) {
        return nullptr;
    }
    CellSlice* row = cells_.alloc_array<CellSlice>(columns_);
    if (row == nullptr) {
        return nullptr;
    }
    appended_rows_++;
    return row;
}

char* TableStore::alloc_bytes(uint32_t len, uint32_t* out_offset) {
    if (len > kCellLengthMask) {
        return nullptr;
    }
    void* p = heap_.alloc(len, 1);
    if (p == nullptr) {
        return nullptr;
    }
    *out_offset = static_cast<uint32_t>(static_cast<uint8_t*>(p) - heap_.base());
    return static_cast<char*>(p);
}

void TableStore::publish_schema() { schema_ready_.store(true, std::memory_order_release); }

void TableStore::publish_rows() { published_rows_.store(appended_rows_, std::memory_order_release); }

void TableStore::finish(LoadState state, StrView message) {
    uint32_t len = message.len > kMessageMax ? kMessageMax : message.len;
    if (!meta_.valid()) {
        meta_.reserve(kMetaReserveBytes);
    }
    char* copy = meta_.valid() ? static_cast<char*>(meta_.alloc(len + 1, 1)) : nullptr;
    if (copy != nullptr) {
        if (len > 0) {
            memcpy(copy, message.ptr, len);
        }
        copy[len] = '\0';
        message_ = {copy, len};
    } else {
        message_ = {nullptr, 0};
    }
    publish_rows();
    load_state_.store(static_cast<uint8_t>(state), std::memory_order_release);
}

void TableStore::reset() {
    meta_.purge();
    cells_.purge();
    heap_.purge();
    proc_.purge();
    proc_tags_ = proc_masks_ = nullptr;
    proc_cells_ = nullptr;
    proc_bytes_ = nullptr;
    proc_rows_ = 0;
    column_info_ = nullptr;
    columns_ = 0;
    appended_rows_ = 0;
    message_ = {nullptr, 0};
    mode_ = StoreMode::Empty;
    published_rows_.store(0, std::memory_order_release);
    load_state_.store(static_cast<uint8_t>(LoadState::Idle), std::memory_order_release);
    schema_ready_.store(false, std::memory_order_release);
    generation_.fetch_add(1, std::memory_order_release);
}

void TableStore::release() {
    reset();
    meta_.release();
    cells_.release();
    heap_.release();
    proc_.release();
}

size_t TableStore::resident_bytes() const {
    return page_round_up(meta_.high_water()) + page_round_up(cells_.high_water()) +
           page_round_up(heap_.high_water()) + page_round_up(proc_.high_water());
}

}  // namespace rova
