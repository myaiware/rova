#include "db/sqlite_source.hpp"

#include "db/load_common.hpp"
#include "db/sqlite_session.hpp"

#include <charconv>
#include <sqlite3.h>
#include <unistd.h>

namespace rova {

using detail::copy_cstr;
using detail::EditExec;
using detail::edit_note_error;
using detail::run_edit_batch;
using detail::cstr_view;

namespace {
constexpr size_t kNamesReserveBytes = size_t(4) << 20;
constexpr size_t kScratchReserveBytes = size_t(16) << 20;
constexpr int kBusyTries = 500;
constexpr useconds_t kBusySleepUs = 10'000;
constexpr int kProgressOps = 1000;

// Waits up to 5 s for another connection's lock, and stops waiting once the run is cancelled.
int busy_wait(void* cancel, int count) {
    if (static_cast<const std::atomic<bool>*>(cancel)->load(std::memory_order_acquire) || count >= kBusyTries) {
        return 0;
    }
    usleep(kBusySleepUs);
    return 1;
}

int progress_check(void* cancel) {
    return static_cast<const std::atomic<bool>*>(cancel)->load(std::memory_order_acquire) ? 1 : 0;
}

// Steps a prepared statement into the store; *msg points at a constant or at errbuf.
LoadState stream_statement(sqlite3* db, sqlite3_stmt* stmt, TableStore* store, const std::atomic<bool>& cancel,
                           char* errbuf, size_t cap, const char** msg) {
    *msg = "";
    const uint32_t cols = static_cast<uint32_t>(sqlite3_column_count(stmt));
    if (!store->begin_materialized(cols)) {
        *msg = "Cannot allocate result columns";
        return LoadState::Failed;
    }

    detail::SchemaProbe probe;
    probe.init(cols);
    bool schema_done = false;
    auto publish_schema = [&] {
        if (schema_done) {
            return;
        }
        schema_done = true;
        for (uint32_t c = 0; c < cols; c++) {
            probe.apply(store, c, cstr_view(sqlite3_column_name(stmt, static_cast<int>(c))));
        }
        store->publish_schema();
        store->publish_rows();
    };

    LoadState final_state = LoadState::Done;
    uint64_t rows = 0;
    bool stop = false;
    while (!stop) {
        const int rc = sqlite3_step(stmt);
        if (rc == SQLITE_DONE) {
            break;
        }
        if (rc != SQLITE_ROW) {
            if (rc == SQLITE_INTERRUPT || cancel.load(std::memory_order_acquire)) {
                final_state = LoadState::Cancelled;
            } else {
                final_state = LoadState::Failed;
                copy_cstr(errbuf, cap, sqlite3_errmsg(db));
                *msg = errbuf;
            }
            break;
        }
        if (cols > 0) {
            CellSlice* slots = store->append_row();
            if (slots == nullptr) {
                final_state = LoadState::Truncated;
                *msg = "Result truncated: arena capacity reached";
                break;
            }
            const bool tracking = rows < detail::kFirstBatchRows;
            for (uint32_t c = 0; c < cols; c++) {
                const int ci = static_cast<int>(c);
                CellKind kind = CellKind::Null;
                const char* p = nullptr;
                size_t n = 0;
                char num[32];
                switch (sqlite3_column_type(stmt, ci)) {
                    case SQLITE_INTEGER:
                        n = rova_format_i64(sqlite3_column_int64(stmt, ci), num, sizeof num);
                        p = num;
                        kind = CellKind::Integer;
                        break;
                    case SQLITE_FLOAT: {
                        const auto res = std::to_chars(num, num + sizeof num, sqlite3_column_double(stmt, ci));
                        n = static_cast<size_t>(res.ptr - num);
                        p = num;
                        kind = CellKind::Real;
                        break;
                    }
                    case SQLITE_TEXT:
                        p = reinterpret_cast<const char*>(sqlite3_column_text(stmt, ci));
                        n = static_cast<size_t>(sqlite3_column_bytes(stmt, ci));
                        kind = CellKind::Text;
                        break;
                    case SQLITE_BLOB:
                        p = static_cast<const char*>(sqlite3_column_blob(stmt, ci));
                        n = static_cast<size_t>(sqlite3_column_bytes(stmt, ci));
                        kind = CellKind::Blob;
                        break;
                    default:
                        break;
                }
                if (!detail::put_cell(store, &slots[c], kind, p, n)) {
                    final_state = LoadState::Truncated;
                    *msg = "Result truncated: arena capacity reached";
                    stop = true;
                    break;
                }
                if (tracking) {
                    probe.note(c, kind, p, n);
                }
            }
        }
        rows++;
        if (rows == detail::kFirstBatchRows) {
            publish_schema();
        } else if (schema_done && rows % detail::kPublishEveryRows == 0) {
            store->publish_rows();
        }
        if (rows % detail::kCancelCheckEveryRows == 0 && cancel.load(std::memory_order_acquire)) {
            final_state = LoadState::Cancelled;
            break;
        }
    }
    publish_schema();
    return final_state;
}

// sqlite3_changes keeps the count of the last INSERT, UPDATE or DELETE, so only a statement that wrote rows reads it.
bool writes_rows(sqlite3_stmt* stmt, const char* tag) {
    if (sqlite3_stmt_readonly(stmt) || sqlite3_column_count(stmt) != 0) {
        return false;
    }
    return strcmp(tag, "INSERT") == 0 || strcmp(tag, "UPDATE") == 0 || strcmp(tag, "DELETE") == 0 ||
           strcmp(tag, "REPLACE") == 0 || strcmp(tag, "WITH") == 0;
}
}  // namespace

SqliteSource::~SqliteSource() { close(); }

StrView SqliteSource::path() const { return path_; }

StrView SqliteSource::file_name() const {
    if (path_.ptr == nullptr) {
        return {nullptr, 0};
    }
    uint32_t start = 0;
    for (uint32_t i = 0; i < path_.len; i++) {
        if (path_.ptr[i] == '/') {
            start = i + 1;
        }
    }
    return {path_.ptr + start, path_.len - start};
}

StrView SqliteSource::error() const { return cstr_view(error_); }

StrView SqliteSource::table_name(uint32_t index) const {
    if (index >= table_count_ || tables_ == nullptr) {
        return {nullptr, 0};
    }
    return tables_[index];
}

int32_t SqliteSource::find_table(StrView name) const {
    for (uint32_t i = 0; i < table_count_; i++) {
        if (tables_[i].len == name.len && (name.len == 0 || memcmp(tables_[i].ptr, name.ptr, name.len) == 0)) {
            return static_cast<int32_t>(i);
        }
    }
    return -1;
}

bool SqliteSource::loading() const { return busy_.load(std::memory_order_acquire); }

bool SqliteSource::open(const char* path) {
    close();
    error_[0] = '\0';
    if (path == nullptr) {
        copy_cstr(error_, sizeof error_, "No path given");
        return false;
    }
    sqlite3* db = nullptr;
    if (sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nullptr) != SQLITE_OK) {
        copy_cstr(error_, sizeof error_, db != nullptr ? sqlite3_errmsg(db) : "Out of memory");
        sqlite3_close(db);
        return false;
    }
    if (!names_.valid() && !names_.reserve(kNamesReserveBytes)) {
        copy_cstr(error_, sizeof error_, "Cannot reserve memory");
        sqlite3_close(db);
        return false;
    }

    static constexpr char kListSchema[] =
        "SELECT name FROM sqlite_schema WHERE type IN ('table','view') AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\' "
        "ORDER BY name COLLATE NOCASE";
    static constexpr char kListMaster[] =
        "SELECT name FROM sqlite_master WHERE type IN ('table','view') AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\' "
        "ORDER BY name COLLATE NOCASE";
    sqlite3_stmt* stmt = nullptr;
    if (sqlite3_prepare_v2(db, kListSchema, -1, &stmt, nullptr) != SQLITE_OK) {
        stmt = nullptr;
        if (sqlite3_prepare_v2(db, kListMaster, -1, &stmt, nullptr) != SQLITE_OK) {
            copy_cstr(error_, sizeof error_, sqlite3_errmsg(db));
            sqlite3_close(db);
            names_.purge();
            return false;
        }
    }

    const size_t path_len = strlen(path);
    char* path_copy = static_cast<char*>(names_.alloc(path_len + 1, 1));
    StrView* tables = names_.alloc_array<StrView>(kMaxSqliteTables);
    bool ok = path_copy != nullptr && tables != nullptr;
    uint32_t count = 0;
    int rc = SQLITE_DONE;
    while (ok && (rc = sqlite3_step(stmt)) == SQLITE_ROW) {
        if (count >= kMaxSqliteTables) {
            break;
        }
        const char* name = reinterpret_cast<const char*>(sqlite3_column_text(stmt, 0));
        const uint32_t n = static_cast<uint32_t>(sqlite3_column_bytes(stmt, 0));
        char* copy = name != nullptr ? static_cast<char*>(names_.alloc(n + 1, 1)) : nullptr;
        if (copy == nullptr) {
            continue;
        }
        memcpy(copy, name, n);
        copy[n] = '\0';
        tables[count++] = {copy, n};
    }
    if (!ok) {
        copy_cstr(error_, sizeof error_, "Out of memory");
    } else if (rc != SQLITE_DONE && rc != SQLITE_ROW) {
        copy_cstr(error_, sizeof error_, sqlite3_errmsg(db));
        ok = false;
    }
    sqlite3_finalize(stmt);
    if (!ok) {
        sqlite3_close(db);
        names_.purge();
        return false;
    }
    memcpy(path_copy, path, path_len + 1);
    path_ = {path_copy, static_cast<uint32_t>(path_len)};
    tables_ = tables;
    table_count_ = count;
    // Set after the table list, which runs on the caller's thread where no cancel can end a lock wait.
    sqlite3_busy_handler(db, busy_wait, &cancel_);
    db_ = db;
    return true;
}

void SqliteSource::close() {
    cancel_and_wait();
    if (db_ != nullptr) {
        sqlite3_close_v2(db_);
        db_ = nullptr;
    }
    names_.purge();
    tables_ = nullptr;
    table_count_ = 0;
    path_ = {nullptr, 0};
}

void SqliteSource::cancel_and_wait() {
    if (!worker_running_) {
        return;
    }
    cancel_.store(true, std::memory_order_release);
    if (db_ != nullptr) {
        sqlite3_interrupt(db_);
    }
    pthread_join(worker_, nullptr);
    worker_running_ = false;
    cancel_.store(false, std::memory_order_release);
    busy_.store(false, std::memory_order_release);
}

bool SqliteSource::start_worker(TableStore* dst) {
    target_ = dst;
    cancel_.store(false, std::memory_order_release);
    busy_.store(true, std::memory_order_release);
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INITIATED, 0);
    const int rc = pthread_create(&worker_, &attr, &SqliteSource::worker_main, this);
    pthread_attr_destroy(&attr);
    if (rc != 0) {
        busy_.store(false, std::memory_order_release);
        copy_cstr(error_, sizeof error_, "Cannot start worker thread");
        return false;
    }
    worker_running_ = true;
    return true;
}

bool SqliteSource::load_table_async(uint32_t index, TableStore* dst) {
    if (db_ == nullptr || dst == nullptr || index >= table_count_) {
        copy_cstr(error_, sizeof error_, "Invalid table");
        return false;
    }
    cancel_and_wait();
    dst->reset();
    static constexpr char kPrefix[] = "SELECT * FROM \"";
    const StrView name = tables_[index];
    size_t pos = sizeof kPrefix - 1;
    memcpy(sql_, kPrefix, pos);
    for (uint32_t i = 0; i < name.len; i++) {
        const size_t need = name.ptr[i] == '"' ? 2 : 1;
        if (pos + need + 2 > sizeof sql_) {
            copy_cstr(error_, sizeof error_, "Table name too long");
            return false;
        }
        if (need == 2) {
            sql_[pos++] = '"';
        }
        sql_[pos++] = name.ptr[i];
    }
    sql_[pos++] = '"';
    sql_[pos] = '\0';
    sql_len_ = static_cast<uint32_t>(pos);
    return start_worker(dst);
}

bool SqliteSource::load_sql_async(StrView sql, TableStore* dst) {
    if (db_ == nullptr || dst == nullptr || sql.ptr == nullptr || sql.len == 0) {
        copy_cstr(error_, sizeof error_, "Invalid query");
        return false;
    }
    if (sql.len >= sizeof sql_) {
        copy_cstr(error_, sizeof error_, "Query too long");
        return false;
    }
    cancel_and_wait();
    dst->reset();
    memcpy(sql_, sql.ptr, sql.len);
    sql_[sql.len] = '\0';
    sql_len_ = sql.len;
    return start_worker(dst);
}

void* SqliteSource::worker_main(void* self) {
    static_cast<SqliteSource*>(self)->run_worker();
    return nullptr;
}

void SqliteSource::run_worker() {
    TableStore* store = target_;
    sqlite3_stmt* stmt = nullptr;
    if (sqlite3_prepare_v2(db_, sql_, static_cast<int>(sql_len_), &stmt, nullptr) != SQLITE_OK || stmt == nullptr) {
        const char* msg = stmt == nullptr && sqlite3_errcode(db_) == SQLITE_OK ? "Empty statement" : sqlite3_errmsg(db_);
        store->finish(LoadState::Failed, cstr_view(msg));
        sqlite3_finalize(stmt);
        busy_.store(false, std::memory_order_release);
        return;
    }
    char errbuf[512];
    const char* msg = "";
    const LoadState state = stream_statement(db_, stmt, store, cancel_, errbuf, sizeof errbuf, &msg);
    sqlite3_finalize(stmt);
    store->finish(state, cstr_view(msg));
    busy_.store(false, std::memory_order_release);
}

SqliteSession::~SqliteSession() { close(); }

bool SqliteSession::running() const { return busy_.load(std::memory_order_acquire); }

StrView SqliteSession::error() const { return cstr_view(error_); }

void SqliteSession::cancel() { cancel_.store(true, std::memory_order_release); }

void SqliteSession::join_worker() {
    if (worker_running_) {
        pthread_join(worker_, nullptr);
        worker_running_ = false;
    }
}

bool SqliteSession::open(const char* path) {
    error_[0] = '\0';
    if (running()) {
        copy_cstr(error_, sizeof error_, "A query is running");
        return false;
    }
    if (path == nullptr || path[0] == '\0' || strlen(path) >= sizeof path_) {
        copy_cstr(error_, sizeof error_, "Invalid database path");
        return false;
    }
    close();
    copy_cstr(path_, sizeof path_, path);
    return true;
}

void SqliteSession::close() {
    cancel_.store(true, std::memory_order_release);
    join_worker();
    if (db_ != nullptr) {
        sqlite3_close_v2(db_);
        db_ = nullptr;
    }
    path_[0] = '\0';
    summary_ = RunSummary{};
    cancel_.store(false, std::memory_order_release);
}

bool SqliteSession::run_async(StrView sql, TableStore* dst) {
    error_[0] = '\0';
    if (running()) {
        copy_cstr(error_, sizeof error_, "A query is running");
        return false;
    }
    if (!is_open()) {
        copy_cstr(error_, sizeof error_, "No database is open");
        return false;
    }
    if (dst == nullptr || sql.ptr == nullptr || sql.len == 0) {
        copy_cstr(error_, sizeof error_, "Invalid query");
        return false;
    }
    join_worker();
    if (!scratch_.valid() && !scratch_.reserve(kScratchReserveBytes)) {
        copy_cstr(error_, sizeof error_, "Cannot reserve memory");
        return false;
    }
    scratch_.reset();
    char* copy = static_cast<char*>(scratch_.alloc(static_cast<size_t>(sql.len) + 1, 1));
    if (copy == nullptr) {
        copy_cstr(error_, sizeof error_, "Query too long");
        return false;
    }
    memcpy(copy, sql.ptr, sql.len);
    copy[sql.len] = '\0';
    sql_ = copy;
    sql_len_ = sql.len;
    dst->reset();
    target_ = dst;
    applying_ = false;
    return start_worker();
}

bool SqliteSession::start_worker() {
    cancel_.store(false, std::memory_order_release);
    busy_.store(true, std::memory_order_release);
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INITIATED, 0);
    const int rc = pthread_create(&worker_, &attr, &SqliteSession::worker_main, this);
    pthread_attr_destroy(&attr);
    if (rc != 0) {
        busy_.store(false, std::memory_order_release);
        copy_cstr(error_, sizeof error_, "Cannot start worker thread");
        return false;
    }
    worker_running_ = true;
    return true;
}

bool SqliteSession::apply_async(const EditBatch* batch) {
    error_[0] = '\0';
    if (running()) {
        copy_cstr(error_, sizeof error_, "A query is running");
        return false;
    }
    if (!is_open()) {
        copy_cstr(error_, sizeof error_, "No database is open");
        return false;
    }
    if (batch == nullptr || batch->count == 0 || batch->dialect != SqlDialect::Sqlite) {
        copy_cstr(error_, sizeof error_, "Invalid edit batch");
        return false;
    }
    if (summary_.tx == TxState::Open || summary_.tx == TxState::Failed) {
        copy_cstr(error_, sizeof error_, "A transaction is open");
        return false;
    }
    join_worker();
    edit_result_ = EditResult{};
    batch_ = batch;
    applying_ = true;
    return start_worker();
}

void* SqliteSession::worker_main(void* self) {
    SqliteSession* s = static_cast<SqliteSession*>(self);
    if (s->applying_) {
        s->run_apply();
    } else {
        s->run_worker();
    }
    return nullptr;
}

bool SqliteSession::open_db(char* err, size_t cap) {
    if (db_ != nullptr) {
        return true;
    }
    sqlite3* db = nullptr;
    if (sqlite3_open_v2(path_, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nullptr) != SQLITE_OK) {
        copy_cstr(err, cap, db != nullptr ? sqlite3_errmsg(db) : "Out of memory");
        sqlite3_close(db);
        return false;
    }
    sqlite3_busy_handler(db, busy_wait, &cancel_);
    sqlite3_progress_handler(db, kProgressOps, progress_check, &cancel_);
    db_ = db;
    return true;
}

namespace {

struct SqliteEdit {
    sqlite3* db;
    const std::atomic<bool>* cancel;

    bool stop_requested() const { return cancel->load(std::memory_order_acquire); }

    EditExec command(const char* sql, char* err, size_t cap) {
        const bool begin = sql[0] == 'B';
        if (!begin && sqlite3_get_autocommit(db)) {
            return EditExec::Ok;
        }
        if (!begin) {
            sqlite3_progress_handler(db, 0, nullptr, nullptr);
            sqlite3_busy_timeout(db, 5000);
        }
        const int rc = sqlite3_exec(db, begin ? "BEGIN IMMEDIATE" : sql, nullptr, nullptr, nullptr);
        if (rc != SQLITE_OK) {
            copy_cstr(err, cap, sqlite3_errmsg(db));
        }
        if (!begin) {
            sqlite3_busy_handler(db, busy_wait, const_cast<std::atomic<bool>*>(cancel));
            sqlite3_progress_handler(db, kProgressOps, progress_check, const_cast<std::atomic<bool>*>(cancel));
        }
        if (rc == SQLITE_OK) {
            return EditExec::Ok;
        }
        return begin && stop_requested() ? EditExec::Cancelled : EditExec::Error;
    }

    EditExec update(const EditStatement& st, int64_t* count, char* err, size_t cap) {
        sqlite3_stmt* stmt = nullptr;
        if (sqlite3_prepare_v2(db, st.sql.ptr, static_cast<int>(st.sql.len), &stmt, nullptr) != SQLITE_OK) {
            copy_cstr(err, cap, sqlite3_errmsg(db));
            sqlite3_finalize(stmt);
            return EditExec::Error;
        }
        for (uint32_t i = 0; i < st.param_count; ++i) {
            const EditParam& p = st.params[i];
            const int at = static_cast<int>(i + 1);
            bool bound = false;
            switch (p.kind) {
                case CellKind::Null:
                    sqlite3_bind_null(stmt, at);
                    bound = true;
                    break;
                case CellKind::Integer: {
                    int64_t v = 0;
                    const auto r = std::from_chars(p.ptr, p.ptr + p.len, v);
                    if (r.ec == std::errc() && r.ptr == p.ptr + p.len) {
                        sqlite3_bind_int64(stmt, at, v);
                        bound = true;
                    }
                    break;
                }
                case CellKind::Real: {
                    // Floating point from_chars needs macOS 26.
                    char* end = nullptr;
                    const double v = strtod(p.ptr, &end);
                    if (p.len > 0 && end == p.ptr + p.len) {
                        sqlite3_bind_double(stmt, at, v);
                        bound = true;
                    }
                    break;
                }
                case CellKind::Blob:
                    sqlite3_bind_blob64(stmt, at, p.ptr, p.len, SQLITE_STATIC);
                    bound = true;
                    break;
                default:
                    break;
            }
            if (!bound) {
                sqlite3_bind_text64(stmt, at, p.ptr, p.len, SQLITE_STATIC, SQLITE_UTF8);
            }
        }
        const int rc = sqlite3_step(stmt);
        EditExec result = EditExec::Ok;
        if (rc == SQLITE_DONE) {
            *count = sqlite3_changes64(db);
        } else if (rc == SQLITE_INTERRUPT || stop_requested()) {
            result = EditExec::Cancelled;
        } else {
            copy_cstr(err, cap, sqlite3_errmsg(db));
            result = EditExec::Error;
        }
        sqlite3_finalize(stmt);
        return result;
    }
};

}  // namespace

void SqliteSession::run_apply() {
    RunSummary summary;
    char err[512];
    if (!open_db(err, sizeof err)) {
        edit_note_error(&edit_result_, nullptr, -1, err);
    } else {
        SqliteEdit engine = {db_, &cancel_};
        run_edit_batch(*batch_, engine, &edit_result_);
        summary.tx = sqlite3_get_autocommit(db_) ? TxState::Idle : TxState::Open;
    }
    copy_cstr(summary.tag, sizeof summary.tag, edit_result_.committed ? "COMMIT" : "ROLLBACK");
    summary_ = summary;
    busy_.store(false, std::memory_order_release);
}

void SqliteSession::run_worker() {
    TableStore* store = target_;
    RunSummary summary;
    detail::copy_statement_tag({sql_, sql_len_}, summary.tag, sizeof summary.tag, false);
    char errbuf[512];
    const char* msg = "";
    LoadState state = LoadState::Failed;
    if (!open_db(errbuf, sizeof errbuf)) {
        summary_ = summary;
        store->finish(LoadState::Failed, cstr_view(errbuf));
        busy_.store(false, std::memory_order_release);
        return;
    }
    sqlite3_stmt* stmt = nullptr;
    if (sqlite3_prepare_v2(db_, sql_, static_cast<int>(sql_len_), &stmt, nullptr) != SQLITE_OK || stmt == nullptr) {
        if (stmt == nullptr && sqlite3_errcode(db_) == SQLITE_OK) {
            msg = "Empty statement";
        } else {
            copy_cstr(errbuf, sizeof errbuf, sqlite3_errmsg(db_));
            msg = errbuf;
        }
    } else {
        state = stream_statement(db_, stmt, store, cancel_, errbuf, sizeof errbuf, &msg);
        if (state == LoadState::Done && writes_rows(stmt, summary.tag)) {
            summary.affected_rows = sqlite3_changes64(db_);
        }
    }
    sqlite3_finalize(stmt);
    summary.tx = sqlite3_get_autocommit(db_) ? TxState::Idle : TxState::Open;
    summary_ = summary;
    store->finish(state, cstr_view(msg));
    busy_.store(false, std::memory_order_release);
}

}  // namespace rova
