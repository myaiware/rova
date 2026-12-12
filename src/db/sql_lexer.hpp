#pragma once

#include <cstdint>

namespace rova {

enum class SqlDialect : uint8_t { Postgres, Mysql, Sqlite };

enum class SqlTokenKind : uint8_t { Space, Comment, Word, Keyword, Identifier, String, Number, Semicolon, Symbol };

struct SqlToken {
    uint32_t begin;
    uint32_t end;
    SqlTokenKind kind;
};

struct SqlRange {
    uint32_t begin;
    uint32_t end;
};

// Case-insensitive; only ASCII words up to 32 characters can match.
bool sql_is_keyword(const char* word, uint32_t len);

// Unit is char for UTF-8 and char16_t for UTF-16; every character SQL syntax uses is ASCII, so offsets stay in units.
template <typename Unit>
class SqlLexer {
public:
    SqlLexer(const Unit* text, uint32_t len, SqlDialect dialect) : s_(text), len_(len), dialect_(dialect) {}

    bool next(SqlToken* out);
    uint32_t position() const { return pos_; }

    // The upper-cased ASCII spelling of a word token, or an empty string when it cannot be a keyword.
    uint32_t upper(const SqlToken& token, char* out, uint32_t cap) const;

private:
    uint32_t at(uint32_t i) const { return i < len_ ? static_cast<uint32_t>(s_[i]) : 0; }
    static bool space(uint32_t c) { return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' || c == '\v'; }
    static bool digit(uint32_t c) { return c >= '0' && c <= '9'; }
    static bool alpha(uint32_t c) { return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '_' || c >= 0x80; }
    bool word_char(uint32_t c) const { return alpha(c) || digit(c) || (c == '$' && dialect_ != SqlDialect::Sqlite); }
    bool line_comment_here() const;
    void skip_block_comment();
    void skip_quoted(uint32_t quote, bool backslash);
    bool skip_dollar_quoted();

    const Unit* s_;
    uint32_t len_;
    uint32_t pos_ = 0;
    SqlDialect dialect_;
};

// Splits a script at semicolons outside strings, comments and the BEGIN ... END body of a CREATE TRIGGER,
// PROCEDURE, FUNCTION or EVENT. Ranges leave out the semicolon and the blanks and comments around a statement.
template <typename Unit>
class SqlStatements {
public:
    SqlStatements(const Unit* text, uint32_t len, SqlDialect dialect) : lexer_(text, len, dialect) {}

    // end_with_semicolon is the offset just past the closing semicolon, or range.end without one.
    bool next(SqlRange* range, uint32_t* end_with_semicolon);

private:
    SqlLexer<Unit> lexer_;
};

// The statement holding offset `at`; in a gap between statements the one before it, else the one after it.
// An empty range when the text holds no statement.
template <typename Unit>
SqlRange sql_statement_at(const Unit* text, uint32_t len, uint32_t at, SqlDialect dialect);

template <typename Unit>
bool SqlLexer<Unit>::line_comment_here() const {
    uint32_t c = at(pos_);
    if (c == '#') {
        return dialect_ == SqlDialect::Mysql;
    }
    if (c != '-' || at(pos_ + 1) != '-') {
        return false;
    }
    // MySQL needs a blank or a control character after the two dashes.
    uint32_t after = at(pos_ + 2);
    return dialect_ != SqlDialect::Mysql || pos_ + 2 >= len_ || after <= ' ';
}

template <typename Unit>
void SqlLexer<Unit>::skip_block_comment() {
    pos_ += 2;
    uint32_t depth = 1;
    while (pos_ < len_) {
        uint32_t c = at(pos_);
        if (c == '*' && at(pos_ + 1) == '/') {
            pos_ += 2;
            if (--depth == 0) {
                return;
            }
        } else if (c == '/' && at(pos_ + 1) == '*' && dialect_ == SqlDialect::Postgres) {
            pos_ += 2;
            ++depth;
        } else {
            ++pos_;
        }
    }
}

template <typename Unit>
void SqlLexer<Unit>::skip_quoted(uint32_t quote, bool backslash) {
    ++pos_;
    while (pos_ < len_) {
        uint32_t c = at(pos_);
        if (backslash && c == '\\') {
            pos_ = pos_ + 2 < len_ ? pos_ + 2 : len_;
        } else if (c == quote) {
            if (at(pos_ + 1) == quote && pos_ + 1 < len_) {
                pos_ += 2;
            } else {
                ++pos_;
                return;
            }
        } else {
            ++pos_;
        }
    }
}

template <typename Unit>
bool SqlLexer<Unit>::skip_dollar_quoted() {
    uint32_t tag_end = pos_ + 1;
    if (digit(at(tag_end))) {
        return false;
    }
    while (tag_end < len_ && at(tag_end) != '$') {
        uint32_t c = at(tag_end);
        if (!alpha(c) && !digit(c)) {
            return false;
        }
        ++tag_end;
    }
    if (tag_end >= len_) {
        return false;
    }
    uint32_t tag_len = tag_end + 1 - pos_;
    uint32_t i = tag_end + 1;
    while (i + tag_len <= len_) {
        if (at(i) == '$') {
            uint32_t k = 0;
            while (k < tag_len && s_[i + k] == s_[pos_ + k]) {
                ++k;
            }
            if (k == tag_len) {
                pos_ = i + tag_len;
                return true;
            }
        }
        ++i;
    }
    pos_ = len_;
    return true;
}

template <typename Unit>
bool SqlLexer<Unit>::next(SqlToken* out) {
    if (pos_ >= len_) {
        return false;
    }
    uint32_t begin = pos_;
    uint32_t c = at(pos_);
    SqlTokenKind kind = SqlTokenKind::Symbol;
    if (space(c)) {
        while (pos_ < len_ && space(at(pos_))) {
            ++pos_;
        }
        kind = SqlTokenKind::Space;
    } else if (line_comment_here()) {
        while (pos_ < len_ && at(pos_) != '\n') {
            ++pos_;
        }
        kind = SqlTokenKind::Comment;
    } else if (c == '/' && at(pos_ + 1) == '*') {
        skip_block_comment();
        kind = SqlTokenKind::Comment;
    } else if (c == '\'') {
        skip_quoted('\'', dialect_ == SqlDialect::Mysql);
        kind = SqlTokenKind::String;
    } else if (c == '"') {
        bool mysql = dialect_ == SqlDialect::Mysql;
        skip_quoted('"', mysql);
        kind = mysql ? SqlTokenKind::String : SqlTokenKind::Identifier;
    } else if (c == '`' && dialect_ != SqlDialect::Postgres) {
        skip_quoted('`', false);
        kind = SqlTokenKind::Identifier;
    } else if (c == '[' && dialect_ == SqlDialect::Sqlite) {
        while (pos_ < len_ && at(pos_) != ']') {
            ++pos_;
        }
        pos_ = pos_ < len_ ? pos_ + 1 : len_;
        kind = SqlTokenKind::Identifier;
    } else if (c == '$' && dialect_ == SqlDialect::Postgres && skip_dollar_quoted()) {
        kind = SqlTokenKind::String;
    } else if ((c == 'E' || c == 'e') && at(pos_ + 1) == '\'' && dialect_ == SqlDialect::Postgres) {
        ++pos_;
        skip_quoted('\'', true);
        kind = SqlTokenKind::String;
    } else if (digit(c) || (c == '.' && digit(at(pos_ + 1)))) {
        bool hex = c == '0' && (at(pos_ + 1) == 'x' || at(pos_ + 1) == 'X');
        ++pos_;
        while (pos_ < len_) {
            uint32_t d = at(pos_);
            uint32_t prev = at(pos_ - 1);
            bool exponent_sign = (d == '+' || d == '-') && (prev == 'e' || prev == 'E') && !hex;
            if (!alpha(d) && !digit(d) && d != '.' && !exponent_sign) {
                break;
            }
            ++pos_;
        }
        kind = SqlTokenKind::Number;
    } else if (alpha(c)) {
        while (pos_ < len_ && word_char(at(pos_))) {
            ++pos_;
        }
        char word[33];
        SqlToken token = {begin, pos_, SqlTokenKind::Word};
        uint32_t n = upper(token, word, sizeof word);
        kind = n && sql_is_keyword(word, n) ? SqlTokenKind::Keyword : SqlTokenKind::Word;
    } else if (c == ';') {
        ++pos_;
        kind = SqlTokenKind::Semicolon;
    } else {
        ++pos_;
    }
    *out = {begin, pos_, kind};
    return true;
}

template <typename Unit>
uint32_t SqlLexer<Unit>::upper(const SqlToken& token, char* out, uint32_t cap) const {
    uint32_t n = token.end - token.begin;
    if (n == 0 || n >= cap) {
        out[0] = 0;
        return 0;
    }
    for (uint32_t i = 0; i < n; ++i) {
        uint32_t c = at(token.begin + i);
        if (c >= 0x80) {
            out[0] = 0;
            return 0;
        }
        out[i] = static_cast<char>(c >= 'a' && c <= 'z' ? c - 32 : c);
    }
    out[n] = 0;
    return n;
}

namespace sql_detail {

inline bool is(const char* word, uint32_t len, const char* want) {
    uint32_t i = 0;
    while (i < len && want[i] && word[i] == want[i]) {
        ++i;
    }
    return i == len && want[i] == 0;
}

}  // namespace sql_detail

template <typename Unit>
bool SqlStatements<Unit>::next(SqlRange* range, uint32_t* end_with_semicolon) {
    using sql_detail::is;
    bool found = false;
    bool first_word = true;
    bool create = false;
    bool body = false;
    bool after_end = false;
    int32_t depth = 0;
    SqlToken token;
    while (lexer_.next(&token)) {
        if (token.kind == SqlTokenKind::Space || token.kind == SqlTokenKind::Comment) {
            continue;
        }
        if (token.kind == SqlTokenKind::Semicolon && (!body || depth <= 0)) {
            if (found) {
                *end_with_semicolon = token.end;
                return true;
            }
            continue;
        }
        if (!found) {
            found = true;
            range->begin = token.begin;
        }
        range->end = token.end;
        if (token.kind == SqlTokenKind::Word || token.kind == SqlTokenKind::Keyword) {
            char word[33];
            uint32_t n = lexer_.upper(token, word, sizeof word);
            if (first_word) {
                create = is(word, n, "CREATE");
            } else if (create && !body) {
                body = is(word, n, "TRIGGER") || is(word, n, "PROCEDURE") || is(word, n, "FUNCTION") ||
                       is(word, n, "EVENT");
            } else if (body) {
                if (after_end && (is(word, n, "IF") || is(word, n, "LOOP") || is(word, n, "WHILE") ||
                                  is(word, n, "REPEAT"))) {
                    ++depth;
                } else if (after_end && is(word, n, "CASE")) {
                } else if (is(word, n, "BEGIN") || is(word, n, "CASE")) {
                    ++depth;
                } else if (is(word, n, "END")) {
                    --depth;
                    after_end = true;
                    first_word = false;
                    continue;
                }
            }
        }
        first_word = false;
        after_end = false;
    }
    if (found) {
        *end_with_semicolon = range->end;
    }
    return found;
}

template <typename Unit>
SqlRange sql_statement_at(const Unit* text, uint32_t len, uint32_t at, SqlDialect dialect) {
    SqlStatements<Unit> statements(text, len, dialect);
    SqlRange range;
    uint32_t end = 0;
    SqlRange previous = {0, 0};
    bool have_previous = false;
    while (statements.next(&range, &end)) {
        if (at >= range.begin && at <= end) {
            return range;
        }
        if (at < range.begin) {
            return have_previous ? previous : range;
        }
        previous = range;
        have_previous = true;
    }
    return have_previous ? previous : SqlRange{0, 0};
}

}  // namespace rova
