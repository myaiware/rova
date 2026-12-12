#include "session.hpp"

#include "core/text.h"

#include <cstdio>
#include <cstring>

namespace rova {

namespace {

constexpr uint32_t kLabelCap = 320;
constexpr uint32_t kStatusCap = 512;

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
};

}  // namespace

struct Session::Text {
    char labels[kTabCount][kLabelCap];
    uint32_t label_len[kTabCount];
    char status[kStatusCap];
    uint32_t status_len;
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
    GridViewport results = chrome_view_.results_viewport(chrome_view_.layout(false, 0));
    for (Tab& t : tabs_) {
        t.grid.set_viewport(results);
    }
}

WorkspaceLayout Session::layout() const {
    return chrome_view_.layout(false, 0);
}

uint32_t Session::tab_at(uint32_t position) const {
    return position < visible_tab_count() ? position : active_;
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
    select_tab(kBenchmarkTab);
}

bool Session::select_tab(uint32_t index) {
    if (index >= kTabCount || !tabs_[index].present) {
        return false;
    }
    active_ = index;
    tabs_[index].grid.mark_dirty();
    return true;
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
    return source_.loading() || pg_.loading() || mysql_.loading() ||
           tabs_[active_].store.load_state() == LoadState::Loading;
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
    size_t n = label ? strlen(label) : 0;
    if (n >= sizeof(server_label_)) {
        n = sizeof(server_label_) - 1;
        // Back off to a character boundary so the label stays valid UTF-8.
        while (n > 0 && (static_cast<unsigned char>(label[n]) & 0xC0) == 0x80) {
            n--;
        }
    }
    if (n) {
        memcpy(server_label_, label, n);
    }
    server_label_[n] = 0;
}

StrView Session::server_label() const { return StrView{server_label_, static_cast<uint32_t>(strlen(server_label_))}; }

void Session::build_text(Text* out) const {
    for (uint32_t i = 0; i < kTabCount; i++) {
        Buf b{out->labels[i], kLabelCap, 0};
        b.data[0] = 0;
        if (i == kBenchmarkTab) {
            b.str("Benchmark");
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
    bool changed = tabs_[active_].grid.sync();
    Text next;
    build_text(&next);
    bool text_changed = next.status_len != status_len_ || memcmp(next.status, status_, next.status_len) != 0;
    for (uint32_t i = 0; i < kTabCount && !text_changed; i++) {
        text_changed = next.label_len[i] != label_len_[i] || memcmp(next.labels[i], labels_[i], next.label_len[i]) != 0;
    }
    if (text_changed) {
        memcpy(labels_, next.labels, sizeof(labels_));
        memcpy(label_len_, next.label_len, sizeof(label_len_));
        memcpy(status_, next.status, next.status_len + 1);
        status_len_ = next.status_len;
    }
    return changed || text_changed;
}

WorkspaceChrome Session::workspace_chrome() {
    uint32_t n = visible_tab_count();
    for (uint32_t i = 0; i < n; i++) {
        chrome_tabs_[i] = WorkspaceTab{StrView{labels_[i], label_len_[i]}, i == active_, false, false};
    }
    return WorkspaceChrome{chrome_tabs_, n, false, StrView{status_, status_len_}, StrView{nullptr, 0}};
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
