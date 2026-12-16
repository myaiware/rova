#include "db/ddl.hpp"

#include <cstdio>
#include <cstring>

namespace rova {

namespace {

constexpr uint32_t kNameInMessage = 48;

struct Writer {
    char* data = nullptr;
    size_t len = 0;

    void put(char c) {
        if (data != nullptr) {
            data[len] = c;
        }
        ++len;
    }
    void put(const char* s, size_t n) {
        if (data != nullptr && n > 0) {
            memcpy(data + len, s, n);
        }
        len += n;
    }
    void put(const char* s) { put(s, strlen(s)); }
    void put(StrView v) { put(v.ptr, v.len); }
};

// Where a typed type or default sits in the statement, for the check that it is one piece of SQL.
struct Fragment {
    uint32_t begin;
    uint32_t end;
    uint32_t col;
    bool is_default;
};

bool blank(char c) { return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' || c == '\v'; }

StrView trimmed(StrView v) {
    while (v.len > 0 && blank(v.ptr[0])) {
        ++v.ptr;
        --v.len;
    }
    while (v.len > 0 && blank(v.ptr[v.len - 1])) {
        --v.len;
    }
    return v;
}

char lower(char c) { return c >= 'A' && c <= 'Z' ? static_cast<char>(c + 32) : c; }

bool same_name(SqlDialect dialect, StrView a, StrView b) {
    if (a.len != b.len) {
        return false;
    }
    if (dialect == SqlDialect::Postgres) {
        return a.len == 0 || memcmp(a.ptr, b.ptr, a.len) == 0;
    }
    for (uint32_t i = 0; i < a.len; ++i) {
        if (lower(a.ptr[i]) != lower(b.ptr[i])) {
            return false;
        }
    }
    return true;
}

bool same_word(StrView v, const char* word) {
    const size_t n = strlen(word);
    if (v.len != n) {
        return false;
    }
    for (uint32_t i = 0; i < v.len; ++i) {
        if (lower(v.ptr[i]) != word[i]) {
            return false;
        }
    }
    return true;
}

// "Column 3", or the column's name cut at a character boundary.
void column_label(const DesignColumn& c, uint32_t index, char* out, size_t cap) {
    if (c.name.len == 0) {
        snprintf(out, cap, "Column %u", index + 1);
        return;
    }
    uint32_t n = c.name.len;
    const char* more = "";
    if (n > kNameInMessage) {
        n = kNameInMessage;
        while (n > 0 && (static_cast<unsigned char>(c.name.ptr[n]) & 0xC0) == 0x80) {
            --n;
        }
        more = "\xE2\x80\xA6";
    }
    snprintf(out, cap, "Column %.*s%s", static_cast<int>(n), c.name.ptr, more);
}

bool say(char* problem, uint32_t cap, const char* text) {
    snprintf(problem, cap, "%s", text);
    return false;
}

bool say_column(char* problem, uint32_t cap, const TableDesign& design, uint32_t col, const char* text) {
    char label[kNameInMessage + 32];
    column_label(design.column(col), col, label, sizeof label);
    snprintf(problem, cap, "%s %s", label, text);
    return false;
}

bool check_design(SqlDialect dialect, StrView schema, const TableDesign& design, char* problem, uint32_t cap) {
    const StrView name = design.name();
    const uint32_t name_max = dialect == SqlDialect::Postgres ? kPostgresNameMax : kEditNameCap - 1;
    if (name.len == 0) {
        return say(problem, cap, "Name the table");
    }
    if (name.len > name_max) {
        return say(problem, cap,
                   dialect == SqlDialect::Postgres ? "The name is longer than the 63 bytes PostgreSQL keeps"
                                                   : "The name is too long");
    }
    if (dialect != SqlDialect::Sqlite && (schema.len == 0 || schema.len >= kEditNameCap)) {
        return say(problem, cap, "There is no schema for the table");
    }
    const uint32_t count = design.column_count();
    if (count == 0) {
        return say(problem, cap, "Add a column");
    }
    uint32_t auto_columns = 0;
    for (uint32_t i = 0; i < count; ++i) {
        const DesignColumn& c = design.column(i);
        if (c.name.len == 0) {
            return say_column(problem, cap, design, i, "has no name");
        }
        if (c.name.len > name_max) {
            return say_column(problem, cap, design, i,
                              dialect == SqlDialect::Postgres ? "has a name longer than the 63 bytes PostgreSQL keeps"
                                                              : "has a name that is too long");
        }
        if (dialect != SqlDialect::Sqlite && trimmed(c.type).len == 0) {
            return say_column(problem, cap, design, i, "has no type");
        }
        for (uint32_t j = 0; j < i; ++j) {
            if (same_name(dialect, design.column(j).name, c.name)) {
                return say_column(problem, cap, design, i, "appears twice");
            }
        }
        auto_columns += c.auto_increment ? 1 : 0;
    }
    for (uint32_t i = 0; i < count && dialect != SqlDialect::Postgres; ++i) {
        const DesignColumn& c = design.column(i);
        if (!c.auto_increment) {
            continue;
        }
        if (dialect == SqlDialect::Sqlite &&
            (c.key == 0 || design.key_count() != 1 || !same_word(trimmed(c.type), "integer"))) {
            return say_column(problem, cap, design, i, "can auto increment only as the only key column, of type INTEGER");
        }
        if (dialect == SqlDialect::Mysql && auto_columns > 1) {
            return say(problem, cap, "Only one column can auto increment");
        }
        if (dialect == SqlDialect::Mysql && c.key == 0) {
            return say_column(problem, cap, design, i, "must be in the key to auto increment");
        }
    }
    return true;
}

void put_identifier(Writer& w, SqlDialect dialect, StrView name) {
    const char quote = dialect == SqlDialect::Mysql ? '`' : '"';
    w.put(quote);
    for (uint32_t i = 0; i < name.len; ++i) {
        if (name.ptr[i] == quote) {
            w.put(quote);
        }
        w.put(name.ptr[i]);
    }
    w.put(quote);
}

void put_table(Writer& w, SqlDialect dialect, StrView schema, StrView name) {
    if (dialect != SqlDialect::Sqlite) {
        put_identifier(w, dialect, schema);
        w.put('.');
    }
    put_identifier(w, dialect, name);
}

// Reads the same with standard_conforming_strings on or off: E'' only when a backslash needs it.
void put_pg_literal(Writer& w, StrView text) {
    const bool backslash = text.len > 0 && memchr(text.ptr, '\\', text.len) != nullptr;
    if (backslash) {
        w.put('E');
    }
    w.put('\'');
    for (uint32_t i = 0; i < text.len; ++i) {
        const char c = text.ptr[i];
        if (c == '\'' || (backslash && c == '\\')) {
            w.put(c);
        }
        w.put(c);
    }
    w.put('\'');
}

void put_mysql_literal(Writer& w, StrView text) {
    w.put('\'');
    for (uint32_t i = 0; i < text.len; ++i) {
        const char c = text.ptr[i];
        if (c == '\'' || c == '\\') {
            w.put(c);
        }
        w.put(c);
    }
    w.put('\'');
}

void write_create(SqlDialect dialect, StrView schema, const TableDesign& design, Writer& w, Fragment* fragments,
                  uint32_t* fragment_count) {
    const uint32_t count = design.column_count();
    const uint32_t keys = design.key_count();
    // SQLite takes AUTOINCREMENT only on a column that is declared the key itself.
    bool inline_key = false;
    for (uint32_t i = 0; i < count && dialect == SqlDialect::Sqlite; ++i) {
        inline_key = inline_key || (design.column(i).auto_increment && design.column(i).key != 0);
    }
    uint32_t n = 0;
    w.put("CREATE TABLE ");
    put_table(w, dialect, schema, design.name());
    w.put(" (\n");
    for (uint32_t i = 0; i < count; ++i) {
        const DesignColumn& c = design.column(i);
        w.put("  ");
        put_identifier(w, dialect, c.name);
        const StrView type = trimmed(c.type);
        if (type.len > 0) {
            w.put(' ');
            fragments[n] = {static_cast<uint32_t>(w.len), 0, i, false};
            w.put(type);
            fragments[n++].end = static_cast<uint32_t>(w.len);
        }
        if (c.not_null) {
            w.put(" NOT NULL");
        }
        const StrView def = trimmed(c.default_sql);
        if (def.len > 0) {
            w.put(" DEFAULT ");
            fragments[n] = {static_cast<uint32_t>(w.len), 0, i, true};
            w.put(def);
            fragments[n++].end = static_cast<uint32_t>(w.len);
        }
        if (c.auto_increment) {
            w.put(dialect == SqlDialect::Postgres ? " GENERATED BY DEFAULT AS IDENTITY"
                  : dialect == SqlDialect::Mysql  ? " AUTO_INCREMENT"
                                                  : " PRIMARY KEY AUTOINCREMENT");
        }
        if (dialect == SqlDialect::Mysql && c.comment.len > 0) {
            w.put(" COMMENT ");
            w.put('\0');
        }
        w.put(i + 1 < count || (keys > 0 && !inline_key) ? ",\n" : "\n");
    }
    if (keys > 0 && !inline_key) {
        w.put("  PRIMARY KEY (");
        for (uint32_t k = 1; k <= keys; ++k) {
            if (k > 1) {
                w.put(", ");
            }
            put_identifier(w, dialect, design.column(design.key_column(k)).name);
        }
        w.put(")\n");
    }
    w.put(')');
    *fragment_count = n;
}

void write_comment(SqlDialect dialect, StrView schema, const TableDesign& design, uint32_t col, Writer& w) {
    w.put("COMMENT ON COLUMN ");
    put_table(w, dialect, schema, design.name());
    w.put('.');
    put_identifier(w, dialect, design.column(col).name);
    w.put(" IS ");
    put_pg_literal(w, design.column(col).comment);
}

// A token crossing the edge of a fragment means the fragment left a quote or a comment open.
bool check_fragments(SqlDialect dialect, StrView sql, const Fragment* f, uint32_t n, const TableDesign& design,
                     char* problem, uint32_t cap) {
    auto fail = [&](uint32_t i, const char* type_text, const char* default_text) {
        return say_column(problem, cap, design, f[i].col, f[i].is_default ? default_text : type_text);
    };
    SqlLexer<char> lexer(sql.ptr, sql.len, dialect);
    SqlToken t{};
    uint32_t fi = 0;
    int depth = 0;
    // PostgreSQL arrays (ARRAY[1, 2], int[]); SQLite lexes [x] as a name.
    const bool brackets = dialect == SqlDialect::Postgres;
    while (lexer.next(&t)) {
        while (fi < n && f[fi].end <= t.begin) {
            if (depth != 0) {
                return fail(fi, "has a type with unbalanced parentheses", "has a default with unbalanced parentheses");
            }
            ++fi;
        }
        const bool inside = fi < n && t.begin < f[fi].end && t.end > f[fi].begin;
        if (!inside) {
            if (t.kind == SqlTokenKind::Semicolon) {
                return say(problem, cap, "The statement holds a semicolon");
            }
            continue;
        }
        if (t.kind == SqlTokenKind::Comment) {
            return fail(fi, "has a type with a comment", "has a default with a comment");
        }
        if (t.begin < f[fi].begin || t.end > f[fi].end) {
            return fail(fi, "has a type with an unclosed quote", "has a default with an unclosed quote");
        }
        if (t.kind == SqlTokenKind::Semicolon) {
            return fail(fi, "has a type with a semicolon", "has a default with a semicolon");
        }
        if (t.kind != SqlTokenKind::Symbol) {
            continue;
        }
        const char c = sql.ptr[t.begin];
        if (c == '(' || (brackets && c == '[')) {
            ++depth;
        } else if ((c == ')' || (brackets && c == ']')) && --depth < 0) {
            return fail(fi, "has a type with unbalanced parentheses", "has a default with unbalanced parentheses");
        } else if (c == ',' && depth == 0) {
            // It would end the column definition and start another.
            return fail(fi, "has a type with a comma outside parentheses",
                        "has a default with a comma outside parentheses");
        }
    }
    if (fi < n && depth != 0) {
        return fail(fi, "has a type with unbalanced parentheses", "has a default with unbalanced parentheses");
    }
    return true;
}

char* write_into(Arena& arena, const Writer& measured) {
    return static_cast<char*>(arena.alloc(measured.len + 1, 1));
}

}  // namespace

StrView design_id_type(SqlDialect dialect) {
    return dialect == SqlDialect::Sqlite ? StrView{"INTEGER", 7} : StrView{"bigint", 6};
}

// SQLite's INTEGER PRIMARY KEY already numbers new rows; AUTOINCREMENT only stops reuse, at a cost.
bool design_id_auto_increment(SqlDialect dialect) { return dialect != SqlDialect::Sqlite; }

StrView design_column_type(SqlDialect dialect) {
    return dialect == SqlDialect::Mysql    ? StrView{"varchar(255)", 12}
           : dialect == SqlDialect::Sqlite ? StrView{"TEXT", 4}
                                           : StrView{"text", 4};
}

bool design_has_comments(SqlDialect dialect) { return dialect != SqlDialect::Sqlite; }

bool build_create_table(SqlDialect dialect, StrView schema, const TableDesign& design, Arena& arena, EditBatch* out,
                        char* problem, uint32_t problem_cap) {
    *out = EditBatch{};
    out->dialect = dialect;
    out->schema_change = true;
    problem[0] = '\0';
    if (!check_design(dialect, schema, design, problem, problem_cap)) {
        out->error = "The design cannot be created";
        return false;
    }
    arena.reset();
    if (!arena.valid() && !arena.reserve(kEditBatchReserve)) {
        out->error = "Cannot reserve memory";
        return say(problem, problem_cap, out->error);
    }
    const uint32_t count = design.column_count();
    uint32_t comments = 0;
    for (uint32_t i = 0; i < count; ++i) {
        comments += design.column(i).comment.len > 0 && design_has_comments(dialect) ? 1 : 0;
    }
    const uint32_t statements = dialect == SqlDialect::Postgres ? 1 + comments : 1;
    auto* list = arena.alloc_array<EditStatement>(statements);
    auto* fragments = arena.alloc_array<Fragment>(2 * size_t(count));
    auto* params = dialect == SqlDialect::Mysql && comments > 0 ? arena.alloc_array<EditParam>(comments) : nullptr;
    if (list == nullptr || fragments == nullptr || (dialect == SqlDialect::Mysql && comments > 0 && params == nullptr)) {
        out->error = "The design is too large";
        return say(problem, problem_cap, out->error);
    }
    Writer measure;
    uint32_t fragment_count = 0;
    write_create(dialect, schema, design, measure, fragments, &fragment_count);
    Writer w;
    w.data = write_into(arena, measure);
    if (w.data == nullptr) {
        out->error = "The design is too large";
        return say(problem, problem_cap, out->error);
    }
    write_create(dialect, schema, design, w, fragments, &fragment_count);
    w.data[w.len] = '\0';
    const StrView create{w.data, static_cast<uint32_t>(w.len)};
    if (!check_fragments(dialect, create, fragments, fragment_count, design, problem, problem_cap)) {
        out->error = "The design cannot be created";
        return false;
    }
    uint32_t param_count = 0;
    for (uint32_t i = 0; params != nullptr && i < count; ++i) {
        const StrView comment = design.column(i).comment;
        if (comment.len == 0) {
            continue;
        }
        char* copy = static_cast<char*>(arena.alloc(static_cast<size_t>(comment.len) + 1, 1));
        if (copy == nullptr) {
            out->error = "The design is too large";
            return say(problem, problem_cap, out->error);
        }
        memcpy(copy, comment.ptr, comment.len);
        copy[comment.len] = '\0';
        params[param_count++] = {copy, comment.len, CellKind::Text};
    }
    list[0] = {create, params, param_count, 0};
    uint32_t at = 1;
    for (uint32_t i = 0; dialect == SqlDialect::Postgres && i < count; ++i) {
        if (design.column(i).comment.len == 0) {
            continue;
        }
        Writer m;
        write_comment(dialect, schema, design, i, m);
        Writer c;
        c.data = write_into(arena, m);
        if (c.data == nullptr) {
            out->error = "The design is too large";
            return say(problem, problem_cap, out->error);
        }
        write_comment(dialect, schema, design, i, c);
        c.data[c.len] = '\0';
        list[at++] = {{c.data, static_cast<uint32_t>(c.len)}, nullptr, 0, 0};
    }
    out->statements = list;
    out->count = at;
    out->error = "";
    return true;
}

bool format_batch_sql(const EditBatch& batch, Arena& arena, StrView* out) {
    Writer w;
    for (int pass = 0; pass < 2; ++pass) {
        w.len = 0;
        for (uint32_t s = 0; s < batch.count; ++s) {
            const EditStatement& st = batch.statements[s];
            uint32_t next = 0;
            for (uint32_t i = 0; i < st.sql.len; ++i) {
                if (st.sql.ptr[i] == '\0' && next < st.param_count) {
                    put_mysql_literal(w, StrView{st.params[next].ptr, st.params[next].len});
                    ++next;
                } else {
                    w.put(st.sql.ptr[i]);
                }
            }
            w.put(";\n");
        }
        if (pass == 0) {
            w.data = write_into(arena, w);
            if (w.data == nullptr) {
                return false;
            }
        }
    }
    w.data[w.len] = '\0';
    *out = StrView{w.data, static_cast<uint32_t>(w.len)};
    return true;
}

}  // namespace rova
