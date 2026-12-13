#include "db/row_format.hpp"

#include <cstring>

namespace rova {

namespace {

// Counts on the first pass and writes on the second, so out is reserved once at the exact size.
struct Writer {
    char* data = nullptr;
    size_t len = 0;

    void put(char c) {
        if (data != nullptr) {
            data[len] = c;
        }
        ++len;
    }
    void put(const char* s, size_t n) {
        if (data != nullptr && n > 0) {
            memcpy(data + len, s, n);
        }
        len += n;
    }
};

constexpr char kHex[] = "0123456789abcdef";

void put_hex(Writer& w, StrView bytes) {
    for (uint32_t i = 0; i < bytes.len; ++i) {
        const uint8_t b = static_cast<uint8_t>(bytes.ptr[i]);
        w.put(kHex[b >> 4]);
        w.put(kHex[b & 15]);
    }
}

void put_shown(Writer& w, const Cell& cell) {
    if (cell.kind == CellKind::Null) {
        return;
    }
    if (cell.kind == CellKind::Blob) {
        w.put("0x", 2);
        put_hex(w, cell.text);
        return;
    }
    w.put(cell.text.ptr, cell.text.len);
}

void put_tsv_field(Writer& w, const Cell& cell) {
    bool quote = false;
    for (uint32_t i = 0; cell.kind == CellKind::Text && i < cell.text.len && !quote; ++i) {
        const char c = cell.text.ptr[i];
        quote = c == '\t' || c == '\n' || c == '\r' || c == '"';
    }
    if (!quote) {
        put_shown(w, cell);
        return;
    }
    w.put('"');
    for (uint32_t i = 0; i < cell.text.len; ++i) {
        if (cell.text.ptr[i] == '"') {
            w.put('"');
        }
        w.put(cell.text.ptr[i]);
    }
    w.put('"');
}

bool is_digit(char c) { return c >= '0' && c <= '9'; }

// Values such as NaN or Infinity of a float column are not literals, so they go in quotes like text.
bool numeric_literal(StrView t) {
    uint32_t i = 0;
    uint32_t digits = 0;
    if (i < t.len && (t.ptr[i] == '+' || t.ptr[i] == '-')) {
        ++i;
    }
    for (; i < t.len && is_digit(t.ptr[i]); ++i) {
        ++digits;
    }
    if (i < t.len && t.ptr[i] == '.') {
        for (++i; i < t.len && is_digit(t.ptr[i]); ++i) {
            ++digits;
        }
    }
    if (digits == 0) {
        return false;
    }
    if (i < t.len && (t.ptr[i] == 'e' || t.ptr[i] == 'E')) {
        ++i;
        if (i < t.len && (t.ptr[i] == '+' || t.ptr[i] == '-')) {
            ++i;
        }
        const uint32_t exponent = i;
        while (i < t.len && is_digit(t.ptr[i])) {
            ++i;
        }
        if (i == exponent) {
            return false;
        }
    }
    return i == t.len;
}

// A typed value keeps the number kind of its column only when it reads as a number.
Cell shown_cell(TableStore& store, const EditSet* edits, uint64_t row, uint32_t col) {
    const PendingEdit* e = edits != nullptr ? edits->find(row, col) : nullptr;
    if (e == nullptr) {
        return store.cell(row, col);
    }
    const StrView value{e->value, e->len};
    if (e->kind == CellKind::Null) {
        return Cell{StrView{"", 0}, CellKind::Null};
    }
    const CellKind column = store.column(col).kind;
    const bool number = (column == CellKind::Integer || column == CellKind::Real) && numeric_literal(value);
    return Cell{value, number ? column : CellKind::Text};
}

void put_literal(Writer& w, SqlDialect dialect, const Cell& cell) {
    if (cell.kind == CellKind::Null) {
        w.put("NULL", 4);
        return;
    }
    if (cell.kind == CellKind::Blob) {
        // PostgreSQL reads '\x...' as bytea hex input.
        w.put(dialect == SqlDialect::Postgres ? "'\\x" : "X'", dialect == SqlDialect::Postgres ? 3 : 2);
        put_hex(w, cell.text);
        w.put('\'');
        return;
    }
    if ((cell.kind == CellKind::Integer || cell.kind == CellKind::Real) && numeric_literal(cell.text)) {
        w.put(cell.text.ptr, cell.text.len);
        return;
    }
    if (dialect == SqlDialect::Sqlite && cell.text.len > 0 && memchr(cell.text.ptr, '\0', cell.text.len) != nullptr) {
        // A pasted NUL would end the statement text, so these bytes go in as a blob cast to text.
        w.put("CAST(X'", 7);
        put_hex(w, cell.text);
        w.put("' AS TEXT)", 10);
        return;
    }
    w.put('\'');
    for (uint32_t i = 0; i < cell.text.len; ++i) {
        const char c = cell.text.ptr[i];
        if (dialect == SqlDialect::Mysql && c == '\0') {
            w.put("\\0", 2);
            continue;
        }
        if (c == '\'' || (dialect == SqlDialect::Mysql && c == '\\')) {
            w.put(c);
        }
        w.put(c);
    }
    w.put('\'');
}

// quote_identifier() without its buffer, so a name of any length fits.
bool put_identifier(Writer& w, SqlDialect dialect, StrView name) {
    const char quote = dialect == SqlDialect::Mysql ? '`' : '"';
    w.put(quote);
    for (uint32_t i = 0; i < name.len; ++i) {
        const char c = name.ptr[i];
        if (c == '\0') {
            return false;
        }
        if (c == quote) {
            w.put(quote);
        }
        w.put(c);
    }
    w.put(quote);
    return true;
}

template <class Fill>
bool emit(Arena& out, StrView* text, Fill fill) {
    Writer count;
    if (!fill(count) || count.len >= UINT32_MAX) {
        return false;
    }
    out.release();
    if (!out.reserve(page_round_up(count.len + 1))) {
        return false;
    }
    char* data = static_cast<char*>(out.alloc(count.len + 1, 1));
    if (data == nullptr) {
        return false;
    }
    Writer write{data, 0};
    fill(write);
    data[write.len] = '\0';
    *text = StrView{data, static_cast<uint32_t>(write.len)};
    return true;
}

}  // namespace

bool copy_cell_text(TableStore& store, uint64_t row, uint32_t col, Arena& out, StrView* text, const EditSet* edits) {
    if (row >= store.row_count() || col >= store.column_count()) {
        return false;
    }
    return emit(out, text, [&](Writer& w) {
        put_shown(w, shown_cell(store, edits, row, col));
        return true;
    });
}

bool copy_row_tsv(TableStore& store, uint64_t row, Arena& out, StrView* text, const EditSet* edits) {
    if (row >= store.row_count() || store.column_count() == 0) {
        return false;
    }
    return emit(out, text, [&](Writer& w) {
        for (uint32_t c = 0; c < store.column_count(); ++c) {
            if (c > 0) {
                w.put('\t');
            }
            put_tsv_field(w, shown_cell(store, edits, row, c));
        }
        return true;
    });
}

bool copy_row_insert(SqlDialect dialect, TableStore& store, uint64_t row, StrView schema, StrView table, Arena& out,
                     StrView* text, const EditSet* edits) {
    if (row >= store.row_count() || store.column_count() == 0) {
        return false;
    }
    return emit(out, text, [&](Writer& w) {
        w.put("INSERT INTO ", 12);
        if (schema.len > 0) {
            if (!put_identifier(w, dialect, schema)) {
                return false;
            }
            w.put('.');
        }
        if (!put_identifier(w, dialect, table)) {
            return false;
        }
        w.put(" (", 2);
        for (uint32_t c = 0; c < store.column_count(); ++c) {
            if (c > 0) {
                w.put(", ", 2);
            }
            if (!put_identifier(w, dialect, store.column(c).name)) {
                return false;
            }
        }
        w.put(") VALUES (", 10);
        for (uint32_t c = 0; c < store.column_count(); ++c) {
            if (c > 0) {
                w.put(", ", 2);
            }
            put_literal(w, dialect, shown_cell(store, edits, row, c));
        }
        w.put(");", 2);
        return true;
    });
}

}  // namespace rova
