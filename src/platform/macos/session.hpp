#pragma once

#include "core/table_store.hpp"
#include "db/mysql_source.hpp"
#include "db/pg_source.hpp"
#include "db/sqlite_source.hpp"
#include "render/chrome_view.hpp"
#include "render/grid_view.hpp"

#include <cstdint>

namespace rova {

inline constexpr uint32_t kBenchmarkTab = 0;
inline constexpr uint32_t kDatabaseTab = 1;
inline constexpr uint32_t kTabCount = 2;

enum class DbKind : uint8_t { None, Sqlite, Postgres, Mysql };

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
    void close_database();

    bool select_tab(uint32_t index);
    bool step_table(int direction);
    bool reload();

    bool refresh();
    bool busy() const;

    // The whole content view; each grid gets the results area of its tab.
    void set_window(const GridViewport& window);
    WorkspaceLayout layout() const;
    WorkspaceChrome workspace_chrome();
    ChromeView& chrome_view() { return chrome_view_; }
    // The tab drawn at a position of the tab bar.
    uint32_t tab_at(uint32_t position) const;

    Tab& tab(uint32_t index) { return tabs_[index]; }
    Tab& active_tab() { return tabs_[active_]; }
    GridView& active_grid() { return tabs_[active_].grid; }
    uint32_t active() const { return active_; }
    uint32_t visible_tab_count() const { return tabs_[kDatabaseTab].present ? 2 : 1; }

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

    bool prompt_active() const { return prompt_active_; }
    void prompt_open();
    void prompt_cancel();
    void prompt_digit(char digit);
    void prompt_backspace();
    void prompt_commit();
    void go_to_row(uint64_t one_based_row);

private:
    bool load_current();
    void stop_loaders();
    void set_error(StrView message);
    bool open_server(DbKind kind, const char* url, const char* sql);
    struct Text;
    void build_text(Text* out) const;

    Tab tabs_[kTabCount];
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
    char labels_[kTabCount][320] = {};
    char status_[512] = {};
    WorkspaceTab chrome_tabs_[kTabCount] = {};
    uint32_t status_len_ = 0;
    uint32_t label_len_[kTabCount] = {};

    bool prompt_active_ = false;
    char prompt_[24] = {};
    uint32_t prompt_len_ = 0;
};

}  // namespace rova
