#include "db/pg_source.hpp"

#include "db/load_common.hpp"
#include "db/pg_session.hpp"

#if ROVA_HAVE_LIBPQ
#include <dlfcn.h>
#include <errno.h>
#include <libpq-fe.h>
#include <poll.h>
#include <time.h>
#endif

namespace rova {

using detail::copy_cstr;
using detail::EditExec;
using detail::edit_note_error;
using detail::run_edit_batch;
using detail::wipe;
using detail::cstr_view;

namespace {
constexpr size_t kScratchReserveBytes = size_t(16) << 20;
constexpr const char* kPqUnavailable =
    ROVA_HAVE_LIBPQ ? "PostgreSQL support is not available (libpq not found)" : "PostgreSQL support not built";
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
    decltype(&PQsendQueryParams) send_query_params;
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
    decltype(&PQtransactionStatus) transaction_status;
    decltype(&PQcmdStatus) cmd_status;
    decltype(&PQcmdTuples) cmd_tuples;
#ifdef LIBPQ_HAS_ASYNC_CANCEL
    decltype(&PQcancelCreate) cancel_create;
    decltype(&PQcancelStart) cancel_start;
    decltype(&PQcancelPoll) cancel_poll;
    decltype(&PQcancelSocket) cancel_socket;
    decltype(&PQcancelFinish) cancel_finish;
#endif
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
    void* lib = nullptr;
#ifdef ROVA_LIBPQ_EMBEDDED
    lib = dlopen("@executable_path/../Frameworks/" ROVA_LIBPQ_EMBEDDED, RTLD_NOW | RTLD_LOCAL);
#endif
    if (lib == nullptr) {
        lib = dlopen(ROVA_LIBPQ_DYLIB, RTLD_NOW | RTLD_LOCAL);
    }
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
                    bind(lib, "PQsendQueryParams", &api.send_query_params) &&
                    bind(lib, "PQsetSingleRowMode", &api.set_single_row_mode) &&
                    bind(lib, "PQsetChunkedRowsMode", &api.set_chunked_rows_mode, false) &&
                    bind(lib, "PQgetResult", &api.get_result) && bind(lib, "PQresultStatus", &api.result_status) &&
                    bind(lib, "PQresultErrorMessage", &api.result_error_message) &&
                    bind(lib, "PQntuples", &api.ntuples) && bind(lib, "PQnfields", &api.nfields) &&
                    bind(lib, "PQfname", &api.fname) && bind(lib, "PQftype", &api.ftype) &&
                    bind(lib, "PQgetvalue", &api.getvalue) && bind(lib, "PQgetlength", &api.getlength) &&
                    bind(lib, "PQgetisnull", &api.getisnull) && bind(lib, "PQclear", &api.clear) &&
                    bind(lib, "PQgetCancel", &api.get_cancel) && bind(lib, "PQfreeCancel", &api.free_cancel) &&
                    bind(lib, "PQcancel", &api.cancel) &&
                    bind(lib, "PQtransactionStatus", &api.transaction_status) &&
                    bind(lib, "PQcmdStatus", &api.cmd_status) && bind(lib, "PQcmdTuples", &api.cmd_tuples);
#ifdef LIBPQ_HAS_ASYNC_CANCEL
    // All or none: libpq before 17 has no nonblocking cancel and falls back to PQcancel.
    if (!bind(lib, "PQcancelCreate", &api.cancel_create) || !bind(lib, "PQcancelStart", &api.cancel_start) ||
        !bind(lib, "PQcancelPoll", &api.cancel_poll) || !bind(lib, "PQcancelSocket", &api.cancel_socket) ||
        !bind(lib, "PQcancelFinish", &api.cancel_finish)) {
        api.cancel_create = nullptr;
    }
#endif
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

struct PgStream {
    LoadState state = LoadState::Done;
    const char* msg = "";
    int64_t affected = -1;
    char tag[32] = {};
    // The run left before the last result, so the connection is mid-protocol.
    bool abandoned = false;
};

// Chunked mode puts the tag of a row set on its last chunk; the closing empty TUPLES_OK has none.
void note_command(PGresult* res, bool counts, PgStream* out) {
    const char* status = g_pq.cmd_status(res);
    if (!counts && (status == nullptr || status[0] == '\0')) {
        return;
    }
    size_t n = 0;
    while (status != nullptr && status[n] != '\0' && status[n] != ' ' && n + 1 < sizeof out->tag) {
        out->tag[n] = status[n];
        n++;
    }
    out->tag[n] = '\0';
    out->affected = -1;
    const char* tuples = counts ? g_pq.cmd_tuples(res) : nullptr;
    if (tuples != nullptr && tuples[0] != '\0') {
        out->affected = strtoll(tuples, nullptr, 10);
    }
}

// Sends sql and streams every row set into the store, which the caller finishes with out->state and out->msg.
// send_cancel() repeats every 500 ms while want_cancel() holds; abandon() leaves without the last result.
template <class WantCancel, class SendCancel, class Abandon>
void stream_query(PGconn* conn, const char* sql, TableStore* store, WantCancel want_cancel, SendCancel send_cancel,
                  Abandon abandon, char* errbuf, size_t cap, PgStream* out) {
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
            out->state = LoadState::Failed;
            out->msg = "Too many columns";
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
                    out->state = LoadState::Truncated;
                    out->msg = "Result truncated: arena capacity reached";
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
                        out->state = LoadState::Truncated;
                        out->msg = "Result truncated: arena capacity reached";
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
            if (rows % detail::kCancelCheckEveryRows == 0 && want_cancel()) {
                out->state = LoadState::Cancelled;
                draining = true;
                return;
            }
        }
    };

    // A cancel request can reach the server before the query does and be dropped, so repeat it until the query ends.
    uint64_t last_cancel_ns = 0;
    auto next_result = [&]() -> PGresult* {
        while (g_pq.is_busy(conn)) {
            if (abandon()) {
                out->abandoned = true;
                return nullptr;
            }
            if (draining || want_cancel()) {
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

    if (want_cancel()) {
        out->state = LoadState::Cancelled;
    } else if (!g_pq.send_query(conn, sql)) {
        copy_cstr(errbuf, cap, g_pq.error_message(conn));
        out->state = LoadState::Failed;
        out->msg = errbuf;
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
                if (out->state == LoadState::Done) {
                    out->state = LoadState::Failed;
                    out->msg = "COPY is not supported";
                }
                g_pq.clear(res);
                break;
            }
            if (draining) {
                g_pq.clear(res);
                continue;
            }
            if (want_cancel()) {
                out->state = LoadState::Cancelled;
                draining = true;
                g_pq.clear(res);
                continue;
            }
            switch (status) {
                case PGRES_SINGLE_TUPLE:
                case PGRES_TUPLES_CHUNK:
                case PGRES_TUPLES_OK:
                    note_command(res, false, out);
                    consume_rows(res);
                    break;
                // A command fixes no columns, so a SELECT after it still shows; the end creates the empty table.
                case PGRES_COMMAND_OK:
                    note_command(res, true, out);
                    break;
                case PGRES_EMPTY_QUERY:
                    break;
                default:
                    if (!failed) {
                        failed = true;
                        copy_cstr(errbuf, cap, g_pq.result_error_message(res));
                        out->state = LoadState::Failed;
                        out->msg = errbuf;
                    }
                    draining = true;
                    break;
            }
            g_pq.clear(res);
        }
    }

    if (!began && out->state != LoadState::Failed) {
        store->begin_materialized(0);
        began = true;
    }
    publish_schema();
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

    PgStream out;
    stream_query(
        conn, sql_, store, [this] { return cancel_.load(); }, [this] { send_cancel(); }, [] { return false; }, errbuf,
        sizeof errbuf, &out);
    store->finish(out.state, cstr_view(out.msg));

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

namespace {

constexpr uint64_t kCancelRequestNs = 2'000'000'000ull;

TxState tx_state(PGconn* conn) {
    switch (g_pq.transaction_status(conn)) {
        case PQTRANS_IDLE:
            return TxState::Idle;
        case PQTRANS_INTRANS:
            return TxState::Open;
        case PQTRANS_INERROR:
            return TxState::Failed;
        default:
            return TxState::Unknown;
    }
}

}  // namespace

bool PgSession::available() { return ensure_pq(); }

void PgSession::disconnect() {
    if (conn_ != nullptr) {
        g_pq.finish(static_cast<PGconn*>(conn_));
        conn_ = nullptr;
    }
}

// Runs on the worker; the nonblocking request of libpq 17 gives up after 2 s or once the session closes.
void PgSession::send_cancel_request() {
    PGconn* conn = static_cast<PGconn*>(conn_);
#ifdef LIBPQ_HAS_ASYNC_CANCEL
    if (g_pq.cancel_create != nullptr) {
        PGcancelConn* cc = g_pq.cancel_create(conn);
        if (cc != nullptr && g_pq.cancel_start(cc)) {
            const uint64_t deadline = now_ns() + kCancelRequestNs;
            PostgresPollingStatusType state = PGRES_POLLING_WRITING;
            while (state != PGRES_POLLING_OK && state != PGRES_POLLING_FAILED &&
                   !closing_.load(std::memory_order_acquire) && now_ns() < deadline) {
                const int fd = g_pq.cancel_socket(cc);
                if (fd < 0) {
                    break;
                }
                const int ready = wait_socket(fd, state == PGRES_POLLING_READING);
                if (ready == 0 || (ready < 0 && errno == EINTR)) {
                    continue;
                }
                state = g_pq.cancel_poll(cc);
            }
        }
        if (cc != nullptr) {
            g_pq.cancel_finish(cc);
        }
        return;
    }
#endif
    if (PGcancel* c = g_pq.get_cancel(conn)) {
        char buf[256];
        g_pq.cancel(c, buf, sizeof buf);
        g_pq.free_cancel(c);
    }
}

void* PgSession::connect_for_run(char* err, size_t cap, LoadState* state) {
    if (conn_ != nullptr) {
        return conn_;
    }
    PGconn* conn = nullptr;
    const Connect connected = connect_polling(conninfo_, cancel_, &conn);
    if (connected == Connect::Ok && g_pq.status(conn) == CONNECTION_OK) {
        conn_ = conn;
        return conn;
    }
    *state = LoadState::Cancelled;
    err[0] = '\0';
    if (connected != Connect::Cancelled) {
        *state = LoadState::Failed;
        copy_cstr(err, cap,
                  connected == Connect::TimedOut ? "Connection timed out"
                  : conn != nullptr          ? g_pq.error_message(conn)
                                             : "Out of memory");
    }
    if (conn != nullptr) {
        g_pq.finish(conn);
    }
    return nullptr;
}

void PgSession::run_worker() {
    TableStore* store = target_;
    RunSummary summary;
    char errbuf[1024];
    LoadState connect_state = LoadState::Failed;
    PGconn* conn = static_cast<PGconn*>(connect_for_run(errbuf, sizeof errbuf, &connect_state));
    if (conn == nullptr) {
        summary_ = summary;
        store->finish(connect_state, cstr_view(errbuf));
        busy_.store(false, std::memory_order_release);
        return;
    }

    PgStream out;
    stream_query(
        conn, sql_, store, [this] { return cancel_.load(std::memory_order_acquire); },
        [this] { send_cancel_request(); }, [this] { return closing_.load(std::memory_order_acquire); }, errbuf,
        sizeof errbuf, &out);
    memcpy(summary.tag, out.tag, sizeof summary.tag);
    summary.affected_rows = out.state == LoadState::Done ? out.affected : -1;
    if (out.abandoned || g_pq.status(conn) != CONNECTION_OK) {
        summary.connection_lost = !out.abandoned;
        if (summary.connection_lost && out.state != LoadState::Failed) {
            out.state = LoadState::Failed;
            out.msg = "The server closed the connection";
        }
        disconnect();
    } else {
        summary.tx = tx_state(conn);
    }
    summary_ = summary;
    store->finish(out.state, cstr_view(out.msg));
    busy_.store(false, std::memory_order_release);
}

namespace {

// Only the UPDATE watches cancel_, so a rollback after a cancel still runs.
template <class SendCancel>
struct PgEdit {
    PGconn* conn;
    const std::atomic<bool>* cancel;
    const std::atomic<bool>* closing;
    SendCancel send_cancel;
    bool lost = false;
    bool abandoned = false;

    bool stop_requested() const {
        return cancel->load(std::memory_order_acquire) || closing->load(std::memory_order_acquire);
    }

    EditExec exec(const char* sql, uint32_t n, const char* const* values, bool watch_cancel, int64_t* count, char* err,
                  size_t cap) {
        err[0] = '\0';
        const bool sent = n == 0 ? g_pq.send_query(conn, sql)
                                 : g_pq.send_query_params(conn, sql, static_cast<int>(n), nullptr, values, nullptr,
                                                          nullptr, 0) != 0;
        if (!sent) {
            copy_cstr(err, cap, g_pq.error_message(conn));
            lost = g_pq.status(conn) != CONNECTION_OK;
            return lost ? EditExec::Lost : EditExec::Error;
        }
        bool errored = false;
        uint64_t last_cancel_ns = 0;
        for (;;) {
            while (g_pq.is_busy(conn)) {
                if (closing->load(std::memory_order_acquire)) {
                    abandoned = true;
                    lost = true;
                    copy_cstr(err, cap, "The connection was closed");
                    return EditExec::Lost;
                }
                if (watch_cancel && cancel->load(std::memory_order_acquire)) {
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
            PGresult* res = g_pq.get_result(conn);
            if (res == nullptr) {
                break;
            }
            const ExecStatusType status = g_pq.result_status(res);
            if (status == PGRES_COMMAND_OK) {
                const char* tuples = g_pq.cmd_tuples(res);
                *count = tuples != nullptr && tuples[0] != '\0' ? strtoll(tuples, nullptr, 10) : -1;
            } else if (status != PGRES_TUPLES_OK && status != PGRES_EMPTY_QUERY && !errored) {
                errored = true;
                copy_cstr(err, cap, g_pq.result_error_message(res));
            }
            g_pq.clear(res);
        }
        if (g_pq.status(conn) != CONNECTION_OK) {
            if (err[0] == '\0') {
                copy_cstr(err, cap, g_pq.error_message(conn));
            }
            lost = true;
            return EditExec::Lost;
        }
        if (errored) {
            return watch_cancel && cancel->load(std::memory_order_acquire) ? EditExec::Cancelled : EditExec::Error;
        }
        return EditExec::Ok;
    }

    EditExec command(const char* sql, char* err, size_t cap) {
        int64_t count = 0;
        const bool rollback = sql[0] == 'R';
        EditExec r = exec(sql, 0, nullptr, false, &count, err, cap);
        // A late cancel request can end the rollback itself.
        for (int retry = 0; rollback && r != EditExec::Lost && retry < 3 &&
                            g_pq.transaction_status(conn) != PQTRANS_IDLE;
             ++retry) {
            r = exec(sql, 0, nullptr, false, &count, err, cap);
        }
        return r;
    }

    EditExec update(const EditStatement& st, int64_t* count, char* err, size_t cap) {
        const char* values[65536 / 16];
        if (st.param_count > sizeof values / sizeof values[0]) {
            copy_cstr(err, cap, "Too many values in one row");
            return EditExec::Error;
        }
        for (uint32_t i = 0; i < st.param_count; ++i) {
            values[i] = st.params[i].kind == CellKind::Null ? nullptr : st.params[i].ptr;
        }
        return exec(st.sql.ptr, st.param_count, values, true, count, err, cap);
    }
};

}  // namespace

void PgSession::run_apply() {
    RunSummary summary;
    char err[512];
    LoadState state = LoadState::Failed;
    PGconn* conn = static_cast<PGconn*>(connect_for_run(err, sizeof err, &state));
    if (conn == nullptr) {
        if (state != LoadState::Cancelled) {
            edit_note_error(&edit_result_, nullptr, -1, err);
        } else {
            edit_result_.cancelled = true;
        }
    } else {
        auto send = [this] { send_cancel_request(); };
        PgEdit<decltype(send)> engine = {conn, &cancel_, &closing_, send};
        run_edit_batch(*batch_, engine, &edit_result_);
        if (engine.lost) {
            summary.connection_lost = !engine.abandoned;
            disconnect();
        } else {
            summary.tx = tx_state(conn);
        }
    }
    copy_cstr(summary.tag, sizeof summary.tag, edit_result_.committed ? "COMMIT" : "ROLLBACK");
    summary_ = summary;
    busy_.store(false, std::memory_order_release);
}

#else

namespace {
bool ensure_pq() { return false; }
}  // namespace

bool PgSource::available() { return false; }

void PgSource::send_cancel() {}

void PgSource::run_worker() {}

bool PgSession::available() { return false; }

void PgSession::disconnect() { conn_ = nullptr; }

void PgSession::send_cancel_request() {}

void PgSession::run_worker() {}

void PgSession::run_apply() {}

void* PgSession::connect_for_run(char*, size_t, LoadState*) { return nullptr; }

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
        copy_cstr(error_, sizeof error_, kPqUnavailable);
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

PgSession::~PgSession() { close(); }

bool PgSession::running() const { return busy_.load(std::memory_order_acquire); }

StrView PgSession::error() const { return cstr_view(error_); }

void PgSession::cancel() { cancel_.store(true, std::memory_order_release); }

void PgSession::join_worker() {
    if (worker_running_) {
        pthread_join(worker_, nullptr);
        worker_running_ = false;
    }
}

bool PgSession::open(const char* conninfo) {
    error_[0] = '\0';
    if (running()) {
        copy_cstr(error_, sizeof error_, "A query is running");
        return false;
    }
    if (conninfo == nullptr || strlen(conninfo) >= sizeof conninfo_) {
        copy_cstr(error_, sizeof error_, "Invalid connection string");
        return false;
    }
    close();
    copy_cstr(conninfo_, sizeof conninfo_, conninfo);
    return true;
}

// The server rolls back a transaction left open; the wipe runs once no worker can read the conninfo.
void PgSession::close() {
    closing_.store(true, std::memory_order_release);
    cancel_.store(true, std::memory_order_release);
    join_worker();
    disconnect();
    wipe(conninfo_, sizeof conninfo_);
    summary_ = RunSummary{};
    cancel_.store(false, std::memory_order_release);
    closing_.store(false, std::memory_order_release);
}

bool PgSession::run_async(StrView sql, TableStore* dst) {
    error_[0] = '\0';
    if (!ensure_pq()) {
        copy_cstr(error_, sizeof error_, kPqUnavailable);
        return false;
    }
    if (running()) {
        copy_cstr(error_, sizeof error_, "A query is running");
        return false;
    }
    if (!is_open()) {
        copy_cstr(error_, sizeof error_, "No connection");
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
    dst->reset();
    target_ = dst;
    applying_ = false;
    return start_worker();
}

bool PgSession::start_worker() {
    cancel_.store(false, std::memory_order_release);
    busy_.store(true, std::memory_order_release);
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INITIATED, 0);
    const int rc = pthread_create(&worker_, &attr, &PgSession::worker_main, this);
    pthread_attr_destroy(&attr);
    if (rc != 0) {
        busy_.store(false, std::memory_order_release);
        copy_cstr(error_, sizeof error_, "Cannot start worker thread");
        return false;
    }
    worker_running_ = true;
    return true;
}

bool PgSession::apply_async(const EditBatch* batch) {
    error_[0] = '\0';
    if (!ensure_pq()) {
        copy_cstr(error_, sizeof error_, kPqUnavailable);
        return false;
    }
    if (running()) {
        copy_cstr(error_, sizeof error_, "A query is running");
        return false;
    }
    if (!is_open()) {
        copy_cstr(error_, sizeof error_, "No connection");
        return false;
    }
    if (batch == nullptr || batch->count == 0 || batch->dialect != SqlDialect::Postgres) {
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

void* PgSession::worker_main(void* self) {
    PgSession* s = static_cast<PgSession*>(self);
    if (s->applying_) {
        s->run_apply();
    } else {
        s->run_worker();
    }
    return nullptr;
}

}  // namespace rova
