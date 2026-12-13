#pragma once

#include "core/table_store.hpp"
#include "db/mysql_source.hpp"
#include "db/pg_source.hpp"
#include "db/sql_lexer.hpp"
#include "db/sqlite_source.hpp"

#include <cstdint>

namespace rova {

// The catalog query of a dialect, in the row layout of core/schema_model.hpp. System schemas are left out.
const char* catalog_sql(SqlDialect dialect);

// SQLite catalog without the columns of views and virtual tables, for when a broken one fails catalog_sql().
const char* catalog_tables_only_sql();
// The foreign keys of a dialect, in the row layout of core/er_model.hpp. System schemas are left out.
const char* keys_sql(SqlDialect dialect);

// "a""b" for PostgreSQL and SQLite, `a``b` for MySQL. False when it does not fit in cap (NUL included).
bool quote_identifier(SqlDialect dialect, StrView name, char* out, uint32_t cap, uint32_t* len);
// SELECT * FROM the quoted object, qualified by the schema unless it is empty.
bool select_all_sql(SqlDialect dialect, StrView schema, StrView object, char* out, uint32_t cap, uint32_t* len);

enum class TableCondition : uint8_t { Blank, Single, SecondStatement };
// The WHERE condition of a table tab: blank when it holds only spaces and comments, and a semicolon outside strings
// and comments would start a second statement.
TableCondition check_table_condition(SqlDialect dialect, StrView condition);
// select_all_sql() with the user's own WHERE condition in parentheses and an ORDER BY column, each left out when empty.
bool table_query_sql(SqlDialect dialect, StrView schema, StrView object, StrView condition, StrView order_column,
                     bool descending, char* out, uint32_t cap, uint32_t* len);

// Loads the catalog of a connection on a connection of its own, so the database tab keeps working meanwhile.
class CatalogLoader {
public:
    CatalogLoader() = default;
    // The workers write into store_, which is destroyed before the sources that would join them.
    ~CatalogLoader() { cancel_and_wait(); }
    CatalogLoader(const CatalogLoader&) = delete;
    CatalogLoader& operator=(const CatalogLoader&) = delete;

    // Each cancels a load in flight first. False with error() set when the load cannot start.
    bool load_sqlite(const char* path);
    bool load_postgres(const char* conninfo);
    bool load_mysql(const char* url);
    // Once a SQLite load failed, loads again without the columns of views and virtual tables, since one broken view
    // or unknown module fails the whole catalog query. False when there is nothing to retry.
    bool retry_without_view_columns();
    // Stops a load in flight and waits for its worker, so the store can be read or reset.
    void cancel_and_wait();
    // Cancels, closes the SQLite file and releases the rows.
    void close();

    bool loading() const;
    // Idle before the first load; Done, Failed or Cancelled once the worker ended.
    LoadState state() const { return store_.load_state(); }
    TableStore& store() { return store_; }
    StrView error() const;
    SqlDialect dialect() const { return dialect_; }

private:
    SqliteSource sqlite_;
    PgSource pg_;
    MysqlSource mysql_;
    TableStore store_;
    SqlDialect dialect_ = SqlDialect::Sqlite;
    bool sqlite_retry_ = false;
    char error_[512] = {};
};

}  // namespace rova
