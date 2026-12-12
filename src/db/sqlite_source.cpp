#include "db/sqlite_source.hpp"

#include "db/load_common.hpp"

#include <charconv>
#include <sqlite3.h>

namespace rova {

using detail::copy_cstr;
using detail::cstr_view;

namespace {
constexpr size_t kNamesReserveBytes = size_t(4) << 20;
}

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

    const uint32_t cols = static_cast<uint32_t>(sqlite3_column_count(stmt));
    if (!store->begin_materialized(cols)) {
        store->finish(LoadState::Failed, cstr_view("Cannot allocate result columns"));
        sqlite3_finalize(stmt);
        busy_.store(false, std::memory_order_release);
        return;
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
    const char* final_msg = "";
    char errbuf[512];
    uint64_t rows = 0;
    bool stop = false;
    while (!stop) {
        const int rc = sqlite3_step(stmt);
        if (rc == SQLITE_DONE) {
            break;
        }
        if (rc != SQLITE_ROW) {
            if (rc == SQLITE_INTERRUPT || cancel_.load(std::memory_order_acquire)) {
                final_state = LoadState::Cancelled;
            } else {
                final_state = LoadState::Failed;
                copy_cstr(errbuf, sizeof errbuf, sqlite3_errmsg(db_));
                final_msg = errbuf;
            }
            break;
        }
        if (cols > 0) {
            CellSlice* slots = store->append_row();
            if (slots == nullptr) {
                final_state = LoadState::Truncated;
                final_msg = "Result truncated: arena capacity reached";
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
                    final_msg = "Result truncated: arena capacity reached";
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
        if (rows % detail::kCancelCheckEveryRows == 0 && cancel_.load(std::memory_order_acquire)) {
            final_state = LoadState::Cancelled;
            break;
        }
    }
    publish_schema();
    sqlite3_finalize(stmt);
    store->finish(final_state, cstr_view(final_msg));
    busy_.store(false, std::memory_order_release);
}

}  // namespace rova
