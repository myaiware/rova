#pragma once

#include "core/edit_set.hpp"
#include "core/er_model.hpp"
#include "core/schema_model.hpp"
#include "core/table_design.hpp"
#include "core/table_store.hpp"
#include "db/catalog.hpp"
#include "db/ddl.hpp"
#include "db/edit_sql.hpp"
#include "db/mysql_session.hpp"
#include "db/mysql_source.hpp"
#include "db/pg_session.hpp"
#include "db/pg_source.hpp"
#include "db/sql_lexer.hpp"
#include "db/sqlite_session.hpp"
#include "db/sqlite_source.hpp"
#include "render/chrome_view.hpp"
#include "render/er_view.hpp"
#include "render/grid_view.hpp"
#include "render/sidebar_view.hpp"

#include <cstdint>

namespace rova {

inline constexpr uint32_t kBenchmarkTab = 0;
inline constexpr uint32_t kDatabaseTab = 1;
inline constexpr uint32_t kFirstQueryTab = 2;
inline constexpr uint32_t kMaxQueryTabs = 32;
inline constexpr uint32_t kTabCount = kFirstQueryTab + kMaxQueryTabs;
inline constexpr float kDefaultEditorHeightPt = 220.0f;
// The strip above the grid of a table tab, which holds its filter field.
inline constexpr float kTableBarHeightPt = 30.0f;
inline constexpr uint32_t kMaxSidebarBuildRows = 1024;
static_assert(kTabCount <= kMaxWorkspaceTabs);

enum class DbKind : uint8_t { None, Sqlite, Postgres, Mysql };
enum class TxCommand : uint8_t { Begin, Commit, Rollback };
enum class CommitState : uint8_t { None, Running, Done, Failed };
enum class DiagramStage : uint8_t { None, Objects, Keys, Ready };

// The grid columns of a designer tab; Comment only where the engine keeps column comments.
enum DesignGridColumn : uint32_t {
    kDesignName,
    kDesignType,
    kDesignNotNull,
    kDesignDefault,
    kDesignKey,
    kDesignAutoIncrement,
    kDesignComment,
};

struct Tab {
    TableStore store;
    GridView grid;
    bool present = false;
};

class Session {
public:
    // Longest conninfo or URL a server connection may use, NUL included.
    static constexpr uint32_t kServerUrlCap = 1024;

    bool init_benchmark();
    bool open_sqlite(const char* path, const char* table);
    bool open_postgres(const char* conninfo, const char* sql);
    bool open_mysql(const char* url, const char* sql);
    // Reruns the open PostgreSQL or MySQL connection with another query.
    bool run_sql(const char* sql);
    // Closes the database tab; query tabs keep their own connection.
    void close_database();

    // A query tab with its own connection, kept until the tab closes; returns its index, or -1 with error() set.
    int32_t open_query_tab();
    // A table or view of schema() in a tab of its own without the editor, which runs SELECT * on its own
    // connection; selects the tab that already shows it on this connection. Its index, or -1 with error() set.
    int32_t open_table_tab(uint32_t node);
    bool is_table_tab(uint32_t index) const { return is_query_tab(index) && query(index).table; }
    bool has_editor(uint32_t index) const {
        return is_query_tab(index) && !query(index).table && !query(index).diagram && !query(index).designer;
    }
    // A new table of the schema of a node of schema() (the home schema for kNoNode, the file on SQLite) in a tab of its
    // own: its columns in the grid, the statements that create it in a preview, run on its own connection by Apply
    // Changes. Once created, the tab shows the table's rows. Its index, or -1 with error() set.
    int32_t open_designer_tab(uint32_t node);
    bool is_designer_tab(uint32_t index) const { return is_query_tab(index) && query(index).designer; }
    // The editor's area holds the SQL editor of a query tab and the preview of a designer tab.
    bool has_editor_area(uint32_t index) const { return has_editor(index) || is_designer_tab(index); }
    // Not Null, Key and Auto Increment toggle instead of taking text.
    bool design_toggles(uint32_t index, uint32_t col) const;
    bool toggle_design_cell(uint32_t index, uint64_t row, uint32_t col);
    bool set_design_name(uint32_t index, StrView name);
    StrView design_name(uint32_t index) const;
    // A column at row `at` (the end for the row count); its row, or -1 with a note.
    int64_t insert_design_column(uint32_t index, uint64_t at);
    bool remove_design_column(uint32_t index, uint64_t row);
    // Moves a column one row up (-1) or down (1) with the cursor.
    bool move_design_column(uint32_t index, uint64_t row, int direction);
    // The statements Apply Changes runs, or a line saying why it cannot; revision changes with the text.
    StrView design_preview(uint32_t index, uint64_t* revision) const;
    // Apply Changes and Discard Changes of a table or designer tab.
    bool can_apply(uint32_t index) const;
    bool can_discard(uint32_t index) const;
    // Changed designer tabs, which tabs_with_pending_edits() counts too.
    uint32_t tabs_with_pending_designs() const;
    // The tables and foreign keys of the schema of a node of schema() in a tab of its own, read on its own
    // connection; the home schema for kNoNode, the whole database on SQLite. Selects the tab that already shows it on
    // this connection. Its index, or -1 with error() set.
    int32_t open_diagram_tab(uint32_t node);
    // The same by name; SQLite ignores the schema. A table of the schema starts selected.
    int32_t open_diagram(StrView schema, StrView table);
    bool is_diagram_tab(uint32_t index) const { return is_query_tab(index) && query(index).diagram; }
    // Reads the tables and keys again; a read in flight is stopped first. The selection stays.
    bool reload_diagram(uint32_t index);
    bool shows_diagram() const;
    ErView& diagram_view(uint32_t index) { return query(index).er_view; }
    // The tables and keys of a diagram tab once it is drawn, else nullptr.
    const ErModel* diagram_model(uint32_t index) const;
    // A box of the tab's diagram, or kNoBox.
    uint32_t diagram_selection(uint32_t index) const;
    // Also selects its table in the sidebar while the sidebar shows the tab's connection.
    void select_diagram_box(uint32_t index, uint32_t box);
    // Its table tab, on the connection the sidebar shows; false with a note on another one.
    bool open_diagram_box(uint32_t index, uint32_t box);
    StrView diagram_box_name(uint32_t index, uint32_t box) const;
    // A pointer from an earlier generation is stale: clearing or drawing the diagram again changes it.
    const ErDiagram* drawn_diagram(uint32_t index, uint64_t* generation) const;
    uint32_t diagram_title(uint32_t index, char* out, uint32_t cap) const;
    // Runs the query of a table tab again; a run in flight is stopped first and the new one starts once it ended.
    bool reload_table(uint32_t index);
    // The WHERE condition of a table tab, empty for every row.
    bool set_table_filter(uint32_t index, StrView condition);
    StrView table_filter(uint32_t index) const;
    // The schema and name of the object a table tab shows.
    bool table_of(uint32_t index, StrView* schema, StrView* object) const;
    // Sorts a table tab by a column of its result: ascending, then descending, then in the table's own order.
    bool sort_table(uint32_t index, uint32_t col);
    // Cell edits of a table tab, kept until they are applied or discarded. A cell takes an edit once the rows
    // finished loading, when the object is a table with a primary key in the result and the cell holds no blob.
    bool can_edit_cell(uint32_t index, uint64_t row, uint32_t col) { return edit_refusal(index, row, col) == nullptr; }
    // Why a cell takes no edit, or null when it does.
    const char* edit_refusal(uint32_t index, uint64_t row, uint32_t col);
    // The text a cell shows: its pending edit, or else its stored value.
    bool cell_text(uint32_t index, uint64_t row, uint32_t col, StrView* text, bool* null);
    // An edit back to the stored value drops the pending one. False with the reason as the tab's note.
    bool edit_cell(uint32_t index, uint64_t row, uint32_t col, StrView text, bool null);
    bool revert_cell(uint32_t index, uint64_t row, uint32_t col);
    bool cell_edited(uint32_t index, uint64_t row, uint32_t col) const;
    uint32_t pending_edits(uint32_t index) const;
    // Table tabs holding edits, for the quit question.
    uint32_t tabs_with_pending_edits() const;
    uint32_t tabs_applying_edits() const;
    // Refused while the edits are being applied, since the worker reads their bytes.
    bool discard_edits(uint32_t index);
    // Writes the edits of a table tab in one transaction on its connection, then loads the rows again. A failed
    // or stopped apply rolls back and keeps the edits.
    bool apply_edits(uint32_t index);
    bool applying_edits(uint32_t index) const {
        return (is_table_tab(index) || is_designer_tab(index)) && query(index).applying;
    }
    // Designer tabs creating their table, which tabs_applying_edits() counts too.
    uint32_t tabs_applying_designs() const;
    // The edits the grid of a table tab draws, null for other tabs.
    const EditSet* edits_of(uint32_t index) const { return is_table_tab(index) ? &query(index).edits : nullptr; }
    // Refused while the tab runs; a query never cancels the one before it.
    bool run_query(uint32_t index, StrView sql);
    // Asks the server to stop and returns at once.
    void stop_query(uint32_t index);
    // Closes the connection, which rolls back an open transaction.
    bool close_tab(uint32_t index);
    bool run_transaction_command(uint32_t index, TxCommand command);
    // An open or failed transaction that closing the tab would roll back.
    bool has_open_transaction(uint32_t index) const;
    bool transaction_failed(uint32_t index) const;
    uint32_t open_transaction_count() const;
    uint32_t failed_transaction_count() const;
    // Commits, and closes the tab in refresh() once the commit went through; a failed commit keeps it open.
    bool commit_and_close(uint32_t index);
    // Query numbers of tabs refresh() closed, for the editor to forget.
    bool take_closed_query(uint32_t* number);
    // Commits every open transaction that has not failed before a quit, or does nothing while one of them runs a
    // statement.
    bool commit_all();
    CommitState commit_state(uint32_t* failed_index) const;
    bool is_query_tab(uint32_t index) const {
        return index >= kFirstQueryTab && index < kTabCount && tabs_[index].present;
    }
    bool query_running(uint32_t index) const;
    // Unique for the life of the process, so the shell can key editor state by it.
    uint32_t query_number(uint32_t index) const;
    SqlDialect query_dialect(uint32_t index) const;
    // Shown in the status bar until the tab runs again.
    void set_query_note(uint32_t index, const char* note);
    bool can_open_query_tab() const;

    bool select_tab(uint32_t index);
    bool step_tab(int direction);
    bool step_table(int direction);
    bool reload();

    bool refresh();
    // Any loader of any tab, so a background tab that finishes still gets its label redrawn.
    bool busy() const;
    bool rows_loading() const;

    // The whole content view; each grid gets the results area of its tab.
    void set_window(const GridViewport& window);
    void set_editor_height(float height_pt);
    float editor_height() const { return editor_height_pt_; }
    WorkspaceLayout layout() const;
    WorkspaceChrome workspace_chrome();
    ChromeView& chrome_view() { return chrome_view_; }
    // The tab drawn at a position of the tab bar.
    uint32_t tab_at(uint32_t position) const;
    // False for a query tab that has not run yet: its results area shows a hint instead.
    bool shows_grid() const;

    Tab& tab(uint32_t index) { return tabs_[index]; }
    Tab& active_tab() { return tabs_[active_]; }
    GridView& active_grid() { return tabs_[active_].grid; }
    uint32_t active() const { return active_; }
    uint32_t visible_tab_count() const;

    DbKind db_kind() const { return kind_; }
    uint32_t table_count() const { return source_.table_count(); }
    const char* error() const { return error_; }
    StrView db_file_name() const;
    StrView table_title() const;
    StrView server_sql() const;
    // Tab label for the open server connection, cleared by close_database().
    void set_server_label(const char* label);
    StrView server_label() const;

    void set_char_width_all(float advance_pt);

    // The schema browser of the open database, shown unless the user hid it.
    bool sidebar_shown() const { return sidebar_visible_ && kind_ != DbKind::None; }
    bool sidebar_visible() const { return sidebar_visible_; }
    void set_sidebar_visible(bool visible);
    void set_sidebar_width(float width_pt);
    SidebarView& sidebar_view() { return sidebar_view_; }
    const SchemaModel& schema() const { return schema_; }
    // The rows SidebarView::build draws, from its first visible row on.
    uint32_t sidebar_rows(SidebarRow* out, uint32_t capacity);
    SidebarChrome sidebar_chrome() const;
    bool sidebar_focused() const { return sidebar_focused_; }
    void set_sidebar_focused(bool focused);
    // A node of schema(), or kNoNode.
    uint32_t sidebar_selection() const { return sidebar_selected_; }
    void sidebar_click(uint32_t row, bool on_disclosure, uint32_t clicks);
    void sidebar_move(int64_t rows);
    void sidebar_move_to_end(bool last);
    // Left collapses or goes to the parent, right expands or goes to the first child.
    void sidebar_left();
    void sidebar_right();
    // Opens the selected table or view, or toggles a schema or group.
    bool sidebar_activate();
    // Opens a table or view of schema() in its table tab.
    bool open_object(uint32_t node);
    void sidebar_filter_input(StrView text);
    void sidebar_filter_backspace();
    // False when the filter was already empty.
    bool sidebar_filter_clear();
    // Loads the catalog of the open database again.
    bool reload_schema();
    bool schema_loading() const { return schema_pending_; }

    bool prompt_active() const { return prompt_active_; }
    void prompt_open();
    void prompt_cancel();
    void prompt_digit(char digit);
    void prompt_backspace();
    void prompt_commit();
    void go_to_row(uint64_t one_based_row);

private:
    // url holds the password of a server connection; it is wiped when the tab closes.
    struct QueryTab {
        // An apply's worker reads these until the session below joins it, so they are destroyed after it.
        EditSet edits;
        // A designer tab's columns and its preview, both used only on the main thread.
        TableDesign design;
        Arena preview;
        // A diagram tab's worker writes the objects, then the foreign keys, into these.
        TableStore objects;
        TableStore keys;
        // The UPDATE statements of an apply, released once it ended.
        Arena batch;
        EditBatch edit_batch;
        SqliteSession sqlite;
        PgSession pg;
        MysqlSession mysql;
        DbKind kind = DbKind::None;
        TxState tx_before = TxState::Unknown;
        bool close_when_done = false;
        bool quit_commit = false;
        uint32_t number = 0;
        uint64_t started_ns = 0;
        uint64_t finished_ns = 0;
        bool ran = false;
        char url[kServerUrlCap] = {};
        char label[128] = {};
        char note[160] = {};
        // A table tab builds its query from these.
        bool table = false;
        bool rerun = false;
        bool sort_desc = false;
        char schema[256] = {};
        char object[256] = {};
        char sort_column[256] = {};
        char filter[2048] = {};
        EditTarget target;
        bool applying = false;
        // bind_result ran for the rows on screen.
        bool target_checked = false;
        uint32_t updated = 0;
        // A diagram tab shows the schema named by schema; the models point into objects and keys.
        bool diagram = false;
        bool objects_retried = false;
        DiagramStage stage = DiagramStage::None;
        SchemaModel er_schema;
        ErModel er_model;
        ErDiagram er_diagram;
        ErView er_view;
        uint32_t er_selected = kNoBox;
        uint64_t er_generation = 0;
        // The selected table while the diagram is read again.
        char er_kept_schema[256] = {};
        char er_kept_object[256] = {};
        // A designer tab creates a table in schema; created marks the table tab it became until it runs again.
        bool designer = false;
        bool design_changed = false;
        bool created = false;
        uint64_t preview_revision = 0;
        StrView preview_text = {"", 0};
        char design_problem[kDesignProblemCap] = {};
    };

    bool load_current();
    void stop_loaders();
    bool start_diagram(uint32_t index);
    bool run_diagram_step(uint32_t index, const char* sql, TableStore* store);
    void advance_diagram(uint32_t index);
    void build_diagram(uint32_t index);
    static void clear_diagram(QueryTab& q);
    static void keep_diagram_selection(QueryTab& q);
    // The object node of schema() with this schema and name, or kNoNode.
    uint32_t find_object(StrView schema, StrView name) const;
    // Opens the rows above an object node and selects it.
    void reveal_object(uint32_t node);
    // PostgreSQL public or the database a MySQL URL names, in decoded for MySQL.
    StrView home_schema(char* decoded, uint32_t cap) const;
    uint32_t home_schema_node() const;
    void start_catalog();
    void finish_catalog();
    void open_home_schema();
    void select_shown_table();
    bool select_kept_object();
    void sidebar_select(uint32_t node);
    void sync_sidebar();
    void apply_viewports();
    void set_error(StrView message);
    bool open_server(DbKind kind, const char* url, const char* sql);
    bool run_table(uint32_t index);
    // True, with a note, while edits wait that a new result would leave pointing at the wrong rows.
    bool edits_pending(uint32_t index);
    bool same_connection(const QueryTab& q) const;
    uint32_t visible_tabs(uint32_t* out) const;
    QueryTab& query(uint32_t index) { return queries_[index - kFirstQueryTab]; }
    const QueryTab& query(uint32_t index) const { return queries_[index - kFirstQueryTab]; }
    static const RunSummary& summary_of(const QueryTab& q);
    static bool running_of(const QueryTab& q);
    static const EditResult& edit_result_of(const QueryTab& q);
    void finish_apply(uint32_t index);
    void design_edited(uint32_t index, bool rows_changed, uint64_t cursor_row);
    void rebuild_design_rows(uint32_t index, uint64_t cursor_row);
    void rebuild_design_preview(uint32_t index);
    bool design_frozen(uint32_t index);
    bool apply_design(uint32_t index);
    void finish_design(uint32_t index);
    void reload_schema_selecting(StrView schema, StrView name);
    void close_finished_commits();
    bool commit_went_through(uint32_t index) const;
    struct Text;
    void build_text(Text* out, uint64_t now_ns) const;

    Tab tabs_[kTabCount];
    QueryTab queries_[kMaxQueryTabs];
    uint32_t query_order_[kMaxQueryTabs] = {};
    uint32_t query_count_ = 0;
    uint32_t next_query_number_ = 0;
    uint32_t active_ = 0;
    DbKind kind_ = DbKind::None;
    uint32_t table_index_ = 0;
    SqliteSource source_;
    PgSource pg_;
    MysqlSource mysql_;
    char server_url_[kServerUrlCap] = {};
    char server_sql_[8192] = {};
    char server_label_[128] = {};
    char error_[512] = {};

    ChromeView chrome_view_;
    float editor_height_pt_ = kDefaultEditorHeightPt;
    float char_w_pt_ = 0;
    char labels_[kTabCount][320] = {};
    char status_[512] = {};
    char placeholder_[256] = {};
    WorkspaceTab chrome_tabs_[kTabCount] = {};
    uint32_t status_len_ = 0;
    uint32_t placeholder_len_ = 0;
    uint32_t closed_numbers_[kMaxQueryTabs] = {};
    uint32_t closed_count_ = 0;
    uint32_t label_len_[kTabCount] = {};

    bool prompt_active_ = false;
    char prompt_[24] = {};
    uint32_t prompt_len_ = 0;

    CatalogLoader catalog_;
    SchemaModel schema_;
    SidebarView sidebar_view_;
    bool schema_pending_ = false;
    bool sidebar_visible_ = true;
    bool sidebar_focused_ = false;
    float sidebar_width_pt_ = kSidebarDefaultWidthPt;
    uint32_t sidebar_selected_ = kNoNode;
    char sqlite_path_[1024] = {};
    char filter_[kMaxSchemaFilter] = {};
    uint32_t filter_len_ = 0;
    char sidebar_message_[256] = {};
    // The object selected when Refresh Objects started, selected again once the objects are back.
    char kept_schema_[256] = {};
    char kept_object_[256] = {};
    char sidebar_counts_[kMaxSidebarBuildRows][12] = {};
};

}  // namespace rova
