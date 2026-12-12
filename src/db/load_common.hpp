#pragma once

#include "core/table_store.hpp"
#include "core/text.h"

#include <cstring>

namespace rova::detail {

inline constexpr uint32_t kFirstBatchRows = 512;
inline constexpr uint64_t kPublishEveryRows = 2048;
inline constexpr uint64_t kCancelCheckEveryRows = 256;

inline StrView cstr_view(const char* s) { return {s, static_cast<uint32_t>(strlen(s))}; }

inline void copy_cstr(char* dst, size_t cap, const char* src) {
    size_t n = src != nullptr ? strlen(src) : 0;
    if (n >= cap) {
        n = cap - 1;
    }
    if (n > 0) {
        memcpy(dst, src, n);
    }
    dst[n] = '\0';
}

// Zeroes a buffer that held a password; the volatile stores cannot be dropped as dead writes.
inline void wipe(char* p, size_t n) {
    volatile char* v = p;
    while (n-- > 0) {
        *v++ = 0;
    }
}

// Upper case first word of a statement after whitespace, comments and opening parentheses.
inline void copy_statement_tag(StrView sql, char* out, size_t cap, bool hash_comments) {
    uint32_t i = 0;
    for (;;) {
        while (i < sql.len && (sql.ptr[i] == ' ' || sql.ptr[i] == '(' || (sql.ptr[i] >= '\t' && sql.ptr[i] <= '\r'))) {
            i++;
        }
        const bool line = (i + 1 < sql.len && sql.ptr[i] == '-' && sql.ptr[i + 1] == '-') ||
                          (hash_comments && i < sql.len && sql.ptr[i] == '#');
        if (line) {
            while (i < sql.len && sql.ptr[i] != '\n') {
                i++;
            }
            continue;
        }
        if (i + 1 < sql.len && sql.ptr[i] == '/' && sql.ptr[i + 1] == '*') {
            i += 2;
            while (i + 1 < sql.len && !(sql.ptr[i] == '*' && sql.ptr[i + 1] == '/')) {
                i++;
            }
            i = i + 2 <= sql.len ? i + 2 : sql.len;
            continue;
        }
        break;
    }
    size_t n = 0;
    while (i < sql.len && n + 1 < cap) {
        const char c = sql.ptr[i++];
        if (c >= 'a' && c <= 'z') {
            out[n++] = static_cast<char>(c - 'a' + 'A');
        } else if ((c >= 'A' && c <= 'Z') || c == '_') {
            out[n++] = c;
        } else {
            break;
        }
    }
    out[n] = '\0';
}

inline bool put_cell(TableStore* store, CellSlice* slot, CellKind kind, const char* p, size_t n) {
    if (kind == CellKind::Null) {
        *slot = make_cell(0, 0, CellKind::Null);
        return true;
    }
    if (n > kCellLengthMask) {
        n = kCellLengthMask;
    }
    uint32_t offset = 0;
    char* dst = store->alloc_bytes(static_cast<uint32_t>(n), &offset);
    if (dst == nullptr) {
        return false;
    }
    if (n > 0) {
        memcpy(dst, p, n);
    }
    *slot = make_cell(offset, static_cast<uint32_t>(n), kind);
    return true;
}

inline uint32_t cell_display_width(CellKind kind, const char* p, size_t n) {
    switch (kind) {
        case CellKind::Null:
            return 4;
        case CellKind::Text:
            return rova_utf8_display_width(p, static_cast<uint32_t>(n > kCellLengthMask ? kCellLengthMask : n),
                                           kMaxColumnChars);
        case CellKind::Blob:
            return 2 + 2 * static_cast<uint32_t>(n < 16 ? n : 16) + 1;
        default:
            return n > kMaxColumnChars ? kMaxColumnChars : static_cast<uint32_t>(n);
    }
}

struct SchemaProbe {
    uint16_t width[kMaxColumns];
    CellKind kind[kMaxColumns];

    void init(uint32_t columns) {
        for (uint32_t i = 0; i < columns; i++) {
            width[i] = 0;
            kind[i] = CellKind::Null;
        }
    }

    void note(uint32_t col, CellKind k, const char* p, size_t n) {
        const uint32_t w = cell_display_width(k, p, n);
        if (w > width[col]) {
            width[col] = static_cast<uint16_t>(w);
        }
        if (kind[col] == CellKind::Null && k != CellKind::Null) {
            kind[col] = k;
        }
    }

    bool apply(TableStore* store, uint32_t col, StrView name) const {
        uint32_t w = rova_utf8_display_width(name.ptr, name.len, kMaxColumnChars);
        if (width[col] > w) {
            w = width[col];
        }
        const CellKind k = kind[col] == CellKind::Null ? CellKind::Text : kind[col];
        return store->set_column(col, name, k, static_cast<uint16_t>(w));
    }
};

}  // namespace rova::detail
