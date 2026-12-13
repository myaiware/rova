#include "db/catalog.hpp"

#include "core/schema_model.hpp"

#include <cstring>

namespace rova {

namespace {

// Each orders schema and object names by their bytes, so the rows of one schema and of one object stay adjacent
// whatever the collation.
constexpr const char kPostgresCatalog[] =
    "SELECT n.nspname AS schema_name, c.relname AS object_name, "
    "CASE WHEN c.oid IS NULL THEN NULL WHEN c.relkind = 'v' THEN 'view' WHEN c.relkind = 'm' THEN 'matview' "
    "ELSE 'table' END AS object_kind, "
    "a.attname AS column_name, format_type(a.atttypid, a.atttypmod) AS data_type, a.attnotnull::int AS not_null, "
    "array_position(pk.conkey, a.attnum) AS pk_position "
    "FROM pg_namespace n "
    "LEFT JOIN pg_class c ON c.relnamespace = n.oid AND c.relkind IN ('r', 'p', 'v', 'm', 'f') "
    "AND NOT c.relispartition "
    "LEFT JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped "
    "LEFT JOIN pg_constraint pk ON pk.conrelid = c.oid AND pk.contype = 'p' "
    "WHERE n.nspname <> 'information_schema' AND n.nspname NOT LIKE 'pg\\_%' "
    "ORDER BY n.nspname, c.relname NULLS FIRST, a.attnum NULLS FIRST";

constexpr const char kMysqlCatalog[] =
    "SELECT s.SCHEMA_NAME AS schema_name, t.TABLE_NAME AS object_name, "
    "CASE WHEN t.TABLE_NAME IS NULL THEN NULL WHEN t.TABLE_TYPE = 'VIEW' THEN 'view' ELSE 'table' END "
    "AS object_kind, "
    "c.COLUMN_NAME AS column_name, c.COLUMN_TYPE AS data_type, "
    "CASE WHEN c.COLUMN_NAME IS NULL THEN NULL WHEN c.IS_NULLABLE = 'NO' THEN 1 ELSE 0 END AS not_null, "
    "k.ORDINAL_POSITION AS pk_position "
    "FROM information_schema.SCHEMATA s "
    "LEFT JOIN information_schema.TABLES t ON t.TABLE_SCHEMA = s.SCHEMA_NAME "
    "LEFT JOIN information_schema.COLUMNS c ON c.TABLE_SCHEMA = t.TABLE_SCHEMA AND c.TABLE_NAME = t.TABLE_NAME "
    "LEFT JOIN information_schema.KEY_COLUMN_USAGE k ON k.TABLE_SCHEMA = c.TABLE_SCHEMA "
    "AND k.TABLE_NAME = c.TABLE_NAME AND k.COLUMN_NAME = c.COLUMN_NAME AND k.CONSTRAINT_NAME = 'PRIMARY' "
    "WHERE s.SCHEMA_NAME NOT IN ('mysql', 'information_schema', 'performance_schema', 'sys') "
    "ORDER BY CAST(s.SCHEMA_NAME AS BINARY), CAST(t.TABLE_NAME AS BINARY), c.ORDINAL_POSITION";

constexpr const char kSqliteCatalog[] =
    "SELECT 'main' AS schema_name, m.name AS object_name, m.type AS object_kind, p.name AS column_name, "
    "p.type AS data_type, p.\"notnull\" AS not_null, NULLIF(p.pk, 0) AS pk_position "
    "FROM sqlite_master m LEFT JOIN pragma_table_info(m.name) p "
    "WHERE m.type IN ('table', 'view') AND m.name NOT LIKE 'sqlite\\_%' ESCAPE '\\' "
    "ORDER BY m.name COLLATE NOCASE, p.cid";

// pragma_table_info compiles a view and loads the module of a virtual table, so one broken view or unknown module
// fails the query above; this one leaves out their columns.
constexpr const char kSqliteTablesCatalog[] =
    "SELECT 'main' AS schema_name, m.name AS object_name, m.type AS object_kind, p.name AS column_name, "
    "p.type AS data_type, p.\"notnull\" AS not_null, NULLIF(p.pk, 0) AS pk_position "
    "FROM sqlite_master m LEFT JOIN pragma_table_info("
    "CASE WHEN m.type = 'table' AND m.sql NOT LIKE 'CREATE VIRTUAL%' THEN m.name END) p "
    "WHERE m.type IN ('table', 'view') AND m.name NOT LIKE 'sqlite\\_%' ESCAPE '\\' "
    "ORDER BY m.name COLLATE NOCASE, p.cid";

// conparentid and relispartition drop the copies of a key that partitions and keys into partitioned tables get.
constexpr const char kPostgresKeys[] =
    "SELECT n.nspname AS schema_name, c.relname AS table_name, k.conname AS key_name, u.ord AS position, "
    "a.attname AS column_name, rn.nspname AS ref_schema, rc.relname AS ref_table, ra.attname AS ref_column "
    "FROM pg_constraint k "
    "JOIN pg_class c ON c.oid = k.conrelid "
    "JOIN pg_namespace n ON n.oid = c.relnamespace "
    "JOIN pg_class rc ON rc.oid = k.confrelid "
    "JOIN pg_namespace rn ON rn.oid = rc.relnamespace "
    "CROSS JOIN LATERAL unnest(k.conkey, k.confkey) WITH ORDINALITY AS u(attnum, ref_attnum, ord) "
    "JOIN pg_attribute a ON a.attrelid = k.conrelid AND a.attnum = u.attnum "
    "JOIN pg_attribute ra ON ra.attrelid = k.confrelid AND ra.attnum = u.ref_attnum "
    "WHERE k.contype = 'f' AND k.conparentid = 0 AND NOT c.relispartition "
    "AND n.nspname <> 'information_schema' AND n.nspname NOT LIKE 'pg\\_%' "
    "ORDER BY n.nspname, c.relname, k.conname, u.ord";

constexpr const char kMysqlKeys[] =
    "SELECT k.TABLE_SCHEMA AS schema_name, k.TABLE_NAME AS table_name, k.CONSTRAINT_NAME AS key_name, "
    "k.ORDINAL_POSITION AS position, k.COLUMN_NAME AS column_name, k.REFERENCED_TABLE_SCHEMA AS ref_schema, "
    "k.REFERENCED_TABLE_NAME AS ref_table, k.REFERENCED_COLUMN_NAME AS ref_column "
    "FROM information_schema.KEY_COLUMN_USAGE k "
    "WHERE k.REFERENCED_TABLE_NAME IS NOT NULL "
    "AND k.TABLE_SCHEMA NOT IN ('mysql', 'information_schema', 'performance_schema', 'sys') "
    "ORDER BY CAST(k.TABLE_SCHEMA AS BINARY), CAST(k.TABLE_NAME AS BINARY), CAST(k.CONSTRAINT_NAME AS BINARY), "
    "k.ORDINAL_POSITION";

// Unlike pragma_table_info, pragma_foreign_key_list does not fail on a broken view or an unknown module.
constexpr const char kSqliteKeys[] =
    "SELECT 'main' AS schema_name, m.name AS table_name, f.id AS key_name, f.seq + 1 AS position, "
    "f.\"from\" AS column_name, 'main' AS ref_schema, f.\"table\" AS ref_table, f.\"to\" AS ref_column "
    "FROM sqlite_master m JOIN pragma_foreign_key_list(m.name) f "
    "WHERE m.type = 'table' AND m.name NOT LIKE 'sqlite\\_%' ESCAPE '\\' "
    "ORDER BY m.name COLLATE NOCASE, f.id, f.seq";

void copy_message(char* out, size_t cap, StrView text) {
    const size_t len = text.len < cap - 1 ? text.len : cap - 1;
    if (len > 0) {
        memcpy(out, text.ptr, len);
    }
    out[len] = '\0';
}

StrView sql_view(SqlDialect dialect) {
    const char* sql = catalog_sql(dialect);
    return {sql, static_cast<uint32_t>(strlen(sql))};
}

}  // namespace

const char* catalog_sql(SqlDialect dialect) {
    switch (dialect) {
        case SqlDialect::Postgres:
            return kPostgresCatalog;
        case SqlDialect::Mysql:
            return kMysqlCatalog;
        case SqlDialect::Sqlite:
            break;
    }
    return kSqliteCatalog;
}

const char* catalog_tables_only_sql() {
    return kSqliteTablesCatalog;
}

const char* keys_sql(SqlDialect dialect) {
    switch (dialect) {
        case SqlDialect::Postgres:
            return kPostgresKeys;
        case SqlDialect::Mysql:
            return kMysqlKeys;
        case SqlDialect::Sqlite:
            break;
    }
    return kSqliteKeys;
}

bool quote_identifier(SqlDialect dialect, StrView name, char* out, uint32_t cap, uint32_t* len) {
    const char quote = dialect == SqlDialect::Mysql ? '`' : '"';
    uint32_t at = 0;
    auto put = [&](char c) {
        if (at + 1 >= cap) {
            return false;
        }
        out[at++] = c;
        return true;
    };
    if (out == nullptr || cap == 0 || (name.ptr == nullptr && name.len > 0) || !put(quote)) {
        return false;
    }
    for (uint32_t i = 0; i < name.len; ++i) {
        const char c = name.ptr[i];
        if (c == '\0' || (c == quote && !put(quote)) || !put(c)) {
            out[0] = '\0';
            return false;
        }
    }
    if (!put(quote)) {
        out[0] = '\0';
        return false;
    }
    out[at] = '\0';
    if (len != nullptr) {
        *len = at;
    }
    return true;
}

bool select_all_sql(SqlDialect dialect, StrView schema, StrView object, char* out, uint32_t cap, uint32_t* len) {
    constexpr char kSelect[] = "SELECT * FROM ";
    constexpr uint32_t kSelectLen = sizeof kSelect - 1;
    if (out == nullptr || cap <= kSelectLen) {
        return false;
    }
    memcpy(out, kSelect, kSelectLen);
    uint32_t at = kSelectLen;
    uint32_t part = 0;
    if (schema.len > 0) {
        if (!quote_identifier(dialect, schema, out + at, cap - at, &part) || at + part + 1 >= cap) {
            out[0] = '\0';
            return false;
        }
        at += part;
        out[at++] = '.';
    }
    if (!quote_identifier(dialect, object, out + at, cap - at, &part)) {
        out[0] = '\0';
        return false;
    }
    at += part;
    if (len != nullptr) {
        *len = at;
    }
    return true;
}

TableCondition check_table_condition(SqlDialect dialect, StrView condition) {
    SqlLexer<char> lexer(condition.ptr, condition.ptr != nullptr ? condition.len : 0, dialect);
    TableCondition result = TableCondition::Blank;
    SqlToken token{};
    while (lexer.next(&token)) {
        if (token.kind == SqlTokenKind::Semicolon) {
            return TableCondition::SecondStatement;
        }
        if (token.kind != SqlTokenKind::Space && token.kind != SqlTokenKind::Comment) {
            result = TableCondition::Single;
        }
    }
    return result;
}

bool table_query_sql(SqlDialect dialect, StrView schema, StrView object, StrView condition, StrView order_column,
                     bool descending, char* out, uint32_t cap, uint32_t* len) {
    uint32_t at = 0;
    if (!select_all_sql(dialect, schema, object, out, cap, &at)) {
        return false;
    }
    auto put = [&](const char* text, uint32_t n) {
        if (n >= cap - at) {
            return false;
        }
        memcpy(out + at, text, n);
        at += n;
        out[at] = '\0';
        return true;
    };
    bool ok = true;
    if (condition.len > 0) {
        // The line break ends a trailing line comment; an unclosed block comment swallows the ")" and fails.
        ok = condition.ptr != nullptr && put(" WHERE (", 8) && put(condition.ptr, condition.len) && put("\n)", 2);
    }
    if (ok && order_column.len > 0) {
        uint32_t part = 0;
        ok = put(" ORDER BY ", 10) && quote_identifier(dialect, order_column, out + at, cap - at, &part);
        at += ok ? part : 0;
        ok = ok && (!descending || put(" DESC", 5));
    }
    if (!ok) {
        out[0] = '\0';
        return false;
    }
    if (len != nullptr) {
        *len = at;
    }
    return true;
}

bool CatalogLoader::load_sqlite(const char* path) {
    cancel_and_wait();
    error_[0] = '\0';
    dialect_ = SqlDialect::Sqlite;
    sqlite_.close();
    if (path == nullptr || !sqlite_.open(path)) {
        copy_message(error_, sizeof error_, sqlite_.error());
        return false;
    }
    if (!sqlite_.load_sql_async(sql_view(SqlDialect::Sqlite), &store_)) {
        copy_message(error_, sizeof error_, sqlite_.error());
        return false;
    }
    sqlite_retry_ = true;
    return true;
}

bool CatalogLoader::retry_without_view_columns() {
    if (!sqlite_retry_ || dialect_ != SqlDialect::Sqlite || loading() || store_.load_state() != LoadState::Failed) {
        return false;
    }
    sqlite_retry_ = false;
    if (!sqlite_.load_sql_async(StrView{kSqliteTablesCatalog, sizeof kSqliteTablesCatalog - 1}, &store_)) {
        copy_message(error_, sizeof error_, sqlite_.error());
        return false;
    }
    return true;
}

bool CatalogLoader::load_postgres(const char* conninfo) {
    cancel_and_wait();
    error_[0] = '\0';
    sqlite_retry_ = false;
    dialect_ = SqlDialect::Postgres;
    if (!pg_.query_async(conninfo, sql_view(SqlDialect::Postgres), &store_)) {
        copy_message(error_, sizeof error_, pg_.error());
        return false;
    }
    return true;
}

bool CatalogLoader::load_mysql(const char* url) {
    cancel_and_wait();
    error_[0] = '\0';
    sqlite_retry_ = false;
    dialect_ = SqlDialect::Mysql;
    if (!mysql_.query_async(url, sql_view(SqlDialect::Mysql), &store_)) {
        copy_message(error_, sizeof error_, mysql_.error());
        return false;
    }
    return true;
}

void CatalogLoader::cancel_and_wait() {
    sqlite_.cancel_and_wait();
    pg_.cancel_and_wait();
    mysql_.cancel_and_wait();
}

void CatalogLoader::close() {
    cancel_and_wait();
    sqlite_.close();
    store_.release();
    error_[0] = '\0';
    sqlite_retry_ = false;
}

bool CatalogLoader::loading() const {
    return sqlite_.loading() || pg_.loading() || mysql_.loading();
}

StrView CatalogLoader::error() const {
    if (error_[0] != '\0') {
        return {error_, static_cast<uint32_t>(strlen(error_))};
    }
    if (store_.load_state() == LoadState::Failed) {
        return store_.status_message();
    }
    return {"", 0};
}

}  // namespace rova
