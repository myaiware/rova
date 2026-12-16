#pragma once

#include "core/arena.hpp"
#include "core/edit_set.hpp"
#include "core/schema_model.hpp"
#include "core/table_store.hpp"
#include "db/sql_lexer.hpp"

#include <cstdint>

namespace rova {

inline constexpr uint32_t kMaxEditKeyColumns = 16;
inline constexpr uint32_t kEditNameCap = 256;
inline constexpr size_t kEditBatchReserve = size_t(64) << 20;

// Copies the names, since a SchemaModel points into a catalog store that is reset later.
class EditTarget {
public:
    // A view or a table without a primary key is accepted here and refused by bind_result.
    bool assign(SqlDialect dialect, const SchemaModel& model, uint32_t node);
    // A table by name, with its primary key columns in key order.
    bool assign_table(SqlDialect dialect, StrView schema, StrView object, const StrView* keys, uint32_t key_count);
    void clear();
    // False, with reason(), for a view, no primary key, or a key column the result lacks or holds twice.
    bool bind_result(const TableStore& result);
    bool assigned() const { return assigned_; }
    bool bound() const { return bound_; }
    const char* reason() const { return reason_; }
    SqlDialect dialect() const { return dialect_; }
    StrView schema() const { return {schema_, schema_len_}; }
    StrView object() const { return {object_, object_len_}; }
    uint32_t key_count() const { return key_count_; }
    StrView key_name(uint32_t i) const { return {keys_[i], key_len_[i]}; }
    uint32_t key_column(uint32_t i) const { return key_col_[i]; }

    static bool column_editable(const TableStore& result, uint32_t col);

private:
    SqlDialect dialect_ = SqlDialect::Sqlite;
    bool assigned_ = false;
    bool bound_ = false;
    bool is_table_ = false;
    const char* reason_ = "";
    char schema_[kEditNameCap] = {};
    char object_[kEditNameCap] = {};
    char keys_[kMaxEditKeyColumns][kEditNameCap] = {};
    uint32_t schema_len_ = 0;
    uint32_t object_len_ = 0;
    uint32_t key_len_[kMaxEditKeyColumns] = {};
    uint32_t key_col_[kMaxEditKeyColumns] = {};
    uint32_t key_count_ = 0;
};

// NUL terminated past len; a WHERE value is a copy of the key cell as shown.
struct EditParam {
    const char* ptr;
    uint32_t len;
    CellKind kind;
};

// MySQL has one NUL byte per parameter, which its worker replaces with an escaped literal.
struct EditStatement {
    StrView sql;
    const EditParam* params;
    uint32_t param_count;
    uint64_t row;
};

// The EditSet and the batch arena must stay untouched until the session applying it stops running.
struct EditBatch {
    SqlDialect dialect = SqlDialect::Sqlite;
    const EditStatement* statements = nullptr;
    uint32_t count = 0;
    const char* error = "";
    // DDL: no statement has to change one row, and a failure names no row.
    bool schema_change = false;
};

// Resets batch first. False, with out->error, when the edits cannot form a batch.
bool build_edit_batch(const EditTarget& target, const EditSet& edits, TableStore& result, Arena& batch, EditBatch* out);

// applied counts committed statements, so it is 0 after a rollback; failed is -1 for a failed BEGIN or COMMIT.
struct EditResult {
    int32_t failed = -1;
    uint32_t applied = 0;
    bool cancelled = false;
    bool committed = false;
    char message[512] = {};
};

namespace detail {

enum class EditExec : uint8_t { Ok, Error, Cancelled, Lost };

// The message says nothing was applied and names the row of statement index, when batch has one; a schema change
// says nothing changed.
void edit_note_error(EditResult* out, const EditBatch* batch, int32_t index, const char* text);
void edit_note_count(EditResult* out, const EditBatch& batch, uint32_t index, int64_t count);
// The server may have committed before the connection dropped.
void edit_note_commit_lost(EditResult* out, const char* text);
// MySQL commits DDL on its own, so a statement cut off by a lost connection may have taken effect.
void edit_note_change_lost(EditResult* out, const char* text);

// A command ignores the cancel flag, so a rollback always runs.
template <class Engine>
void run_edit_batch(const EditBatch& batch, Engine& engine, EditResult* out) {
    *out = EditResult{};
    char err[512];
    if (engine.stop_requested()) {
        out->cancelled = true;
        return;
    }
    EditExec r = engine.command("BEGIN", err, sizeof err);
    if (r != EditExec::Ok) {
        out->cancelled = r == EditExec::Cancelled;
        if (r != EditExec::Cancelled) {
            edit_note_error(out, &batch, -1, err);
        }
        return;
    }
    bool ok = true;
    for (uint32_t i = 0; i < batch.count && ok; ++i) {
        if (engine.stop_requested()) {
            out->cancelled = true;
            ok = false;
            break;
        }
        int64_t count = -1;
        r = engine.update(batch.statements[i], &count, err, sizeof err);
        if (r == EditExec::Ok) {
            if (count != 1 && !batch.schema_change) {
                edit_note_count(out, batch, i, count);
                ok = false;
            }
        } else if (r == EditExec::Cancelled) {
            out->cancelled = true;
            ok = false;
        } else {
            if (r == EditExec::Lost && batch.schema_change && batch.dialect == SqlDialect::Mysql) {
                edit_note_change_lost(out, err);
            } else {
                edit_note_error(out, &batch, static_cast<int32_t>(i), err);
            }
            ok = false;
            if (r == EditExec::Lost) {
                return;
            }
        }
    }
    if (ok && engine.stop_requested()) {
        out->cancelled = true;
        ok = false;
    }
    if (ok) {
        r = engine.command("COMMIT", err, sizeof err);
        if (r == EditExec::Ok) {
            out->committed = true;
            out->applied = batch.count;
            return;
        }
        if (r == EditExec::Lost) {
            edit_note_commit_lost(out, err);
            return;
        }
        if (r == EditExec::Cancelled) {
            out->cancelled = true;
        } else {
            edit_note_error(out, &batch, -1, err);
        }
    }
    engine.command("ROLLBACK", err, sizeof err);
}

}  // namespace detail

}  // namespace rova
