#pragma once

#include "core/arena.hpp"
#include "core/table_store.hpp"

#include <atomic>
#include <cstdint>
#include <pthread.h>

namespace rova {

// Values of mysql_ssl_mode, kept here so the URL parser builds without the client headers.
enum class MysqlSslMode : uint8_t { Default = 0, Disabled = 1, Preferred = 2, Required = 3, VerifyCa = 4, VerifyIdentity = 5 };

// Decoded mysql://user:password@host:port/database?socket=PATH&ssl-mode=MODE, strings point into the caller's buffer.
struct MysqlUrl {
    const char* host;
    const char* user;
    const char* password;
    const char* database;
    const char* socket;
    uint32_t port;
    MysqlSslMode ssl_mode;
};

// On failure *why names the problem without quoting the URL, which may hold a password.
bool parse_mysql_url(StrView url, char* buf, uint32_t cap, MysqlUrl* out, const char** why);

class MysqlSource {
public:
    MysqlSource() = default;
    ~MysqlSource();
    MysqlSource(const MysqlSource&) = delete;
    MysqlSource& operator=(const MysqlSource&) = delete;

    static bool available();

    bool query_async(const char* url, StrView sql, TableStore* dst);
    void cancel_and_wait();
    bool loading() const;
    StrView error() const;

private:
    Arena scratch_;
    char* url_buf_ = nullptr;
    MysqlUrl url_ = {};
    char* sql_ = nullptr;
    uint32_t sql_len_ = 0;
    TableStore* target_ = nullptr;
    pthread_t worker_ = {};
    bool worker_running_ = false;
    std::atomic<bool> cancel_{false};
    std::atomic<bool> busy_{false};
    char error_[512] = {};

    static void* worker_main(void* self);
    void run_worker();
};

}  // namespace rova
