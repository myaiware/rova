#include "core/table_design.hpp"

#include <cstring>

namespace rova {

namespace {

constexpr StrView kEmpty = {"", 0};

}  // namespace

bool TableDesign::reset(StrView id_type, bool auto_increment) {
    if (!columns_arena_.valid() &&
        !columns_arena_.reserve(page_round_up(sizeof(DesignColumn) * kMaxDesignColumns))) {
        return false;
    }
    if (!bytes_.valid() && !bytes_.reserve(kDesignBytesReserve)) {
        return false;
    }
    columns_arena_.reset();
    bytes_.reset();
    columns_ = columns_arena_.alloc_array<DesignColumn>(kMaxDesignColumns);
    count_ = 0;
    name_ = kEmpty;
    refusal_ = DesignRefusal::None;
    ++revision_;
    if (columns_ == nullptr || !insert_column(0, id_type) || !set_text(0, DesignText::Name, StrView{"id", 2})) {
        columns_ = nullptr;
        count_ = 0;
        return false;
    }
    columns_[0].key = 1;
    columns_[0].not_null = true;
    columns_[0].auto_increment = auto_increment;
    return true;
}

void TableDesign::release() {
    columns_arena_.release();
    bytes_.release();
    columns_ = nullptr;
    count_ = 0;
    name_ = kEmpty;
    refusal_ = DesignRefusal::None;
    ++revision_;
}

bool TableDesign::copy(StrView text, StrView* out) {
    refusal_ = DesignRefusal::None;
    if (text.len > 0 && memchr(text.ptr, '\0', text.len) != nullptr) {
        refusal_ = DesignRefusal::NulByte;
        return false;
    }
    if (text.len == 0) {
        *out = kEmpty;
        return true;
    }
    char* bytes = static_cast<char*>(bytes_.alloc(static_cast<size_t>(text.len) + 1, 1));
    if (bytes == nullptr) {
        refusal_ = DesignRefusal::Full;
        return false;
    }
    memcpy(bytes, text.ptr, text.len);
    bytes[text.len] = '\0';
    *out = StrView{bytes, text.len};
    return true;
}

bool TableDesign::set_name(StrView name) {
    if (!ready() || !copy(name, &name_)) {
        return false;
    }
    ++revision_;
    return true;
}

bool TableDesign::set_text(uint32_t col, DesignText field, StrView text) {
    if (col >= count_) {
        return false;
    }
    DesignColumn& c = columns_[col];
    StrView* target = field == DesignText::Name    ? &c.name
                      : field == DesignText::Type  ? &c.type
                      : field == DesignText::Default ? &c.default_sql
                                                     : &c.comment;
    if (!copy(text, target)) {
        return false;
    }
    ++revision_;
    return true;
}

void TableDesign::toggle_not_null(uint32_t col) {
    if (col < count_) {
        columns_[col].not_null = !columns_[col].not_null;
        ++revision_;
    }
}

void TableDesign::toggle_key(uint32_t col) {
    if (col >= count_) {
        return;
    }
    DesignColumn& c = columns_[col];
    if (c.key == 0) {
        c.key = key_count() + 1;
        c.not_null = true;
    } else {
        const uint32_t removed = c.key;
        for (uint32_t i = 0; i < count_; ++i) {
            if (columns_[i].key > removed) {
                --columns_[i].key;
            }
        }
        c.key = 0;
    }
    ++revision_;
}

void TableDesign::toggle_auto_increment(uint32_t col) {
    if (col >= count_) {
        return;
    }
    DesignColumn& c = columns_[col];
    c.auto_increment = !c.auto_increment;
    if (c.auto_increment) {
        c.not_null = true;
    }
    ++revision_;
}

bool TableDesign::insert_column(uint32_t at, StrView type) {
    if (!ready() || count_ == kMaxDesignColumns || at > count_) {
        return false;
    }
    StrView typed = kEmpty;
    if (!copy(type, &typed)) {
        return false;
    }
    memmove(columns_ + at + 1, columns_ + at, sizeof(DesignColumn) * (count_ - at));
    columns_[at] = DesignColumn{kEmpty, typed, kEmpty, kEmpty, 0, false, false};
    ++count_;
    ++revision_;
    return true;
}

bool TableDesign::remove_column(uint32_t at) {
    if (at >= count_) {
        return false;
    }
    if (columns_[at].key != 0) {
        toggle_key(at);
    }
    memmove(columns_ + at, columns_ + at + 1, sizeof(DesignColumn) * (count_ - at - 1));
    --count_;
    ++revision_;
    return true;
}

bool TableDesign::move_column(uint32_t from, uint32_t to) {
    if (from >= count_ || to >= count_) {
        return false;
    }
    if (from == to) {
        return true;
    }
    const DesignColumn moved = columns_[from];
    if (from < to) {
        memmove(columns_ + from, columns_ + from + 1, sizeof(DesignColumn) * (to - from));
    } else {
        memmove(columns_ + to + 1, columns_ + to, sizeof(DesignColumn) * (from - to));
    }
    columns_[to] = moved;
    ++revision_;
    return true;
}

uint32_t TableDesign::key_count() const {
    uint32_t n = 0;
    for (uint32_t i = 0; i < count_; ++i) {
        n += columns_[i].key != 0 ? 1 : 0;
    }
    return n;
}

uint32_t TableDesign::key_column(uint32_t position) const {
    for (uint32_t i = 0; position > 0 && i < count_; ++i) {
        if (columns_[i].key == position) {
            return i;
        }
    }
    return count_;
}

}  // namespace rova
