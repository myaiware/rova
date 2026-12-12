#pragma once

#include "core/arena.hpp"
#include "core/table_store.hpp"
#include "db/query_session.hpp"

#include <atomic>
#include <cstdint>
#include <pthread.h>

namespace rova {

// A PostgreSQL connection kept across runs; the worker sends cancel requests itself, so cancel() never blocks.
class PgSession {
public:
    static constexpr uint32_t kConninfoCap = 4096;

    PgSession() = default;
    ~PgSession();
    PgSession(const PgSession&) = delete;
    PgSession& operator=(const PgSession&) = delete;

    static bool available();

    bool open(const char* conninfo);
    bool run_async(StrView sql, TableStore* dst);
    void cancel();
    bool running() const;
    const RunSummary& summary() const { return summary_; }
    void close();
    bool is_open() const { return conninfo_[0] != '\0'; }
    StrView error() const;

private:
    Arena scratch_;
    char conninfo_[kConninfoCap] = {};
    const char* sql_ = nullptr;
    void* conn_ = nullptr;
    TableStore* target_ = nullptr;
    RunSummary summary_;
    pthread_t worker_ = {};
    bool worker_running_ = false;
    std::atomic<bool> cancel_{false};
    std::atomic<bool> closing_{false};
    std::atomic<bool> busy_{false};
    char error_[512] = {};

    static void* worker_main(void* self);
    void run_worker();
    void join_worker();
    void send_cancel_request();
    void disconnect();
};

}  // namespace rova
