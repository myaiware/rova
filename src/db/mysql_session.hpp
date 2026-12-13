#pragma once

#include "core/arena.hpp"
#include "core/table_store.hpp"
#include "db/mysql_source.hpp"
#include "db/edit_sql.hpp"
#include "db/query_session.hpp"

#include <atomic>
#include <cstdint>
#include <pthread.h>

namespace rova {

// A kept MySQL connection: the handle outlives each run, a worker thread exists only while a run does.
// Cancel sends KILL QUERY from a side session and drains the result, so the session and its transaction survive.
class MysqlSession {
public:
    MysqlSession() = default;
    ~MysqlSession();
    MysqlSession(const MysqlSession&) = delete;
    MysqlSession& operator=(const MysqlSession&) = delete;

    static bool available();

    bool open(const char* url);
    bool run_async(StrView sql, TableStore* dst);
    // One transaction on the worker; refused while a run is in flight or a transaction is open.
    bool apply_async(const EditBatch* batch);
    const EditResult& edit_result() const { return edit_result_; }
    void cancel();
    bool running() const;
    const RunSummary& summary() const;
    void close();
    bool is_open() const;
    StrView error() const;

private:
    static constexpr uint32_t kUrlBytes = 4096;
    static constexpr uint32_t kAddressBytes = 128;

    Arena scratch_;
    char url_buf_[kUrlBytes] = {};
    MysqlUrl url_ = {};
    bool open_ = false;
    void* handle_ = nullptr;
    unsigned long thread_id_ = 0;
    char address_[kAddressBytes] = {};
    char* sql_ = nullptr;
    uint32_t sql_len_ = 0;
    char tag_[32] = {};
    TableStore* target_ = nullptr;
    pthread_t worker_ = {};
    bool worker_started_ = false;
    std::atomic<bool> cancel_{false};
    std::atomic<bool> closing_{false};
    std::atomic<bool> busy_{false};
    RunSummary summary_ = {};
    EditResult edit_result_;
    const EditBatch* batch_ = nullptr;
    bool applying_ = false;
    char error_[512] = {};

    static void* worker_main(void* self);
    void run_worker();
    void run_apply();
    bool connect_handle(char* err, size_t cap, LoadState* state);
    bool start_worker();
    void join_worker();
    void drop_handle();
};

}  // namespace rova
