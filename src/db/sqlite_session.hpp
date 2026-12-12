#pragma once

#include "core/arena.hpp"
#include "core/table_store.hpp"
#include "db/query_session.hpp"

#include <atomic>
#include <cstdint>
#include <pthread.h>

struct sqlite3;

namespace rova {

// A read-write handle kept across runs, so BEGIN in one run and COMMIT in a later one share a transaction.
class SqliteSession {
public:
    static constexpr uint32_t kPathCap = 1024;

    SqliteSession() = default;
    ~SqliteSession();
    SqliteSession(const SqliteSession&) = delete;
    SqliteSession& operator=(const SqliteSession&) = delete;

    static bool available() { return true; }

    bool open(const char* path);
    bool run_async(StrView sql, TableStore* dst);
    void cancel();
    bool running() const;
    const RunSummary& summary() const { return summary_; }
    void close();
    bool is_open() const { return path_[0] != '\0'; }
    StrView error() const;

private:
    Arena scratch_;
    char path_[kPathCap] = {};
    const char* sql_ = nullptr;
    uint32_t sql_len_ = 0;
    sqlite3* db_ = nullptr;
    TableStore* target_ = nullptr;
    RunSummary summary_;
    pthread_t worker_ = {};
    bool worker_running_ = false;
    std::atomic<bool> cancel_{false};
    std::atomic<bool> busy_{false};
    char error_[512] = {};

    static void* worker_main(void* self);
    void run_worker();
    void join_worker();
};

}  // namespace rova
