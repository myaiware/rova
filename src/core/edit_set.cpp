#include "core/edit_set.hpp"

#include <cstring>

namespace rova {

EditSet::~EditSet() {
    entries_arena_.release();
    bytes_.release();
}

bool EditSet::ensure_reserved() {
    if (entries_ != nullptr) {
        return true;
    }
    if (!entries_arena_.valid() && !entries_arena_.reserve(page_round_up(kMaxPendingEdits * sizeof(PendingEdit)))) {
        return false;
    }
    if (!bytes_.valid() && !bytes_.reserve(kEditBytesReserve)) {
        return false;
    }
    entries_ = entries_arena_.alloc_array<PendingEdit>(kMaxPendingEdits);
    return entries_ != nullptr;
}

// Index of the cell, or of the first edit after it.
uint32_t EditSet::position(uint64_t row, uint32_t col) const {
    uint32_t lo = 0;
    uint32_t hi = count_;
    while (lo < hi) {
        const uint32_t mid = lo + (hi - lo) / 2;
        const PendingEdit& e = entries_[mid];
        if (e.row < row || (e.row == row && e.col < col)) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return lo;
}

bool EditSet::set(uint64_t row, uint32_t col, StrView value, bool null) {
    refusal_ = EditRefusal::None;
    const uint32_t len = null ? 0 : value.len;
    if (!null && len > 0 && memchr(value.ptr, '\0', len) != nullptr) {
        refusal_ = EditRefusal::NulByte;
        return false;
    }
    if (!ensure_reserved()) {
        refusal_ = EditRefusal::Full;
        return false;
    }
    const uint32_t at = position(row, col);
    const bool replace = at < count_ && entries_[at].row == row && entries_[at].col == col;
    if (!replace && count_ == kMaxPendingEdits) {
        refusal_ = EditRefusal::Full;
        return false;
    }
    char* bytes = static_cast<char*>(bytes_.alloc(size_t(len) + 1, 1));
    if (bytes == nullptr) {
        refusal_ = EditRefusal::Full;
        return false;
    }
    if (len > 0) {
        memcpy(bytes, value.ptr, len);
    }
    bytes[len] = '\0';
    if (!replace) {
        memmove(entries_ + at + 1, entries_ + at, size_t(count_ - at) * sizeof(PendingEdit));
        ++count_;
    }
    entries_[at] = {row, bytes, len, col, null ? CellKind::Null : CellKind::Text};
    return true;
}

bool EditSet::remove(uint64_t row, uint32_t col) {
    const uint32_t at = position(row, col);
    if (at >= count_ || entries_[at].row != row || entries_[at].col != col) {
        return false;
    }
    memmove(entries_ + at, entries_ + at + 1, size_t(count_ - at - 1) * sizeof(PendingEdit));
    --count_;
    return true;
}

const PendingEdit* EditSet::find(uint64_t row, uint32_t col) const {
    const uint32_t at = position(row, col);
    if (at >= count_ || entries_[at].row != row || entries_[at].col != col) {
        return nullptr;
    }
    return &entries_[at];
}

uint32_t EditSet::lower_bound(uint64_t row) const { return position(row, 0); }

uint32_t EditSet::row_count() const {
    uint32_t rows = 0;
    for (uint32_t i = 0; i < count_; ++i) {
        rows += (i == 0 || entries_[i].row != entries_[i - 1].row) ? 1 : 0;
    }
    return rows;
}

void EditSet::clear(bool purge) {
    count_ = 0;
    refusal_ = EditRefusal::None;
    if (purge) {
        entries_arena_.purge();
        bytes_.purge();
        entries_ = nullptr;
    } else {
        bytes_.reset();
    }
}

}  // namespace rova
