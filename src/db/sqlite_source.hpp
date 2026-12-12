#pragma once

#include "core/arena.hpp"
#include "core/table_store.hpp"

#include <atomic>
#include <cstdint>
#include <pthread.h>

struct sqlite3;

namespace rova {

inline constexpr uint32_t kMaxSqliteTables = 4096;

class SqliteSource {
public:
    SqliteSource() = default;
    ~SqliteSource();
    SqliteSource(const SqliteSource&) = delete;
    SqliteSource& operator=(const SqliteSource&) = delete;

    bool open(const char* path);
    void close();
    bool is_open() const { return db_ != nullptr; }

    StrView path() const;
    StrView file_name() const;
    StrView error() const;

    uint32_t table_count() const { return table_count_; }
    StrView table_name(uint32_t index) const;
    int32_t find_table(StrView name) const;

    bool load_table_async(uint32_t index, TableStore* dst);
    bool load_sql_async(StrView sql, TableStore* dst);
    void cancel_and_wait();
    bool loading() const;

private:
    sqlite3* db_ = nullptr;
    Arena names_;
    StrView* tables_ = nullptr;
    uint32_t table_count_ = 0;
    StrView path_ = {nullptr, 0};
    char error_[512] = {};

    pthread_t worker_ = {};
    bool worker_running_ = false;
    std::atomic<bool> cancel_{false};
    std::atomic<bool> busy_{false};
    TableStore* target_ = nullptr;
    char sql_[8192] = {};
    uint32_t sql_len_ = 0;

    static void* worker_main(void* self);
    void run_worker();
    bool start_worker(TableStore* dst);
};

}  // namespace rova
