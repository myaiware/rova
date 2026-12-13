#pragma once

#include "core/arena.hpp"
#include "core/table_store.hpp"
#include "db/edit_sql.hpp"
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
    // One transaction on the worker; refused while a run is in flight or a transaction is open.
    bool apply_async(const EditBatch* batch);
    const EditResult& edit_result() const { return edit_result_; }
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
    EditResult edit_result_;
    const EditBatch* batch_ = nullptr;
    bool applying_ = false;
    pthread_t worker_ = {};
    bool worker_running_ = false;
    std::atomic<bool> cancel_{false};
    std::atomic<bool> closing_{false};
    std::atomic<bool> busy_{false};
    char error_[512] = {};

    static void* worker_main(void* self);
    void run_worker();
    void run_apply();
    void* connect_for_run(char* err, size_t cap, LoadState* state);
    bool start_worker();
    void join_worker();
    void send_cancel_request();
    void disconnect();
};

}  // namespace rova
