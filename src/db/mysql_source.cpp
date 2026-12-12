#include "db/mysql_source.hpp"

#include "db/load_common.hpp"

#include <cstdio>

#if ROVA_HAVE_MYSQL
#include <dlfcn.h>
#include <errmsg.h>
#include <mysql.h>
#include <netdb.h>
#include <poll.h>
#include <sys/socket.h>
#include <time.h>

#include <algorithm>
#endif

namespace rova {

using detail::copy_cstr;
using detail::wipe;
using detail::cstr_view;

namespace {

constexpr size_t kScratchReserveBytes = size_t(16) << 20;
constexpr uint32_t kUrlBytes = 4096;

char fold(char c) {
    if (c >= 'A' && c <= 'Z') {
        return static_cast<char>(c - 'A' + 'a');
    }
    return c == '-' ? '_' : c;
}

// Case-insensitive, with '-' and '_' treated alike.
bool same_word(StrView s, const char* word) {
    const uint32_t n = static_cast<uint32_t>(strlen(word));
    if (s.len != n) {
        return false;
    }
    for (uint32_t i = 0; i < n; i++) {
        if (fold(s.ptr[i]) != fold(word[i])) {
            return false;
        }
    }
    return true;
}

bool starts_with_word(StrView s, const char* word) {
    const uint32_t n = static_cast<uint32_t>(strlen(word));
    return s.len >= n && same_word(StrView{s.ptr, n}, word);
}

int hex_value(char c) {
    if (c >= '0' && c <= '9') {
        return c - '0';
    }
    if (c >= 'a' && c <= 'f') {
        return c - 'a' + 10;
    }
    if (c >= 'A' && c <= 'F') {
        return c - 'A' + 10;
    }
    return -1;
}

struct Decoder {
    char* buf;
    uint32_t cap;
    uint32_t used;
    const char* why;

    // Percent-decodes one URL part into buf as a C string.
    const char* put(const char* p, uint32_t n) {
        if (why != nullptr) {
            return nullptr;
        }
        char* start = buf + used;
        for (uint32_t i = 0; i < n; i++) {
            char c = p[i];
            if (c == '%') {
                const int hi = i + 2 < n ? hex_value(p[i + 1]) : -1;
                const int lo = i + 2 < n ? hex_value(p[i + 2]) : -1;
                if (hi < 0 || lo < 0 || (hi == 0 && lo == 0)) {
                    why = "bad percent escape";
                    return nullptr;
                }
                c = static_cast<char>(hi * 16 + lo);
                i += 2;
            }
            if (used + 1 >= cap) {
                why = "too long";
                return nullptr;
            }
            buf[used++] = c;
        }
        if (used >= cap) {
            why = "too long";
            return nullptr;
        }
        buf[used++] = '\0';
        return start;
    }
};

bool parse_ssl_mode(StrView v, MysqlSslMode* out) {
    static const struct {
        const char* name;
        MysqlSslMode mode;
    } kModes[] = {
        {"disabled", MysqlSslMode::Disabled},   {"preferred", MysqlSslMode::Preferred},
        {"required", MysqlSslMode::Required},   {"verify_ca", MysqlSslMode::VerifyCa},
        {"verify_identity", MysqlSslMode::VerifyIdentity},
    };
    for (const auto& m : kModes) {
        if (same_word(v, m.name)) {
            *out = m.mode;
            return true;
        }
    }
    return false;
}

bool is_space(char c) { return c == ' ' || c == '\t' || c == '\r' || c == '\n'; }

}  // namespace

bool parse_mysql_url(StrView url, char* buf, uint32_t cap, MysqlUrl* out, const char** why) {
    *out = MysqlUrl{"localhost", nullptr, nullptr, nullptr, nullptr, 0, MysqlSslMode::Default};
    *why = nullptr;
    while (url.len > 0 && is_space(url.ptr[0])) {
        url.ptr++;
        url.len--;
    }
    while (url.len > 0 && is_space(url.ptr[url.len - 1])) {
        url.len--;
    }
    const char* s = url.ptr;
    uint32_t pos = 0;
    if (starts_with_word(url, "mysql://")) {
        pos = 8;
    } else if (starts_with_word(url, "mariadb://")) {
        pos = 10;
    } else {
        *why = "it must start with mysql://";
        return false;
    }

    uint32_t auth_end = pos;
    while (auth_end < url.len && s[auth_end] != '/' && s[auth_end] != '?' && s[auth_end] != '#') {
        auth_end++;
    }
    Decoder d{buf, cap, 0, nullptr};
    uint32_t at = auth_end;
    for (uint32_t i = pos; i < auth_end; i++) {
        if (s[i] == '@') {
            at = i;
        }
    }
    if (at < auth_end) {
        uint32_t colon = pos;
        while (colon < at && s[colon] != ':') {
            colon++;
        }
        out->user = colon > pos ? d.put(s + pos, colon - pos) : nullptr;
        if (colon < at) {
            out->password = d.put(s + colon + 1, at - colon - 1);
        }
        pos = at + 1;
    }

    uint32_t host_start = pos;
    uint32_t host_end = pos;
    uint32_t port_start = auth_end;
    if (pos < auth_end && s[pos] == '[') {
        uint32_t close = pos;
        while (close < auth_end && s[close] != ']') {
            close++;
        }
        if (close == auth_end) {
            *why = "unclosed [ in the host";
            return false;
        }
        host_start = pos + 1;
        host_end = close;
        if (close + 1 < auth_end) {
            if (s[close + 1] != ':') {
                *why = "unexpected text after the host";
                return false;
            }
            port_start = close + 2;
        }
    } else {
        while (host_end < auth_end && s[host_end] != ':') {
            host_end++;
        }
        if (host_end < auth_end) {
            port_start = host_end + 1;
        }
    }
    if (port_start <= auth_end && (port_start < auth_end || (port_start > pos && s[port_start - 1] == ':'))) {
        uint32_t port = 0;
        if (port_start == auth_end) {
            *why = "empty port";
            return false;
        }
        for (uint32_t i = port_start; i < auth_end; i++) {
            if (s[i] < '0' || s[i] > '9' || port > 65535) {
                *why = "port must be a number from 1 to 65535";
                return false;
            }
            port = port * 10 + static_cast<uint32_t>(s[i] - '0');
        }
        if (port == 0 || port > 65535) {
            *why = "port must be a number from 1 to 65535";
            return false;
        }
        out->port = port;
    }
    if (host_end > host_start) {
        const char* host = d.put(s + host_start, host_end - host_start);
        if (host != nullptr && host[0] == '/') {
            out->socket = host;
        } else if (host != nullptr) {
            out->host = host;
        }
    }

    pos = auth_end;
    if (pos < url.len && s[pos] == '/') {
        uint32_t end = pos + 1;
        while (end < url.len && s[end] != '?' && s[end] != '#') {
            end++;
        }
        if (end > pos + 1) {
            out->database = d.put(s + pos + 1, end - pos - 1);
        }
        pos = end;
    }
    if (pos < url.len && s[pos] == '?') {
        pos++;
        while (pos < url.len && s[pos] != '#') {
            uint32_t end = pos;
            while (end < url.len && s[end] != '&' && s[end] != '#') {
                end++;
            }
            uint32_t eq = pos;
            while (eq < end && s[eq] != '=') {
                eq++;
            }
            const StrView key{s + pos, eq - pos};
            const StrView value{s + (eq < end ? eq + 1 : end), eq < end ? end - eq - 1 : 0};
            if (same_word(key, "socket")) {
                out->socket = value.len > 0 ? d.put(value.ptr, value.len) : nullptr;
            } else if (same_word(key, "ssl_mode") || same_word(key, "sslmode")) {
                if (!parse_ssl_mode(value, &out->ssl_mode)) {
                    *why = "ssl-mode must be disabled, preferred, required, verify_ca or verify_identity";
                    return false;
                }
            }
            pos = end < url.len && s[end] == '&' ? end + 1 : end;
        }
    }
    if (d.why != nullptr) {
        *why = d.why;
        return false;
    }
    return true;
}

MysqlSource::~MysqlSource() { cancel_and_wait(); }

bool MysqlSource::loading() const { return busy_.load(std::memory_order_acquire); }

StrView MysqlSource::error() const { return cstr_view(error_); }

#if ROVA_HAVE_MYSQL

static_assert(static_cast<int>(MysqlSslMode::Disabled) == SSL_MODE_DISABLED &&
              static_cast<int>(MysqlSslMode::Preferred) == SSL_MODE_PREFERRED &&
              static_cast<int>(MysqlSslMode::Required) == SSL_MODE_REQUIRED &&
              static_cast<int>(MysqlSslMode::VerifyCa) == SSL_MODE_VERIFY_CA &&
              static_cast<int>(MysqlSslMode::VerifyIdentity) == SSL_MODE_VERIFY_IDENTITY);

namespace {

struct MysqlApi {
    decltype(&mysql_server_init) library_init;
    decltype(&mysql_get_client_version) client_version;
    decltype(&mysql_thread_init) thread_init;
    decltype(&mysql_thread_end) thread_end;
    decltype(&mysql_init) init;
    decltype(&mysql_options) options;
    decltype(&mysql_real_connect_nonblocking) connect;
    decltype(&mysql_real_query_nonblocking) query;
    decltype(&mysql_next_result_nonblocking) next_result;
    decltype(&mysql_more_results) more_results;
    decltype(&mysql_field_count) field_count;
    decltype(&mysql_use_result) use_result;
    decltype(&mysql_num_fields) num_fields;
    decltype(&mysql_fetch_fields) fetch_fields;
    decltype(&mysql_fetch_row_nonblocking) fetch_row;
    decltype(&mysql_fetch_lengths) fetch_lengths;
    decltype(&mysql_free_result) free_result;
    decltype(&mysql_thread_id) thread_id;
    decltype(&mysql_errno) error_number;
    decltype(&mysql_error) error_message;
    decltype(&mysql_close) close;
};

MysqlApi g_my = {};
bool g_my_loaded = false;
pthread_once_t g_my_once = PTHREAD_ONCE_INIT;

template <class Fn>
bool bind(void* lib, const char* name, Fn* out) {
    *out = reinterpret_cast<Fn>(dlsym(lib, name));
    return *out != nullptr;
}

void load_mysql() {
    void* lib = dlopen(ROVA_MYSQL_DYLIB, RTLD_NOW | RTLD_LOCAL);
    if (lib == nullptr) {
        return;
    }
    MysqlApi api = {};
    const bool ok =
        bind(lib, "mysql_server_init", &api.library_init) &&
        bind(lib, "mysql_get_client_version", &api.client_version) &&
        bind(lib, "mysql_thread_init", &api.thread_init) && bind(lib, "mysql_thread_end", &api.thread_end) &&
        bind(lib, "mysql_init", &api.init) && bind(lib, "mysql_options", &api.options) &&
        bind(lib, "mysql_real_connect_nonblocking", &api.connect) &&
        bind(lib, "mysql_real_query_nonblocking", &api.query) &&
        bind(lib, "mysql_next_result_nonblocking", &api.next_result) &&
        bind(lib, "mysql_more_results", &api.more_results) && bind(lib, "mysql_field_count", &api.field_count) &&
        bind(lib, "mysql_use_result", &api.use_result) && bind(lib, "mysql_num_fields", &api.num_fields) &&
        bind(lib, "mysql_fetch_fields", &api.fetch_fields) &&
        bind(lib, "mysql_fetch_row_nonblocking", &api.fetch_row) &&
        bind(lib, "mysql_fetch_lengths", &api.fetch_lengths) && bind(lib, "mysql_free_result", &api.free_result) &&
        bind(lib, "mysql_thread_id", &api.thread_id) && bind(lib, "mysql_errno", &api.error_number) &&
        bind(lib, "mysql_error", &api.error_message) && bind(lib, "mysql_close", &api.close);
    // The socket descriptor is read from the MYSQL struct, so the library must match the headers' release series.
    if (ok && api.client_version() / 100 == MYSQL_VERSION_ID / 100 && api.library_init(0, nullptr, nullptr) == 0) {
        g_my = api;
        g_my_loaded = true;
        return;
    }
    dlclose(lib);
}

bool ensure_mysql() {
    pthread_once(&g_my_once, load_mysql);
    return g_my_loaded;
}

constexpr int kPollSliceMs = 50;
constexpr uint64_t kConnectTimeoutNs = 30'000'000'000ull;
constexpr uint64_t kAddressTimeoutNs = 5'000'000'000ull;
constexpr uint64_t kKillTimeoutNs = 2'000'000'000ull;
constexpr unsigned kBinaryCharset = 63;

uint64_t now_ns() { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

enum class Step : uint8_t { Done, Failed, Cancelled, TimedOut };

// A failed call closes the socket but leaves its number in net.fd, where another thread may have reused it.
int live_fd(const MYSQL* m) { return m->net.vio != nullptr ? m->net.fd : 0; }

// The nonblocking calls do not say which direction they wait on. Nearly every wait is a read,
// so this polls for input and backs off from 1 ms to cover the rest.
template <class Call>
Step drive(MYSQL* m, const std::atomic<bool>* cancel, uint64_t deadline_ns, Call call, net_async_status* status,
           uint64_t tcp_deadline_ns = 0) {
    int backoff_ms = 1;
    for (;;) {
        *status = call();
        if (*status != NET_ASYNC_NOT_READY) {
            return *status == NET_ASYNC_ERROR ? Step::Failed : Step::Done;
        }
        if (cancel != nullptr && cancel->load(std::memory_order_acquire)) {
            return Step::Cancelled;
        }
        // net.fd stays 0 until the TCP handshake completes, and 0 is stdin.
        const int fd = live_fd(m);
        const uint64_t now = now_ns();
        if ((deadline_ns != 0 && now >= deadline_ns) || (fd <= 0 && tcp_deadline_ns != 0 && now >= tcp_deadline_ns)) {
            return Step::TimedOut;
        }
        pollfd p = {fd, POLLIN, 0};
        const int ready = fd > 0 ? poll(&p, 1, backoff_ms) : poll(nullptr, 0, backoff_ms);
        backoff_ms = ready > 0 ? 1 : std::min(backoff_ms * 2, kPollSliceMs);
    }
}

// Freeing an unfinished result first reads every remaining row, so the socket is shut down beforehand.
void abort_connection(MYSQL* m, MYSQL_RES* res) {
    const int fd = live_fd(m);
    if (fd > 0) {
        shutdown(fd, SHUT_RDWR);
    }
    if (res != nullptr) {
        g_my.free_result(res);
    }
    g_my.close(m);
}

MYSQL* connect_to(const MysqlUrl& url, const char* host, const std::atomic<bool>* cancel, uint64_t deadline_ns,
                  uint64_t tcp_deadline_ns, Step* step, unsigned* code, char* err, size_t cap) {
    *code = 0;
    MYSQL* m = g_my.init(nullptr);
    if (m == nullptr) {
        *step = Step::Failed;
        copy_cstr(err, cap, "Out of memory");
        return nullptr;
    }
    g_my.options(m, MYSQL_SET_CHARSET_NAME, "utf8mb4");
    if (url.ssl_mode != MysqlSslMode::Default) {
        const unsigned mode = static_cast<unsigned>(url.ssl_mode);
        g_my.options(m, MYSQL_OPT_SSL_MODE, &mode);
    }
    // The library takes localhost as its default socket even when a port is given.
    if (url.socket == nullptr && url.port != 0) {
        const unsigned tcp = MYSQL_PROTOCOL_TCP;
        g_my.options(m, MYSQL_OPT_PROTOCOL, &tcp);
    }
    net_async_status status;
    *step = drive(
        m, cancel, deadline_ns,
        [&] {
            return g_my.connect(m, host, url.user, url.password, url.database, url.port, url.socket,
                                CLIENT_MULTI_STATEMENTS);
        },
        &status, tcp_deadline_ns);
    if (*step == Step::Done) {
        return m;
    }
    if (*step == Step::Failed) {
        *code = g_my.error_number(m);
        copy_cstr(err, cap, g_my.error_message(m));
    }
    abort_connection(m, nullptr);
    return nullptr;
}

// The nonblocking connect gives up after the first address a name resolves to (::1 for localhost, which an
// IPv4-only server refuses), so each address is tried here. *address receives the one that answered.
MYSQL* open_connection(const MysqlUrl& url, const char* pinned, const std::atomic<bool>* cancel, uint64_t timeout_ns,
                       Step* step, char* err, size_t cap, char* address, size_t address_cap) {
    const uint64_t deadline = now_ns() + timeout_ns;
    unsigned code = 0;
    if (address != nullptr) {
        address[0] = '\0';
    }
    if (pinned != nullptr && pinned[0] != '\0') {
        return connect_to(url, pinned, cancel, deadline, 0, step, &code, err, cap);
    }
    // Same test as the library, which takes only lowercase localhost as its socket.
    const bool socket = url.socket != nullptr || (url.port == 0 && strcmp(url.host, "localhost") == 0);
    addrinfo hints = {};
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    addrinfo* list = nullptr;
    // VERIFY_IDENTITY checks the certificate against the name handed to the library, so the name stays.
    if (socket || url.ssl_mode == MysqlSslMode::VerifyIdentity || getaddrinfo(url.host, nullptr, &hints, &list) != 0) {
        return connect_to(url, url.host, cancel, deadline, 0, step, &code, err, cap);
    }
    *step = Step::Failed;
    copy_cstr(err, cap, "No usable address for the host");
    MYSQL* m = nullptr;
    for (const addrinfo* a = list; a != nullptr; a = a->ai_next) {
        char ip[NI_MAXHOST];
        if (getnameinfo(a->ai_addr, a->ai_addrlen, ip, sizeof ip, nullptr, 0, NI_NUMERICHOST) != 0) {
            continue;
        }
        const uint64_t tcp_deadline = a->ai_next != nullptr ? now_ns() + kAddressTimeoutNs : 0;
        m = connect_to(url, ip, cancel, deadline, tcp_deadline, step, &code, err, cap);
        if (m != nullptr) {
            if (address != nullptr) {
                copy_cstr(address, address_cap, ip);
            }
            break;
        }
        // Only an address that refused or never answered the TCP connect is worth trying the next one.
        const bool unreachable =
            *step == Step::TimedOut ? now_ns() < deadline : *step == Step::Failed && code == CR_CONN_HOST_ERROR;
        if (!unreachable) {
            break;
        }
    }
    freeaddrinfo(list);
    return m;
}

// Closing the socket does not stop a statement the server is still executing, so a second session asks it to.
// Thread ids are per server, so the session goes to the address the query used.
void kill_query(const MysqlUrl& url, const char* address, unsigned long thread_id) {
    Step step;
    char err[16];
    MYSQL* side = open_connection(url, address, nullptr, kKillTimeoutNs, &step, err, sizeof err, nullptr, 0);
    if (side == nullptr) {
        return;
    }
    char sql[40];
    const int n = snprintf(sql, sizeof sql, "KILL QUERY %lu", thread_id);
    net_async_status status;
    drive(side, nullptr, now_ns() + kKillTimeoutNs,
          [&] { return g_my.query(side, sql, static_cast<unsigned long>(n)); }, &status);
    abort_connection(side, nullptr);
}

// mysql_fetch_row_nonblocking reports any error that ends a stream as CR_COMMANDS_OUT_OF_SYNC,
// so the server is asked for the real one. A lost connection leaves no server to ask.
Step stream_error(MYSQL* m, const std::atomic<bool>* cancel, char* err, size_t cap) {
    if (m->net.vio == nullptr) {
        copy_cstr(err, cap, "Lost connection to MySQL server during query");
        return Step::Done;
    }
    copy_cstr(err, cap, "The query failed while its rows were read");
    static constexpr char kSql[] = "SHOW ERRORS LIMIT 1";
    const uint64_t deadline = now_ns() + kKillTimeoutNs;
    net_async_status status;
    Step step = drive(m, cancel, deadline, [&] { return g_my.query(m, kSql, sizeof kSql - 1); }, &status);
    if (step != Step::Done) {
        return step;
    }
    MYSQL_RES* res = g_my.use_result(m);
    if (res == nullptr) {
        return Step::Failed;
    }
    bool drained = false;
    for (;;) {
        MYSQL_ROW row = nullptr;
        step = drive(m, cancel, deadline, [&] { return g_my.fetch_row(res, &row); }, &status);
        if (step != Step::Done) {
            break;
        }
        if (row == nullptr) {
            drained = true;
            break;
        }
        if (g_my.num_fields(res) >= 3 && row[2] != nullptr) {
            copy_cstr(err, cap, row[2]);
        }
    }
    const int fd = live_fd(m);
    if (!drained && fd > 0) {
        shutdown(fd, SHUT_RDWR);
    }
    g_my.free_result(res);
    return step;
}

CellKind kind_from_field(const MYSQL_FIELD& f) {
    switch (f.type) {
        case MYSQL_TYPE_TINY:
        case MYSQL_TYPE_SHORT:
        case MYSQL_TYPE_LONG:
        case MYSQL_TYPE_INT24:
        case MYSQL_TYPE_LONGLONG:
        case MYSQL_TYPE_YEAR:
            return CellKind::Integer;
        case MYSQL_TYPE_FLOAT:
        case MYSQL_TYPE_DOUBLE:
        case MYSQL_TYPE_DECIMAL:
        case MYSQL_TYPE_NEWDECIMAL:
            return CellKind::Real;
        case MYSQL_TYPE_BIT:
        case MYSQL_TYPE_GEOMETRY:
            return CellKind::Blob;
        // TEXT and BLOB share these types; only the binary charset marks bytes.
        case MYSQL_TYPE_TINY_BLOB:
        case MYSQL_TYPE_MEDIUM_BLOB:
        case MYSQL_TYPE_LONG_BLOB:
        case MYSQL_TYPE_BLOB:
        case MYSQL_TYPE_VAR_STRING:
        case MYSQL_TYPE_STRING:
        case MYSQL_TYPE_VARCHAR:
            return f.charsetnr == kBinaryCharset ? CellKind::Blob : CellKind::Text;
        default:
            return CellKind::Text;
    }
}

}  // namespace

bool MysqlSource::available() { return ensure_mysql(); }

void MysqlSource::run_worker() {
    g_my.thread_init();
    TableStore* store = target_;
    char errbuf[1024];
    char address[NI_MAXHOST];
    Step step = Step::Done;
    MYSQL* m = open_connection(url_, nullptr, &cancel_, kConnectTimeoutNs, &step, errbuf, sizeof errbuf, address,
                               sizeof address);
    if (m == nullptr) {
        if (step == Step::Cancelled) {
            store->finish(LoadState::Cancelled, cstr_view(""));
        } else {
            store->finish(LoadState::Failed, cstr_view(step == Step::TimedOut ? "Connection timed out" : errbuf));
        }
        busy_.store(false, std::memory_order_release);
        g_my.thread_end();
        return;
    }
    const unsigned long thread_id = g_my.thread_id(m);

    LoadState final_state = LoadState::Done;
    const char* final_msg = "";
    bool began = false;
    bool schema_done = false;
    bool teardown = false;
    bool kill = false;
    uint32_t cols = 0;
    uint64_t rows = 0;
    uint64_t seen = 0;
    detail::SchemaProbe probe;
    CellKind kinds[kMaxColumns];
    CellKind cell_kinds[kMaxColumns];
    MYSQL_RES* res = nullptr;

    auto stop = [&](LoadState state, const char* msg, bool server_still_running) {
        final_state = state;
        final_msg = msg;
        teardown = true;
        kill = server_still_running;
    };
    auto server_error = [&] {
        copy_cstr(errbuf, sizeof errbuf, g_my.error_message(m));
        final_state = LoadState::Failed;
        final_msg = errbuf;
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
            store->set_column(c, name, kinds[c], static_cast<uint16_t>(w));
        }
        store->publish_schema();
        store->publish_rows();
    };
    auto begin_from = [&](MYSQL_RES* r) {
        const uint32_t n = g_my.num_fields(r);
        if (!store->begin_materialized(n)) {
            stop(LoadState::Failed, "Too many columns", true);
            return false;
        }
        began = true;
        cols = n;
        probe.init(n);
        const MYSQL_FIELD* fields = g_my.fetch_fields(r);
        for (uint32_t c = 0; c < n; c++) {
            kinds[c] = kind_from_field(fields[c]);
            cell_kinds[c] = kinds[c];
            store->set_column(c, StrView{fields[c].name, fields[c].name_length}, kinds[c], kMinColumnChars);
        }
        return true;
    };
    // Rows of a later result with a different width are read and dropped, as in PgSource. One of the same
    // width keeps its own cell kinds, so its bytes are not drawn as the first result's numbers or text.
    auto stream = [&](MYSQL_RES* r) {
        bool keep = true;
        if (!began) {
            if (!begin_from(r)) {
                return false;
            }
        } else if (g_my.num_fields(r) != cols) {
            keep = false;
        } else {
            const MYSQL_FIELD* fields = g_my.fetch_fields(r);
            for (uint32_t c = 0; c < cols; c++) {
                cell_kinds[c] = kind_from_field(fields[c]);
            }
        }
        net_async_status status;
        for (;;) {
            MYSQL_ROW row = nullptr;
            const Step s = drive(m, &cancel_, 0, [&] { return g_my.fetch_row(r, &row); }, &status);
            if (s == Step::Cancelled) {
                stop(LoadState::Cancelled, "", true);
                return false;
            }
            if (s == Step::Failed || (row == nullptr && g_my.error_number(m) != 0)) {
                if (g_my.error_number(m) != CR_COMMANDS_OUT_OF_SYNC) {
                    server_error();
                } else if (stream_error(m, &cancel_, errbuf, sizeof errbuf) == Step::Cancelled) {
                    stop(LoadState::Cancelled, "", false);
                } else {
                    final_state = LoadState::Failed;
                    final_msg = errbuf;
                }
                teardown = true;
                return false;
            }
            if (row == nullptr) {
                return true;
            }
            if (keep && cols > 0) {
                CellSlice* slots = store->append_row();
                if (slots == nullptr) {
                    stop(LoadState::Truncated, "Result truncated: arena capacity reached", true);
                    return false;
                }
                const unsigned long* lengths = g_my.fetch_lengths(r);
                const bool tracking = rows < detail::kFirstBatchRows;
                for (uint32_t c = 0; c < cols; c++) {
                    const CellKind kind = row[c] == nullptr ? CellKind::Null : cell_kinds[c];
                    const size_t len = row[c] == nullptr ? 0 : static_cast<size_t>(lengths[c]);
                    if (!detail::put_cell(store, &slots[c], kind, row[c], len)) {
                        stop(LoadState::Truncated, "Result truncated: arena capacity reached", true);
                        return false;
                    }
                    if (tracking) {
                        probe.note(c, kind, row[c], len);
                    }
                }
            }
            if (keep) {
                rows++;
                if (rows == detail::kFirstBatchRows) {
                    publish_schema();
                } else if (schema_done && rows % detail::kPublishEveryRows == 0) {
                    store->publish_rows();
                }
            }
            if (++seen % detail::kCancelCheckEveryRows == 0 && cancel_.load(std::memory_order_acquire)) {
                stop(LoadState::Cancelled, "", true);
                return false;
            }
        }
    };

    net_async_status status;
    step = drive(m, &cancel_, 0, [&] { return g_my.query(m, sql_, sql_len_); }, &status);
    for (;;) {
        if (step == Step::Cancelled) {
            stop(LoadState::Cancelled, "", true);
            break;
        }
        if (step == Step::Failed) {
            server_error();
            break;
        }
        if (g_my.field_count(m) > 0) {
            res = g_my.use_result(m);
            if (res == nullptr) {
                server_error();
                teardown = true;
                break;
            }
            if (!stream(res)) {
                break;
            }
            g_my.free_result(res);
            res = nullptr;
        }
        if (!g_my.more_results(m)) {
            break;
        }
        step = drive(m, &cancel_, 0, [&] { return g_my.next_result(m); }, &status);
        if (step == Step::Done && status == NET_ASYNC_COMPLETE_NO_MORE_RESULTS) {
            break;
        }
    }

    if (teardown) {
        if (kill) {
            kill_query(url_, address, thread_id);
        }
        abort_connection(m, res);
    } else {
        g_my.close(m);
    }
    if (!began && final_state != LoadState::Failed) {
        store->begin_materialized(0);
        began = true;
    }
    publish_schema();
    store->finish(final_state, cstr_view(final_msg));
    busy_.store(false, std::memory_order_release);
    g_my.thread_end();
}

#else

namespace {
bool ensure_mysql() { return false; }
}  // namespace

bool MysqlSource::available() { return false; }

void MysqlSource::run_worker() {}

#endif

// Also wipes the decoded URL, which can hold a password, once no worker can read it.
void MysqlSource::cancel_and_wait() {
    if (worker_running_) {
        cancel_.store(true, std::memory_order_release);
        pthread_join(worker_, nullptr);
        worker_running_ = false;
        cancel_.store(false, std::memory_order_release);
        busy_.store(false, std::memory_order_release);
    }
    if (url_buf_ != nullptr) {
        wipe(url_buf_, kUrlBytes);
        url_buf_ = nullptr;
        url_ = {};
    }
}

bool MysqlSource::query_async(const char* url, StrView sql, TableStore* dst) {
    error_[0] = '\0';
    if (!ensure_mysql()) {
        copy_cstr(error_, sizeof error_,
                  ROVA_HAVE_MYSQL ? "MySQL support is not available (libmysqlclient not found or a different version)"
                                  : "MySQL support not built");
        return false;
    }
    if (url == nullptr || dst == nullptr || sql.ptr == nullptr || sql.len == 0) {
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
    char* url_buf = static_cast<char*>(scratch_.alloc(kUrlBytes, 1));
    url_buf_ = url_buf;
    sql_ = static_cast<char*>(scratch_.alloc(static_cast<size_t>(sql.len) + 1, 1));
    if (url_buf == nullptr || sql_ == nullptr) {
        copy_cstr(error_, sizeof error_, "Query too long");
        return false;
    }
    const char* why = nullptr;
    if (!parse_mysql_url(cstr_view(url), url_buf, kUrlBytes, &url_, &why)) {
        snprintf(error_, sizeof error_, "Invalid MySQL URL: %s", why);
        return false;
    }
    memcpy(sql_, sql.ptr, sql.len);
    sql_[sql.len] = '\0';
    sql_len_ = sql.len;

    target_ = dst;
    cancel_.store(false, std::memory_order_release);
    busy_.store(true, std::memory_order_release);
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INITIATED, 0);
    const int rc = pthread_create(&worker_, &attr, &MysqlSource::worker_main, this);
    pthread_attr_destroy(&attr);
    if (rc != 0) {
        busy_.store(false, std::memory_order_release);
        copy_cstr(error_, sizeof error_, "Cannot start worker thread");
        return false;
    }
    worker_running_ = true;
    return true;
}

void* MysqlSource::worker_main(void* self) {
    static_cast<MysqlSource*>(self)->run_worker();
    return nullptr;
}

}  // namespace rova
