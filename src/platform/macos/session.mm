// memset_s wipes a password buffer without the compiler dropping the store.
#define __STDC_WANT_LIB_EXT1__ 1

#include "session.hpp"

#include "core/text.h"
#include "render/hud.hpp"

#include <algorithm>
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

bool same_text(StrView a, StrView b) { return a.len == b.len && (a.len == 0 || memcmp(a.ptr, b.ptr, a.len) == 0); }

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
        height_pt = chrome_view_.layout(true, height_pt, sidebar_shown() ? sidebar_width_pt_ : 0).editor.h;
    }
    editor_height_pt_ = height_pt;
    apply_viewports();
}

void Session::apply_viewports() {
    const float sidebar = sidebar_shown() ? sidebar_width_pt_ : 0;
    const WorkspaceLayout plain_layout = chrome_view_.layout(false, 0, sidebar);
    GridViewport plain = chrome_view_.results_viewport(plain_layout);
    GridViewport split = chrome_view_.results_viewport(chrome_view_.layout(true, editor_height_pt_, sidebar));
    GridViewport table = plain;
    table.top_inset_pt = kTableBarHeightPt;
    GridViewport design = split;
    design.top_inset_pt = kTableBarHeightPt;
    for (uint32_t i = 0; i < kTabCount; i++) {
        tabs_[i].grid.set_viewport(i < kFirstQueryTab ? plain
                                   : is_table_tab(i)  ? table
                                   : is_designer_tab(i) ? design
                                                        : split);
        if (is_diagram_tab(i)) {
            query(i).er_view.set_viewport(plain);
        }
    }
    sidebar_view_.set_viewport(GridViewport{plain_layout.sidebar.w, plain_layout.sidebar.h,
                                            chrome_view_.viewport().scale, 0, 0, 0});
    tabs_[active_].grid.mark_dirty();
}

WorkspaceLayout Session::layout() const {
    return chrome_view_.layout(has_editor_area(active_), editor_height_pt_, sidebar_shown() ? sidebar_width_pt_ : 0);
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
    return !is_query_tab(active_) || (placeholder_len_ == 0 && !query(active_).diagram);
}

bool Session::shows_diagram() const {
    return is_diagram_tab(active_) && placeholder_len_ == 0 && query(active_).er_view.diagram() != nullptr;
}

void Session::set_char_width_all(float advance_pt) {
    for (Tab& t : tabs_) {
        t.grid.set_char_width(advance_pt);
    }
    sidebar_view_.set_char_width(advance_pt);
    if (advance_pt == char_w_pt_) {
        return;
    }
    char_w_pt_ = advance_pt;
    for (uint32_t i = 0; i < query_count_; i++) {
        const uint32_t index = query_order_[i];
        QueryTab& q = query(index);
        if (q.diagram && q.stage == DiagramStage::Ready && q.er_view.diagram() != nullptr) {
            keep_diagram_selection(q);
            build_diagram(index);
        }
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
    copy_utf8(sqlite_path_, sizeof(sqlite_path_), path, strlen(path));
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
    // The objects come over a connection of their own, so the sidebar can list them when the first table fails.
    const bool ok = load_current();
    if (ok) {
        select_tab(kDatabaseTab);
    }
    start_catalog();
    return ok;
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
    const bool ok = load_current();
    if (ok) {
        select_tab(kDatabaseTab);
    }
    start_catalog();
    return ok;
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
    // The model points into the catalog rows, so it goes first.
    schema_.clear();
    catalog_.close();
    schema_pending_ = false;
    sidebar_selected_ = kNoNode;
    sidebar_focused_ = false;
    filter_len_ = 0;
    sidebar_message_[0] = 0;
    sidebar_view_.set_row_count(0);
    Tab& db = tabs_[kDatabaseTab];
    db.store.reset();
    db.present = false;
    kind_ = DbKind::None;
    table_index_ = 0;
    sqlite_path_[0] = 0;
    server_url_[0] = 0;
    server_sql_[0] = 0;
    server_label_[0] = 0;
    if (active_ == kDatabaseTab) {
        select_tab(kBenchmarkTab);
    }
    apply_viewports();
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
    q.table = false;
    q.rerun = false;
    q.diagram = false;
    q.stage = DiagramStage::None;
    q.er_selected = kNoBox;
    q.designer = false;
    q.design_changed = false;
    q.created = false;
    q.preview_text = StrView{"", 0};
    q.design_problem[0] = 0;
    Tab& t = tabs_[index];
    t.grid.attach(nullptr);
    t.present = true;
    query_order_[query_count_++] = index;
    error_[0] = 0;
    apply_viewports();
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
    q.target_checked = false;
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
    q.table = false;
    q.rerun = false;
    q.edits.clear(true);
    q.target.clear();
    q.batch.release();
    q.edit_batch = EditBatch{};
    q.applying = false;
    q.target_checked = false;
    q.updated = 0;
    clear_diagram(q);
    q.er_diagram.release();
    q.er_model.release();
    q.objects.release();
    q.keys.release();
    q.diagram = false;
    q.objects_retried = false;
    q.stage = DiagramStage::None;
    q.er_kept_schema[0] = 0;
    q.er_kept_object[0] = 0;
    q.designer = false;
    q.design_changed = false;
    q.created = false;
    q.design.release();
    q.preview_text = StrView{"", 0};
    q.preview.release();
    q.design_problem[0] = 0;
    Tab& t = tabs_[index];
    t.grid.set_edits(nullptr);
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

const EditResult& Session::edit_result_of(const QueryTab& q) {
    return q.kind == DbKind::Mysql      ? q.mysql.edit_result()
           : q.kind == DbKind::Postgres ? q.pg.edit_result()
                                        : q.sqlite.edit_result();
}

bool Session::run_transaction_command(uint32_t index, TxCommand command) {
    // The command would replace the rows of a table tab, which has no statements for a transaction to hold.
    if (!has_editor(index)) {
        return false;
    }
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
    select_shown_table();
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
    return catalog_.loading() || rows_loading();
}

bool Session::rows_loading() const {
    if (source_.loading() || pg_.loading() || mysql_.loading()) {
        return true;
    }
    for (uint32_t i = 0; i < query_count_; i++) {
        const QueryTab& q = query(query_order_[i]);
        if (query_running(query_order_[i]) || (q.diagram && q.stage != DiagramStage::Ready)) {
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
            if (tabs_[i].present && query(i).table) {
                b.str(query(i).object);
            } else if (tabs_[i].present && query(i).designer) {
                const StrView name = query(i).design.name();
                b.view(name.len > 0 ? name : StrView{"new table", 9});
                b.str(" design");
            } else if (tabs_[i].present && query(i).diagram) {
                b.str(query(i).schema[0] ? query(i).schema : query(i).label);
                b.str(" diagram");
            } else if (tabs_[i].present) {
                b.str("Query ");
                b.u64(query(i).number);
            }
        } else if (kind_ == DbKind::Sqlite) {
            b.view(source_.file_name());
            b.str(" \xE2\x80\xBA ");
            b.view(source_.table_name(table_index_));
        } else {
            b.str(server_label_[0] ? server_label_ : kind_ == DbKind::Mysql ? "MySQL" : "PostgreSQL");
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
    } else if (is_diagram_tab(active_)) {
        const QueryTab& q = query(active_);
        s.str(q.label);
        if (q.schema[0]) {
            s.str(" \xE2\x80\xBA ");
            s.str(q.schema);
        }
        Buf p{out->placeholder, kPlaceholderCap, 0};
        const LoadState objects = q.objects.load_state();
        if (q.stage == DiagramStage::Objects || q.stage == DiagramStage::Keys) {
            s.str(kSep);
            s.str(q.stage == DiagramStage::Keys ? "reading keys\xE2\x80\xA6 " : "reading tables\xE2\x80\xA6 ");
            s.seconds(now_ns - q.started_ns, 1);
            p.str("Reading the tables and keys\xE2\x80\xA6  \xE2\x8C\x98. stops it");
        } else if (q.er_view.diagram() == nullptr) {
            StrView why = first_line(q.objects.status_message());
            if (objects == LoadState::Cancelled) {
                why = {"Stopped", 7};
            } else if (q.note[0]) {
                why = {q.note, static_cast<uint32_t>(strlen(q.note))};
            } else if (why.len == 0) {
                why = {"Could not read the tables", 25};
            }
            s.str(kSep);
            s.view(why);
            p.view(why);
        } else {
            const uint32_t tables = q.er_model.entity_count();
            const uint32_t keys = q.er_model.relation_count();
            s.str(kSep);
            s.u64(tables);
            s.str(tables == 1 ? " table" : " tables");
            s.str(kSep);
            s.u64(keys);
            s.str(keys == 1 ? " key" : " keys");
            if (q.er_model.dangling_count() > 0) {
                s.str(kSep);
                s.u64(q.er_model.dangling_count());
                s.str(" to missing tables");
            }
            if (q.note[0]) {
                s.str(kSep);
                s.str(q.note);
            }
            s.str(kSep);
            s.seconds(q.finished_ns - q.started_ns, 2);
            if (tables == 0) {
                p.str(q.schema[0] ? "No tables in " : "No tables");
                p.str(q.schema);
            }
        }
        out->placeholder_len = p.len;
    } else if (is_designer_tab(active_)) {
        const QueryTab& q = query(active_);
        s.str(q.label);
        if (q.schema[0]) {
            s.str(" \xE2\x80\xBA ");
            s.str(q.schema);
        }
        s.str(kSep);
        if (q.applying) {
            s.str("creating the table\xE2\x80\xA6");
        } else if (q.note[0]) {
            s.str(q.note);
        } else if (q.design_problem[0]) {
            s.str(q.design_problem);
        } else {
            const uint32_t columns = q.design.column_count();
            s.u64(columns);
            s.str(columns == 1 ? " column" : " columns");
            s.str(kSep);
            s.str("\xE2\x8C\x98S creates the table");
        }
    } else if (is_query_tab(active_)) {
        const QueryTab& q = query(active_);
        const TableStore& store = tabs_[active_].store;
        const bool command = store.schema_ready() && store.column_count() == 0;
        s.str(q.label);
        if (q.table) {
            s.str(" \xE2\x80\xBA ");
            s.str(q.object);
        }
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
                if (q.table && check_table_condition(query_dialect(active_), table_filter(active_)) ==
                                   TableCondition::Single) {
                    s.str(" \xC2\xB7 filtered");
                }
                if (q.table && q.sort_column[0]) {
                    s.str(" \xC2\xB7 by ");
                    s.str(q.sort_column);
                    s.str(q.sort_desc ? " \xE2\x86\x93" : " \xE2\x86\x91");
                }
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

        if (q.table && q.updated > 0) {
            s.str(kSep);
            s.u64(q.updated);
            s.str(q.updated == 1 ? " row updated" : " rows updated");
        }
        if (q.table && q.created) {
            s.str(kSep);
            s.str("table created");
        }
        if (q.table && q.edits.count() > 0) {
            s.str(kSep);
            s.u64(q.edits.count());
            if (q.applying) {
                s.str(q.edits.count() == 1 ? " change, applying\xE2\x80\xA6" : " changes, applying\xE2\x80\xA6");
            } else {
                s.str(q.edits.count() == 1 ? " change, \xE2\x8C\x98S applies" : " changes, \xE2\x8C\x98S applies");
            }
        }

        Buf p{out->placeholder, kPlaceholderCap, 0};
        if (q.table) {
            // The filter field covers the strip where the grid writes its own error, so a failed load shows here.
            if (q.finished_ns != 0 && state == LoadState::Failed) {
                p.view(first_line(store.status_message()));
            }
        } else if (!q.ran) {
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
    if (schema_pending_ && !catalog_.loading()) {
        finish_catalog();
        changed = true;
    }
    uint64_t now = monotonic_ns();
    for (uint32_t i = 0; i < query_count_; i++) {
        uint32_t index = query_order_[i];
        QueryTab& q = query(index);
        if (q.applying && !query_running(index)) {
            finish_apply(index);
            changed = true;
        }
        if (q.ran && q.finished_ns == 0 && !query_running(index)) {
            // An apply finished above may have started a reload that is already over.
            q.finished_ns = q.started_ns > now ? monotonic_ns() : now;
            q.note[0] = 0;
        }
        if (q.diagram && q.finished_ns != 0 && !q.rerun &&
            (q.stage == DiagramStage::Objects || q.stage == DiagramStage::Keys)) {
            advance_diagram(index);
            changed = true;
        }
        if (q.rerun && !query_running(index)) {
            q.rerun = false;
            if (q.diagram) {
                start_diagram(index);
            } else {
                run_table(index);
            }
            changed = true;
        }
    }
    Text next;
    // Runs started during this refresh began after `now`.
    build_text(&next, monotonic_ns());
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

void Session::start_catalog() {
    schema_.clear();
    schema_pending_ = false;
    sidebar_selected_ = kNoNode;
    sidebar_message_[0] = 0;
    sidebar_view_.set_row_count(0);
    bool ok = false;
    if (kind_ == DbKind::Sqlite) {
        ok = catalog_.load_sqlite(sqlite_path_);
    } else if (kind_ == DbKind::Postgres) {
        ok = catalog_.load_postgres(server_url_);
    } else if (kind_ == DbKind::Mysql) {
        ok = catalog_.load_mysql(server_url_);
    }
    if (ok) {
        schema_pending_ = true;
    } else {
        const StrView why = catalog_.error();
        copy_utf8(sidebar_message_, sizeof(sidebar_message_), why.ptr ? why.ptr : "", why.len);
    }
    apply_viewports();
}

void Session::finish_catalog() {
    if (catalog_.state() == LoadState::Failed && catalog_.retry_without_view_columns()) {
        return;
    }
    schema_pending_ = false;
    if (catalog_.state() != LoadState::Done || !schema_.build(catalog_.store(), kind_ == DbKind::Sqlite)) {
        const StrView why = catalog_.error();
        const char* text = why.len > 0 ? why.ptr : "Could not read the objects of this database";
        copy_utf8(sidebar_message_, sizeof(sidebar_message_), text, why.len > 0 ? why.len : strlen(text));
        schema_.clear();
    }
    schema_.set_filter(StrView{filter_, filter_len_});
    open_home_schema();
    if (!select_kept_object()) {
        select_shown_table();
    }
    sync_sidebar();
    // Selecting scrolled before the view knew the new row count.
    if (sidebar_selected_ != kNoNode) {
        sidebar_select(sidebar_selected_);
    }
}

// Keeps the sidebar on the table the SQLite database tab shows, also after ⌘] and ⌘[.
void Session::select_shown_table() {
    if (kind_ != DbKind::Sqlite) {
        return;
    }
    const StrView shown = source_.table_name(table_index_);
    for (uint32_t i = 0; i < schema_.node_count(); i++) {
        const SchemaNode& node = schema_.node(i);
        if (schema_.object_of(i) == i && node.label.len == shown.len &&
            (shown.len == 0 || memcmp(node.label.ptr, shown.ptr, shown.len) == 0)) {
            sidebar_select(i);
            return;
        }
    }
}

StrView Session::home_schema(char* decoded, uint32_t cap) const {
    if (kind_ == DbKind::Postgres) {
        return {"public", 6};
    }
    MysqlUrl url{};
    const char* why = nullptr;
    if (kind_ == DbKind::Mysql &&
        parse_mysql_url(StrView{server_url_, static_cast<uint32_t>(strlen(server_url_))}, decoded, cap, &url, &why) &&
        url.database != nullptr) {
        return {url.database, static_cast<uint32_t>(strlen(url.database))};
    }
    return {nullptr, 0};
}

uint32_t Session::home_schema_node() const {
    char decoded[kServerUrlCap];
    const StrView home = home_schema(decoded, sizeof(decoded));
    uint32_t first = kNoNode;
    uint32_t found = kNoNode;
    for (uint32_t i = 0; i < schema_.node_count() && found == kNoNode; i += schema_.node(i).subtree) {
        if (schema_.node(i).kind == SchemaNodeKind::Schema) {
            first = first == kNoNode ? i : first;
            found = home.len > 0 && same_text(schema_.node(i).label, home) ? i : kNoNode;
        }
    }
    memset_s(decoded, sizeof(decoded), 0, sizeof(decoded));
    return found != kNoNode ? found : first;
}

// Opens the groups of the database the connection names, where the user most likely starts.
void Session::open_home_schema() {
    char decoded[kServerUrlCap];
    const StrView home = home_schema(decoded, sizeof(decoded));
    for (uint32_t i = 0; home.len > 0 && i < schema_.node_count(); i += schema_.node(i).subtree) {
        const SchemaNode& node = schema_.node(i);
        if (node.kind == SchemaNodeKind::Schema && node.label.len == home.len &&
            memcmp(node.label.ptr, home.ptr, home.len) == 0) {
            for (uint32_t g = i + 1; g < i + node.subtree; g += schema_.node(g).subtree) {
                schema_.set_expanded(g, true);
            }
            break;
        }
    }
    memset_s(decoded, sizeof(decoded), 0, sizeof(decoded));
}

void Session::sync_sidebar() {
    sidebar_view_.set_row_count(schema_.visible_count());
    tabs_[active_].grid.mark_dirty();
}

void Session::set_sidebar_visible(bool visible) {
    sidebar_visible_ = visible;
    if (!visible) {
        sidebar_focused_ = false;
    }
    apply_viewports();
}

void Session::set_sidebar_width(float width_pt) {
    // The layout reads a width of 0 or less as no sidebar, so a drag past the window edge must stop at the minimum.
    width_pt = std::max(width_pt, kSidebarMinWidthPt);
    if (chrome_view_.viewport().width_pt > 0) {
        width_pt = chrome_view_.layout(false, 0, width_pt).sidebar.w;
    }
    sidebar_width_pt_ = width_pt;
    apply_viewports();
}

void Session::set_sidebar_focused(bool focused) {
    focused = focused && sidebar_shown();
    if (focused != sidebar_focused_) {
        sidebar_focused_ = focused;
        tabs_[active_].grid.mark_dirty();
    }
}

uint32_t Session::sidebar_rows(SidebarRow* out, uint32_t capacity) {
    const uint32_t first = sidebar_view_.first_visible_row();
    const uint32_t total = schema_.visible_count();
    uint32_t count = first < total ? total - first : 0;
    count = std::min({count, capacity, sidebar_view_.visible_row_capacity(), kMaxSidebarBuildRows});
    for (uint32_t i = 0; i < count; i++) {
        const uint32_t index = schema_.visible_node(first + i);
        const SchemaNode& node = schema_.node(index);
        SidebarIcon icon = SidebarIcon::Column;
        StrView detail = node.detail;
        switch (node.kind) {
            case SchemaNodeKind::Schema:
                icon = SidebarIcon::Schema;
                break;
            case SchemaNodeKind::Tables:
            case SchemaNodeKind::Views: {
                icon = SidebarIcon::Folder;
                const uint32_t n = rova_format_u64_grouped(schema_.child_count(index), sidebar_counts_[i],
                                                           sizeof(sidebar_counts_[i]));
                detail = StrView{sidebar_counts_[i], n};
                break;
            }
            case SchemaNodeKind::Table:
                icon = SidebarIcon::Table;
                break;
            case SchemaNodeKind::View:
                icon = SidebarIcon::View;
                break;
            case SchemaNodeKind::MatView:
                icon = SidebarIcon::MatView;
                break;
            case SchemaNodeKind::Column:
                icon = node.pk_position > 0 ? SidebarIcon::KeyColumn : SidebarIcon::Column;
                break;
        }
        SidebarDisclosure disclosure = SidebarDisclosure::None;
        if (schema_.has_children(index)) {
            disclosure = schema_.expanded(index) ? SidebarDisclosure::Expanded : SidebarDisclosure::Collapsed;
        }
        out[i] = SidebarRow{node.label, detail, node.depth, icon, disclosure};
    }
    return count;
}

SidebarChrome Session::sidebar_chrome() const {
    StrView message = {nullptr, 0};
    if (schema_pending_) {
        message = StrView{"Loading objects\xE2\x80\xA6", 18};
    } else if (sidebar_message_[0]) {
        message = StrView{sidebar_message_, static_cast<uint32_t>(strlen(sidebar_message_))};
    } else if (schema_.visible_count() == 0) {
        message = filter_len_ > 0 ? StrView{"No matches", 10} : StrView{"No tables or views", 18};
    }
    const uint32_t row = schema_.row_of(sidebar_selected_);
    return SidebarChrome{StrView{filter_, filter_len_},
                         sidebar_focused_ ? StrView{"Type to filter", 14} : StrView{"Filter", 6}, message,
                         row == kNoNode ? kNoSidebarRow : row, sidebar_focused_};
}

void Session::sidebar_select(uint32_t node) {
    sidebar_selected_ = node;
    const uint32_t row = schema_.row_of(node);
    if (row != kNoNode) {
        sidebar_view_.scroll_to_row(row);
    }
    tabs_[active_].grid.mark_dirty();
}

void Session::sidebar_click(uint32_t row, bool on_disclosure, uint32_t clicks) {
    set_sidebar_focused(true);
    if (row >= schema_.visible_count()) {
        return;
    }
    const uint32_t node = schema_.visible_node(row);
    sidebar_select(node);
    const bool container = schema_.object_of(node) == kNoNode;
    if (on_disclosure || (clicks == 2 && container)) {
        schema_.set_expanded(node, !schema_.expanded(node));
        sync_sidebar();
    } else if (clicks == 2) {
        open_object(schema_.object_of(node));
    }
}

void Session::sidebar_move(int64_t rows) {
    const uint32_t count = schema_.visible_count();
    if (count == 0) {
        return;
    }
    const uint32_t current = schema_.row_of(sidebar_selected_);
    int64_t next = current == kNoNode ? (rows > 0 ? -1 : static_cast<int64_t>(count)) : static_cast<int64_t>(current);
    next = std::clamp<int64_t>(next + rows, 0, static_cast<int64_t>(count) - 1);
    sidebar_select(schema_.visible_node(static_cast<uint32_t>(next)));
}

void Session::sidebar_move_to_end(bool last) {
    const uint32_t count = schema_.visible_count();
    if (count > 0) {
        sidebar_select(schema_.visible_node(last ? count - 1 : 0));
    }
}

void Session::sidebar_left() {
    const uint32_t node = sidebar_selected_;
    if (schema_.row_of(node) == kNoNode) {
        sidebar_move(1);
        return;
    }
    const bool forced_open = filter_len_ > 0 && schema_.object_of(node) == kNoNode;
    if (schema_.has_children(node) && schema_.expanded(node) && !forced_open) {
        schema_.set_expanded(node, false);
        sync_sidebar();
        return;
    }
    const uint32_t parent = schema_.node(node).parent;
    if (parent != kNoNode && schema_.row_of(parent) != kNoNode) {
        sidebar_select(parent);
    }
}

void Session::sidebar_right() {
    const uint32_t node = sidebar_selected_;
    if (schema_.row_of(node) == kNoNode) {
        sidebar_move(1);
        return;
    }
    if (!schema_.has_children(node)) {
        return;
    }
    if (!schema_.expanded(node)) {
        schema_.set_expanded(node, true);
        sync_sidebar();
    } else if (schema_.row_of(node + 1) != kNoNode) {
        sidebar_select(node + 1);
    }
}

bool Session::sidebar_activate() {
    const uint32_t node = sidebar_selected_;
    if (schema_.row_of(node) == kNoNode) {
        return false;
    }
    const uint32_t object = schema_.object_of(node);
    if (object != kNoNode) {
        return open_object(object);
    }
    schema_.set_expanded(node, !schema_.expanded(node));
    sync_sidebar();
    return true;
}

bool Session::open_object(uint32_t node) { return open_table_tab(node) >= 0; }

bool Session::same_connection(const QueryTab& q) const {
    if (q.kind != kind_) {
        return false;
    }
    if (kind_ == DbKind::Sqlite) {
        const StrView path = source_.path();
        return strlen(q.url) == path.len && memcmp(q.url, path.ptr, path.len) == 0;
    }
    return strcmp(q.url, server_url_) == 0;
}

int32_t Session::open_table_tab(uint32_t node) {
    if (node == kNoNode || schema_.object_of(node) != node) {
        snprintf(error_, sizeof(error_), "Select a table or view");
        return -1;
    }
    const StrView schema = schema_.schema_of(node);
    const StrView object = schema_.node(node).label;
    if (schema.len >= sizeof(QueryTab::schema) || object.len >= sizeof(QueryTab::object)) {
        snprintf(error_, sizeof(error_), "The name is too long to query");
        return -1;
    }
    for (uint32_t i = 0; i < query_count_; i++) {
        const uint32_t index = query_order_[i];
        const QueryTab& q = query(index);
        if (q.table && same_connection(q) && strlen(q.schema) == schema.len &&
            memcmp(q.schema, schema.ptr, schema.len) == 0 && strlen(q.object) == object.len &&
            memcmp(q.object, object.ptr, object.len) == 0) {
            select_tab(index);
            return static_cast<int32_t>(index);
        }
    }
    const int32_t opened = open_query_tab();
    if (opened < 0) {
        return -1;
    }
    QueryTab& q = query(static_cast<uint32_t>(opened));
    q.table = true;
    q.target.assign(query_dialect(static_cast<uint32_t>(opened)), schema_, node);
    tabs_[opened].grid.set_edits(&q.edits);
    q.sort_desc = false;
    memcpy(q.schema, schema.ptr, schema.len);
    q.schema[schema.len] = 0;
    memcpy(q.object, object.ptr, object.len);
    q.object[object.len] = 0;
    q.sort_column[0] = 0;
    q.filter[0] = 0;
    apply_viewports();
    run_table(static_cast<uint32_t>(opened));
    return opened;
}

bool Session::run_table(uint32_t index) {
    QueryTab& q = query(index);
    q.updated = 0;
    q.created = false;
    const SqlDialect dialect = query_dialect(index);
    StrView condition{q.filter, static_cast<uint32_t>(strlen(q.filter))};
    const TableCondition check = check_table_condition(dialect, condition);
    if (check == TableCondition::SecondStatement) {
        set_query_note(index, "The filter can hold one condition, without a semicolon");
        tabs_[index].grid.mark_dirty();
        return false;
    }
    if (check == TableCondition::Blank) {
        condition = StrView{nullptr, 0};
    }
    // Room for every name quoted with each character doubled.
    char sql[64 + sizeof(QueryTab::filter) +
             2 * (sizeof(QueryTab::schema) + sizeof(QueryTab::object) + sizeof(QueryTab::sort_column))];
    uint32_t len = 0;
    if (!table_query_sql(dialect, StrView{q.schema, static_cast<uint32_t>(strlen(q.schema))},
                         StrView{q.object, static_cast<uint32_t>(strlen(q.object))}, condition,
                         StrView{q.sort_column, static_cast<uint32_t>(strlen(q.sort_column))}, q.sort_desc, sql,
                         sizeof(sql), &len)) {
        set_query_note(index, "The query of this table is too long");
        return false;
    }
    return run_query(index, StrView{sql, len});
}

bool Session::reload_table(uint32_t index) {
    if (!is_table_tab(index) || edits_pending(index)) {
        return false;
    }
    QueryTab& q = query(index);
    if (running_of(q)) {
        stop_query(index);
        q.rerun = true;
        return true;
    }
    return run_table(index);
}

bool Session::set_table_filter(uint32_t index, StrView condition) {
    if (!is_table_tab(index) || edits_pending(index)) {
        return false;
    }
    QueryTab& q = query(index);
    if (condition.len >= sizeof(q.filter) || (condition.len > 0 && condition.ptr == nullptr)) {
        set_query_note(index, "The filter is too long");
        return false;
    }
    if (condition.len > 0) {
        memcpy(q.filter, condition.ptr, condition.len);
    }
    q.filter[condition.len] = 0;
    return reload_table(index);
}

StrView Session::table_filter(uint32_t index) const {
    if (!is_table_tab(index)) {
        return StrView{nullptr, 0};
    }
    const QueryTab& q = query(index);
    return StrView{q.filter, static_cast<uint32_t>(strlen(q.filter))};
}

bool Session::table_of(uint32_t index, StrView* schema, StrView* object) const {
    if (!is_table_tab(index)) {
        return false;
    }
    const QueryTab& q = query(index);
    *schema = StrView{q.schema, static_cast<uint32_t>(strlen(q.schema))};
    *object = StrView{q.object, static_cast<uint32_t>(strlen(q.object))};
    return true;
}

bool Session::edits_pending(uint32_t index) {
    if (query(index).edits.count() == 0) {
        return false;
    }
    set_query_note(index, "Apply (\xE2\x8C\x98S) or discard the changes first");
    tabs_[index].grid.mark_dirty();
    return true;
}

const char* Session::edit_refusal(uint32_t index, uint64_t row, uint32_t col) {
    if (is_designer_tab(index)) {
        if (query(index).applying) {
            return "The table is being created, \xE2\x8C\x98. stops it";
        }
        if (row >= query(index).design.column_count() || col >= tabs_[index].store.column_count()) {
            return "There is no cell there";
        }
        return design_toggles(index, col) ? "Space, Return or a double click switches it" : nullptr;
    }
    if (!is_table_tab(index)) {
        return "Only a table tab edits its rows";
    }
    QueryTab& q = query(index);
    if (q.applying) {
        return "The changes are being applied, \xE2\x8C\x98. stops them";
    }
    TableStore& store = tabs_[index].store;
    const LoadState state = store.load_state();
    if (running_of(q) || state == LoadState::Loading) {
        return "Wait for the rows to load";
    }
    if ((state != LoadState::Done && state != LoadState::Truncated) || !store.schema_ready()) {
        return "Reload the table (\xE2\x8C\x98R) to edit its rows";
    }
    if (row >= store.row_count() || col >= store.column_count()) {
        return "There is no cell there";
    }
    if (!q.target_checked) {
        q.target_checked = true;
        q.target.bind_result(store);
    }
    if (!q.target.bound()) {
        return q.target.reason();
    }
    if (!EditTarget::column_editable(store, col) || store.cell(row, col).kind == CellKind::Blob) {
        return "A blob cannot be edited as text";
    }
    return nullptr;
}

bool Session::cell_text(uint32_t index, uint64_t row, uint32_t col, StrView* text, bool* null) {
    if (is_designer_tab(index)) {
        const TableDesign& design = query(index).design;
        if (row >= design.column_count()) {
            return false;
        }
        const DesignColumn& c = design.column(static_cast<uint32_t>(row));
        *null = false;
        switch (col) {
            case kDesignName:
                *text = c.name;
                return true;
            case kDesignType:
                *text = c.type;
                return true;
            case kDesignDefault:
                *text = c.default_sql;
                return true;
            case kDesignComment:
                *text = c.comment;
                return design_has_comments(query_dialect(index));
            default:
                return false;
        }
    }
    if (!is_table_tab(index)) {
        return false;
    }
    TableStore& store = tabs_[index].store;
    if (!store.schema_ready() || row >= store.row_count() || col >= store.column_count()) {
        return false;
    }
    if (const PendingEdit* e = query(index).edits.find(row, col)) {
        *text = StrView{e->value, e->len};
        *null = e->kind == CellKind::Null;
        return true;
    }
    const Cell cell = store.cell(row, col);
    *null = cell.kind == CellKind::Null;
    *text = *null ? StrView{"", 0} : cell.text;
    return true;
}

bool Session::edit_cell(uint32_t index, uint64_t row, uint32_t col, StrView text, bool null) {
    if (const char* why = edit_refusal(index, row, col)) {
        set_query_note(index, why);
        return false;
    }
    if (is_designer_tab(index)) {
        StrView shown{};
        bool shown_null = false;
        if (!cell_text(index, row, col, &shown, &shown_null)) {
            return false;
        }
        const StrView value = null ? StrView{"", 0} : text;
        if (same_text(shown, value)) {
            return true;
        }
        QueryTab& q = query(index);
        const DesignText field = col == kDesignName      ? DesignText::Name
                                 : col == kDesignType    ? DesignText::Type
                                 : col == kDesignDefault ? DesignText::Default
                                                         : DesignText::Comment;
        if (!q.design.set_text(static_cast<uint32_t>(row), field, value)) {
            set_query_note(index, q.design.refusal() == DesignRefusal::NulByte
                                      ? "A value cannot hold a NUL character"
                                      : "The design is too large, apply or discard it");
            return false;
        }
        design_edited(index, true, row);
        return true;
    }
    QueryTab& q = query(index);
    q.updated = 0;
    const Cell stored = tabs_[index].store.cell(row, col);
    const bool same = null ? stored.kind == CellKind::Null
                           : stored.kind != CellKind::Null && stored.text.len == text.len &&
                                 (text.len == 0 || memcmp(stored.text.ptr, text.ptr, text.len) == 0);
    if (same) {
        q.edits.remove(row, col);
    } else if (!q.edits.set(row, col, text, null)) {
        set_query_note(index, q.edits.refusal() == EditRefusal::NulByte ? "A value cannot hold a NUL character"
                                                                         : "Too many changes, apply them first");
        return false;
    }
    q.note[0] = 0;
    tabs_[index].grid.mark_dirty();
    return true;
}

bool Session::revert_cell(uint32_t index, uint64_t row, uint32_t col) {
    if (!is_table_tab(index) || query(index).applying || !query(index).edits.remove(row, col)) {
        return false;
    }
    tabs_[index].grid.mark_dirty();
    return true;
}

bool Session::cell_edited(uint32_t index, uint64_t row, uint32_t col) const {
    return is_table_tab(index) && query(index).edits.find(row, col) != nullptr;
}

uint32_t Session::pending_edits(uint32_t index) const {
    if (is_designer_tab(index)) {
        return query(index).design_changed ? 1 : 0;
    }
    return is_table_tab(index) ? query(index).edits.count() : 0;
}

uint32_t Session::tabs_with_pending_designs() const {
    uint32_t n = 0;
    for (uint32_t i = 0; i < query_count_; i++) {
        n += is_designer_tab(query_order_[i]) && query(query_order_[i]).design_changed ? 1 : 0;
    }
    return n;
}

uint32_t Session::tabs_applying_designs() const {
    uint32_t n = 0;
    for (uint32_t i = 0; i < query_count_; i++) {
        n += is_designer_tab(query_order_[i]) && query(query_order_[i]).applying ? 1 : 0;
    }
    return n;
}

bool Session::can_apply(uint32_t index) const {
    if (is_designer_tab(index)) {
        const QueryTab& q = query(index);
        return !q.applying && q.design_problem[0] == 0;
    }
    return is_table_tab(index) && query(index).edits.count() > 0 && !query(index).applying;
}

bool Session::can_discard(uint32_t index) const {
    if (is_designer_tab(index)) {
        return query(index).design_changed && !query(index).applying;
    }
    return is_table_tab(index) && query(index).edits.count() > 0 && !query(index).applying;
}

uint32_t Session::tabs_with_pending_edits() const {
    uint32_t n = 0;
    for (uint32_t i = 0; i < query_count_; i++) {
        n += pending_edits(query_order_[i]) > 0 ? 1 : 0;
    }
    return n;
}

uint32_t Session::tabs_applying_edits() const {
    uint32_t n = 0;
    for (uint32_t i = 0; i < query_count_; i++) {
        n += applying_edits(query_order_[i]) ? 1 : 0;
    }
    return n;
}

bool Session::discard_edits(uint32_t index) {
    if (is_designer_tab(index) && !query(index).applying) {
        QueryTab& q = query(index);
        const SqlDialect dialect = query_dialect(index);
        if (!q.design.reset(design_id_type(dialect), design_id_auto_increment(dialect))) {
            set_query_note(index, "Cannot reserve memory");
            return false;
        }
        q.design_changed = false;
        q.note[0] = 0;
        rebuild_design_rows(index, 0);
        rebuild_design_preview(index);
        return true;
    }
    if (!is_table_tab(index) || query(index).applying) {
        return false;
    }
    query(index).edits.clear(true);
    query(index).note[0] = 0;
    tabs_[index].grid.mark_dirty();
    return true;
}

bool Session::apply_edits(uint32_t index) {
    if (is_designer_tab(index)) {
        return apply_design(index);
    }
    if (!is_table_tab(index)) {
        return false;
    }
    QueryTab& q = query(index);
    Tab& t = tabs_[index];
    t.grid.mark_dirty();
    if (q.edits.count() == 0 || q.applying) {
        return false;
    }
    if (running_of(q)) {
        set_query_note(index, "A query is running, \xE2\x8C\x98. stops it");
        return false;
    }
    if (!q.target_checked) {
        q.target_checked = true;
        q.target.bind_result(t.store);
    }
    if (!q.target.bound()) {
        set_query_note(index, q.target.reason());
        return false;
    }
    if (!build_edit_batch(q.target, q.edits, t.store, q.batch, &q.edit_batch)) {
        set_query_note(index, q.edit_batch.error);
        q.batch.release();
        return false;
    }
    bool ok = false;
    StrView why{nullptr, 0};
    if (q.kind == DbKind::Sqlite) {
        ok = q.sqlite.apply_async(&q.edit_batch);
        why = q.sqlite.error();
    } else if (q.kind == DbKind::Postgres) {
        ok = q.pg.apply_async(&q.edit_batch);
        why = q.pg.error();
    } else if (q.kind == DbKind::Mysql) {
        ok = q.mysql.apply_async(&q.edit_batch);
        why = q.mysql.error();
    }
    if (!ok) {
        copy_utf8(q.note, sizeof(q.note), why.ptr ? why.ptr : "Could not apply the changes", why.ptr ? why.len : 27);
        q.batch.release();
        q.edit_batch = EditBatch{};
        return false;
    }
    q.applying = true;
    q.updated = 0;
    q.note[0] = 0;
    return true;
}

void Session::finish_apply(uint32_t index) {
    if (is_designer_tab(index)) {
        finish_design(index);
        return;
    }
    QueryTab& q = query(index);
    q.applying = false;
    const EditResult& r = edit_result_of(q);
    q.batch.release();
    q.edit_batch = EditBatch{};
    if (r.committed) {
        const uint32_t applied = r.applied;
        q.edits.clear(true);
        run_table(index);
        q.updated = applied;
    } else if (r.cancelled) {
        set_query_note(index, "Stopped, no change was applied");
    } else {
        const StrView message = first_line(StrView{r.message, static_cast<uint32_t>(strlen(r.message))});
        copy_utf8(q.note, sizeof(q.note), message.ptr, message.len);
    }
    tabs_[index].grid.mark_dirty();
}

bool Session::sort_table(uint32_t index, uint32_t col) {
    if (!is_table_tab(index) || edits_pending(index)) {
        return false;
    }
    TableStore& store = tabs_[index].store;
    if (!store.schema_ready() || col >= store.column_count()) {
        return false;
    }
    QueryTab& q = query(index);
    const StrView name = store.column(col).name;
    if (name.len == 0 || name.len >= sizeof(q.sort_column)) {
        set_query_note(index, "This column cannot be sorted by name");
        return false;
    }
    if (strlen(q.sort_column) == name.len && memcmp(q.sort_column, name.ptr, name.len) == 0) {
        if (!q.sort_desc) {
            q.sort_desc = true;
        } else {
            q.sort_column[0] = 0;
            q.sort_desc = false;
        }
    } else {
        memcpy(q.sort_column, name.ptr, name.len);
        q.sort_column[name.len] = 0;
        q.sort_desc = false;
    }
    return reload_table(index);
}

void Session::sidebar_filter_input(StrView text) {
    if (!sidebar_shown() || text.len == 0) {
        return;
    }
    uint32_t room = kMaxSchemaFilter - filter_len_;
    uint32_t n = std::min(text.len, room);
    while (n > 0 && n < text.len && (static_cast<unsigned char>(text.ptr[n]) & 0xC0) == 0x80) {
        n--;
    }
    if (n == 0) {
        return;
    }
    memcpy(filter_ + filter_len_, text.ptr, n);
    filter_len_ += n;
    schema_.set_filter(StrView{filter_, filter_len_});
    // The first match takes the selection, so Return opens it.
    for (uint32_t row = 0; row < schema_.visible_count(); row++) {
        const uint32_t node = schema_.visible_node(row);
        if (schema_.object_of(node) == node) {
            sidebar_selected_ = node;
            break;
        }
    }
    sidebar_view_.scroll_by(-sidebar_view_.scroll_y());
    sync_sidebar();
}

void Session::sidebar_filter_backspace() {
    if (filter_len_ == 0) {
        return;
    }
    do {
        filter_len_--;
    } while (filter_len_ > 0 && (static_cast<unsigned char>(filter_[filter_len_]) & 0xC0) == 0x80);
    schema_.set_filter(StrView{filter_, filter_len_});
    sync_sidebar();
    const uint32_t row = schema_.row_of(sidebar_selected_);
    if (row != kNoNode) {
        sidebar_view_.scroll_to_row(row);
    }
}

bool Session::sidebar_filter_clear() {
    if (filter_len_ == 0) {
        return false;
    }
    filter_len_ = 0;
    schema_.set_filter(StrView{filter_, 0});
    sync_sidebar();
    const uint32_t row = schema_.row_of(sidebar_selected_);
    if (row != kNoNode) {
        sidebar_view_.scroll_to_row(row);
    }
    return true;
}

bool Session::reload_schema() {
    if (kind_ == DbKind::None) {
        return false;
    }
    kept_schema_[0] = 0;
    kept_object_[0] = 0;
    const uint32_t object = sidebar_selected_ == kNoNode ? kNoNode : schema_.object_of(sidebar_selected_);
    if (object != kNoNode) {
        const StrView schema = schema_.schema_of(object);
        const StrView name = schema_.node(object).label;
        if (schema.len < sizeof(kept_schema_) && name.len < sizeof(kept_object_)) {
            memcpy(kept_schema_, schema.ptr, schema.len);
            kept_schema_[schema.len] = 0;
            memcpy(kept_object_, name.ptr, name.len);
            kept_object_[name.len] = 0;
        }
    }
    start_catalog();
    return true;
}

// Selects the object reload_schema() kept again, opening the rows above it.
bool Session::select_kept_object() {
    const StrView kept_schema{kept_schema_, static_cast<uint32_t>(strlen(kept_schema_))};
    const StrView kept_name{kept_object_, static_cast<uint32_t>(strlen(kept_object_))};
    uint32_t found = kNoNode;
    for (uint32_t i = 0; kept_name.len > 0 && i < schema_.node_count() && found == kNoNode; i++) {
        if (schema_.object_of(i) == i && same_text(schema_.node(i).label, kept_name) &&
            same_text(schema_.schema_of(i), kept_schema)) {
            found = i;
        }
    }
    kept_schema_[0] = 0;
    kept_object_[0] = 0;
    if (found == kNoNode) {
        return false;
    }
    reveal_object(found);
    return true;
}

void Session::reveal_object(uint32_t node) {
    bool opened = false;
    for (uint32_t above = 0; above < node; above++) {
        if (above + schema_.node(above).subtree > node && !schema_.expanded(above)) {
            schema_.set_expanded(above, true);
            opened = true;
        }
    }
    if (opened) {
        sync_sidebar();
    }
    sidebar_select(node);
}

uint32_t Session::find_object(StrView schema, StrView name) const {
    for (uint32_t i = 0; i < schema_.node_count(); i++) {
        if (schema_.object_of(i) == i && same_text(schema_.node(i).label, name) &&
            same_text(schema_.schema_of(i), schema)) {
            return i;
        }
    }
    return kNoNode;
}

int32_t Session::open_diagram_tab(uint32_t node) {
    if (kind_ == DbKind::None) {
        snprintf(error_, sizeof(error_), "Open a connection first");
        return -1;
    }
    const bool known = node < schema_.node_count();
    char decoded[kServerUrlCap];
    StrView schema = {"", 0};
    if (kind_ != DbKind::Sqlite) {
        uint32_t at = known ? node : home_schema_node();
        while (at != kNoNode && schema_.node(at).kind != SchemaNodeKind::Schema) {
            at = schema_.node(at).parent;
        }
        // Before the sidebar loaded, the home schema still has a name.
        schema = at != kNoNode ? schema_.node(at).label : home_schema(decoded, sizeof(decoded));
    }
    const uint32_t object = known ? schema_.object_of(node) : kNoNode;
    const bool table = object != kNoNode && schema_.node(object).kind == SchemaNodeKind::Table;
    const int32_t opened = open_diagram(schema, table ? schema_.node(object).label : StrView{"", 0});
    memset_s(decoded, sizeof(decoded), 0, sizeof(decoded));
    return opened;
}

int32_t Session::open_diagram(StrView schema, StrView table) {
    if (kind_ == DbKind::None) {
        snprintf(error_, sizeof(error_), "Open a connection first");
        return -1;
    }
    if (kind_ == DbKind::Sqlite) {
        schema = {"", 0};
    } else if (schema.len == 0) {
        snprintf(error_, sizeof(error_), "There is no schema to draw");
        return -1;
    }
    if (schema.len >= sizeof(QueryTab::schema) || table.len >= sizeof(QueryTab::er_kept_object)) {
        snprintf(error_, sizeof(error_), "The name is too long to query");
        return -1;
    }
    for (uint32_t i = 0; i < query_count_; i++) {
        const uint32_t index = query_order_[i];
        QueryTab& q = query(index);
        if (!q.diagram || !same_connection(q) ||
            !same_text(StrView{q.schema, static_cast<uint32_t>(strlen(q.schema))}, schema)) {
            continue;
        }
        select_tab(index);
        if (table.len > 0 && q.stage != DiagramStage::Ready) {
            copy_utf8(q.er_kept_schema, sizeof(q.er_kept_schema), schema.ptr, schema.len);
            copy_utf8(q.er_kept_object, sizeof(q.er_kept_object), table.ptr, table.len);
        }
        for (uint32_t e = 0; table.len > 0 && e < q.er_model.entity_count(); e++) {
            if (!q.er_model.entity(e).external && same_text(q.er_model.entity(e).name, table)) {
                q.er_selected = e;
                q.er_view.scroll_to_box(e);
                break;
            }
        }
        return static_cast<int32_t>(index);
    }
    const int32_t opened = open_query_tab();
    if (opened < 0) {
        return -1;
    }
    QueryTab& q = query(static_cast<uint32_t>(opened));
    q.diagram = true;
    copy_utf8(q.schema, sizeof(q.schema), schema.ptr, schema.len);
    copy_utf8(q.er_kept_schema, sizeof(q.er_kept_schema), schema.ptr, table.len > 0 ? schema.len : 0);
    copy_utf8(q.er_kept_object, sizeof(q.er_kept_object), table.ptr, table.len);
    q.er_view.scroll_to(0, 0);
    apply_viewports();
    start_diagram(static_cast<uint32_t>(opened));
    return opened;
}

const ErModel* Session::diagram_model(uint32_t index) const {
    return is_diagram_tab(index) && query(index).er_view.diagram() != nullptr ? &query(index).er_model : nullptr;
}

void Session::clear_diagram(QueryTab& q) {
    q.er_generation++;
    q.er_view.set_diagram(nullptr);
    q.er_diagram.clear();
    q.er_model.clear();
    q.er_schema.clear();
    q.er_selected = kNoBox;
}

void Session::keep_diagram_selection(QueryTab& q) {
    if (q.er_selected >= q.er_model.entity_count()) {
        return;
    }
    const ErEntity& entity = q.er_model.entity(q.er_selected);
    copy_utf8(q.er_kept_schema, sizeof(q.er_kept_schema), entity.schema.ptr, entity.schema.len);
    copy_utf8(q.er_kept_object, sizeof(q.er_kept_object), entity.name.ptr, entity.name.len);
}

bool Session::start_diagram(uint32_t index) {
    QueryTab& q = query(index);
    clear_diagram(q);
    // Keys of an earlier read must not meet the tables of this one if the keys never load.
    q.keys.reset();
    q.stage = DiagramStage::Objects;
    q.objects_retried = false;
    q.ran = true;
    q.started_ns = monotonic_ns();
    q.note[0] = 0;
    tabs_[index].grid.mark_dirty();
    if (!run_diagram_step(index, catalog_sql(query_dialect(index)), &q.objects)) {
        q.stage = DiagramStage::Ready;
        return false;
    }
    return true;
}

bool Session::run_diagram_step(uint32_t index, const char* sql, TableStore* store) {
    QueryTab& q = query(index);
    const StrView text = {sql, static_cast<uint32_t>(strlen(sql))};
    bool ok = false;
    StrView why = {nullptr, 0};
    if (q.kind == DbKind::Sqlite) {
        ok = q.sqlite.run_async(text, store);
        why = q.sqlite.error();
    } else if (q.kind == DbKind::Postgres) {
        ok = q.pg.run_async(text, store);
        why = q.pg.error();
    } else if (q.kind == DbKind::Mysql) {
        ok = q.mysql.run_async(text, store);
        why = q.mysql.error();
    }
    if (!ok) {
        copy_utf8(q.note, sizeof(q.note), why.ptr ? why.ptr : "Could not read the diagram", why.ptr ? why.len : 26);
        q.finished_ns = monotonic_ns();
        return false;
    }
    q.finished_ns = 0;
    return true;
}

void Session::advance_diagram(uint32_t index) {
    QueryTab& q = query(index);
    if (q.stage == DiagramStage::Objects) {
        if (q.objects.load_state() == LoadState::Failed && q.kind == DbKind::Sqlite && !q.objects_retried) {
            q.objects_retried = true;
            if (run_diagram_step(index, catalog_tables_only_sql(), &q.objects)) {
                return;
            }
        }
        if (q.objects.load_state() != LoadState::Done) {
            q.stage = DiagramStage::Ready;
            return;
        }
        q.stage = DiagramStage::Keys;
        if (run_diagram_step(index, keys_sql(query_dialect(index)), &q.keys)) {
            return;
        }
    }
    q.stage = DiagramStage::Ready;
    build_diagram(index);
}

void Session::build_diagram(uint32_t index) {
    QueryTab& q = query(index);
    clear_diagram(q);
    const bool flat = q.kind == DbKind::Sqlite;
    if (!q.er_schema.build(q.objects, flat)) {
        set_query_note(index, "Could not read the tables");
        return;
    }
    const LoadState keys = q.keys.load_state();
    if (keys == LoadState::Failed || keys == LoadState::Cancelled) {
        Buf b{q.note, sizeof(q.note), 0};
        b.str("keys not read, ");
        b.view(keys == LoadState::Cancelled ? StrView{"stopped", 7} : first_line(q.keys.status_message()));
    }
    const StrView schema = {q.schema, static_cast<uint32_t>(strlen(q.schema))};
    if (!q.er_model.build(q.er_schema, &q.keys, schema, flat, q.kind != DbKind::Postgres) ||
        !q.er_diagram.layout(q.er_model, er_metrics(char_w_pt_ > 0 ? char_w_pt_ : 7.2f))) {
        clear_diagram(q);
        set_query_note(index, "Could not lay out the diagram");
        return;
    }
    q.er_view.set_diagram(&q.er_diagram);
    q.er_generation++;
    const StrView kept_schema = {q.er_kept_schema, static_cast<uint32_t>(strlen(q.er_kept_schema))};
    const StrView kept_object = {q.er_kept_object, static_cast<uint32_t>(strlen(q.er_kept_object))};
    for (uint32_t e = 0; kept_object.len > 0 && e < q.er_model.entity_count(); e++) {
        const ErEntity& entity = q.er_model.entity(e);
        if (same_text(entity.name, kept_object) && same_text(entity.schema, kept_schema)) {
            q.er_selected = e;
            q.er_view.scroll_to_box(e);
            break;
        }
    }
    q.er_kept_schema[0] = 0;
    q.er_kept_object[0] = 0;
    tabs_[index].grid.mark_dirty();
}

bool Session::reload_diagram(uint32_t index) {
    if (!is_diagram_tab(index)) {
        return false;
    }
    QueryTab& q = query(index);
    keep_diagram_selection(q);
    if (running_of(q)) {
        stop_query(index);
        q.rerun = true;
        return true;
    }
    return start_diagram(index);
}

uint32_t Session::diagram_selection(uint32_t index) const {
    return is_diagram_tab(index) ? query(index).er_selected : kNoBox;
}

void Session::select_diagram_box(uint32_t index, uint32_t box) {
    if (!is_diagram_tab(index)) {
        return;
    }
    QueryTab& q = query(index);
    q.er_selected = box < q.er_model.entity_count() ? box : kNoBox;
    tabs_[index].grid.mark_dirty();
    if (q.er_selected == kNoBox || !same_connection(q)) {
        return;
    }
    const ErEntity& entity = q.er_model.entity(q.er_selected);
    const uint32_t node = find_object(entity.schema, entity.name);
    if (node != kNoNode) {
        reveal_object(node);
    }
}

bool Session::open_diagram_box(uint32_t index, uint32_t box) {
    if (!is_diagram_tab(index) || box >= query(index).er_model.entity_count()) {
        return false;
    }
    QueryTab& q = query(index);
    if (!same_connection(q)) {
        set_query_note(index, "Connect to this database again to open its tables");
        return false;
    }
    const ErEntity& entity = q.er_model.entity(box);
    const uint32_t node = find_object(entity.schema, entity.name);
    if (node == kNoNode) {
        set_query_note(index, "Refresh Objects, then open the table again");
        return false;
    }
    return open_table_tab(node) >= 0;
}

StrView Session::diagram_box_name(uint32_t index, uint32_t box) const {
    if (!is_diagram_tab(index) || box >= query(index).er_model.entity_count()) {
        return {nullptr, 0};
    }
    return query(index).er_model.entity(box).name;
}

const ErDiagram* Session::drawn_diagram(uint32_t index, uint64_t* generation) const {
    if (!is_diagram_tab(index)) {
        return nullptr;
    }
    const QueryTab& q = query(index);
    *generation = q.er_generation;
    const bool drawn = q.stage == DiagramStage::Ready && q.er_view.diagram() == &q.er_diagram;
    return drawn && q.er_diagram.box_count() > 0 ? &q.er_diagram : nullptr;
}

uint32_t Session::diagram_title(uint32_t index, char* out, uint32_t cap) const {
    if (cap == 0) {
        return 0;
    }
    Buf b{out, cap, 0};
    out[0] = 0;
    if (is_diagram_tab(index)) {
        const QueryTab& q = query(index);
        b.str(q.schema[0] ? q.schema : q.label);
        b.str(" diagram");
    }
    return b.len;
}

int32_t Session::open_designer_tab(uint32_t node) {
    if (kind_ == DbKind::None) {
        snprintf(error_, sizeof(error_), "Open a connection first");
        return -1;
    }
    char decoded[kServerUrlCap];
    StrView schema = {"", 0};
    if (kind_ != DbKind::Sqlite) {
        uint32_t at = node < schema_.node_count() ? node : home_schema_node();
        while (at != kNoNode && schema_.node(at).kind != SchemaNodeKind::Schema) {
            at = schema_.node(at).parent;
        }
        schema = at != kNoNode ? schema_.node(at).label : home_schema(decoded, sizeof(decoded));
    }
    const bool fits = schema.len < sizeof(QueryTab::schema);
    if (kind_ != DbKind::Sqlite && (schema.len == 0 || !fits)) {
        snprintf(error_, sizeof(error_), schema.len == 0 ? "Select a schema in the sidebar first" : "The schema name is too long");
        memset_s(decoded, sizeof(decoded), 0, sizeof(decoded));
        return -1;
    }
    const int32_t opened = open_query_tab();
    if (opened < 0) {
        memset_s(decoded, sizeof(decoded), 0, sizeof(decoded));
        return -1;
    }
    const uint32_t index = static_cast<uint32_t>(opened);
    QueryTab& q = query(index);
    copy_utf8(q.schema, sizeof(q.schema), schema.ptr, schema.len);
    memset_s(decoded, sizeof(decoded), 0, sizeof(decoded));
    const SqlDialect dialect = query_dialect(index);
    if (!q.design.reset(design_id_type(dialect), design_id_auto_increment(dialect))) {
        close_tab(index);
        snprintf(error_, sizeof(error_), "Cannot reserve memory");
        return -1;
    }
    q.designer = true;
    q.design_changed = false;
    Tab& t = tabs_[index];
    t.grid.attach(&t.store);
    apply_viewports();
    rebuild_design_rows(index, 0);
    rebuild_design_preview(index);
    return opened;
}

bool Session::design_toggles(uint32_t index, uint32_t col) const {
    return is_designer_tab(index) && (col == kDesignNotNull || col == kDesignKey || col == kDesignAutoIncrement);
}

// The worker reads only the batch, but a design changing under an apply would leave the tab showing another table.
bool Session::design_frozen(uint32_t index) {
    if (!query(index).applying) {
        return false;
    }
    set_query_note(index, "The table is being created, \xE2\x8C\x98. stops it");
    tabs_[index].grid.mark_dirty();
    return true;
}

bool Session::toggle_design_cell(uint32_t index, uint64_t row, uint32_t col) {
    if (!design_toggles(index, col) || design_frozen(index)) {
        return false;
    }
    QueryTab& q = query(index);
    if (row >= q.design.column_count()) {
        return false;
    }
    const uint32_t r = static_cast<uint32_t>(row);
    if (col == kDesignNotNull) {
        q.design.toggle_not_null(r);
    } else if (col == kDesignKey) {
        q.design.toggle_key(r);
    } else {
        q.design.toggle_auto_increment(r);
    }
    design_edited(index, true, row);
    return true;
}

bool Session::set_design_name(uint32_t index, StrView name) {
    if (!is_designer_tab(index)) {
        return false;
    }
    QueryTab& q = query(index);
    if (same_text(q.design.name(), name)) {
        return true;
    }
    if (design_frozen(index)) {
        return false;
    }
    if (!q.design.set_name(name)) {
        set_query_note(index, q.design.refusal() == DesignRefusal::NulByte ? "A name cannot hold a NUL character"
                                                                           : "The design is too large, apply or discard it");
        return false;
    }
    design_edited(index, false, UINT64_MAX);
    return true;
}

StrView Session::design_name(uint32_t index) const {
    return is_designer_tab(index) ? query(index).design.name() : StrView{"", 0};
}

int64_t Session::insert_design_column(uint32_t index, uint64_t at) {
    if (!is_designer_tab(index) || design_frozen(index)) {
        return -1;
    }
    QueryTab& q = query(index);
    const uint32_t count = q.design.column_count();
    const uint32_t row = at > count ? count : static_cast<uint32_t>(at);
    if (!q.design.insert_column(row, design_column_type(query_dialect(index)))) {
        set_query_note(index, count >= kMaxDesignColumns ? "A design holds at most 1000 columns"
                                                         : "The design is too large, apply or discard it");
        return -1;
    }
    design_edited(index, true, row);
    return row;
}

bool Session::remove_design_column(uint32_t index, uint64_t row) {
    if (!is_designer_tab(index) || design_frozen(index)) {
        return false;
    }
    QueryTab& q = query(index);
    if (row >= q.design.column_count() || !q.design.remove_column(static_cast<uint32_t>(row))) {
        return false;
    }
    const uint32_t count = q.design.column_count();
    design_edited(index, true, count == 0 ? 0 : std::min<uint64_t>(row, count - 1));
    return true;
}

bool Session::move_design_column(uint32_t index, uint64_t row, int direction) {
    if (!is_designer_tab(index) || design_frozen(index)) {
        return false;
    }
    QueryTab& q = query(index);
    const uint32_t count = q.design.column_count();
    if (row >= count || (direction < 0 && row == 0) || (direction > 0 && row + 1 >= count)) {
        return false;
    }
    const uint32_t to = static_cast<uint32_t>(direction < 0 ? row - 1 : row + 1);
    q.design.move_column(static_cast<uint32_t>(row), to);
    design_edited(index, true, to);
    return true;
}

StrView Session::design_preview(uint32_t index, uint64_t* revision) const {
    if (!is_designer_tab(index)) {
        *revision = 0;
        return StrView{"", 0};
    }
    *revision = query(index).preview_revision;
    return query(index).preview_text;
}

void Session::design_edited(uint32_t index, bool rows_changed, uint64_t cursor_row) {
    QueryTab& q = query(index);
    q.design_changed = true;
    q.note[0] = 0;
    if (rows_changed) {
        rebuild_design_rows(index, cursor_row);
    }
    rebuild_design_preview(index);
    tabs_[index].grid.mark_dirty();
}

// Runs once per change on the main thread, the only thread that reads a designer's store; cursor_row UINT64_MAX keeps
// the cursor where it is.
void Session::rebuild_design_rows(uint32_t index, uint64_t cursor_row) {
    struct Heading {
        const char* name;
        CellKind kind;
        uint16_t width;
    };
    static constexpr Heading kHeadings[] = {
        {"Name", CellKind::Text, 24},   {"Type", CellKind::Text, 20},           {"Not Null", CellKind::Text, 8},
        {"Default", CellKind::Text, 20}, {"Key", CellKind::Integer, 4},         {"Auto Increment", CellKind::Text, 14},
        {"Comment", CellKind::Text, 32},
    };
    static constexpr StrView kCheck = {"\xE2\x9C\x93", 3};
    static constexpr StrView kBlank = {"", 0};
    QueryTab& q = query(index);
    Tab& t = tabs_[index];
    GridView& grid = t.grid;
    TableStore& store = t.store;
    const uint64_t keep_row = cursor_row == UINT64_MAX ? grid.cursor_row() : cursor_row;
    const uint32_t keep_col = grid.cursor_col();
    const double scroll_x = grid.scroll_x();
    const double scroll_y = grid.scroll_y();
    const uint32_t columns = design_has_comments(query_dialect(index)) ? kDesignComment + 1 : kDesignComment;
    auto put = [&store](CellSlice* cell, StrView text, CellKind kind) {
        if (text.len == 0) {
            *cell = make_cell(0, 0, CellKind::Text);
            return true;
        }
        uint32_t offset = 0;
        char* bytes = store.alloc_bytes(text.len, &offset);
        if (bytes == nullptr) {
            return false;
        }
        memcpy(bytes, text.ptr, text.len);
        *cell = make_cell(offset, text.len, kind);
        return true;
    };
    store.reset();
    bool ok = store.begin_materialized(columns);
    for (uint32_t c = 0; ok && c < columns; c++) {
        ok = store.set_column(c, StrView{kHeadings[c].name, static_cast<uint32_t>(strlen(kHeadings[c].name))},
                              kHeadings[c].kind, kHeadings[c].width);
    }
    store.publish_schema();
    for (uint32_t r = 0; ok && r < q.design.column_count(); r++) {
        const DesignColumn& d = q.design.column(r);
        CellSlice* row = store.append_row();
        if (row == nullptr) {
            ok = false;
            break;
        }
        char key[16];
        const int key_len = d.key > 0 ? snprintf(key, sizeof(key), "%u", d.key) : 0;
        const StrView cells[] = {d.name,
                                 d.type,
                                 d.not_null ? kCheck : kBlank,
                                 d.default_sql,
                                 StrView{key, static_cast<uint32_t>(key_len > 0 ? key_len : 0)},
                                 d.auto_increment ? kCheck : kBlank,
                                 d.comment};
        for (uint32_t c = 0; ok && c < columns; c++) {
            ok = put(&row[c], cells[c], kHeadings[c].kind);
        }
    }
    store.publish_rows();
    store.finish(ok ? LoadState::Done : LoadState::Failed,
                 ok ? StrView{"", 0} : StrView{"The design is too large to show", 31});
    grid.sync();
    grid.scroll_by(scroll_x, scroll_y);
    if (store.row_count() > 0) {
        grid.set_cursor(std::min<uint64_t>(keep_row, store.row_count() - 1), std::min(keep_col, columns - 1));
    }
    grid.mark_dirty();
}

void Session::rebuild_design_preview(uint32_t index) {
    QueryTab& q = query(index);
    const StrView schema{q.schema, static_cast<uint32_t>(strlen(q.schema))};
    EditBatch batch;
    StrView text{"", 0};
    if (build_create_table(query_dialect(index), schema, q.design, q.preview, &batch, q.design_problem,
                           sizeof(q.design_problem)) &&
        !format_batch_sql(batch, q.preview, &text)) {
        copy_utf8(q.design_problem, sizeof(q.design_problem), "The design is too large", 23);
    }
    if (text.len == 0) {
        q.preview.reset();
        const uint32_t len = static_cast<uint32_t>(strlen(q.design_problem));
        char* line = (q.preview.valid() || q.preview.reserve(kEditBatchReserve))
                         ? static_cast<char*>(q.preview.alloc(len + 5, 1))
                         : nullptr;
        if (line != nullptr) {
            memcpy(line, "-- ", 3);
            memcpy(line + 3, q.design_problem, len);
            line[len + 3] = '\n';
            line[len + 4] = 0;
            text = StrView{line, len + 4};
        }
    }
    q.preview_text = text;
    q.preview_revision++;
}

bool Session::apply_design(uint32_t index) {
    QueryTab& q = query(index);
    tabs_[index].grid.mark_dirty();
    if (q.applying) {
        return false;
    }
    if (running_of(q)) {
        set_query_note(index, "A query is running, \xE2\x8C\x98. stops it");
        return false;
    }
    const StrView schema{q.schema, static_cast<uint32_t>(strlen(q.schema))};
    if (!build_create_table(query_dialect(index), schema, q.design, q.batch, &q.edit_batch, q.design_problem,
                            sizeof(q.design_problem))) {
        set_query_note(index, q.design_problem);
        q.batch.release();
        q.edit_batch = EditBatch{};
        return false;
    }
    bool ok = false;
    StrView why{nullptr, 0};
    if (q.kind == DbKind::Sqlite) {
        ok = q.sqlite.apply_async(&q.edit_batch);
        why = q.sqlite.error();
    } else if (q.kind == DbKind::Postgres) {
        ok = q.pg.apply_async(&q.edit_batch);
        why = q.pg.error();
    } else if (q.kind == DbKind::Mysql) {
        ok = q.mysql.apply_async(&q.edit_batch);
        why = q.mysql.error();
    }
    if (!ok) {
        copy_utf8(q.note, sizeof(q.note), why.ptr ? why.ptr : "Could not create the table", why.ptr ? why.len : 26);
        q.batch.release();
        q.edit_batch = EditBatch{};
        return false;
    }
    q.applying = true;
    q.note[0] = 0;
    return true;
}

// A created table turns the tab into its table tab, on the connection that created it.
void Session::finish_design(uint32_t index) {
    QueryTab& q = query(index);
    q.applying = false;
    const EditResult& r = edit_result_of(q);
    q.batch.release();
    q.edit_batch = EditBatch{};
    tabs_[index].grid.mark_dirty();
    if (!r.committed) {
        if (r.cancelled) {
            set_query_note(index, "Stopped, nothing changed");
        } else {
            const StrView message = first_line(StrView{r.message, static_cast<uint32_t>(strlen(r.message))});
            copy_utf8(q.note, sizeof(q.note), message.ptr, message.len);
        }
        return;
    }
    const SqlDialect dialect = query_dialect(index);
    const StrView name = q.design.name();
    const StrView schema{q.schema, static_cast<uint32_t>(strlen(q.schema))};
    copy_utf8(q.object, sizeof(q.object), name.ptr, name.len);
    StrView keys[kMaxEditKeyColumns];
    const uint32_t key_count = q.design.key_count();
    for (uint32_t k = 0; k < key_count && k < kMaxEditKeyColumns; k++) {
        keys[k] = q.design.column(q.design.key_column(k + 1)).name;
    }
    q.target.assign_table(dialect, schema, name, keys, key_count);
    q.designer = false;
    q.design_changed = false;
    q.design.release();
    q.preview_text = StrView{"", 0};
    q.preview.release();
    q.design_problem[0] = 0;
    q.table = true;
    q.sort_desc = false;
    q.sort_column[0] = 0;
    q.filter[0] = 0;
    tabs_[index].grid.set_edits(&q.edits);
    apply_viewports();
    run_table(index);
    q.created = true;
    if (same_connection(q)) {
        // The SQLite tree is flat, so its objects have no schema to match.
        reload_schema_selecting(dialect == SqlDialect::Sqlite ? StrView{"", 0} : schema,
                                StrView{q.object, static_cast<uint32_t>(strlen(q.object))});
    }
}

void Session::reload_schema_selecting(StrView schema, StrView name) {
    if (kind_ == DbKind::None) {
        return;
    }
    const bool fits = schema.len < sizeof(kept_schema_) && name.len < sizeof(kept_object_);
    copy_utf8(kept_schema_, sizeof(kept_schema_), schema.ptr, fits ? schema.len : 0);
    copy_utf8(kept_object_, sizeof(kept_object_), name.ptr, fits ? name.len : 0);
    start_catalog();
}

}  // namespace rova
