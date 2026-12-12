#include "db/pg_source.hpp"

#include "db/load_common.hpp"

#if ROVA_HAVE_LIBPQ
#include <dlfcn.h>
#include <errno.h>
#include <libpq-fe.h>
#include <poll.h>
#include <time.h>
#endif

namespace rova {

using detail::copy_cstr;
using detail::wipe;
using detail::cstr_view;

namespace {
constexpr size_t kScratchReserveBytes = size_t(16) << 20;
}

PgSource::~PgSource() { cancel_and_wait(); }

bool PgSource::loading() const { return busy_.load(std::memory_order_acquire); }

StrView PgSource::error() const { return cstr_view(error_); }

#if ROVA_HAVE_LIBPQ

namespace {

struct PqApi {
    decltype(&PQconnectStartParams) connect_start_params;
    decltype(&PQconnectPoll) connect_poll;
    decltype(&PQsocket) socket;
    decltype(&PQconsumeInput) consume_input;
    decltype(&PQisBusy) is_busy;
    decltype(&PQstatus) status;
    decltype(&PQerrorMessage) error_message;
    decltype(&PQfinish) finish;
    decltype(&PQsendQuery) send_query;
    decltype(&PQsetSingleRowMode) set_single_row_mode;
    decltype(&PQsetChunkedRowsMode) set_chunked_rows_mode;
    decltype(&PQgetResult) get_result;
    decltype(&PQresultStatus) result_status;
    decltype(&PQresultErrorMessage) result_error_message;
    decltype(&PQntuples) ntuples;
    decltype(&PQnfields) nfields;
    decltype(&PQfname) fname;
    decltype(&PQftype) ftype;
    decltype(&PQgetvalue) getvalue;
    decltype(&PQgetlength) getlength;
    decltype(&PQgetisnull) getisnull;
    decltype(&PQclear) clear;
    decltype(&PQgetCancel) get_cancel;
    decltype(&PQfreeCancel) free_cancel;
    decltype(&PQcancel) cancel;
};

PqApi g_pq = {};
bool g_pq_loaded = false;
pthread_once_t g_pq_once = PTHREAD_ONCE_INIT;

template <class Fn>
bool bind(void* lib, const char* name, Fn* out, bool required = true) {
    *out = reinterpret_cast<Fn>(dlsym(lib, name));
    return *out != nullptr || !required;
}

void load_pq() {
    void* lib = dlopen(ROVA_LIBPQ_DYLIB, RTLD_NOW | RTLD_LOCAL);
    if (lib == nullptr) {
        lib = dlopen("libpq.5.dylib", RTLD_NOW | RTLD_LOCAL);
    }
    if (lib == nullptr) {
        return;
    }
    PqApi api = {};
    const bool ok = bind(lib, "PQconnectStartParams", &api.connect_start_params) &&
                    bind(lib, "PQconnectPoll", &api.connect_poll) && bind(lib, "PQsocket", &api.socket) &&
                    bind(lib, "PQconsumeInput", &api.consume_input) && bind(lib, "PQisBusy", &api.is_busy) &&
                    bind(lib, "PQstatus", &api.status) &&
                    bind(lib, "PQerrorMessage", &api.error_message) && bind(lib, "PQfinish", &api.finish) &&
                    bind(lib, "PQsendQuery", &api.send_query) &&
                    bind(lib, "PQsetSingleRowMode", &api.set_single_row_mode) &&
                    bind(lib, "PQsetChunkedRowsMode", &api.set_chunked_rows_mode, false) &&
                    bind(lib, "PQgetResult", &api.get_result) && bind(lib, "PQresultStatus", &api.result_status) &&
                    bind(lib, "PQresultErrorMessage", &api.result_error_message) &&
                    bind(lib, "PQntuples", &api.ntuples) && bind(lib, "PQnfields", &api.nfields) &&
                    bind(lib, "PQfname", &api.fname) && bind(lib, "PQftype", &api.ftype) &&
                    bind(lib, "PQgetvalue", &api.getvalue) && bind(lib, "PQgetlength", &api.getlength) &&
                    bind(lib, "PQgetisnull", &api.getisnull) && bind(lib, "PQclear", &api.clear) &&
                    bind(lib, "PQgetCancel", &api.get_cancel) && bind(lib, "PQfreeCancel", &api.free_cancel) &&
                    bind(lib, "PQcancel", &api.cancel);
    if (ok) {
        g_pq = api;
        g_pq_loaded = true;
    }
}

bool ensure_pq() {
    pthread_once(&g_pq_once, load_pq);
    return g_pq_loaded;
}

constexpr int kPollSliceMs = 50;
constexpr uint64_t kConnectTimeoutNs = 30'000'000'000ull;
constexpr uint64_t kCancelResendNs = 500'000'000ull;

uint64_t now_ns() { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

int wait_socket(int fd, bool readable) {
    pollfd p = {fd, static_cast<short>(readable ? POLLIN : POLLOUT), 0};
    return poll(&p, 1, kPollSliceMs);
}

enum class Connect : uint8_t { Ok, Failed, Cancelled, TimedOut };

// libpq ignores connect_timeout in polling mode, so the deadline is ours.
Connect connect_polling(const char* conninfo, const std::atomic<bool>& cancel, PGconn** out) {
    const char* const keys[] = {"dbname", nullptr};
    const char* const values[] = {conninfo, nullptr};
    PGconn* conn = g_pq.connect_start_params(keys, values, 1);
    *out = conn;
    if (conn == nullptr || g_pq.status(conn) == CONNECTION_BAD) {
        return Connect::Failed;
    }
    const uint64_t deadline = now_ns() + kConnectTimeoutNs;
    PostgresPollingStatusType state = PGRES_POLLING_WRITING;
    for (;;) {
        if (state == PGRES_POLLING_OK) {
            return Connect::Ok;
        }
        if (state == PGRES_POLLING_FAILED) {
            return Connect::Failed;
        }
        if (cancel.load()) {
            return Connect::Cancelled;
        }
        if (now_ns() >= deadline) {
            return Connect::TimedOut;
        }
        const int fd = g_pq.socket(conn);
        if (fd >= 0 && (state == PGRES_POLLING_READING || state == PGRES_POLLING_WRITING)) {
            const int ready = wait_socket(fd, state == PGRES_POLLING_READING);
            if (ready == 0 || (ready < 0 && errno == EINTR)) {
                continue;
            }
        }
        state = g_pq.connect_poll(conn);
    }
}

CellKind kind_from_oid(unsigned oid) {
    switch (oid) {
        case 20:
        case 21:
        case 23:
        case 26:
            return CellKind::Integer;
        case 700:
        case 701:
        case 1700:
            return CellKind::Real;
        default:
            return CellKind::Text;
    }
}

}  // namespace

bool PgSource::available() { return ensure_pq(); }

void PgSource::send_cancel() {
    void* handle = cancel_handle_.exchange(nullptr);
    if (handle == nullptr) {
        return;
    }
    char buf[256];
    g_pq.cancel(static_cast<PGcancel*>(handle), buf, sizeof buf);
    void* expected = nullptr;
    cancel_handle_.compare_exchange_strong(expected, handle);
}

void PgSource::run_worker() {
    TableStore* store = target_;
    PGconn* conn = nullptr;
    const Connect connected = connect_polling(conninfo_, cancel_, &conn);
    char errbuf[1024];
    if (connected != Connect::Ok || g_pq.status(conn) != CONNECTION_OK) {
        if (connected == Connect::Cancelled) {
            store->finish(LoadState::Cancelled, cstr_view(""));
        } else {
            copy_cstr(errbuf, sizeof errbuf,
                      connected == Connect::TimedOut ? "Connection timed out"
                      : conn != nullptr          ? g_pq.error_message(conn)
                                                 : "Out of memory");
            store->finish(LoadState::Failed, cstr_view(errbuf));
        }
        if (conn != nullptr) {
            g_pq.finish(conn);
        }
        busy_.store(false, std::memory_order_release);
        return;
    }

    // Sequentially consistent with cancel_and_wait(): either it sees this handle or the check below sees its flag.
    bool handle_published = false;
    if (PGcancel* c = g_pq.get_cancel(conn)) {
        cancel_handle_.store(c);
        handle_published = true;
    }

    LoadState final_state = LoadState::Done;
    const char* final_msg = "";
    bool began = false;
    bool schema_done = false;
    uint32_t cols = 0;
    uint64_t rows = 0;
    detail::SchemaProbe probe;
    CellKind oid_kind[kMaxColumns];
    bool draining = false;

    auto begin_from = [&](PGresult* res) {
        const uint32_t n = static_cast<uint32_t>(g_pq.nfields(res));
        if (!store->begin_materialized(n)) {
            final_state = LoadState::Failed;
            final_msg = "Too many columns";
            draining = true;
            return;
        }
        began = true;
        cols = n;
        probe.init(n);
        for (uint32_t c = 0; c < n; c++) {
            oid_kind[c] = kind_from_oid(g_pq.ftype(res, static_cast<int>(c)));
            store->set_column(c, cstr_view(g_pq.fname(res, static_cast<int>(c))), oid_kind[c], kMinColumnChars);
        }
    };
    auto publish_schema = [&] {
        if (!began || schema_done) {
            return;
        }
        schema_done = true;
        for (uint32_t c = 0; c < cols; c++) {
            const StrView name = store->column(c).name;
            uint32_t w = rova_utf8_display_width(name.ptr, name.len, kMaxColumnChars);
            if (probe.width[c] > w) {
                w = probe.width[c];
            }
            store->set_column(c, name, oid_kind[c], static_cast<uint16_t>(w));
        }
        store->publish_schema();
        store->publish_rows();
    };
    auto consume_rows = [&](PGresult* res) {
        if (!began) {
            begin_from(res);
            if (draining) {
                return;
            }
        } else if (static_cast<uint32_t>(g_pq.nfields(res)) != cols) {
            return;
        }
        const int n = g_pq.ntuples(res);
        for (int r = 0; r < n; r++) {
            if (cols > 0) {
                CellSlice* slots = store->append_row();
                if (slots == nullptr) {
                    final_state = LoadState::Truncated;
                    final_msg = "Result truncated: arena capacity reached";
                    draining = true;
                    return;
                }
                const bool tracking = rows < detail::kFirstBatchRows;
                for (uint32_t c = 0; c < cols; c++) {
                    const int ci = static_cast<int>(c);
                    const bool is_null = g_pq.getisnull(res, r, ci) != 0;
                    const CellKind kind = is_null ? CellKind::Null : oid_kind[c];
                    const char* p = is_null ? nullptr : g_pq.getvalue(res, r, ci);
                    const size_t len = is_null ? 0 : static_cast<size_t>(g_pq.getlength(res, r, ci));
                    if (!detail::put_cell(store, &slots[c], kind, p, len)) {
                        final_state = LoadState::Truncated;
                        final_msg = "Result truncated: arena capacity reached";
                        draining = true;
                        return;
                    }
                    if (tracking) {
                        probe.note(c, kind, p, len);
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
                draining = true;
                return;
            }
        }
    };

    // A cancel request can reach the server before the query does and be dropped, so repeat it until the query ends.
    uint64_t last_cancel_ns = 0;
    auto next_result = [&]() -> PGresult* {
        while (g_pq.is_busy(conn)) {
            if (draining || cancel_.load()) {
                const uint64_t now = now_ns();
                if (last_cancel_ns == 0 || now - last_cancel_ns >= kCancelResendNs) {
                    send_cancel();
                    last_cancel_ns = now;
                }
            }
            const int fd = g_pq.socket(conn);
            if (fd < 0) {
                break;
            }
            const int ready = wait_socket(fd, true);
            if ((ready < 0 && errno != EINTR) || (ready > 0 && !g_pq.consume_input(conn))) {
                break;
            }
        }
        return g_pq.get_result(conn);
    };

    if (cancel_.load()) {
        final_state = LoadState::Cancelled;
    } else if (!g_pq.send_query(conn, sql_)) {
        copy_cstr(errbuf, sizeof errbuf, g_pq.error_message(conn));
        final_state = LoadState::Failed;
        final_msg = errbuf;
    } else {
        if (g_pq.set_chunked_rows_mode != nullptr) {
            g_pq.set_chunked_rows_mode(conn, 4096);
        } else {
            g_pq.set_single_row_mode(conn);
        }
        bool failed = false;
        while (PGresult* res = next_result()) {
            const ExecStatusType status = g_pq.result_status(res);
            if (status == PGRES_COPY_OUT || status == PGRES_COPY_IN || status == PGRES_COPY_BOTH) {
                if (final_state == LoadState::Done) {
                    final_state = LoadState::Failed;
                    final_msg = "COPY is not supported";
                }
                g_pq.clear(res);
                break;
            }
            if (draining) {
                g_pq.clear(res);
                continue;
            }
            if (cancel_.load()) {
                final_state = LoadState::Cancelled;
                draining = true;
                g_pq.clear(res);
                continue;
            }
            switch (status) {
                case PGRES_SINGLE_TUPLE:
                case PGRES_TUPLES_CHUNK:
                case PGRES_TUPLES_OK:
                    consume_rows(res);
                    break;
                // A command fixes no columns, so a SELECT after it still shows; the end creates the empty table.
                case PGRES_COMMAND_OK:
                case PGRES_EMPTY_QUERY:
                    break;
                default:
                    if (!failed) {
                        failed = true;
                        copy_cstr(errbuf, sizeof errbuf, g_pq.result_error_message(res));
                        final_state = LoadState::Failed;
                        final_msg = errbuf;
                    }
                    draining = true;
                    break;
            }
            g_pq.clear(res);
        }
    }

    if (!began && final_state != LoadState::Failed) {
        store->begin_materialized(0);
        began = true;
    }
    publish_schema();
    store->finish(final_state, cstr_view(final_msg));

    if (handle_published) {
        void* handle = nullptr;
        while ((handle = cancel_handle_.exchange(nullptr, std::memory_order_acq_rel)) == nullptr) {
            sched_yield();
        }
        g_pq.free_cancel(static_cast<PGcancel*>(handle));
    }
    g_pq.finish(conn);
    busy_.store(false, std::memory_order_release);
}

#else

namespace {
bool ensure_pq() { return false; }
}  // namespace

bool PgSource::available() { return false; }

void PgSource::send_cancel() {}

void PgSource::run_worker() {}

#endif

// Also wipes the copied conninfo, which can hold a password, once no worker can read it.
void PgSource::cancel_and_wait() {
    if (worker_running_) {
        cancel_.store(true);
        send_cancel();
        pthread_join(worker_, nullptr);
        worker_running_ = false;
        cancel_.store(false, std::memory_order_release);
        busy_.store(false, std::memory_order_release);
    }
    if (conninfo_ != nullptr) {
        wipe(conninfo_, strlen(conninfo_));
        conninfo_ = nullptr;
    }
}

bool PgSource::query_async(const char* conninfo, StrView sql, TableStore* dst) {
    error_[0] = '\0';
    if (!ensure_pq()) {
        copy_cstr(error_, sizeof error_, "PostgreSQL support not built");
        return false;
    }
    if (conninfo == nullptr || dst == nullptr || sql.ptr == nullptr || sql.len == 0) {
        copy_cstr(error_, sizeof error_, "Invalid query");
        return false;
    }
    cancel_and_wait();
    dst->reset();
    scratch_.purge();
    if (!scratch_.valid() && !scratch_.reserve(kScratchReserveBytes)) {
        copy_cstr(error_, sizeof error_, "Cannot reserve memory");
        return false;
    }
    const size_t conn_len = strlen(conninfo);
    conninfo_ = static_cast<char*>(scratch_.alloc(conn_len + 1, 1));
    sql_ = static_cast<char*>(scratch_.alloc(static_cast<size_t>(sql.len) + 1, 1));
    if (conninfo_ == nullptr || sql_ == nullptr) {
        copy_cstr(error_, sizeof error_, "Query too long");
        return false;
    }
    memcpy(conninfo_, conninfo, conn_len + 1);
    memcpy(sql_, sql.ptr, sql.len);
    sql_[sql.len] = '\0';

    target_ = dst;
    cancel_.store(false, std::memory_order_release);
    busy_.store(true, std::memory_order_release);
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INITIATED, 0);
    const int rc = pthread_create(&worker_, &attr, &PgSource::worker_main, this);
    pthread_attr_destroy(&attr);
    if (rc != 0) {
        busy_.store(false, std::memory_order_release);
        copy_cstr(error_, sizeof error_, "Cannot start worker thread");
        return false;
    }
    worker_running_ = true;
    return true;
}

void* PgSource::worker_main(void* self) {
    static_cast<PgSource*>(self)->run_worker();
    return nullptr;
}

}  // namespace rova
