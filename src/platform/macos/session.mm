// memset_s wipes a password buffer without the compiler dropping the store.
#define __STDC_WANT_LIB_EXT1__ 1

#include "session.hpp"

#include "core/text.h"
#include "render/hud.hpp"

#include <cstdio>
#include <cstring>

namespace rova {

namespace {

constexpr uint32_t kLabelCap = 320;
constexpr uint32_t kStatusCap = 512;
constexpr uint32_t kPlaceholderCap = 256;

struct Buf {
    char* data;
    uint32_t cap;
    uint32_t len;

    void bytes(const char* s, uint32_t n) {
        if (n > cap - 1 - len) {
            n = cap - 1 - len;
        }
        memcpy(data + len, s, n);
        len += n;
        data[len] = 0;
    }
    void str(const char* s) { bytes(s, static_cast<uint32_t>(strlen(s))); }
    void view(StrView v) { bytes(v.ptr, v.len); }
    void u64(uint64_t value) {
        char tmp[40];
        uint32_t n = rova_format_u64_grouped(value, tmp, sizeof(tmp));
        bytes(tmp, n);
    }
    void seconds(uint64_t ns, int decimals) {
        char tmp[40];
        int n = snprintf(tmp, sizeof(tmp), "%.*f s", decimals, static_cast<double>(ns) / 1e9);
        bytes(tmp, n > 0 ? static_cast<uint32_t>(n) : 0);
    }
};

constexpr const char kSep[] = " \xC2\xB7 ";
constexpr const char kRunHint[] = "\xE2\x8C\x98R or \xE2\x8C\x98\xE2\x86\xA9 runs the statement at the cursor, or the selection";

StrView first_line(StrView text) {
    uint32_t n = 0;
    while (n < text.len && text.ptr[n] != '\n' && text.ptr[n] != '\r') {
        n++;
    }
    return {text.ptr, n};
}

bool open_or_failed(TxState tx) { return tx == TxState::Open || tx == TxState::Failed; }

bool ends_transaction(const char* tag) {
    return strcmp(tag, "COMMIT") == 0 || strcmp(tag, "END") == 0 || strcmp(tag, "ROLLBACK") == 0 ||
           strcmp(tag, "ABORT") == 0;
}

// Copies at most cap - 1 bytes and backs off to a character boundary so the copy stays valid UTF-8.
void copy_utf8(char* out, uint32_t cap, const char* text, size_t len) {
    if (len >= cap) {
        len = cap - 1;
        while (len > 0 && (static_cast<unsigned char>(text[len]) & 0xC0) == 0x80) {
            len--;
        }
    }
    if (len) {
        memcpy(out, text, len);
    }
    out[len] = 0;
}

}  // namespace

struct Session::Text {
    char labels[kTabCount][kLabelCap];
    uint32_t label_len[kTabCount];
    char status[kStatusCap];
    uint32_t status_len;
    char placeholder[kPlaceholderCap];
    uint32_t placeholder_len;
};

void Session::set_error(StrView message) {
    uint32_t n = message.len < sizeof(error_) - 1 ? message.len : static_cast<uint32_t>(sizeof(error_) - 1);
    if (n) {
        memcpy(error_, message.ptr, n);
    }
    error_[n] = 0;
}

bool Session::init_benchmark() {
    Tab& bench = tabs_[kBenchmarkTab];
    if (!bench.store.init_procedural(kBenchmarkRows)) {
        snprintf(error_, sizeof(error_), "Could not create the procedural benchmark table");
        return false;
    }
    bench.grid.attach(&bench.store);
    bench.present = true;
    return true;
}

void Session::stop_loaders() {
    source_.cancel_and_wait();
    pg_.cancel_and_wait();
    mysql_.cancel_and_wait();
}

void Session::set_window(const GridViewport& window) {
    chrome_view_.set_viewport(window);
    apply_viewports();
}

// A drag stores the clamped height; a smaller window only clamps the layout, so the editor grows back with it.
void Session::set_editor_height(float height_pt) {
    if (chrome_view_.viewport().height_pt > 0) {
        height_pt = chrome_view_.layout(true, height_pt).editor.h;
    }
    editor_height_pt_ = height_pt;
    apply_viewports();
}

void Session::apply_viewports() {
    GridViewport plain = chrome_view_.results_viewport(chrome_view_.layout(false, 0));
    GridViewport split = chrome_view_.results_viewport(chrome_view_.layout(true, editor_height_pt_));
    for (uint32_t i = 0; i < kTabCount; i++) {
        tabs_[i].grid.set_viewport(i >= kFirstQueryTab ? split : plain);
    }
}

WorkspaceLayout Session::layout() const {
    return chrome_view_.layout(is_query_tab(active_), editor_height_pt_);
}

uint32_t Session::visible_tabs(uint32_t* out) const {
    uint32_t n = 0;
    out[n++] = kBenchmarkTab;
    if (tabs_[kDatabaseTab].present) {
        out[n++] = kDatabaseTab;
    }
    for (uint32_t i = 0; i < query_count_; i++) {
        out[n++] = query_order_[i];
    }
    return n;
}

uint32_t Session::visible_tab_count() const {
    return 1 + (tabs_[kDatabaseTab].present ? 1 : 0) + query_count_;
}

uint32_t Session::tab_at(uint32_t position) const {
    uint32_t order[kTabCount];
    uint32_t n = visible_tabs(order);
    return position < n ? order[position] : active_;
}

bool Session::shows_grid() const {
    return !is_query_tab(active_) || placeholder_len_ == 0;
}

void Session::set_char_width_all(float advance_pt) {
    for (Tab& t : tabs_) {
        t.grid.set_char_width(advance_pt);
    }
}

bool Session::load_current() {
    Tab& db = tabs_[kDatabaseTab];
    stop_loaders();
    db.store.reset();
    bool ok = false;
    if (kind_ == DbKind::Sqlite) {
        ok = source_.load_table_async(table_index_, &db.store);
        if (!ok) {
            set_error(source_.error());
        }
    } else if (kind_ == DbKind::Postgres) {
        ok = pg_.query_async(server_url_, StrView{server_sql_, static_cast<uint32_t>(strlen(server_sql_))}, &db.store);
        if (!ok) {
            set_error(pg_.error());
        }
    } else if (kind_ == DbKind::Mysql) {
        ok = mysql_.query_async(server_url_, StrView{server_sql_, static_cast<uint32_t>(strlen(server_sql_))},
                                &db.store);
        if (!ok) {
            set_error(mysql_.error());
        }
    }
    db.grid.attach(&db.store);
    db.present = true;
    return ok;
}

bool Session::open_sqlite(const char* path, const char* table) {
    {
        SqliteSource probe;
        if (!probe.open(path)) {
            set_error(probe.error());
            return false;
        }
        if (probe.table_count() == 0) {
            snprintf(error_, sizeof(error_), "The database contains no tables");
            return false;
        }
    }
    close_database();
    if (!source_.open(path)) {
        set_error(source_.error());
        return false;
    }
    kind_ = DbKind::Sqlite;
    table_index_ = 0;
    if (table) {
        int32_t found = source_.find_table(StrView{table, static_cast<uint32_t>(strlen(table))});
        if (found >= 0) {
            table_index_ = static_cast<uint32_t>(found);
        } else {
            fprintf(stderr, "rova: table '%s' not found, showing the first table\n", table);
        }
    }
    error_[0] = 0;
    if (!load_current()) {
        return false;
    }
    select_tab(kDatabaseTab);
    return true;
}

bool Session::open_postgres(const char* conninfo, const char* sql) {
    if (!PgSource::available()) {
        snprintf(error_, sizeof(error_), "%s",
                 ROVA_HAVE_LIBPQ ? "PostgreSQL support is not available (libpq not found)" : "PostgreSQL support not built");
        return false;
    }
    return open_server(DbKind::Postgres, conninfo, sql);
}

bool Session::open_mysql(const char* url, const char* sql) {
    if (!MysqlSource::available()) {
        snprintf(error_, sizeof(error_), "%s",
                 ROVA_HAVE_MYSQL ? "MySQL support is not available (libmysqlclient not found or a different version)"
                                 : "MySQL support not built");
        return false;
    }
    char decoded[sizeof(server_url_)];
    MysqlUrl parsed;
    const char* why = nullptr;
    if (!parse_mysql_url(StrView{url, static_cast<uint32_t>(strlen(url))}, decoded, sizeof(decoded), &parsed, &why)) {
        snprintf(error_, sizeof(error_), "Invalid MySQL URL: %s", why);
        return false;
    }
    return open_server(DbKind::Mysql, url, sql);
}

// Checks run before close_database() so a bad request keeps the open database.
bool Session::open_server(DbKind kind, const char* url, const char* sql) {
    if (strlen(url) >= sizeof(server_url_) || strlen(sql) >= sizeof(server_sql_)) {
        snprintf(error_, sizeof(error_), "Connection string or query too long");
        return false;
    }
    close_database();
    snprintf(server_url_, sizeof(server_url_), "%s", url);
    snprintf(server_sql_, sizeof(server_sql_), "%s", sql);
    kind_ = kind;
    error_[0] = 0;
    if (!load_current()) {
        return false;
    }
    select_tab(kDatabaseTab);
    return true;
}

bool Session::run_sql(const char* sql) {
    if (kind_ != DbKind::Postgres && kind_ != DbKind::Mysql) {
        snprintf(error_, sizeof(error_), "Open a PostgreSQL or MySQL connection first");
        return false;
    }
    if (sql == nullptr || sql[0] == 0) {
        snprintf(error_, sizeof(error_), "Enter a query");
        return false;
    }
    if (strlen(sql) >= sizeof(server_sql_)) {
        snprintf(error_, sizeof(error_), "Query too long");
        return false;
    }
    snprintf(server_sql_, sizeof(server_sql_), "%s", sql);
    error_[0] = 0;
    bool ok = load_current();
    select_tab(kDatabaseTab);
    return ok;
}

void Session::close_database() {
    if (kind_ == DbKind::None) {
        return;
    }
    stop_loaders();
    source_.close();
    Tab& db = tabs_[kDatabaseTab];
    db.store.reset();
    db.present = false;
    kind_ = DbKind::None;
    table_index_ = 0;
    server_url_[0] = 0;
    server_sql_[0] = 0;
    server_label_[0] = 0;
    if (active_ == kDatabaseTab) {
        select_tab(kBenchmarkTab);
    }
}

bool Session::can_open_query_tab() const {
    return kind_ != DbKind::None && query_count_ < kMaxQueryTabs;
}

int32_t Session::open_query_tab() {
    if (kind_ == DbKind::None) {
        snprintf(error_, sizeof(error_), "Open a connection first");
        return -1;
    }
    uint32_t index = kFirstQueryTab;
    while (index < kTabCount && tabs_[index].present) {
        index++;
    }
    if (index == kTabCount) {
        snprintf(error_, sizeof(error_), "%u query tabs are open, close one first", kMaxQueryTabs);
        return -1;
    }
    QueryTab& q = query(index);
    StrView label = server_label();
    if (kind_ == DbKind::Sqlite) {
        StrView path = source_.path();
        if (path.len >= sizeof(q.url)) {
            snprintf(error_, sizeof(error_), "The database path is too long");
            return -1;
        }
        memcpy(q.url, path.ptr, path.len);
        q.url[path.len] = 0;
        if (!q.sqlite.open(q.url)) {
            set_error(q.sqlite.error());
            q.url[0] = 0;
            return -1;
        }
        label = source_.file_name();
    } else {
        snprintf(q.url, sizeof(q.url), "%s", server_url_);
        bool opened = kind_ == DbKind::Mysql ? q.mysql.open(q.url) : q.pg.open(q.url);
        if (!opened) {
            set_error(kind_ == DbKind::Mysql ? q.mysql.error() : q.pg.error());
            memset_s(q.url, sizeof(q.url), 0, sizeof(q.url));
            return -1;
        }
        if (label.len == 0) {
            label = kind_ == DbKind::Mysql ? StrView{"MySQL", 5} : StrView{"PostgreSQL", 10};
        }
    }
    copy_utf8(q.label, sizeof(q.label), label.ptr, label.len);
    q.kind = kind_;
    q.number = ++next_query_number_;
    q.ran = false;
    q.tx_before = TxState::Unknown;
    q.close_when_done = false;
    q.quit_commit = false;
    q.started_ns = 0;
    q.finished_ns = 0;
    q.note[0] = 0;
    Tab& t = tabs_[index];
    t.grid.attach(nullptr);
    t.present = true;
    query_order_[query_count_++] = index;
    error_[0] = 0;
    select_tab(index);
    return static_cast<int32_t>(index);
}

bool Session::run_query(uint32_t index, StrView sql) {
    if (!is_query_tab(index)) {
        return false;
    }
    QueryTab& q = query(index);
    Tab& t = tabs_[index];
    t.grid.mark_dirty();
    if (sql.ptr == nullptr || sql.len == 0) {
        set_query_note(index, "Enter a query");
        return false;
    }
    if (running_of(q)) {
        set_query_note(index, "A query is running, \xE2\x8C\x98. stops it");
        return false;
    }
    const TxState before = q.ran ? summary_of(q).tx : TxState::Unknown;
    bool ok = false;
    StrView why = {nullptr, 0};
    if (q.kind == DbKind::Sqlite) {
        ok = q.sqlite.run_async(sql, &t.store);
        why = q.sqlite.error();
    } else if (q.kind == DbKind::Postgres) {
        ok = q.pg.run_async(sql, &t.store);
        why = q.pg.error();
    } else if (q.kind == DbKind::Mysql) {
        ok = q.mysql.run_async(sql, &t.store);
        why = q.mysql.error();
    }
    if (!ok) {
        copy_utf8(q.note, sizeof(q.note), why.ptr ? why.ptr : "Could not run the query", why.ptr ? why.len : 22);
        return false;
    }
    t.grid.attach(&t.store);
    q.ran = true;
    q.tx_before = before;
    q.started_ns = monotonic_ns();
    q.finished_ns = 0;
    q.note[0] = 0;
    return true;
}

void Session::stop_query(uint32_t index) {
    if (!is_query_tab(index)) {
        return;
    }
    QueryTab& q = query(index);
    q.sqlite.cancel();
    q.pg.cancel();
    q.mysql.cancel();
    tabs_[index].grid.mark_dirty();
}

bool Session::close_tab(uint32_t index) {
    if (!is_query_tab(index)) {
        return false;
    }
    QueryTab& q = query(index);
    q.sqlite.close();
    q.pg.close();
    q.mysql.close();
    memset_s(q.url, sizeof(q.url), 0, sizeof(q.url));
    q.kind = DbKind::None;
    q.ran = false;
    q.tx_before = TxState::Unknown;
    q.close_when_done = false;
    q.quit_commit = false;
    q.label[0] = 0;
    q.note[0] = 0;
    Tab& t = tabs_[index];
    t.grid.attach(nullptr);
    t.store.release();
    t.present = false;

    uint32_t position = 0;
    while (position < query_count_ && query_order_[position] != index) {
        position++;
    }
    for (uint32_t i = position; i + 1 < query_count_; i++) {
        query_order_[i] = query_order_[i + 1];
    }
    query_count_ -= position < query_count_ ? 1 : 0;
    if (active_ == index) {
        if (position < query_count_) {
            select_tab(query_order_[position]);
        } else if (query_count_ > 0) {
            select_tab(query_order_[query_count_ - 1]);
        } else if (!select_tab(kDatabaseTab)) {
            select_tab(kBenchmarkTab);
        }
    }
    return true;
}

bool Session::query_running(uint32_t index) const {
    if (!is_query_tab(index)) {
        return false;
    }
    return running_of(query(index));
}

const RunSummary& Session::summary_of(const QueryTab& q) {
    return q.kind == DbKind::Mysql ? q.mysql.summary() : q.kind == DbKind::Postgres ? q.pg.summary() : q.sqlite.summary();
}

bool Session::running_of(const QueryTab& q) {
    return q.kind == DbKind::Mysql ? q.mysql.running() : q.kind == DbKind::Postgres ? q.pg.running() : q.sqlite.running();
}

bool Session::run_transaction_command(uint32_t index, TxCommand command) {
    static constexpr char kBegin[] = "BEGIN";
    static constexpr char kCommit[] = "COMMIT";
    static constexpr char kRollback[] = "ROLLBACK";
    StrView sql = command == TxCommand::Begin    ? StrView{kBegin, sizeof(kBegin) - 1}
                  : command == TxCommand::Commit ? StrView{kCommit, sizeof(kCommit) - 1}
                                                 : StrView{kRollback, sizeof(kRollback) - 1};
    return run_query(index, sql);
}

// While a statement runs, the state it started from stands in for the one it will end in.
bool Session::has_open_transaction(uint32_t index) const {
    if (!is_query_tab(index) || !query(index).ran) {
        return false;
    }
    const QueryTab& q = query(index);
    return open_or_failed(running_of(q) ? q.tx_before : summary_of(q).tx);
}

bool Session::transaction_failed(uint32_t index) const {
    if (!is_query_tab(index) || !query(index).ran) {
        return false;
    }
    const QueryTab& q = query(index);
    return (running_of(q) ? q.tx_before : summary_of(q).tx) == TxState::Failed;
}

uint32_t Session::open_transaction_count() const {
    uint32_t n = 0;
    for (uint32_t i = 0; i < query_count_; i++) {
        n += has_open_transaction(query_order_[i]) ? 1 : 0;
    }
    return n;
}

uint32_t Session::failed_transaction_count() const {
    uint32_t n = 0;
    for (uint32_t i = 0; i < query_count_; i++) {
        n += transaction_failed(query_order_[i]) ? 1 : 0;
    }
    return n;
}

bool Session::commit_and_close(uint32_t index) {
    if (!run_transaction_command(index, TxCommand::Commit)) {
        return false;
    }
    query(index).close_when_done = true;
    return true;
}

bool Session::take_closed_query(uint32_t* number) {
    if (closed_count_ == 0) {
        return false;
    }
    *number = closed_numbers_[--closed_count_];
    return true;
}

bool Session::commit_all() {
    for (uint32_t i = 0; i < query_count_; i++) {
        if (has_open_transaction(query_order_[i]) && running_of(query(query_order_[i]))) {
            return false;
        }
    }
    for (uint32_t i = 0; i < query_count_; i++) {
        uint32_t index = query_order_[i];
        QueryTab& q = query(index);
        q.quit_commit = false;
        if (has_open_transaction(index) && !transaction_failed(index) && !running_of(q) &&
            run_transaction_command(index, TxCommand::Commit)) {
            q.quit_commit = true;
        }
    }
    return true;
}

CommitState Session::commit_state(uint32_t* failed_index) const {
    CommitState state = CommitState::None;
    for (uint32_t i = 0; i < query_count_; i++) {
        uint32_t index = query_order_[i];
        const QueryTab& q = query(index);
        if (!q.quit_commit) {
            continue;
        }
        if (running_of(q)) {
            return CommitState::Running;
        }
        if (!commit_went_through(index)) {
            *failed_index = index;
            return CommitState::Failed;
        }
        state = CommitState::Done;
    }
    return state;
}

// PostgreSQL answers COMMIT in a failed transaction with the tag ROLLBACK and no error.
bool Session::commit_went_through(uint32_t index) const {
    const RunSummary& r = summary_of(query(index));
    return r.tx == TxState::Idle && tabs_[index].store.load_state() == LoadState::Done &&
           strcmp(r.tag, "ROLLBACK") != 0;
}

void Session::close_finished_commits() {
    for (uint32_t i = 0; i < query_count_;) {
        uint32_t index = query_order_[i];
        QueryTab& q = query(index);
        if (!q.close_when_done || running_of(q)) {
            i++;
            continue;
        }
        q.close_when_done = false;
        if (!commit_went_through(index)) {
            i++;
            continue;
        }
        uint32_t number = q.number;
        close_tab(index);
        if (closed_count_ < kMaxQueryTabs) {
            closed_numbers_[closed_count_++] = number;
        }
    }
}

uint32_t Session::query_number(uint32_t index) const {
    return is_query_tab(index) ? query(index).number : 0;
}

SqlDialect Session::query_dialect(uint32_t index) const {
    DbKind kind = is_query_tab(index) ? query(index).kind : kind_;
    return kind == DbKind::Mysql ? SqlDialect::Mysql : kind == DbKind::Sqlite ? SqlDialect::Sqlite : SqlDialect::Postgres;
}

void Session::set_query_note(uint32_t index, const char* note) {
    if (is_query_tab(index)) {
        copy_utf8(query(index).note, sizeof(query(index).note), note, strlen(note));
        tabs_[index].grid.mark_dirty();
    }
}

bool Session::select_tab(uint32_t index) {
    if (index >= kTabCount || !tabs_[index].present) {
        return false;
    }
    active_ = index;
    tabs_[index].grid.mark_dirty();
    return true;
}

bool Session::step_tab(int direction) {
    uint32_t order[kTabCount];
    uint32_t n = visible_tabs(order);
    uint32_t position = 0;
    while (position < n && order[position] != active_) {
        position++;
    }
    if (n < 2 || position == n) {
        return false;
    }
    return select_tab(order[(position + (direction < 0 ? n - 1 : 1)) % n]);
}

bool Session::step_table(int direction) {
    if (kind_ != DbKind::Sqlite || source_.table_count() < 2) {
        return false;
    }
    uint32_t n = source_.table_count();
    table_index_ = (table_index_ + (direction < 0 ? n - 1 : 1)) % n;
    load_current();
    return true;
}

bool Session::reload() {
    if (kind_ == DbKind::None) {
        return false;
    }
    load_current();
    return true;
}

bool Session::busy() const {
    if (source_.loading() || pg_.loading() || mysql_.loading()) {
        return true;
    }
    for (uint32_t i = 0; i < query_count_; i++) {
        if (query_running(query_order_[i])) {
            return true;
        }
    }
    return tabs_[active_].store.load_state() == LoadState::Loading;
}

StrView Session::db_file_name() const {
    return kind_ == DbKind::Sqlite ? source_.file_name() : StrView{nullptr, 0};
}

StrView Session::table_title() const {
    return kind_ == DbKind::Sqlite ? source_.table_name(table_index_) : StrView{nullptr, 0};
}

StrView Session::server_sql() const {
    bool server = kind_ == DbKind::Postgres || kind_ == DbKind::Mysql;
    return server ? StrView{server_sql_, static_cast<uint32_t>(strlen(server_sql_))} : StrView{nullptr, 0};
}

void Session::set_server_label(const char* label) {
    copy_utf8(server_label_, sizeof(server_label_), label ? label : "", label ? strlen(label) : 0);
}

StrView Session::server_label() const { return StrView{server_label_, static_cast<uint32_t>(strlen(server_label_))}; }

void Session::build_text(Text* out, uint64_t now_ns) const {
    for (uint32_t i = 0; i < kTabCount; i++) {
        Buf b{out->labels[i], kLabelCap, 0};
        b.data[0] = 0;
        if (i == kBenchmarkTab) {
            b.str("Benchmark");
        } else if (i >= kFirstQueryTab) {
            if (tabs_[i].present) {
                b.str("Query ");
                b.u64(query(i).number);
            }
        } else if (kind_ == DbKind::Sqlite) {
            b.view(source_.file_name());
            b.str(" \xE2\x80\xBA ");
            b.view(source_.table_name(table_index_));
        } else if (server_label_[0]) {
            b.str(server_label_);
        } else {
            b.str(kind_ == DbKind::Mysql ? "MySQL" : "PostgreSQL");
        }
        out->label_len[i] = b.len;
    }

    Buf s{out->status, kStatusCap, 0};
    s.data[0] = 0;
    out->placeholder[0] = 0;
    out->placeholder_len = 0;
    if (prompt_active_) {
        s.str("Go to row: ");
        s.bytes(prompt_, prompt_len_);
        s.str("\xE2\x96\x8F  \xE2\x8F\x8E jump \xC2\xB7 esc cancel");
    } else if (active_ == kBenchmarkTab) {
        const TableStore& store = tabs_[kBenchmarkTab].store;
        s.u64(store.row_count());
        s.str(" rows \xC3\x97 ");
        s.u64(store.column_count());
        s.str(" columns \xC2\xB7 procedural");
        if (kind_ == DbKind::None) {
            s.str(" \xC2\xB7 \xE2\x8C\x98N new connection");
        }
    } else if (is_query_tab(active_)) {
        const QueryTab& q = query(active_);
        const TableStore& store = tabs_[active_].store;
        const bool command = store.schema_ready() && store.column_count() == 0;
        s.str(q.label);
        LoadState state = store.load_state();
        if (q.note[0]) {
            s.str(kSep);
            s.str(q.note);
        } else if (!q.ran) {
            s.str(kSep);
            s.str(q.kind == DbKind::Mysql ? "MySQL" : q.kind == DbKind::Sqlite ? "SQLite" : "PostgreSQL");
        } else if (q.finished_ns == 0) {
            s.str(kSep);
            s.str("running\xE2\x80\xA6 ");
            s.seconds(now_ns - q.started_ns, 1);
            if (store.row_count() > 0) {
                s.str(kSep);
                s.u64(store.row_count());
                s.str(" rows");
            }
        } else {
            const RunSummary& r = summary_of(q);
            s.str(kSep);
            if (state == LoadState::Failed) {
                s.view(first_line(store.status_message()));
            } else if (command && state == LoadState::Done) {
                s.str(r.tag[0] ? r.tag : "Done");
                if (r.affected_rows >= 0) {
                    s.str(kSep);
                    s.u64(static_cast<uint64_t>(r.affected_rows));
                    s.str(r.affected_rows == 1 ? " row affected" : " rows affected");
                }
            } else {
                s.u64(store.row_count());
                s.str(store.row_count() == 1 ? " row" : " rows");
                if (state == LoadState::Truncated) {
                    s.str(" \xC2\xB7 truncated");
                } else if (state == LoadState::Cancelled) {
                    s.str(" \xC2\xB7 stopped");
                }
            }
            s.str(kSep);
            s.seconds(q.finished_ns - q.started_ns, 2);
            // MySQL commits an open transaction on DDL; the other engines end one early only by rolling it back.
            if (r.connection_lost) {
                s.str(open_or_failed(q.tx_before) ? " \xC2\xB7 connection lost, transaction rolled back"
                                                  : " \xC2\xB7 connection lost");
            } else if (open_or_failed(q.tx_before) && r.tx == TxState::Idle && !ends_transaction(r.tag)) {
                s.str(q.kind == DbKind::Mysql && state == LoadState::Done ? " \xC2\xB7 transaction committed"
                                                                          : " \xC2\xB7 transaction rolled back");
            }
            if (r.tx == TxState::Open) {
                s.str(" \xC2\xB7 in transaction");
            } else if (r.tx == TxState::Failed) {
                s.str(" \xC2\xB7 transaction failed, roll back");
            }
        }

        Buf p{out->placeholder, kPlaceholderCap, 0};
        if (!q.ran) {
            p.str(kRunHint);
        } else if (!store.schema_ready() || command) {
            if (q.finished_ns == 0) {
                p.str("Running\xE2\x80\xA6  \xE2\x8C\x98. stops it");
            } else if (state == LoadState::Failed) {
                p.view(first_line(store.status_message()));
            } else if (state == LoadState::Cancelled) {
                p.str("Stopped");
            } else {
                const RunSummary& r = summary_of(q);
                p.str(r.tag[0] ? r.tag : "Statement");
                if (r.affected_rows >= 0) {
                    p.str(kSep);
                    p.u64(static_cast<uint64_t>(r.affected_rows));
                    p.str(r.affected_rows == 1 ? " row affected" : " rows affected");
                } else {
                    p.str(" done");
                }
            }
        }
        out->placeholder_len = p.len;
    } else {
        const TableStore& store = tabs_[kDatabaseTab].store;
        if (kind_ == DbKind::Sqlite) {
            s.view(source_.table_name(table_index_));
            s.str(" (");
            s.u64(table_index_ + 1);
            s.str("/");
            s.u64(source_.table_count());
            s.str(")");
        } else {
            s.str(kind_ == DbKind::Mysql ? "MySQL" : "PostgreSQL");
        }
        LoadState state = store.load_state();
        if (state == LoadState::Failed) {
            s.str(" \xC2\xB7 ");
            s.view(store.status_message());
        } else {
            s.str(" \xC2\xB7 ");
            s.u64(store.row_count());
            s.str(" rows");
            if (state == LoadState::Loading) {
                s.str(" \xC2\xB7 loading\xE2\x80\xA6");
            } else if (state == LoadState::Truncated) {
                s.str(" \xC2\xB7 truncated");
            }
        }
    }
    out->status_len = s.len;
}

bool Session::refresh() {
    uint32_t active_before = active_;
    close_finished_commits();
    bool changed = tabs_[active_].grid.sync() || active_ != active_before;
    uint64_t now = monotonic_ns();
    for (uint32_t i = 0; i < query_count_; i++) {
        uint32_t index = query_order_[i];
        QueryTab& q = query(index);
        if (q.ran && q.finished_ns == 0 && !query_running(index)) {
            q.finished_ns = now;
            q.note[0] = 0;
        }
    }
    Text next;
    build_text(&next, now);
    bool text_changed = next.status_len != status_len_ || memcmp(next.status, status_, next.status_len) != 0 ||
                        next.placeholder_len != placeholder_len_ ||
                        memcmp(next.placeholder, placeholder_, next.placeholder_len) != 0;
    for (uint32_t i = 0; i < kTabCount && !text_changed; i++) {
        text_changed = next.label_len[i] != label_len_[i] || memcmp(next.labels[i], labels_[i], next.label_len[i]) != 0;
    }
    if (text_changed) {
        memcpy(labels_, next.labels, sizeof(labels_));
        memcpy(label_len_, next.label_len, sizeof(label_len_));
        memcpy(status_, next.status, next.status_len + 1);
        status_len_ = next.status_len;
        memcpy(placeholder_, next.placeholder, next.placeholder_len + 1);
        placeholder_len_ = next.placeholder_len;
    }
    return changed || text_changed;
}

WorkspaceChrome Session::workspace_chrome() {
    uint32_t order[kTabCount];
    uint32_t n = visible_tabs(order);
    for (uint32_t i = 0; i < n; i++) {
        uint32_t index = order[i];
        bool query_tab = is_query_tab(index);
        chrome_tabs_[i] = WorkspaceTab{StrView{labels_[index], label_len_[index]}, index == active_, query_tab,
                                       query_tab && query_running(index)};
    }
    StrView placeholder = {nullptr, 0};
    if (is_query_tab(active_)) {
        placeholder = StrView{placeholder_, placeholder_len_};
    }
    return WorkspaceChrome{chrome_tabs_, n, can_open_query_tab(), StrView{status_, status_len_}, placeholder};
}

void Session::prompt_open() {
    prompt_active_ = true;
    prompt_len_ = 0;
    prompt_[0] = 0;
}

void Session::prompt_cancel() {
    prompt_active_ = false;
    prompt_len_ = 0;
}

void Session::prompt_digit(char digit) {
    if (!prompt_active_) {
        prompt_open();
    }
    if (prompt_len_ < 18) {
        prompt_[prompt_len_++] = digit;
        prompt_[prompt_len_] = 0;
    }
}

void Session::prompt_backspace() {
    if (prompt_active_ && prompt_len_ > 0) {
        prompt_[--prompt_len_] = 0;
    }
}

void Session::prompt_commit() {
    if (!prompt_active_) {
        return;
    }
    uint64_t value = 0;
    for (uint32_t i = 0; i < prompt_len_; i++) {
        value = value * 10 + static_cast<uint64_t>(prompt_[i] - '0');
    }
    bool any = prompt_len_ > 0;
    prompt_cancel();
    if (any) {
        go_to_row(value);
    }
}

void Session::go_to_row(uint64_t one_based_row) {
    GridView& grid = tabs_[active_].grid;
    uint64_t rows = tabs_[active_].store.row_count();
    if (rows == 0) {
        return;
    }
    uint64_t row = one_based_row == 0 ? 0 : one_based_row - 1;
    if (row >= rows) {
        row = rows - 1;
    }
    grid.set_cursor(row, grid.cursor_col());
    uint64_t half = grid.visible_row_count() / 2;
    grid.scroll_to_row(row > half ? row - half : 0);
}

}  // namespace rova
