#include "db/sql_lexer.hpp"

#include <cstring>

namespace rova {

namespace {

// Sorted by strcmp for the binary search.
constexpr const char* kKeywords[] = {
    "ADD", "ALL", "ALTER", "ANALYZE", "AND", "ANY", "AS", "ASC", "ATTACH", "AUTOINCREMENT", "AUTO_INCREMENT",
    "BEFORE", "BEGIN", "BETWEEN", "BIGINT", "BINARY", "BLOB", "BOOLEAN", "BOTH", "BY", "CALL", "CASCADE", "CASE",
    "CAST", "CHAR", "CHARACTER", "CHECK", "COLLATE", "COLUMN", "COMMIT", "CONFLICT", "CONSTRAINT", "COPY", "CREATE",
    "CROSS", "CURRENT_DATE", "CURRENT_TIME", "CURRENT_TIMESTAMP", "DATABASE", "DATE", "DATETIME", "DECIMAL",
    "DECLARE", "DEFAULT", "DEFERRABLE", "DEFERRED", "DELETE", "DESC", "DESCRIBE", "DETACH", "DISTINCT", "DO",
    "DOUBLE", "DROP", "EACH", "ELSE", "ELSEIF", "END", "ENGINE", "ENUM", "ESCAPE", "EXCEPT", "EXCLUSIVE", "EXECUTE",
    "EXISTS", "EXPLAIN", "FALSE", "FETCH", "FILTER", "FIRST", "FLOAT", "FOLLOWING", "FOR", "FOREIGN", "FROM",
    "FULL", "FUNCTION", "GLOB", "GRANT", "GROUP", "GROUPS", "HAVING", "IF", "IGNORE", "ILIKE", "IMMEDIATE", "IN",
    "INDEX", "INNER", "INSERT", "INSTEAD", "INT", "INTEGER", "INTERSECT", "INTERVAL", "INTO", "IS", "ISNULL",
    "JOIN", "JSON", "JSONB", "KEY", "LAST", "LATERAL", "LEADING", "LEFT", "LIKE", "LIMIT", "LOCK", "LOOP",
    "MATERIALIZED", "MERGE", "NATURAL", "NOT", "NOTHING", "NOTNULL", "NULL", "NULLS", "NUMERIC", "OF", "OFFSET",
    "ON", "OR", "ORDER", "OUTER", "OVER", "PARTITION", "PRAGMA", "PRECEDING", "PRIMARY", "PROCEDURE", "RANGE",
    "REAL", "RECURSIVE", "REFERENCES", "REGEXP", "REINDEX", "RELEASE", "RENAME", "REPEAT", "REPLACE", "RESTRICT",
    "RETURN", "RETURNING", "RETURNS", "REVOKE", "RIGHT", "ROLLBACK", "ROW", "ROWS", "SAVEPOINT", "SCHEMA", "SELECT",
    "SEQUENCE", "SERIAL", "SET", "SHOW", "SIMILAR", "SMALLINT", "SOME", "TABLE", "TEMP", "TEMPORARY", "TEXT",
    "THEN", "TIME", "TIMESTAMP", "TO", "TRAILING", "TRANSACTION", "TRIGGER", "TRUE", "TRUNCATE", "UNBOUNDED",
    "UNION", "UNIQUE", "UNSIGNED", "UPDATE", "USE", "USING", "UUID", "VACUUM", "VALUES", "VARCHAR", "VIEW",
    "VIRTUAL", "WHEN", "WHERE", "WHILE", "WINDOW", "WITH", "WITHOUT",
};

}  // namespace

bool sql_is_keyword(const char* word, uint32_t len) {
    char upper[33];
    if (len == 0 || len >= sizeof upper) {
        return false;
    }
    for (uint32_t i = 0; i < len; ++i) {
        char c = word[i];
        upper[i] = c >= 'a' && c <= 'z' ? static_cast<char>(c - 32) : c;
    }
    upper[len] = 0;
    uint32_t lo = 0;
    uint32_t hi = sizeof kKeywords / sizeof kKeywords[0];
    while (lo < hi) {
        uint32_t mid = (lo + hi) / 2;
        int order = std::strcmp(kKeywords[mid], upper);
        if (order == 0) {
            return true;
        }
        if (order < 0) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return false;
}

}  // namespace rova
