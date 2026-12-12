#pragma once

#include "core/arena.hpp"
#include "core/table_store.hpp"

#include <atomic>
#include <cstdint>
#include <pthread.h>

namespace rova {

class PgSource {
public:
    PgSource() = default;
    ~PgSource();
    PgSource(const PgSource&) = delete;
    PgSource& operator=(const PgSource&) = delete;

    static bool available();

    bool query_async(const char* conninfo, StrView sql, TableStore* dst);
    void cancel_and_wait();
    bool loading() const;
    StrView error() const;

private:
    Arena scratch_;
    char* conninfo_ = nullptr;
    char* sql_ = nullptr;
    TableStore* target_ = nullptr;
    std::atomic<void*> cancel_handle_{nullptr};
    pthread_t worker_ = {};
    bool worker_running_ = false;
    std::atomic<bool> cancel_{false};
    std::atomic<bool> busy_{false};
    char error_[512] = {};

    static void* worker_main(void* self);
    void run_worker();
    void send_cancel();
};

}  // namespace rova
