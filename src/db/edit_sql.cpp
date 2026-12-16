#include "db/edit_sql.hpp"

#include <cstdio>
#include <cstring>

namespace rova {

namespace {

bool same_name(StrView a, StrView b) { return a.len == b.len && (a.len == 0 || memcmp(a.ptr, b.ptr, a.len) == 0); }

bool copy_name(StrView from, char* to, uint32_t* len) {
    if (from.len >= kEditNameCap) {
        return false;
    }
    if (from.len > 0) {
        memcpy(to, from.ptr, from.len);
    }
    to[from.len] = '\0';
    *len = from.len;
    return true;
}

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
    void put(const char* s) { put(s, strlen(s)); }
};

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

void put_placeholder(Writer& w, SqlDialect dialect, uint32_t n) {
    if (dialect == SqlDialect::Mysql) {
        w.put('\0');
        return;
    }
    char digits[16];
    const int len = snprintf(digits, sizeof digits, "%c%u", dialect == SqlDialect::Postgres ? '$' : '?', n);
    w.put(digits, static_cast<size_t>(len));
}

bool put_target(Writer& w, const EditTarget& target) {
    if (target.schema().len > 0 && target.dialect() != SqlDialect::Sqlite) {
        if (!put_identifier(w, target.dialect(), target.schema())) {
            return false;
        }
        w.put('.');
    }
    return put_identifier(w, target.dialect(), target.object());
}

}  // namespace

bool EditTarget::assign(SqlDialect dialect, const SchemaModel& model, uint32_t node) {
    clear();
    const uint32_t object = node < model.node_count() ? model.object_of(node) : kNoNode;
    if (object == kNoNode) {
        reason_ = "Not a table or view";
        return false;
    }
    const SchemaNode& obj = model.node(object);
    dialect_ = dialect;
    is_table_ = obj.kind == SchemaNodeKind::Table;
    const StrView schema = dialect == SqlDialect::Sqlite ? StrView{nullptr, 0} : model.schema_of(object);
    if (!copy_name(schema, schema_, &schema_len_) || !copy_name(obj.label, object_, &object_len_)) {
        reason_ = "The name is too long to edit";
        return false;
    }
    uint32_t positions[kMaxEditKeyColumns] = {};
    const uint32_t end = object + obj.subtree;
    for (uint32_t i = object + 1; i < end; ++i) {
        const SchemaNode& col = model.node(i);
        if (col.kind != SchemaNodeKind::Column || col.pk_position == 0) {
            continue;
        }
        if (key_count_ == kMaxEditKeyColumns || !copy_name(col.label, keys_[key_count_], &key_len_[key_count_])) {
            reason_ = "The primary key is too large to edit";
            key_count_ = 0;
            return false;
        }
        positions[key_count_++] = col.pk_position;
    }
    for (uint32_t i = 1; i < key_count_; ++i) {
        for (uint32_t j = i; j > 0 && positions[j - 1] > positions[j]; --j) {
            char tmp[kEditNameCap];
            memcpy(tmp, keys_[j], kEditNameCap);
            memcpy(keys_[j], keys_[j - 1], kEditNameCap);
            memcpy(keys_[j - 1], tmp, kEditNameCap);
            const uint32_t len = key_len_[j];
            key_len_[j] = key_len_[j - 1];
            key_len_[j - 1] = len;
            const uint32_t pos = positions[j];
            positions[j] = positions[j - 1];
            positions[j - 1] = pos;
        }
    }
    assigned_ = true;
    return true;
}

bool EditTarget::assign_table(SqlDialect dialect, StrView schema, StrView object, const StrView* keys,
                              uint32_t key_count) {
    clear();
    dialect_ = dialect;
    is_table_ = true;
    if (!copy_name(dialect == SqlDialect::Sqlite ? StrView{nullptr, 0} : schema, schema_, &schema_len_) ||
        !copy_name(object, object_, &object_len_)) {
        reason_ = "The name is too long to edit";
        return false;
    }
    if (key_count > kMaxEditKeyColumns) {
        reason_ = "The primary key is too large to edit";
        return false;
    }
    for (uint32_t k = 0; k < key_count; ++k) {
        if (!copy_name(keys[k], keys_[k], &key_len_[k])) {
            reason_ = "The primary key is too large to edit";
            return false;
        }
    }
    key_count_ = key_count;
    assigned_ = true;
    return true;
}

void EditTarget::clear() {
    assigned_ = false;
    bound_ = false;
    is_table_ = false;
    reason_ = "";
    schema_len_ = 0;
    object_len_ = 0;
    key_count_ = 0;
}

bool EditTarget::bind_result(const TableStore& result) {
    bound_ = false;
    if (!assigned_) {
        // A failed assign keeps its own reason.
        if (reason_[0] == '\0') {
            reason_ = "No table is open";
        }
        return false;
    }
    if (!is_table_) {
        reason_ = "A view cannot be edited";
        return false;
    }
    if (key_count_ == 0) {
        reason_ = "The table has no primary key";
        return false;
    }
    for (uint32_t k = 0; k < key_count_; ++k) {
        bool found = false;
        for (uint32_t c = 0; c < result.column_count(); ++c) {
            if (!same_name(result.column(c).name, key_name(k))) {
                continue;
            }
            if (found) {
                reason_ = "A primary key column appears twice in the result";
                return false;
            }
            found = true;
            key_col_[k] = c;
        }
        if (!found) {
            reason_ = "A primary key column is missing from the result";
            return false;
        }
    }
    reason_ = "";
    bound_ = true;
    return true;
}

bool EditTarget::column_editable(const TableStore& result, uint32_t col) {
    return col < result.column_count() && result.column(col).kind != CellKind::Blob;
}

bool build_edit_batch(const EditTarget& target, const EditSet& edits, TableStore& result, Arena& batch, EditBatch* out) {
    *out = EditBatch{};
    out->dialect = target.dialect();
    auto fail = [&](const char* why) {
        out->error = why;
        out->statements = nullptr;
        out->count = 0;
        return false;
    };
    if (!target.bound()) {
        return fail(target.assigned() ? "The result is not bound to the table" : "No table is open");
    }
    if (edits.count() == 0) {
        return fail("There are no edits");
    }
    const SqlDialect dialect = target.dialect();
    const uint32_t columns = result.column_count();
    const uint64_t rows = result.row_count();
    for (uint32_t k = 0; k < target.key_count(); ++k) {
        if (target.key_column(k) >= columns) {
            return fail("The result changed");
        }
    }
    for (uint32_t i = 0; i < edits.count(); ++i) {
        const PendingEdit& e = edits.edit(i);
        if (e.row >= rows || e.col >= columns) {
            return fail("An edit is outside the result");
        }
        if (!EditTarget::column_editable(result, e.col)) {
            return fail("A binary column cannot be edited");
        }
    }
    batch.reset();
    if (!batch.valid() && !batch.reserve(kEditBatchReserve)) {
        return fail("Cannot reserve memory");
    }
    auto* statements = batch.alloc_array<EditStatement>(edits.row_count());
    if (statements == nullptr) {
        return fail("The batch is too large");
    }
    uint32_t count = 0;
    for (uint32_t i = 0; i < edits.count();) {
        uint32_t j = i;
        while (j < edits.count() && edits.edit(j).row == edits.edit(i).row) {
            ++j;
        }
        const uint64_t row = edits.edit(i).row;
        const uint32_t sets = j - i;
        Cell keys[kMaxEditKeyColumns];
        uint32_t where_params = 0;
        for (uint32_t k = 0; k < target.key_count(); ++k) {
            keys[k] = result.cell(row, target.key_column(k));
            where_params += keys[k].kind == CellKind::Null ? 0 : 1;
        }
        auto* params = batch.alloc_array<EditParam>(sets + where_params);
        if (params == nullptr) {
            return fail("The batch is too large");
        }
        Writer w;
        char* text = nullptr;
        for (int pass = 0; pass < 2; ++pass) {
            w.len = 0;
            w.put("UPDATE ");
            if (!put_target(w, target)) {
                return fail("A name holds a NUL byte");
            }
            w.put(" SET ");
            uint32_t n = 0;
            for (uint32_t s = i; s < j; ++s) {
                if (s > i) {
                    w.put(", ");
                }
                if (!put_identifier(w, dialect, result.column(edits.edit(s).col).name)) {
                    return fail("A name holds a NUL byte");
                }
                w.put(" = ");
                put_placeholder(w, dialect, ++n);
            }
            w.put(" WHERE ");
            for (uint32_t k = 0; k < target.key_count(); ++k) {
                if (k > 0) {
                    w.put(" AND ");
                }
                if (!put_identifier(w, dialect, target.key_name(k))) {
                    return fail("A name holds a NUL byte");
                }
                if (keys[k].kind == CellKind::Null) {
                    w.put(" IS NULL");
                } else {
                    w.put(" = ");
                    put_placeholder(w, dialect, ++n);
                }
            }
            if (pass == 0) {
                text = static_cast<char*>(batch.alloc(w.len + 1, 1));
                if (text == nullptr) {
                    return fail("The batch is too large");
                }
                w.data = text;
            }
        }
        text[w.len] = '\0';
        uint32_t n = 0;
        for (uint32_t s = i; s < j; ++s) {
            const PendingEdit& e = edits.edit(s);
            params[n++] = {e.value, e.len, e.kind};
        }
        for (uint32_t k = 0; k < target.key_count(); ++k) {
            if (keys[k].kind == CellKind::Null) {
                continue;
            }
            char* copy = static_cast<char*>(batch.alloc(static_cast<size_t>(keys[k].text.len) + 1, 1));
            if (copy == nullptr) {
                return fail("The batch is too large");
            }
            if (keys[k].text.len > 0) {
                memcpy(copy, keys[k].text.ptr, keys[k].text.len);
            }
            copy[keys[k].text.len] = '\0';
            params[n++] = {copy, keys[k].text.len, keys[k].kind};
        }
        statements[count++] = {{text, static_cast<uint32_t>(w.len)}, params, n, row};
        i = j;
    }
    out->statements = statements;
    out->count = count;
    return true;
}

namespace detail {

namespace {

// A message cut by snprintf ends at a character boundary.
void end_at_character(char* message, int written, size_t cap) {
    if (written < 0 || static_cast<size_t>(written) < cap) {
        return;
    }
    size_t n = cap - 1;
    while (n > 0 && (static_cast<unsigned char>(message[n]) & 0xC0) == 0x80) {
        --n;
    }
    message[n] = '\0';
}

}  // namespace

void edit_note_error(EditResult* out, const EditBatch* batch, int32_t index, const char* text) {
    out->failed = index;
    size_t n = strlen(text);
    while (n > 0 && (text[n - 1] == '\n' || text[n - 1] == '\r' || text[n - 1] == ' ')) {
        --n;
    }
    const int len = static_cast<int>(n < sizeof out->message ? n : sizeof out->message - 1);
    int written = 0;
    if (batch != nullptr && batch->schema_change) {
        written = snprintf(out->message, sizeof out->message, "Nothing changed: %.*s", len, text);
    } else if (batch != nullptr && index >= 0 && static_cast<uint32_t>(index) < batch->count) {
        written = snprintf(out->message, sizeof out->message, "Nothing applied, row %llu: %.*s",
                           static_cast<unsigned long long>(batch->statements[index].row) + 1, len, text);
    } else {
        written = snprintf(out->message, sizeof out->message, "Nothing applied: %.*s", len, text);
    }
    end_at_character(out->message, written, sizeof out->message);
}

void edit_note_commit_lost(EditResult* out, const char* text) {
    out->failed = -1;
    size_t n = strlen(text);
    while (n > 0 && (text[n - 1] == '\n' || text[n - 1] == '\r' || text[n - 1] == ' ')) {
        --n;
    }
    const int len = static_cast<int>(n < sizeof out->message ? n : sizeof out->message - 1);
    const int written = snprintf(out->message, sizeof out->message,
                                 "Connection lost during COMMIT, the changes may have been applied: %.*s", len, text);
    end_at_character(out->message, written, sizeof out->message);
}

void edit_note_change_lost(EditResult* out, const char* text) {
    out->failed = -1;
    size_t n = strlen(text);
    while (n > 0 && (text[n - 1] == '\n' || text[n - 1] == '\r' || text[n - 1] == ' ')) {
        --n;
    }
    const int len = static_cast<int>(n < sizeof out->message ? n : sizeof out->message - 1);
    const int written = snprintf(out->message, sizeof out->message,
                                 "Connection lost, the change may have been applied: %.*s", len, text);
    end_at_character(out->message, written, sizeof out->message);
}

void edit_note_count(EditResult* out, const EditBatch& batch, uint32_t index, int64_t count) {
    out->failed = static_cast<int32_t>(index);
    const unsigned long long row = static_cast<unsigned long long>(batch.statements[index].row) + 1;
    if (count == 0) {
        snprintf(out->message, sizeof out->message, "Nothing applied, row %llu changed or is gone", row);
    } else {
        snprintf(out->message, sizeof out->message, "Nothing applied, row %llu matches %lld rows", row,
                 static_cast<long long>(count));
    }
}

}  // namespace detail

}  // namespace rova
