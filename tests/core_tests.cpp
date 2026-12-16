#include "core/arena.hpp"
#include "core/edit_set.hpp"
#include "core/er_model.hpp"
#include "core/schema_model.hpp"
#include "core/table_design.hpp"
#include "core/table_store.hpp"
#include "core/text.h"
#include "db/catalog.hpp"
#include "db/connection_url.hpp"
#include "db/ddl.hpp"
#include "db/edit_sql.hpp"
#include "db/mysql_session.hpp"
#include "db/mysql_source.hpp"
#include "db/pg_session.hpp"
#include "db/pg_source.hpp"
#include "db/row_format.hpp"
#include "db/sql_lexer.hpp"
#include "db/sqlite_session.hpp"
#include "db/sqlite_source.hpp"

#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <poll.h>
#include <sqlite3.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

using namespace rova;

static int g_failures = 0;
static int g_checks = 0;

#define CHECK(cond)                                                      \
    do {                                                                 \
        g_checks++;                                                      \
        if (!(cond)) {                                                   \
            g_failures++;                                                \
            std::fprintf(stderr, "%s:%d: CHECK failed: %s\n", __FILE__, __LINE__, #cond); \
        }                                                                \
    } while (0)

static bool eq(StrView v, const char* s) {
    const size_t n = std::strlen(s);
    return v.len == n && (n == 0 || std::memcmp(v.ptr, s, n) == 0);
}

static bool eq_bytes(StrView v, const void* p, size_t n) {
    return v.len == n && (n == 0 || std::memcmp(v.ptr, p, n) == 0);
}

static void test_arena() {
    Arena a;
    CHECK(!a.valid());
    CHECK(!a.reserve(0));
    CHECK(a.reserve(100000));
    CHECK(!a.reserve(100000));
    CHECK(a.valid());
    CHECK(reinterpret_cast<uintptr_t>(a.base()) % kPageSize == 0);
    CHECK(a.capacity() == page_round_up(100000));
    CHECK(a.capacity() % kPageSize == 0);

    void* p1 = a.alloc(1, 1);
    CHECK(p1 == a.base());
    void* p16 = a.alloc(8, 16);
    CHECK(reinterpret_cast<uintptr_t>(p16) % 16 == 0);
    void* p64 = a.alloc(8, 64);
    CHECK(reinterpret_cast<uintptr_t>(p64) % 64 == 0);
    void* p4k = a.alloc(8, 4096);
    CHECK(reinterpret_cast<uintptr_t>(p4k) % 4096 == 0);
    CHECK(a.alloc(8, 3) == nullptr);
    CHECK(a.alloc(8, 0) == nullptr);
    CHECK(a.alloc(8, kPageSize * 2) == nullptr);

    const size_t used = a.used();
    void* same = a.alloc(0, 16);
    CHECK(same != nullptr);
    CHECK(a.used() == used);

    const size_t hw = a.high_water();
    CHECK(a.alloc(a.capacity(), 16) == nullptr);
    CHECK(a.used() == used);
    CHECK(a.high_water() == hw);
    CHECK(a.alloc_array<uint64_t>(SIZE_MAX / 4) == nullptr);
    CHECK(a.used() == used);

    a.reset();
    CHECK(a.used() == 0);
    CHECK(a.high_water() == hw);
    CHECK(a.alloc(1, 1) == a.base());

    uint8_t* data = static_cast<uint8_t*>(a.alloc(40000, 16));
    CHECK(data != nullptr);
    std::memset(data, 0xAB, 40000);
    uint8_t* base_before = a.base();
    CHECK(a.purge());
    CHECK(a.base() == base_before);
    CHECK(a.used() == 0);
    CHECK(a.high_water() == 0);
    bool zeroed = true;
    for (size_t i = 0; i < 40000; i++) {
        zeroed = zeroed && base_before[i] == 0;
    }
    CHECK(zeroed);

    uint64_t* arr = a.alloc_array<uint64_t>(10);
    CHECK(arr != nullptr && reinterpret_cast<uintptr_t>(arr) % alignof(uint64_t) == 0);

    a.release();
    CHECK(!a.valid());
    CHECK(a.capacity() == 0 && a.used() == 0 && a.high_water() == 0);
    CHECK(a.alloc(8, 8) == nullptr);
    CHECK(a.reserve(kPageSize));
    CHECK(a.capacity() == kPageSize);
}

static uint32_t dec(const char* s, uint32_t len, uint32_t* cp) { return rova_utf8_decode(s, len, cp); }

static void test_text() {
    uint32_t cp = 0;
    CHECK(dec("", 0, &cp) == 0);
    CHECK(dec("A", 1, &cp) == 1 && cp == 'A');
    CHECK(dec("\xC3\xA9", 2, &cp) == 2 && cp == 0xE9);
    CHECK(dec("\xE6\x9D\xB1", 3, &cp) == 3 && cp == 0x6771);
    CHECK(dec("\xF0\x9F\x98\x80", 4, &cp) == 4 && cp == 0x1F600);
    CHECK(dec("\xC0\x80", 2, &cp) == 1 && cp == 0xFFFD);
    CHECK(dec("\xED\xA0\x80", 3, &cp) == 1 && cp == 0xFFFD);
    CHECK(dec("\xE2\x82", 2, &cp) == 1 && cp == 0xFFFD);
    CHECK(dec("\x80", 1, &cp) == 1 && cp == 0xFFFD);
    CHECK(dec("\xF4\x90\x80\x80", 4, &cp) == 1 && cp == 0xFFFD);
    CHECK(dec("\xE0\x80\x80", 3, &cp) == 1 && cp == 0xFFFD);
    CHECK(dec("\xC3\x28", 2, &cp) == 1 && cp == 0xFFFD);
    CHECK(dec("\xFF", 1, &cp) == 1 && cp == 0xFFFD);

    CHECK(rova_cp_width('a') == 1);
    CHECK(rova_cp_width(0x0301) == 0);
    CHECK(rova_cp_width(0x200B) == 0);
    CHECK(rova_cp_width(0xFEFF) == 0);
    CHECK(rova_cp_width(0xE0100) == 0);
    CHECK(rova_cp_width(0x6771) == 2);
    CHECK(rova_cp_width(0xAC00) == 2);
    CHECK(rova_cp_width(0x1F600) == 2);
    CHECK(rova_cp_width(0x30000) == 2);
    CHECK(rova_cp_width(0x1F300) == 2);
    CHECK(rova_cp_width(0x0A) == 1);
    CHECK(rova_cp_width(0x10FFFF) == 1);

    CHECK(rova_utf8_display_width("abc", 3, 10) == 3);
    CHECK(rova_utf8_display_width("abcdef", 6, 3) == 4);
    CHECK(rova_utf8_display_width("\xE6\x9D\xB1\xE4\xBA\xAC", 6, 60) == 4);
    CHECK(rova_utf8_display_width("e\xCC\x81", 3, 60) == 1);
    CHECK(rova_utf8_display_width("", 0, 5) == 0);
    CHECK(rova_utf8_display_width("abc", 3, 0) == 1);

    char buf[40];
    CHECK(rova_format_u64_grouped(0, buf, sizeof buf) == 1 && std::strcmp(buf, "0") == 0);
    CHECK(rova_format_u64_grouped(999, buf, sizeof buf) == 3 && std::strcmp(buf, "999") == 0);
    CHECK(rova_format_u64_grouped(1000, buf, sizeof buf) == 5 && std::strcmp(buf, "1,000") == 0);
    CHECK(rova_format_u64_grouped(10000000, buf, sizeof buf) == 10 && std::strcmp(buf, "10,000,000") == 0);
    CHECK(rova_format_u64_grouped(UINT64_MAX, buf, sizeof buf) == 26 &&
          std::strcmp(buf, "18,446,744,073,709,551,615") == 0);
    CHECK(rova_format_u64_grouped(1000, buf, 5) == 0);
    CHECK(rova_format_u64_grouped(1000, buf, 6) == 5);
    CHECK(rova_format_u64_grouped(0, buf, 1) == 0);

    CHECK(rova_format_i64(0, buf, sizeof buf) == 1 && std::strcmp(buf, "0") == 0);
    CHECK(rova_format_i64(-42, buf, sizeof buf) == 3 && std::strcmp(buf, "-42") == 0);
    CHECK(rova_format_i64(INT64_MIN, buf, sizeof buf) == 20 && std::strcmp(buf, "-9223372036854775808") == 0);
    CHECK(rova_format_i64(INT64_MAX, buf, sizeof buf) == 19 && std::strcmp(buf, "9223372036854775807") == 0);
    CHECK(rova_format_i64(-42, buf, 3) == 0);
}

static void test_procedural() {
    TableStore t;
    CHECK(t.init_procedural(kBenchmarkRows));
    CHECK(t.mode() == StoreMode::Procedural);
    CHECK(t.schema_ready());
    CHECK(t.row_count() == 10000000);
    CHECK(t.load_state() == LoadState::Done);
    CHECK(t.column_count() == 8);
    static const char* const names[8] = {"id", "uuid", "full_name", "email", "amount", "created_at", "status", "city"};
    for (uint32_t c = 0; c < 8; c++) {
        CHECK(eq(t.column(c).name, names[c]));
    }
    CHECK(t.column(0).kind == CellKind::Integer && t.column(0).align == ColumnAlign::Right);
    CHECK(t.column(4).kind == CellKind::Real && t.column(4).align == ColumnAlign::Right);
    CHECK(t.column(1).kind == CellKind::Text && t.column(1).align == ColumnAlign::Left);
    CHECK(t.column(0).width_chars == 9 && t.column(1).width_chars == 36 && t.column(7).width_chars == 14);

    CHECK(eq(t.cell(0, 0).text, "1"));
    CHECK(eq(t.cell(9999999, 0).text, "10000000"));
    CHECK(t.cell(0, 0).kind == CellKind::Integer);
    CHECK(t.cell(0, 4).kind == CellKind::Real);
    CHECK(t.cell(0, 3).kind == CellKind::Text);
    CHECK(t.cell(10000000, 0).text.len == 0);

    for (uint32_t r : {0u, 1u, 77u, 123456u, 9999999u}) {
        const StrView uuid = t.cell(r, 1).text;
        CHECK(uuid.len == 36 && uuid.ptr[8] == '-' && uuid.ptr[13] == '-' && uuid.ptr[18] == '-' &&
              uuid.ptr[23] == '-' && uuid.ptr[14] == '4');
        const StrView amount = t.cell(r, 4).text;
        CHECK(amount.len >= 4 && amount.ptr[amount.len - 3] == '.');
        const StrView when = t.cell(r, 5).text;
        CHECK(when.len == 19 && when.ptr[4] == '-' && when.ptr[7] == '-' && when.ptr[10] == ' ' &&
              when.ptr[13] == ':' && when.ptr[16] == ':');
        CHECK(std::memcmp(when.ptr, "20", 2) == 0);
        const StrView email = t.cell(r, 3).text;
        CHECK(std::memchr(email.ptr, '@', email.len) != nullptr);
    }
    const StrView first_date = t.cell(0, 5).text;
    CHECK(std::memcmp(first_date.ptr, "2015-01-01 00:00:", 17) == 0);

    char saved[8][128];
    uint32_t saved_len[8];
    for (uint32_t c = 0; c < 8; c++) {
        const StrView v = t.cell(123456, c).text;
        CHECK(v.len < sizeof saved[c]);
        std::memcpy(saved[c], v.ptr, v.len);
        saved_len[c] = v.len;
    }
    for (uint64_t p = 0; p < 1000; p++) {
        for (uint32_t c = 0; c < 8; c++) {
            (void)t.cell(p * 64 * 7 + 5, c);
        }
    }
    for (uint32_t c = 0; c < 8; c++) {
        CHECK(eq_bytes(t.cell(123456, c).text, saved[c], saved_len[c]));
    }

    bool non_ascii = false;
    for (uint64_t r = 0; r < 100; r++) {
        const StrView v = t.cell(r, 7).text;
        for (uint32_t i = 0; i < v.len; i++) {
            non_ascii = non_ascii || static_cast<uint8_t>(v.ptr[i]) >= 0x80;
        }
    }
    CHECK(non_ascii);

    for (uint64_t p = 0; p < 100000; p++) {
        (void)t.cell(p * 64, 0);
        (void)t.cell(p * 64 + 63, 7);
    }
    CHECK(t.resident_bytes() < size_t(4) << 20);
    std::printf("procedural resident after 100k pages: %zu bytes\n", t.resident_bytes());

    constexpr uint64_t kCalls = 1000000;
    uint64_t rng = 0x1234567;
    uint64_t sink = 0;
    const auto t0 = std::chrono::steady_clock::now();
    for (uint64_t i = 0; i < kCalls; i++) {
        rng = rng * 6364136223846793005ull + 1442695040888963407ull;
        const uint64_t row = (rng >> 33) % kBenchmarkRows;
        sink += t.cell(row, static_cast<uint32_t>(rng & 7)).text.len;
    }
    const auto t1 = std::chrono::steady_clock::now();
    const double ns = std::chrono::duration<double, std::nano>(t1 - t0).count() / static_cast<double>(kCalls);
    std::printf("procedural cell(): %.1f ns/cell (random, sink %llu)\n", ns, static_cast<unsigned long long>(sink));

    const uint32_t gen = t.generation();
    CHECK(t.init_procedural(1000));
    CHECK(t.generation() > gen);
    CHECK(t.row_count() == 1000);
    CHECK(eq(t.cell(999, 0).text, "1000"));
    CHECK(t.cell(1000, 0).text.len == 0);
    t.release();
    CHECK(t.mode() == StoreMode::Empty);
}

static bool put_text(TableStore& t, CellSlice* slot, const char* s, CellKind kind) {
    uint32_t off = 0;
    const size_t n = std::strlen(s);
    char* dst = t.alloc_bytes(static_cast<uint32_t>(n), &off);
    if (dst == nullptr) {
        return false;
    }
    std::memcpy(dst, s, n);
    *slot = make_cell(off, static_cast<uint32_t>(n), kind);
    return true;
}

static void test_materialized() {
    TableStore t;
    CHECK(!t.begin_materialized(kMaxColumns + 1));
    CHECK(t.begin_materialized(0));
    CHECK(t.append_row() == nullptr);
    t.publish_schema();
    t.finish(LoadState::Done, StrView{"", 0});
    CHECK(t.schema_ready() && t.column_count() == 0 && t.row_count() == 0);
    t.reset();

    const uint32_t gen = t.generation();
    CHECK(t.begin_materialized(3));
    CHECK(t.mode() == StoreMode::Materialized);
    CHECK(t.load_state() == LoadState::Loading);
    CHECK(!t.schema_ready());
    CHECK(t.set_column(0, StrView{"n", 1}, CellKind::Integer, 1));
    CHECK(t.set_column(1, StrView{"label", 5}, CellKind::Text, 500));
    CHECK(t.set_column(2, StrView{"ratio", 5}, CellKind::Real, 12));
    CHECK(!t.set_column(3, StrView{"x", 1}, CellKind::Text, 10));
    t.publish_schema();
    CHECK(t.schema_ready());
    CHECK(t.column_count() == 3);
    CHECK(eq(t.column(0).name, "n") && t.column(0).width_chars == kMinColumnChars);
    CHECK(t.column(0).align == ColumnAlign::Right);
    CHECK(t.column(1).width_chars == kMaxColumnChars && t.column(1).align == ColumnAlign::Left);
    CHECK(t.column(2).align == ColumnAlign::Right && t.column(2).width_chars == 12);

    for (int i = 0; i < 1000; i++) {
        CellSlice* row = t.append_row();
        CHECK(row != nullptr);
        if (row == nullptr) {
            break;
        }
        char num[16];
        rova_format_i64(i, num, sizeof num);
        CHECK(put_text(t, &row[0], num, CellKind::Integer));
        if (i % 3 == 0) {
            row[1] = make_cell(0, 0, CellKind::Null);
        } else {
            CHECK(put_text(t, &row[1], "Z\xC3\xBCrich", CellKind::Text));
        }
        CHECK(put_text(t, &row[2], "2.5", CellKind::Real));
        if (i == 999) {
            t.publish_rows();
        }
    }
    CHECK(t.rows_appended() == 1000);
    t.finish(LoadState::Truncated, StrView{"cut", 3});
    CHECK(t.row_count() == 1000);
    CHECK(t.load_state() == LoadState::Truncated);
    CHECK(eq(t.status_message(), "cut"));
    CHECK(eq(t.cell(7, 0).text, "7") && t.cell(7, 0).kind == CellKind::Integer);
    CHECK(eq(t.cell(999, 0).text, "999"));
    CHECK(t.cell(0, 1).kind == CellKind::Null && t.cell(0, 1).text.len == 0 && t.cell(0, 1).text.ptr == nullptr);
    CHECK(eq(t.cell(1, 1).text, "Z\xC3\xBCrich") && t.cell(1, 1).kind == CellKind::Text);
    CHECK(eq(t.cell(2, 2).text, "2.5") && t.cell(2, 2).kind == CellKind::Real);
    CHECK(t.cell(1000, 0).text.len == 0);
    CHECK(t.cell(0, 3).text.len == 0);
    CHECK(t.resident_bytes() > 0);

    const size_t before = t.resident_bytes();
    t.reset();
    CHECK(t.row_count() == 0);
    CHECK(!t.schema_ready());
    CHECK(t.generation() > gen);
    CHECK(t.mode() == StoreMode::Empty);
    CHECK(t.load_state() == LoadState::Idle);
    CHECK(t.column_count() == 0);
    CHECK(t.resident_bytes() < before);
    CHECK(t.resident_bytes() == 0);

    CHECK(t.begin_materialized(1));
    CellSlice* row = t.append_row();
    CHECK(row != nullptr && put_text(t, &row[0], "again", CellKind::Text));
    t.publish_rows();
    CHECK(eq(t.cell(0, 0).text, "again"));
    t.release();
}

static bool wait_done(SqliteSource& src) {
    for (int i = 0; i < 1000; i++) {
        if (!src.loading()) {
            return true;
        }
        usleep(10000);
    }
    return false;
}

static void exec_ok(sqlite3* db, const char* sql) {
    char* err = nullptr;
    const int rc = sqlite3_exec(db, sql, nullptr, nullptr, &err);
    CHECK(rc == SQLITE_OK);
    if (err != nullptr) {
        std::fprintf(stderr, "sqlite: %s\n", err);
        sqlite3_free(err);
    }
}

static void test_sqlite() {
    const char* tmp = std::getenv("TMPDIR");
    if (tmp == nullptr || *tmp == '\0') {
        tmp = "/tmp";
    }
    char db_path[1024];
    char txt_path[1024];
    std::snprintf(db_path, sizeof db_path, "%s/rova_core_test_%d.db", tmp, static_cast<int>(getpid()));
    std::snprintf(txt_path, sizeof txt_path, "%s/rova_core_test_%d.txt", tmp, static_cast<int>(getpid()));
    unlink(db_path);

    sqlite3* db = nullptr;
    CHECK(sqlite3_open(db_path, &db) == SQLITE_OK);
    exec_ok(db, "CREATE TABLE people(id INTEGER PRIMARY KEY, name TEXT, score REAL, avatar BLOB, note TEXT)");
    {
        char long_text[256];
        std::memset(long_text, 'x', 250);
        long_text[250] = '\0';
        sqlite3_stmt* st = nullptr;
        CHECK(sqlite3_prepare_v2(db, "INSERT INTO people VALUES(?1,?2,?3,?4,?5)", -1, &st, nullptr) == SQLITE_OK);
        const unsigned char blob[3] = {0x00, 0xFF, 0x10};
        sqlite3_bind_int(st, 1, 1);
        sqlite3_bind_text(st, 2, "Z\xC3\xBCrich", -1, SQLITE_STATIC);
        sqlite3_bind_double(st, 3, 2.5);
        sqlite3_bind_blob(st, 4, blob, 3, SQLITE_STATIC);
        sqlite3_bind_text(st, 5, long_text, -1, SQLITE_STATIC);
        CHECK(sqlite3_step(st) == SQLITE_DONE);
        sqlite3_reset(st);
        sqlite3_clear_bindings(st);
        sqlite3_bind_int(st, 1, 2);
        sqlite3_bind_text(st, 2, "\xE6\x9D\xB1\xE4\xBA\xAC\xE3\x82\xBF\xE3\x83\xAF\xE3\x83\xBC", -1, SQLITE_STATIC);
        CHECK(sqlite3_step(st) == SQLITE_DONE);
        sqlite3_reset(st);
        sqlite3_clear_bindings(st);
        sqlite3_bind_int(st, 1, 3);
        CHECK(sqlite3_step(st) == SQLITE_DONE);
        sqlite3_finalize(st);
    }
    exec_ok(db, "CREATE TABLE big(n INTEGER, s TEXT)");
    exec_ok(db, "BEGIN");
    exec_ok(db,
            "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM c WHERE x < 200000) "
            "INSERT INTO big SELECT x, 'row-' || x FROM c");
    exec_ok(db, "COMMIT");
    exec_ok(db, "CREATE VIEW v_people AS SELECT id, name FROM people");
    sqlite3_close(db);

    SqliteSource src;
    TableStore store;
    CHECK(src.open(db_path));
    CHECK(src.is_open());
    CHECK(src.table_count() == 3);
    CHECK(eq(src.table_name(0), "big") && eq(src.table_name(1), "people") && eq(src.table_name(2), "v_people"));
    CHECK(src.find_table(StrView{"people", 6}) == 1);
    CHECK(src.find_table(StrView{"nope", 4}) == -1);
    CHECK(src.file_name().len > 0 && std::strncmp(src.file_name().ptr, "rova_core_test_", 15) == 0);
    CHECK(src.path().len == std::strlen(db_path));

    CHECK(src.load_table_async(1, &store));
    CHECK(wait_done(src));
    CHECK(store.load_state() == LoadState::Done);
    CHECK(store.schema_ready() && store.row_count() == 3 && store.column_count() == 5);
    CHECK(eq(store.column(0).name, "id") && eq(store.column(3).name, "avatar"));
    for (uint32_t c = 0; c < 5; c++) {
        CHECK(store.column(c).width_chars >= 4 && store.column(c).width_chars <= 60);
    }
    CHECK(store.column(0).kind == CellKind::Integer && store.column(2).kind == CellKind::Real);
    CHECK(store.column(3).kind == CellKind::Blob && store.column(1).kind == CellKind::Text);
    CHECK(store.column(4).width_chars == 60);
    CHECK(eq(store.cell(0, 0).text, "1") && store.cell(0, 0).kind == CellKind::Integer);
    CHECK(eq(store.cell(0, 1).text, "Z\xC3\xBCrich"));
    CHECK(eq(store.cell(0, 2).text, "2.5") && store.cell(0, 2).kind == CellKind::Real);
    const unsigned char blob[3] = {0x00, 0xFF, 0x10};
    CHECK(eq_bytes(store.cell(0, 3).text, blob, 3) && store.cell(0, 3).kind == CellKind::Blob);
    CHECK(store.cell(0, 4).text.len == 250);
    CHECK(eq(store.cell(1, 1).text, "\xE6\x9D\xB1\xE4\xBA\xAC\xE3\x82\xBF\xE3\x83\xAF\xE3\x83\xBC"));
    CHECK(store.cell(1, 2).kind == CellKind::Null && store.cell(1, 3).kind == CellKind::Null);
    CHECK(store.cell(2, 1).kind == CellKind::Null && store.cell(2, 4).kind == CellKind::Null);
    CHECK(eq(store.cell(2, 0).text, "3"));

    CHECK(src.load_table_async(2, &store));
    CHECK(wait_done(src));
    CHECK(store.load_state() == LoadState::Done && store.row_count() == 3 && store.column_count() == 2);

    CHECK(src.load_table_async(0, &store));
    src.cancel_and_wait();
    CHECK(!src.loading());
    CHECK(store.load_state() == LoadState::Cancelled || store.load_state() == LoadState::Done);

    CHECK(src.load_table_async(0, &store));
    CHECK(wait_done(src));
    CHECK(store.load_state() == LoadState::Done);
    CHECK(store.row_count() == 200000 && store.column_count() == 2);
    CHECK(eq(store.cell(0, 0).text, "1") && eq(store.cell(0, 1).text, "row-1"));
    CHECK(eq(store.cell(199999, 0).text, "200000") && eq(store.cell(199999, 1).text, "row-200000"));
    CHECK(store.column(1).width_chars >= 4 && store.column(1).width_chars <= 60);

    const char* empty_sql = "SELECT 1 AS one WHERE 0";
    CHECK(src.load_sql_async(StrView{empty_sql, static_cast<uint32_t>(std::strlen(empty_sql))}, &store));
    CHECK(wait_done(src));
    CHECK(store.load_state() == LoadState::Done);
    CHECK(store.schema_ready() && store.row_count() == 0 && store.column_count() == 1);
    CHECK(eq(store.column(0).name, "one"));

    const char* bad_sql = "SELEC nonsense";
    CHECK(src.load_sql_async(StrView{bad_sql, static_cast<uint32_t>(std::strlen(bad_sql))}, &store));
    CHECK(wait_done(src));
    CHECK(store.load_state() == LoadState::Failed);
    CHECK(store.status_message().len > 0);

    CHECK(!src.load_table_async(99, &store));

    src.close();
    CHECK(!src.is_open() && src.table_count() == 0);

    FILE* f = std::fopen(txt_path, "w");
    CHECK(f != nullptr);
    if (f != nullptr) {
        for (int i = 0; i < 200; i++) {
            std::fputs("this is plain text, not a sqlite database\n", f);
        }
        std::fclose(f);
    }
    SqliteSource bad;
    CHECK(!bad.open(txt_path));
    CHECK(!bad.is_open());
    CHECK(bad.error().len > 0);
    CHECK(!bad.open("/nonexistent/dir/none.db"));
    CHECK(bad.error().len > 0);

    store.release();
    unlink(db_path);
    unlink(txt_path);
}

// Only the reserved sqlite_ prefix is internal; an underscore in LIKE would also match names such as sqlite3_logs.
static void test_sqlite_internal_tables() {
    const char* tmp = std::getenv("TMPDIR");
    if (tmp == nullptr || *tmp == '\0') {
        tmp = "/tmp";
    }
    char db_path[1024];
    std::snprintf(db_path, sizeof db_path, "%s/rova_core_names_%d.db", tmp, static_cast<int>(getpid()));
    unlink(db_path);
    sqlite3* db = nullptr;
    CHECK(sqlite3_open(db_path, &db) == SQLITE_OK);
    exec_ok(db, "CREATE TABLE sqlite3_logs(id INTEGER PRIMARY KEY AUTOINCREMENT, line TEXT)");
    exec_ok(db, "INSERT INTO sqlite3_logs(line) VALUES ('started')");
    exec_ok(db, "CREATE TABLE sqliteXnotes(id INTEGER)");
    exec_ok(db, "ANALYZE");
    sqlite3_close(db);

    SqliteSource src;
    CHECK(src.open(db_path));
    CHECK(src.table_count() == 2);
    CHECK(src.find_table(StrView{"sqlite3_logs", 12}) >= 0);
    CHECK(src.find_table(StrView{"sqliteXnotes", 12}) >= 0);
    CHECK(src.find_table(StrView{"sqlite_sequence", 15}) == -1);
    CHECK(src.find_table(StrView{"sqlite_stat1", 12}) == -1);
    src.close();
    unlink(db_path);
}

// Runs one statement on a kept session and waits for it.
template <class Session>
static bool session_run(Session& s, const char* sql, TableStore* store, int max_ms = 10000) {
    if (!s.run_async(StrView{sql, static_cast<uint32_t>(std::strlen(sql))}, store)) {
        return false;
    }
    for (int i = 0; i < max_ms && s.running(); i++) {
        usleep(1000);
    }
    return !s.running();
}

template <class Session>
static double session_cancel_ms(Session& s, int max_ms) {
    const auto t0 = std::chrono::steady_clock::now();
    s.cancel();
    for (int i = 0; i < max_ms && s.running(); i++) {
        usleep(1000);
    }
    return std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
}

static void test_sqlite_session() {
    const char* tmp = std::getenv("TMPDIR");
    if (tmp == nullptr || *tmp == '\0') {
        tmp = "/tmp";
    }
    char db_path[1024];
    std::snprintf(db_path, sizeof db_path, "%s/rova_session_test_%d.db", tmp, static_cast<int>(getpid()));
    unlink(db_path);
    sqlite3* other = nullptr;
    CHECK(sqlite3_open(db_path, &other) == SQLITE_OK);
    exec_ok(other, "CREATE TABLE items(id INTEGER PRIMARY KEY, name TEXT)");
    exec_ok(other, "INSERT INTO items VALUES (1, 'one'), (2, 'two')");
    auto other_count = [&] {
        sqlite3_stmt* st = nullptr;
        int n = -1;
        if (sqlite3_prepare_v2(other, "SELECT count(*) FROM items", -1, &st, nullptr) == SQLITE_OK &&
            sqlite3_step(st) == SQLITE_ROW) {
            n = sqlite3_column_int(st, 0);
        }
        sqlite3_finalize(st);
        return n;
    };

    SqliteSession s;
    TableStore store;
    CHECK((!s.run_async(StrView{"SELECT 1", 8}, &store) && !s.is_open()));
    CHECK(s.open(db_path) && s.is_open());

    CHECK(session_run(s, "CREATE TEMP TABLE scratch(x)", &store));
    CHECK(store.load_state() == LoadState::Done && s.summary().tx == TxState::Idle);
    CHECK(std::strcmp(s.summary().tag, "CREATE") == 0 && s.summary().affected_rows == -1);
    CHECK(session_run(s, "-- two rows\nINSERT INTO scratch VALUES (1), (2)", &store));
    CHECK(s.summary().affected_rows == 2 && std::strcmp(s.summary().tag, "INSERT") == 0);
    CHECK(session_run(s, "SELECT count(*) FROM scratch", &store));
    CHECK(store.row_count() == 1 && eq(store.cell(0, 0).text, "2") && s.summary().affected_rows == -1);

    CHECK(session_run(s, "BEGIN", &store) && s.summary().tx == TxState::Open);
    CHECK(session_run(s, "INSERT INTO items VALUES (3, 'three')", &store) && s.summary().affected_rows == 1);
    CHECK(other_count() == 2);
    CHECK(session_run(s, "SELECT count(*) FROM items", &store) && eq(store.cell(0, 0).text, "3"));
    CHECK(s.summary().tx == TxState::Open);
    CHECK(session_run(s, "ROLLBACK", &store) && s.summary().tx == TxState::Idle);
    CHECK(other_count() == 2);
    CHECK(session_run(s, "BEGIN", &store));
    CHECK(session_run(s, "INSERT INTO items VALUES (3, 'three')", &store));
    CHECK(session_run(s, "COMMIT", &store) && s.summary().tx == TxState::Idle);
    CHECK(other_count() == 3);
    CHECK(session_run(s, "UPDATE items SET name = name", &store) && s.summary().affected_rows == 3);
    CHECK(session_run(s, "SELECT 1", &store) && s.summary().affected_rows == -1);

    CHECK(session_run(s, "SELEC 1", &store) && store.load_state() == LoadState::Failed);
    CHECK(eq(store.status_message(), "near \"SELEC\": syntax error"));
    CHECK(session_run(s, "-- nothing", &store) && store.load_state() == LoadState::Failed);

    static constexpr char kEndless[] =
        "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c) SELECT count(*) FROM c";
    CHECK((s.run_async(StrView{kEndless, sizeof kEndless - 1}, &store)));
    CHECK((!s.run_async(StrView{"SELECT 1", 8}, &store) && eq(s.error(), "A query is running")));
    usleep(100000);
    CHECK(session_cancel_ms(s, 2000) < 500);
    CHECK(store.load_state() == LoadState::Cancelled);
    CHECK(session_run(s, "SELECT 7", &store) && eq(store.cell(0, 0).text, "7"));

    // Phase 0: interrupting a write ends the whole transaction, not just the statement.
    CHECK(session_run(s, "BEGIN", &store));
    CHECK(session_run(s, "INSERT INTO items VALUES (4, 'four')", &store));
    static constexpr char kEndlessWrite[] =
        "INSERT INTO scratch WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c) SELECT x FROM c";
    CHECK((s.run_async(StrView{kEndlessWrite, sizeof kEndlessWrite - 1}, &store)));
    usleep(100000);
    CHECK(session_cancel_ms(s, 2000) < 500);
    CHECK(store.load_state() == LoadState::Cancelled && s.summary().tx == TxState::Idle);
    CHECK(session_run(s, "SELECT count(*) FROM items", &store) && eq(store.cell(0, 0).text, "3"));

    exec_ok(other, "BEGIN IMMEDIATE");
    static constexpr char kInsert[] = "INSERT INTO items VALUES (5, 'five')";
    CHECK((s.run_async(StrView{kInsert, sizeof kInsert - 1}, &store)));
    usleep(100000);
    CHECK(s.running());
    CHECK(session_cancel_ms(s, 2000) < 500);
    CHECK(store.load_state() == LoadState::Cancelled);
    exec_ok(other, "ROLLBACK");
    CHECK(session_run(s, kInsert, &store) && s.summary().affected_rows == 1);

    char long_sql[20000];
    std::memcpy(long_sql, "SELECT '", 8);
    std::memset(long_sql + 8, 'y', 19000);
    std::memcpy(long_sql + 19008, "' AS y", 7);
    CHECK(session_run(s, long_sql, &store) && store.cell(0, 0).text.len == 19000);

    CHECK((s.run_async(StrView{kEndless, sizeof kEndless - 1}, &store)));
    usleep(50000);
    const auto t0 = std::chrono::steady_clock::now();
    s.close();
    const double close_ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
    CHECK(close_ms < 500);
    CHECK(!s.is_open() && !s.running());

    CHECK(s.open("/nonexistent/rova.db"));
    CHECK(session_run(s, "SELECT 1", &store) && store.load_state() == LoadState::Failed);
    CHECK(s.summary().tx == TxState::Unknown);
    s.close();
    sqlite3_close(other);
    unlink(db_path);
}

template <class Source>
static double cancel_ms_of(Source& source) {
    const auto t0 = std::chrono::steady_clock::now();
    source.cancel_and_wait();
    return std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
}

template <class Source>
static bool wait_done(Source& source, int max_ms) {
    for (int i = 0; i < max_ms && source.loading(); i++) {
        usleep(1000);
    }
    return !source.loading();
}

static double cancel_ms(PgSource& pg) {
    const auto t0 = std::chrono::steady_clock::now();
    pg.cancel_and_wait();
    return std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
}

static void test_pg_session() {
    const bool available = PgSession::available();
    const char* conninfo = std::getenv("ROVA_TEST_PG_CONNINFO");
    if (!available || conninfo == nullptr || *conninfo == '\0') {
        std::printf("pg session: skipped (available=%d)\n", available ? 1 : 0);
        return;
    }
    char table[64];
    std::snprintf(table, sizeof table, "rova_session_test_%d", static_cast<int>(getpid()));
    char sql[512];
    PgSession s;
    PgSession other;
    TableStore store;
    TableStore other_store;
    CHECK(s.open(conninfo) && other.open(conninfo));
    auto run = [&](PgSession& session, TableStore* dst, const char* format) {
        std::snprintf(sql, sizeof sql, format, table);
        return session_run(session, sql, dst);
    };

    CHECK(run(s, &store, "DROP TABLE IF EXISTS %s"));
    CHECK(run(s, &store, "CREATE TABLE %s (id int PRIMARY KEY, name text)"));
    CHECK(store.load_state() == LoadState::Done && std::strcmp(s.summary().tag, "CREATE") == 0);
    CHECK(s.summary().tx == TxState::Idle && s.summary().affected_rows == -1);
    CHECK(run(s, &store, "INSERT INTO %s VALUES (1, 'one'), (2, 'two')"));
    CHECK(s.summary().affected_rows == 2 && std::strcmp(s.summary().tag, "INSERT") == 0);
    CHECK(session_run(s, "CREATE TEMP TABLE scratch AS SELECT 41 + 1 AS x", &store));
    CHECK(session_run(s, "SELECT x FROM scratch", &store) && eq(store.cell(0, 0).text, "42"));
    CHECK(std::strcmp(s.summary().tag, "SELECT") == 0 && s.summary().affected_rows == -1);

    CHECK(session_run(s, "BEGIN", &store) && s.summary().tx == TxState::Open);
    CHECK(run(s, &store, "INSERT INTO %s VALUES (3, 'three')") && s.summary().affected_rows == 1);
    CHECK(run(other, &other_store, "SELECT count(*) FROM %s") && eq(other_store.cell(0, 0).text, "2"));
    CHECK(run(s, &store, "SELECT count(*) FROM %s") && eq(store.cell(0, 0).text, "3"));
    CHECK(session_run(s, "ROLLBACK", &store) && s.summary().tx == TxState::Idle);
    CHECK(std::strcmp(s.summary().tag, "ROLLBACK") == 0);
    CHECK(run(s, &store, "UPDATE %s SET name = name") && s.summary().affected_rows == 2);

    CHECK(session_run(s, "BEGIN", &store));
    CHECK(session_run(s, "SELECT 1 / 0", &store) && store.load_state() == LoadState::Failed);
    CHECK(s.summary().tx == TxState::Failed);
    CHECK(session_run(s, "COMMIT", &store) && s.summary().tx == TxState::Idle);
    CHECK(std::strcmp(s.summary().tag, "ROLLBACK") == 0);

    static constexpr char kSleep[] = "SELECT pg_sleep(5)";
    CHECK(session_run(s, "BEGIN", &store));
    CHECK(run(s, &store, "INSERT INTO %s VALUES (4, 'four')"));
    CHECK((s.run_async(StrView{kSleep, sizeof kSleep - 1}, &store)));
    CHECK((!s.run_async(StrView{kSleep, sizeof kSleep - 1}, &store) && eq(s.error(), "A query is running")));
    usleep(200000);
    const double in_tx_ms = session_cancel_ms(s, 3000);
    std::printf("pg session: cancel inside a transaction took %.1f ms\n", in_tx_ms);
    CHECK(in_tx_ms < 1000);
    CHECK(store.load_state() == LoadState::Cancelled && s.summary().tx == TxState::Failed);
    CHECK(session_run(s, "ROLLBACK", &store) && s.summary().tx == TxState::Idle);
    CHECK(run(s, &store, "SELECT count(*) FROM %s") && eq(store.cell(0, 0).text, "2"));
    CHECK((s.run_async(StrView{kSleep, sizeof kSleep - 1}, &store)));
    usleep(200000);
    CHECK(session_cancel_ms(s, 3000) < 1000);
    CHECK(store.load_state() == LoadState::Cancelled && s.summary().tx == TxState::Idle);
    CHECK(session_run(s, "SELECT x FROM scratch", &store) && eq(store.cell(0, 0).text, "42"));

    char long_sql[20000];
    std::memcpy(long_sql, "SELECT '", 8);
    std::memset(long_sql + 8, 'y', 19000);
    std::memcpy(long_sql + 19008, "' AS y", 7);
    CHECK(session_run(s, long_sql, &store) && store.cell(0, 0).text.len == 19000);

    CHECK(session_run(s, "SELECT pg_backend_pid()", &store) && store.row_count() == 1);
    char pid[32] = {};
    std::memcpy(pid, store.cell(0, 0).text.ptr, store.cell(0, 0).text.len < 31 ? store.cell(0, 0).text.len : 31);
    CHECK(session_run(s, "BEGIN", &store) && s.summary().tx == TxState::Open);
    std::snprintf(sql, sizeof sql, "SELECT pg_terminate_backend(%s)", pid);
    CHECK(session_run(other, sql, &other_store) && eq(other_store.cell(0, 0).text, "t"));
    usleep(100000);
    CHECK(session_run(s, "SELECT 1", &store) && store.load_state() == LoadState::Failed);
    CHECK(s.summary().connection_lost && s.summary().tx == TxState::Unknown);
    CHECK(session_run(s, "SELECT 2", &store) && eq(store.cell(0, 0).text, "2"));
    CHECK(!s.summary().connection_lost && s.summary().tx == TxState::Idle);
    CHECK(session_run(s, "SELECT count(*) FROM pg_tables WHERE tablename = 'scratch'", &store));
    CHECK(eq(store.cell(0, 0).text, "0"));

    CHECK((s.run_async(StrView{kSleep, sizeof kSleep - 1}, &store)));
    usleep(200000);
    const auto t0 = std::chrono::steady_clock::now();
    s.close();
    const double close_ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
    std::printf("pg session: close while running took %.1f ms\n", close_ms);
    CHECK(close_ms < 1000 && !s.is_open());

    CHECK(run(other, &other_store, "DROP TABLE %s"));
    other.close();
}

// A listening socket that never answers keeps the client inside the connection handshake.
static void test_pg_cancel_during_connect() {
    if (!PgSource::available()) {
        std::printf("pg connect cancel: skipped\n");
        return;
    }
    const char* tmp = std::getenv("TMPDIR");
    if (tmp == nullptr || *tmp == '\0' || std::strlen(tmp) > 60) {
        tmp = "/tmp";
    }
    char dir[256];
    std::snprintf(dir, sizeof dir, "%s/rova_pg_%d", tmp, static_cast<int>(getpid()));
    mkdir(dir, 0700);
    const int port = 50000 + static_cast<int>(getpid() % 10000);
    sockaddr_un addr = {};
    addr.sun_family = AF_UNIX;
    const int path_len = std::snprintf(addr.sun_path, sizeof addr.sun_path, "%s/.s.PGSQL.%d", dir, port);
    CHECK(path_len > 0 && static_cast<size_t>(path_len) < sizeof addr.sun_path);
    unlink(addr.sun_path);
    const int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    CHECK(fd >= 0);
    CHECK(bind(fd, reinterpret_cast<const sockaddr*>(&addr), sizeof addr) == 0);
    CHECK(listen(fd, 8) == 0);

    char conninfo[512];
    std::snprintf(conninfo, sizeof conninfo, "host=%s port=%d user=rova dbname=rova", dir, port);
    const char* sql = "SELECT 1";
    PgSource pg;
    TableStore store;
    CHECK(pg.query_async(conninfo, StrView{sql, static_cast<uint32_t>(std::strlen(sql))}, &store));
    usleep(200000);
    CHECK(pg.loading());
    const double ms = cancel_ms(pg);
    CHECK(ms < 500);
    CHECK(!pg.loading());
    CHECK(store.load_state() == LoadState::Cancelled);
    std::printf("pg: cancel during connect took %.1f ms\n", ms);

    close(fd);
    unlink(addr.sun_path);
    rmdir(dir);
    store.release();
}

static void test_pg() {
    const bool available = PgSource::available();
    const char* conninfo = std::getenv("ROVA_TEST_PG_CONNINFO");
    if (!available || conninfo == nullptr || *conninfo == '\0') {
        std::printf("pg: skipped (available=%d)\n", available ? 1 : 0);
        return;
    }
    PgSource pg;
    TableStore store;
    const char* sql = "SELECT g, md5(g::text) FROM generate_series(1,100000) g";
    CHECK(pg.query_async(conninfo, StrView{sql, static_cast<uint32_t>(std::strlen(sql))}, &store));
    for (int i = 0; i < 3000 && pg.loading(); i++) {
        usleep(10000);
    }
    CHECK(!pg.loading());
    CHECK(store.load_state() == LoadState::Done);
    CHECK(store.row_count() == 100000 && store.column_count() == 2);
    CHECK(store.column(0).kind == CellKind::Integer);
    CHECK(eq(store.cell(0, 0).text, "1") && eq(store.cell(99999, 0).text, "100000"));
    CHECK(store.cell(5, 1).text.len == 32);
    pg.cancel_and_wait();
    std::printf("pg: streamed 100000 rows\n");

    const char* lead_sql = "SET search_path TO public; SELECT 1 AS one";
    CHECK(pg.query_async(conninfo, StrView{lead_sql, static_cast<uint32_t>(std::strlen(lead_sql))}, &store));
    CHECK(wait_done(pg, 30000));
    CHECK(store.load_state() == LoadState::Done && store.row_count() == 1 && eq(store.cell(0, 0).text, "1"));
    const char* command_sql = "SET search_path TO public";
    CHECK(pg.query_async(conninfo, StrView{command_sql, static_cast<uint32_t>(std::strlen(command_sql))}, &store));
    CHECK(wait_done(pg, 30000));
    CHECK(store.load_state() == LoadState::Done && store.row_count() == 0 && store.column_count() == 0);

    const char* sleep_sql = "SELECT pg_sleep(30)";
    const useconds_t delays[] = {0, 1000, 5000, 20000, 300000};
    for (useconds_t delay : delays) {
        CHECK(pg.query_async(conninfo, StrView{sleep_sql, static_cast<uint32_t>(std::strlen(sleep_sql))}, &store));
        usleep(delay);
        const double ms = cancel_ms(pg);
        CHECK(ms < 1500);
        CHECK(!pg.loading());
        CHECK(store.load_state() == LoadState::Cancelled);
        std::printf("pg: cancel after %u us took %.1f ms\n", static_cast<unsigned>(delay), ms);
    }
    store.release();
}

static bool cstr_eq(const char* a, const char* b) {
    return (a == nullptr || b == nullptr) ? a == b : std::strcmp(a, b) == 0;
}

static void test_mysql_url() {
    char buf[512];
    MysqlUrl u;
    const char* why = nullptr;
    auto parse = [&](const char* url) {
        return parse_mysql_url(StrView{url, static_cast<uint32_t>(std::strlen(url))}, buf, sizeof buf, &u, &why);
    };

    CHECK(parse("mysql://rova:p%40ss%3Aw%2Frd%25x@db.example:3407/shop"));
    CHECK(cstr_eq(u.user, "rova") && cstr_eq(u.password, "p@ss:w/rd%x") && cstr_eq(u.host, "db.example"));
    CHECK(u.port == 3407 && cstr_eq(u.database, "shop") && u.socket == nullptr && u.ssl_mode == MysqlSslMode::Default);

    CHECK(parse("mysql://rova:p@ss:w@127.0.0.1/x"));
    CHECK(cstr_eq(u.user, "rova") && cstr_eq(u.password, "p@ss:w") && cstr_eq(u.host, "127.0.0.1") && u.port == 0);

    CHECK(parse("MySQL://u@[::1]:3306/d?ssl-mode=VERIFY-IDENTITY#frag"));
    CHECK(cstr_eq(u.host, "::1") && u.port == 3306 && cstr_eq(u.database, "d"));
    CHECK(u.ssl_mode == MysqlSslMode::VerifyIdentity && u.password == nullptr);

    CHECK(parse("mariadb://root@localhost/db?serverVersion=8.0&socket=%2Ftmp%2Fmy.sock&sslmode=disabled"));
    CHECK(cstr_eq(u.host, "localhost") && cstr_eq(u.socket, "/tmp/my.sock") && u.ssl_mode == MysqlSslMode::Disabled);

    CHECK(parse("mysql://root@%2Ftmp%2Fmy.sock/db"));
    CHECK(cstr_eq(u.host, "localhost") && cstr_eq(u.socket, "/tmp/my.sock") && cstr_eq(u.database, "db"));

    CHECK(parse("  mysql://localhost\n"));
    CHECK(u.user == nullptr && u.password == nullptr && u.database == nullptr && cstr_eq(u.host, "localhost"));
    CHECK(parse("mysql://"));
    CHECK(cstr_eq(u.host, "localhost") && u.port == 0);
    CHECK(parse("mysql://:secret@h"));
    CHECK(u.user == nullptr && cstr_eq(u.password, "secret"));

    const char* bad[] = {
        "postgres://u:secret@h/db", "mysql://u:secret@h:99999/db", "mysql://u:secret@h:/db", "mysql://u:secret@h:12a",
        "mysql://u:%zzsecret@h",   "mysql://u:secret%00@h",       "mysql://u:secret@[::1",  "mysql://h/?ssl-mode=bogus",
        "mysql://u:secret@h:0",
    };
    for (const char* url : bad) {
        why = nullptr;
        CHECK(!parse(url));
        CHECK(why != nullptr && std::strstr(why, "secret") == nullptr);
    }
    char tiny[8];
    const char* long_url = "mysql://someone:password@host/database";
    CHECK(!parse_mysql_url(StrView{long_url, static_cast<uint32_t>(std::strlen(long_url))}, tiny, sizeof tiny, &u, &why));
    CHECK(why != nullptr && std::strcmp(why, "too long") == 0);
}

static StrView sv(const char* s) { return StrView{s, static_cast<uint32_t>(std::strlen(s))}; }

static void test_connection_url() {
    char out[1024];
    const char* nasty = "p@:/?#%& 'x\\ \xC3\xA9";

    ServerLogin pg = {sv("db.example"), sv("rova"), sv("it's\\x"), sv("shop"), sv(""), sv("verify-full"), 5433};
    CHECK(format_pg_conninfo(pg, out, sizeof out));
    CHECK(std::strcmp(out, "host='db.example' port='5433' user='rova' password='it\\'s\\\\x' dbname='shop' "
                           "sslmode='verify-full' fallback_application_name='Rova'") == 0);
    ServerLogin pg_empty = {};
    CHECK(format_pg_conninfo(pg_empty, out, sizeof out));
    CHECK(std::strcmp(out, "fallback_application_name='Rova'") == 0);
    ServerLogin pg_socket = {sv("/tmp/pg dir"), sv(""), sv(""), sv(""), sv("/ignored"), sv(""), 0};
    CHECK(format_pg_conninfo(pg_socket, out, sizeof out));
    CHECK(std::strcmp(out, "host='/tmp/pg dir' fallback_application_name='Rova'") == 0);

    char buf[1024];
    MysqlUrl u;
    const char* why = nullptr;
    auto round_trip = [&](const ServerLogin& login) {
        return format_mysql_url(login, out, sizeof out) && parse_mysql_url(sv(out), buf, sizeof buf, &u, &why);
    };
    ServerLogin my = {sv("db.example"), sv(nasty), sv(nasty), sv("my/db?#"), sv("/tmp/my sock?.sock"), sv("verify_ca"), 3307};
    CHECK(round_trip(my));
    CHECK(std::strstr(out, "@db.example:3307/") != nullptr);
    CHECK(cstr_eq(u.user, nasty) && cstr_eq(u.password, nasty) && cstr_eq(u.host, "db.example") && u.port == 3307);
    CHECK(cstr_eq(u.database, "my/db?#") && cstr_eq(u.socket, "/tmp/my sock?.sock") && u.ssl_mode == MysqlSslMode::VerifyCa);

    ServerLogin v6 = {sv("fe80::1%en0"), sv(""), sv(""), sv(""), sv(""), sv(""), 3306};
    CHECK(round_trip(v6));
    CHECK(std::strcmp(out, "mysql://[fe80::1%25en0]:3306") == 0);
    CHECK(cstr_eq(u.host, "fe80::1%en0") && u.port == 3306 && u.user == nullptr);

    ServerLogin password_only = {sv(""), sv(""), sv("secret"), sv(""), sv(""), sv(""), 0};
    CHECK(round_trip(password_only));
    CHECK(u.user == nullptr && cstr_eq(u.password, "secret") && cstr_eq(u.host, "localhost") && u.port == 0);

    ServerLogin socket_host = {sv("/tmp/my.sock"), sv("root"), sv(""), sv(""), sv(""), sv(""), 0};
    CHECK(round_trip(socket_host));
    CHECK(cstr_eq(u.socket, "/tmp/my.sock") && cstr_eq(u.host, "localhost") && cstr_eq(u.user, "root"));

    ServerLogin my_empty = {};
    CHECK(round_trip(my_empty));
    CHECK(std::strcmp(out, "mysql://") == 0 && cstr_eq(u.host, "localhost"));

    const char nul_password[] = {'a', '\0', 'b'};
    ServerLogin with_nul = {sv("h"), sv("u"), StrView{nul_password, 3}, sv(""), sv(""), sv(""), 0};
    out[0] = 'x';
    CHECK(!format_mysql_url(with_nul, out, sizeof out) && out[0] == '\0');
    CHECK(!format_pg_conninfo(with_nul, out, sizeof out) && out[0] == '\0');
    ServerLogin bad_port = {sv("h"), sv(""), sv(""), sv(""), sv(""), sv(""), 65536};
    CHECK(!format_mysql_url(bad_port, out, sizeof out) && !format_pg_conninfo(bad_port, out, sizeof out));
    char tiny[24];
    CHECK(!format_mysql_url(my, tiny, sizeof tiny) && tiny[0] == '\0');
    CHECK(!format_pg_conninfo(pg, tiny, sizeof tiny) && tiny[0] == '\0');
    CHECK(!format_pg_conninfo(pg, tiny, 0));
}

static bool run_mysql(MysqlSource& my, const char* url, const char* sql, TableStore* store) {
    return my.query_async(url, StrView{sql, static_cast<uint32_t>(std::strlen(sql))}, store) && wait_done(my, 30000);
}

// A TCP listener on 127.0.0.1 only that never greets keeps the client inside the handshake.
static int silent_ipv4_listener(int* port) {
    const int fd = socket(AF_INET, SOCK_STREAM, 0);
    sockaddr_in addr = {};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    CHECK(bind(fd, reinterpret_cast<const sockaddr*>(&addr), sizeof addr) == 0);
    CHECK(listen(fd, 8) == 0);
    socklen_t addr_len = sizeof addr;
    CHECK(getsockname(fd, reinterpret_cast<sockaddr*>(&addr), &addr_len) == 0);
    *port = ntohs(addr.sin_port);
    return fd;
}

static void test_mysql_cancel_during_connect() {
    if (!MysqlSource::available()) {
        std::printf("mysql connect cancel: skipped\n");
        return;
    }
    const char* sql = "SELECT 1";
    MysqlSource my;
    TableStore store;
    const char* hosts[] = {"127.0.0.1", "localhost"};
    for (const char* host : hosts) {
        int port = 0;
        const int fd = silent_ipv4_listener(&port);
        char url[128];
        std::snprintf(url, sizeof url, "mysql://root@%s:%d/rova", host, port);
        CHECK(my.query_async(url, StrView{sql, static_cast<uint32_t>(std::strlen(sql))}, &store));
        // localhost with a port must still be TCP, and reach the IPv4 listener when ::1 refuses.
        pollfd pending = {fd, POLLIN, 0};
        CHECK(poll(&pending, 1, 2000) == 1);
        usleep(100000);
        CHECK(my.loading());
        const double ms = cancel_ms_of(my);
        CHECK(ms < 500);
        CHECK(!my.loading());
        CHECK(store.load_state() == LoadState::Cancelled);
        std::printf("mysql: cancel during connect to %s took %.1f ms\n", host, ms);
        close(fd);
    }

    CHECK(!my.query_async("http://example/db", StrView{sql, 8}, &store));
    CHECK(std::strstr(my.error().ptr, "Invalid MySQL URL") != nullptr);
    store.release();
}

static const char* kDigits = "(SELECT 0 n UNION ALL SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3 UNION ALL SELECT 4 "
                             "UNION ALL SELECT 5 UNION ALL SELECT 6 UNION ALL SELECT 7 UNION ALL SELECT 8 UNION ALL "
                             "SELECT 9)";

// Statements carry the test's pid, so a second test run on the same server is not counted or killed.
static char g_sleep_sql[64];
static char g_lost_marker[64];

static uint64_t count_sleepers(const char* url) {
    MysqlSource my;
    TableStore store;
    char sql[256];
    std::snprintf(sql, sizeof sql, "SELECT COUNT(*) FROM information_schema.PROCESSLIST WHERE INFO = '%s'",
                  g_sleep_sql);
    if (!run_mysql(my, url, sql, &store) || store.load_state() != LoadState::Done || store.row_count() != 1) {
        return UINT64_MAX;
    }
    const StrView v = store.cell(0, 0).text;
    uint64_t n = 0;
    for (uint32_t i = 0; i < v.len; i++) {
        n = n * 10 + static_cast<uint64_t>(v.ptr[i] - '0');
    }
    store.release();
    return n;
}

static void test_mysql() {
    const bool available = MysqlSource::available();
    const char* url = std::getenv("ROVA_TEST_MYSQL_URL");
    if (!available || url == nullptr || *url == '\0') {
        std::printf("mysql: skipped (available=%d)\n", available ? 1 : 0);
        return;
    }
    MysqlSource my;
    TableStore store;

    char sql[2048];
    std::snprintf(sql, sizeof sql,
                  "SELECT a.n + 10 * b.n + 100 * c.n + 1000 * d.n + 10000 * e.n + 1 AS id, MD5(a.n + 10 * b.n) AS h "
                  "FROM %s a, %s b, %s c, %s d, %s e ORDER BY id",
                  kDigits, kDigits, kDigits, kDigits, kDigits);
    CHECK(run_mysql(my, url, sql, &store));
    CHECK(store.load_state() == LoadState::Done);
    CHECK(store.row_count() == 100000 && store.column_count() == 2);
    CHECK(store.column(0).kind == CellKind::Integer && store.column(1).kind == CellKind::Text);
    CHECK(eq(store.column(0).name, "id") && eq(store.column(1).name, "h"));
    CHECK(eq(store.cell(0, 0).text, "1") && eq(store.cell(99999, 0).text, "100000"));
    CHECK(store.cell(5, 1).text.len == 32);
    std::printf("mysql: streamed 100000 rows\n");

    CHECK(run_mysql(my, url,
                    "SELECT 7 AS i, 2.5 AS d, CAST(1 AS DOUBLE) AS f, 'h\xC3\xA9llo' AS t, x'00ff10' AS b, NULL AS n, "
                    "CAST('{\"a\": 1}' AS JSON) AS j, b'101' AS bits",
                    &store));
    CHECK(store.load_state() == LoadState::Done && store.row_count() == 1 && store.column_count() == 8);
    CHECK(store.column(0).kind == CellKind::Integer && store.column(1).kind == CellKind::Real);
    CHECK(store.column(2).kind == CellKind::Real && store.column(3).kind == CellKind::Text);
    CHECK(store.column(4).kind == CellKind::Blob && store.column(6).kind == CellKind::Text);
    CHECK(store.column(7).kind == CellKind::Blob);
    CHECK(eq(store.cell(0, 3).text, "h\xC3\xA9llo") && eq_bytes(store.cell(0, 4).text, "\x00\xff\x10", 3));
    CHECK(store.cell(0, 5).kind == CellKind::Null && eq(store.cell(0, 6).text, "{\"a\": 1}"));

    CHECK(run_mysql(my, url,
                    "CREATE TEMPORARY TABLE rova_kinds (tx TEXT, bl BLOB, vb VARBINARY(4), vc VARCHAR(4)); "
                    "INSERT INTO rova_kinds VALUES ('text', x'0001', x'02', 'abc'); "
                    "SELECT tx, bl, vb, vc FROM rova_kinds",
                    &store));
    CHECK(store.load_state() == LoadState::Done && store.row_count() == 1 && store.column_count() == 4);
    CHECK(store.column(0).kind == CellKind::Text && store.column(1).kind == CellKind::Blob);
    CHECK(store.column(2).kind == CellKind::Blob && store.column(3).kind == CellKind::Text);
    CHECK(eq_bytes(store.cell(0, 1).text, "\x00\x01", 2) && eq(store.cell(0, 3).text, "abc"));

    CHECK(run_mysql(my, url, "SET @x := 5; SELECT @x + 1 AS y; SELECT 'other width', 2", &store));
    CHECK(store.load_state() == LoadState::Done && store.row_count() == 1 && eq(store.cell(0, 0).text, "6"));
    CHECK(run_mysql(my, url, "SELECT 1 AS a; SELECT x'00ff10' AS a", &store));
    CHECK(store.load_state() == LoadState::Done && store.row_count() == 2 && store.column(0).kind == CellKind::Integer);
    CHECK(store.cell(0, 0).kind == CellKind::Integer && store.cell(1, 0).kind == CellKind::Blob);
    CHECK(eq_bytes(store.cell(1, 0).text, "\x00\xff\x10", 3));

    CHECK(run_mysql(my, url, "UPDATE nothing_here SET x = 1", &store));
    CHECK(store.load_state() == LoadState::Failed && std::strstr(store.status_message().ptr, "nothing_here") != nullptr);
    CHECK(run_mysql(my, url, "SELEC 1", &store));
    CHECK(store.load_state() == LoadState::Failed && std::strstr(store.status_message().ptr, "SQL syntax") != nullptr);
    CHECK(run_mysql(my, url, "DO 1", &store));
    CHECK(store.load_state() == LoadState::Done && store.row_count() == 0 && store.column_count() == 0);

    char wrong[512];
    const char* at = std::strrchr(url, '@');
    const char* scheme_end = std::strstr(url, "://");
    if (at != nullptr && scheme_end != nullptr) {
        const char* user_end = scheme_end + 3;
        while (user_end < at && *user_end != ':') {
            user_end++;
        }
        std::snprintf(wrong, sizeof wrong, "%.*s:not-the-password%s", static_cast<int>(user_end - url), url, at);
        CHECK(run_mysql(my, wrong, "SELECT 1", &store));
        CHECK(store.load_state() == LoadState::Failed);
        CHECK(std::strstr(store.status_message().ptr, "Access denied") != nullptr);
        CHECK(std::strstr(store.status_message().ptr, "not-the-password") == nullptr);
    }

    std::snprintf(g_sleep_sql, sizeof g_sleep_sql, "SELECT SLEEP(30) /* rova-test-%d */", static_cast<int>(getpid()));
    std::snprintf(g_lost_marker, sizeof g_lost_marker, "/* rova-lost-connection-%d */", static_cast<int>(getpid()));
    const char* sleep_sql = g_sleep_sql;
    const useconds_t delays[] = {0, 1000, 5000, 20000, 300000};
    for (useconds_t delay : delays) {
        CHECK(my.query_async(url, StrView{sleep_sql, static_cast<uint32_t>(std::strlen(sleep_sql))}, &store));
        usleep(delay);
        const double ms = cancel_ms_of(my);
        CHECK(ms < 1500);
        CHECK(!my.loading());
        CHECK(store.load_state() == LoadState::Cancelled);
        std::printf("mysql: cancel after %u us took %.1f ms\n", static_cast<unsigned>(delay), ms);
    }
    usleep(200000);
    CHECK(count_sleepers(url) == 0);

    std::snprintf(sql, sizeof sql, "SELECT a.n, REPEAT('x', 40) FROM %s a, %s b, %s c, %s d, %s e, %s f", kDigits,
                  kDigits, kDigits, kDigits, kDigits, kDigits);
    CHECK(my.query_async(url, StrView{sql, static_cast<uint32_t>(std::strlen(sql))}, &store));
    for (int i = 0; i < 5000 && store.row_count() == 0; i++) {
        usleep(1000);
    }
    CHECK(store.row_count() > 0);
    const double stream_ms = cancel_ms_of(my);
    CHECK(stream_ms < 500);
    CHECK(store.load_state() == LoadState::Cancelled && store.rows_appended() < 1000000);
    std::printf("mysql: cancel while streaming took %.1f ms after %llu rows\n", stream_ms,
                static_cast<unsigned long long>(store.rows_appended()));

    // A statement that fails after rows were sent must show the server's error.
    std::snprintf(sql, sizeof sql,
                  "SELECT a.n + 10 * b.n + 100 * c.n + 1000 * d.n AS v, JSON_EXTRACT(IF(a.n + 10 * b.n + 100 * c.n + "
                  "1000 * d.n < 6000, '{\"a\": 1}', 'oops'), '$.a') AS j FROM %s a, %s b, %s c, %s d",
                  kDigits, kDigits, kDigits, kDigits);
    CHECK(run_mysql(my, url, sql, &store));
    CHECK(store.load_state() == LoadState::Failed && store.rows_appended() > 0);
    CHECK(std::strstr(store.status_message().ptr, "Invalid JSON") != nullptr);
    std::printf("mysql: error after %llu rows: %.*s\n", static_cast<unsigned long long>(store.rows_appended()),
                static_cast<int>(store.status_message().len), store.status_message().ptr);

    std::snprintf(sql, sizeof sql,
                  "SELECT %s a.n, REPEAT('x', 200), SLEEP(0.001) FROM %s a, %s b, %s c, %s d", g_lost_marker,
                  kDigits, kDigits, kDigits, kDigits);
    CHECK(my.query_async(url, StrView{sql, static_cast<uint32_t>(std::strlen(sql))}, &store));
    for (int i = 0; i < 5000 && store.row_count() == 0; i++) {
        usleep(1000);
    }
    CHECK(store.row_count() > 0);
    {
        MysqlSource killer;
        TableStore found;
        char find_sql[256];
        std::snprintf(find_sql, sizeof find_sql,
                      "SELECT ID FROM information_schema.PROCESSLIST WHERE INFO LIKE 'SELECT %s%%'", g_lost_marker);
        CHECK(run_mysql(killer, url, find_sql, &found));
        CHECK(found.load_state() == LoadState::Done && found.row_count() == 1);
        if (found.row_count() == 1) {
            const StrView id = found.cell(0, 0).text;
            char kill_sql[64];
            std::snprintf(kill_sql, sizeof kill_sql, "KILL %.*s", static_cast<int>(id.len), id.ptr);
            CHECK(run_mysql(killer, url, kill_sql, &found));
            CHECK(found.load_state() == LoadState::Done);
        }
        found.release();
    }
    CHECK(wait_done(my, 30000));
    CHECK(store.load_state() == LoadState::Failed);
    CHECK(std::strstr(store.status_message().ptr, "Lost connection") != nullptr);
    std::printf("mysql: connection killed after %llu rows: %.*s\n",
                static_cast<unsigned long long>(store.rows_appended()), static_cast<int>(store.status_message().len),
                store.status_message().ptr);

    // localhost with a port is TCP, falls back from ::1 when needed, and the cancel's KILL follows that address.
    const char* loopback = std::strstr(url, "@127.0.0.1:");
    if (loopback != nullptr) {
        char local_url[512];
        std::snprintf(local_url, sizeof local_url, "%.*s@localhost:%s", static_cast<int>(loopback - url), url,
                      loopback + std::strlen("@127.0.0.1:"));
        CHECK(run_mysql(my, local_url, "SELECT HOST FROM information_schema.PROCESSLIST WHERE ID = CONNECTION_ID()",
                        &store));
        CHECK(store.load_state() == LoadState::Done && store.row_count() == 1);
        const StrView host = store.cell(0, 0).text;
        CHECK(std::memchr(host.ptr, ':', host.len) != nullptr);
        CHECK(my.query_async(local_url, StrView{sleep_sql, static_cast<uint32_t>(std::strlen(sleep_sql))}, &store));
        usleep(300000);
        const double ms = cancel_ms_of(my);
        CHECK(ms < 1500 && store.load_state() == LoadState::Cancelled);
        usleep(200000);
        CHECK(count_sleepers(url) == 0);
        std::printf("mysql: localhost with a port connected over TCP, cancel took %.1f ms\n", ms);
    }

    const char* socket_url = std::getenv("ROVA_TEST_MYSQL_SOCKET_URL");
    if (socket_url != nullptr && *socket_url != '\0') {
        CHECK(run_mysql(my, socket_url, "SELECT CURRENT_USER() AS who", &store));
        CHECK(store.load_state() == LoadState::Done && store.row_count() == 1);
        std::printf("mysql: socket URL ok\n");
    }
    store.release();
}

static bool sess_wait(MysqlSession& s, int max_ms) {
    for (int i = 0; i < max_ms && s.running(); i++) {
        usleep(1000);
    }
    return !s.running();
}

static bool sess_run(MysqlSession& s, const char* sql, TableStore* store) {
    return s.run_async(StrView{sql, static_cast<uint32_t>(std::strlen(sql))}, store) && sess_wait(s, 30000);
}

static double ms_since(std::chrono::steady_clock::time_point t0) {
    return std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
}

static bool first_cell_is(TableStore& store, const char* want) {
    return store.row_count() >= 1 && eq(store.cell(0, 0).text, want);
}

static void test_mysql_session() {
    const char* url = std::getenv("ROVA_TEST_MYSQL_URL");
    if (!MysqlSession::available() || url == nullptr || *url == '\0') {
        std::printf("mysql session: skipped\n");
        return;
    }
    MysqlSession s;
    TableStore store;
    CHECK(!s.run_async(StrView{"SELECT 1", 8}, &store) && s.error().len > 0);
    CHECK(!s.is_open());
    CHECK(s.open(url) && s.is_open());
    CHECK(!s.run_async(StrView{"", 0}, &store));

    CHECK(sess_run(s, "CREATE TEMPORARY TABLE rova_session_t (id INT, v INT)", &store));
    CHECK(store.load_state() == LoadState::Done);
    CHECK(s.summary().tx == TxState::Idle && s.summary().affected_rows == 0 && !s.summary().connection_lost);
    CHECK(std::strcmp(s.summary().tag, "CREATE") == 0);

    CHECK(sess_run(s, "/* c */ -- x\n select count(*) from rova_session_t", &store));
    CHECK(store.load_state() == LoadState::Done && first_cell_is(store, "0"));
    CHECK(s.summary().affected_rows == -1 && std::strcmp(s.summary().tag, "SELECT") == 0);

    CHECK(sess_run(s, "BEGIN", &store));
    CHECK(s.summary().tx == TxState::Open);
    CHECK(sess_run(s, "INSERT INTO rova_session_t VALUES (1, 5)", &store));
    CHECK(s.summary().tx == TxState::Open && s.summary().affected_rows == 1);
    CHECK(std::strcmp(s.summary().tag, "INSERT") == 0);
    CHECK(sess_run(s, "ROLLBACK", &store));
    CHECK(s.summary().tx == TxState::Idle);
    CHECK(sess_run(s, "SELECT count(*) FROM rova_session_t", &store));
    CHECK(first_cell_is(store, "0"));

    CHECK(sess_run(s, "INSERT INTO rova_session_t VALUES (1, 5)", &store));
    CHECK(sess_run(s, "UPDATE rova_session_t SET v = 5 WHERE id = 1", &store));
    CHECK(store.load_state() == LoadState::Done && s.summary().affected_rows == 1);

    CHECK(sess_run(s, "SELEC 1", &store));
    CHECK(store.load_state() == LoadState::Failed && s.summary().tx == TxState::Idle && !s.summary().connection_lost);
    CHECK(sess_run(s, "SELECT 1", &store) && store.load_state() == LoadState::Done);

    CHECK(sess_run(s, "DELETE FROM rova_session_t", &store));
    CHECK(sess_run(s, "BEGIN", &store));
    CHECK(sess_run(s, "INSERT INTO rova_session_t VALUES (2, 7)", &store));
    const char* cancelled[] = {
        "SELECT SLEEP(5)",
        "SELECT 1 FROM information_schema.COLUMNS a, information_schema.COLUMNS b, information_schema.COLUMNS c",
    };
    for (const char* sql : cancelled) {
        const auto t0 = std::chrono::steady_clock::now();
        CHECK(s.run_async(StrView{sql, static_cast<uint32_t>(std::strlen(sql))}, &store));
        usleep(200000);
        CHECK(s.running());
        s.cancel();
        CHECK(sess_wait(s, 10000));
        const double ms = ms_since(t0);
        std::printf("mysql session: cancel of %.20s took %.1f ms in total\n", sql, ms);
        CHECK(store.load_state() == LoadState::Cancelled && ms < 2000);
        CHECK(s.summary().tx == TxState::Open && !s.summary().connection_lost);
        CHECK(sess_run(s, "SELECT v FROM rova_session_t WHERE id = 2", &store));
        CHECK(store.load_state() == LoadState::Done && first_cell_is(store, "7") && s.summary().tx == TxState::Open);
    }
    CHECK(sess_run(s, "ROLLBACK", &store));
    CHECK(s.summary().tx == TxState::Idle);
    CHECK(sess_run(s, "SELECT count(*) FROM rova_session_t WHERE id = 2", &store));
    CHECK(first_cell_is(store, "0"));

    CHECK(sess_run(s, "SELECT CONNECTION_ID()", &store));
    char id_before[32] = {};
    CHECK(store.cell(0, 0).text.len < sizeof id_before);
    std::memcpy(id_before, store.cell(0, 0).text.ptr, store.cell(0, 0).text.len);
    CHECK(sess_run(s, "SELECT CONNECTION_ID()", &store) && first_cell_is(store, id_before));

    // A mid-stream error leaves the session usable; a server side KILL is reported as a lost connection and the
    // next run reconnects without retrying.
    {
        static const char kDigit[] =
            "(SELECT 0 AS n UNION SELECT 1 UNION SELECT 2 UNION SELECT 3 UNION SELECT 4 UNION SELECT 5 UNION SELECT 6 "
            "UNION SELECT 7 UNION SELECT 8 UNION SELECT 9)";
        char sql[1024];
        std::snprintf(sql, sizeof sql,
                      "SELECT a.n + 10 * b.n + 100 * c.n + 1000 * d.n AS v, JSON_EXTRACT(IF(a.n + 10 * b.n + 100 * c.n + "
                      "1000 * d.n < 6000, '{\"a\": 1}', 'oops'), '$.a') AS j FROM %s a, %s b, %s c, %s d",
                      kDigit, kDigit, kDigit, kDigit);
        CHECK(sess_run(s, sql, &store));
        CHECK(store.load_state() == LoadState::Failed && store.rows_appended() > 0);
        CHECK(std::strstr(store.status_message().ptr, "Invalid JSON") != nullptr);
        CHECK(s.summary().tx == TxState::Idle && !s.summary().connection_lost);
        CHECK(sess_run(s, "SELECT CONNECTION_ID()", &store) && first_cell_is(store, id_before));

        MysqlSource killer;
        TableStore killed;
        char kill_sql[64];
        std::snprintf(kill_sql, sizeof kill_sql, "KILL %s", id_before);
        CHECK(run_mysql(killer, url, kill_sql, &killed));
        CHECK(killed.load_state() == LoadState::Done);
        CHECK(sess_run(s, "SELECT 1", &store));
        CHECK(store.load_state() == LoadState::Failed && s.summary().connection_lost &&
              s.summary().tx == TxState::Unknown);
        CHECK(sess_run(s, "SELECT CONNECTION_ID()", &store) && store.load_state() == LoadState::Done);
        CHECK(!first_cell_is(store, id_before) && !s.summary().connection_lost && s.summary().tx == TxState::Idle);
        killed.release();
    }

    const auto t0 = std::chrono::steady_clock::now();
    CHECK(s.run_async(StrView{"SELECT SLEEP(5)", 15}, &store));
    usleep(200000);
    s.close();
    const double close_ms = ms_since(t0) - 200.0;
    std::printf("mysql session: close during SLEEP took %.1f ms\n", close_ms);
    CHECK(close_ms < 1000 && !s.running() && !s.is_open());
    CHECK(!s.run_async(StrView{"SELECT 1", 8}, &store));
    CHECK(s.open(url));
    CHECK(sess_run(s, "SELECT 1", &store) && store.load_state() == LoadState::Done);
    CHECK(s.running() == false);
    s.close();
    store.release();
}

template <typename Unit>
static uint32_t split(const Unit* text, SqlDialect dialect, SqlRange* out, uint32_t cap) {
    uint32_t len = 0;
    while (text[len]) {
        len++;
    }
    SqlStatements<Unit> statements(text, len, dialect);
    uint32_t n = 0;
    uint32_t end = 0;
    SqlRange range;
    while (n < cap && statements.next(&range, &end)) {
        out[n++] = range;
    }
    return n;
}

static bool range_is(const char* text, SqlRange range, const char* want) {
    return eq(StrView{text + range.begin, range.end - range.begin}, want);
}

static void test_sql_lexer() {
    CHECK(sql_is_keyword("select", 6));
    CHECK(sql_is_keyword("AUTO_INCREMENT", 14));
    CHECK(!sql_is_keyword("selects", 7));
    CHECK(!sql_is_keyword("", 0));

    {
        const char* text = "select foo, 1.5e-3, 0x1F;";
        SqlLexer<char> lexer(text, static_cast<uint32_t>(strlen(text)), SqlDialect::Postgres);
        SqlToken t;
        SqlTokenKind kinds[16];
        uint32_t n = 0;
        while (n < 16 && lexer.next(&t)) {
            if (t.kind != SqlTokenKind::Space) {
                kinds[n++] = t.kind;
            }
        }
        CHECK(n == 7);
        CHECK(kinds[0] == SqlTokenKind::Keyword && kinds[1] == SqlTokenKind::Word);
        CHECK(kinds[2] == SqlTokenKind::Symbol && kinds[3] == SqlTokenKind::Number);
        CHECK(kinds[5] == SqlTokenKind::Number && kinds[6] == SqlTokenKind::Semicolon);
    }

    SqlRange r[8];
    {
        const char* text = "SELECT 'a;b', $$x;y$$, $fn$ $$; $fn$, \"c;d\", E'\\';' -- e;f\n"
                           "/* g; /* h; */ i; */ FROM t WHERE a = $1;  SELECT 2";
        CHECK(split(text, SqlDialect::Postgres, r, 8) == 2);
        CHECK(range_is(text, r[1], "SELECT 2"));
        CHECK(text[r[0].end - 1] == '1');
    }
    {
        const char* text = "SELECT 'it\\'s;', \"q;\" # c;\n, `b;` --x\n; -- c;\nSELECT 2;";
        CHECK(split(text, SqlDialect::Mysql, r, 8) == 2);
        CHECK(text[r[0].end - 1] == 'x');
        CHECK(range_is(text, r[1], "SELECT 2"));
    }
    {
        const char* text = "CREATE TRIGGER t AFTER INSERT ON a BEGIN UPDATE b SET x = CASE WHEN 1 THEN 2 END; "
                           "DELETE FROM c; END; SELECT [a;b] FROM `c;`;";
        CHECK(split(text, SqlDialect::Sqlite, r, 8) == 2);
        CHECK(range_is(text, r[1], "SELECT [a;b] FROM `c;`"));
        CHECK(text[r[0].end - 1] == 'D');
    }
    {
        const char* text = "CREATE DEFINER=`x`@`%` PROCEDURE p() BEGIN IF 1 THEN SELECT 1; END IF; "
                           "CASE 1 WHEN 1 THEN SELECT 2; END CASE; WHILE 0 DO SELECT 3; END WHILE; END; BEGIN; COMMIT";
        CHECK(split(text, SqlDialect::Mysql, r, 8) == 3);
        CHECK(range_is(text, r[1], "BEGIN"));
        CHECK(range_is(text, r[2], "COMMIT"));
    }
    {
        const char* text = "SELECT 1;\nSELECT 2; -- two\n\n  SELECT 3\n";
        uint32_t len = static_cast<uint32_t>(strlen(text));
        CHECK(range_is(text, sql_statement_at(text, len, 0, SqlDialect::Sqlite), "SELECT 1"));
        CHECK(range_is(text, sql_statement_at(text, len, 9, SqlDialect::Sqlite), "SELECT 1"));
        CHECK(range_is(text, sql_statement_at(text, len, 10, SqlDialect::Sqlite), "SELECT 2"));
        CHECK(range_is(text, sql_statement_at(text, len, 22, SqlDialect::Sqlite), "SELECT 2"));
        CHECK(range_is(text, sql_statement_at(text, len, 30, SqlDialect::Sqlite), "SELECT 3"));
        CHECK(range_is(text, sql_statement_at(text, len, len, SqlDialect::Sqlite), "SELECT 3"));
        const char* lead = "\n\n-- first\nSELECT 1";
        SqlRange first = sql_statement_at(lead, static_cast<uint32_t>(strlen(lead)), 0, SqlDialect::Postgres);
        CHECK(range_is(lead, first, "SELECT 1"));
        SqlRange none = sql_statement_at(" -- only\n/* c */ ;", 18, 3, SqlDialect::Postgres);
        CHECK(none.begin == 0 && none.end == 0);
        CHECK(split("", SqlDialect::Postgres, r, 8) == 0);
    }
    {
        const char16_t text[] = u"SELECT 'é;\U0001F600'; SELECT 2";
        CHECK(split(text, SqlDialect::Postgres, r, 8) == 2);
        CHECK(r[0].begin == 0 && r[0].end == 13);
        CHECK(r[1].begin == 15 && r[1].end == 23);
    }
}

// ---- copy formats ----

static bool same_cells(TableStore& a, TableStore& b) {
    if (a.column_count() != b.column_count() || a.row_count() != b.row_count()) {
        return false;
    }
    for (uint64_t r = 0; r < a.row_count(); r++) {
        for (uint32_t c = 0; c < a.column_count(); c++) {
            const Cell x = a.cell(r, c);
            const Cell y = b.cell(r, c);
            if (x.kind != y.kind || x.text.len != y.text.len ||
                (x.text.len > 0 && std::memcmp(x.text.ptr, y.text.ptr, x.text.len) != 0)) {
                std::fprintf(stderr, "copy: row %llu column %u differs\n", static_cast<unsigned long long>(r), c);
                return false;
            }
        }
    }
    return true;
}

// Reads the row the setup inserted, runs the INSERT copied from it in place of that row and reads it again.
template <class Session>
static void check_insert_roundtrip(Session& s, SqlDialect dialect, const char* schema, const char* create,
                                   const char* insert, const char* expect = nullptr) {
    char sql[1024];
    TableStore first;
    TableStore second;
    TableStore scratch;
    auto run = [&](const char* text, TableStore* store) {
        return session_run(s, text, store) && store->load_state() == LoadState::Done;
    };
    std::snprintf(sql, sizeof sql, create, schema);
    CHECK(run(sql, &scratch));
    std::snprintf(sql, sizeof sql, insert, schema);
    CHECK(run(sql, &scratch));
    char select[256];
    uint32_t len = 0;
    const StrView schema_view{schema, static_cast<uint32_t>(std::strlen(schema))};
    CHECK(select_all_sql(dialect, schema_view, StrView{"t", 1}, select, sizeof select, &len));
    CHECK(run(select, &first) && first.row_count() == 1);
    Arena out;
    StrView copied{};
    CHECK(copy_row_insert(dialect, first, 0, schema_view, StrView{"t", 1}, out, &copied));
    std::snprintf(sql, sizeof sql, "DELETE FROM %s%st", schema, schema[0] ? "." : "");
    CHECK(run(sql, &scratch));
    CHECK(copied.len < sizeof sql);
    std::memcpy(sql, copied.ptr, copied.len);
    sql[copied.len] = 0;
    CHECK(expect == nullptr || std::strstr(sql, expect) != nullptr);
    if (!run(sql, &scratch)) {
        std::fprintf(stderr, "copy: %s\n%.*s\n", sql, static_cast<int>(scratch.status_message().len),
                     scratch.status_message().ptr);
        CHECK(false);
    }
    CHECK(run(select, &second) && same_cells(first, second));
}

static void test_row_format() {
    TableStore t;
    CHECK(t.begin_materialized(6));
    const char* names[] = {"id", "na\"me", "price", "note", "data", "gone"};
    const CellKind kinds[] = {CellKind::Integer, CellKind::Text, CellKind::Real,
                              CellKind::Text,    CellKind::Blob, CellKind::Text};
    for (uint32_t c = 0; c < 6; c++) {
        t.set_column(c, StrView{names[c], static_cast<uint32_t>(std::strlen(names[c]))}, kinds[c], 8);
    }
    t.publish_schema();
    CellSlice* row = t.append_row();
    CHECK(row != nullptr);
    if (row != nullptr) {
        CHECK(put_text(t, &row[0], "42", CellKind::Integer));
        CHECK(put_text(t, &row[1], "it's a \\ \"test\"", CellKind::Text));
        CHECK(put_text(t, &row[2], "NaN", CellKind::Real));
        CHECK(put_text(t, &row[3], "a\tb\nc", CellKind::Text));
        uint32_t off = 0;
        char* bytes = t.alloc_bytes(3, &off);
        CHECK(bytes != nullptr);
        if (bytes != nullptr) {
            bytes[0] = 0;
            bytes[1] = static_cast<char>(0xFF);
            bytes[2] = 'A';
            row[4] = make_cell(off, 3, CellKind::Blob);
        }
        row[5] = make_cell(0, 0, CellKind::Null);
    }
    CellSlice* second = t.append_row();
    CHECK(second != nullptr);
    if (second != nullptr) {
        CHECK(put_text(t, &second[0], "-1.5e-3", CellKind::Integer));
        CHECK(put_text(t, &second[1], "", CellKind::Text));
        CHECK(put_text(t, &second[2], "1e", CellKind::Real));
        uint32_t off = 0;
        char* bytes = t.alloc_bytes(3, &off);
        CHECK(bytes != nullptr);
        if (bytes != nullptr) {
            std::memcpy(bytes, "a\0b", 3);
            second[3] = make_cell(off, 3, CellKind::Text);
        }
        second[4] = make_cell(0, 0, CellKind::Null);
        second[5] = make_cell(0, 0, CellKind::Null);
    }
    t.publish_rows();
    t.finish(LoadState::Done, StrView{"", 0});

    Arena out;
    StrView text{};
    CHECK(copy_cell_text(t, 0, 1, out, &text) && eq(text, "it's a \\ \"test\""));
    CHECK(copy_cell_text(t, 0, 4, out, &text) && eq(text, "0x00ff41"));
    CHECK(copy_cell_text(t, 0, 5, out, &text) && text.len == 0 && text.ptr != nullptr);
    CHECK(!copy_cell_text(t, 2, 0, out, &text) && !copy_cell_text(t, 0, 6, out, &text));
    CHECK(copy_row_tsv(t, 0, out, &text) &&
          eq(text, "42\t\"it's a \\ \"\"test\"\"\"\tNaN\t\"a\tb\nc\"\t0x00ff41\t"));
    CHECK(!copy_row_tsv(t, 2, out, &text));
    CHECK(copy_row_insert(SqlDialect::Postgres, t, 0, StrView{"s", 1}, StrView{"t", 1}, out, &text));
    CHECK(eq(text, "INSERT INTO \"s\".\"t\" (\"id\", \"na\"\"me\", \"price\", \"note\", \"data\", \"gone\") VALUES "
                   "(42, 'it''s a \\ \"test\"', 'NaN', 'a\tb\nc', '\\x00ff41', NULL);"));
    CHECK(copy_row_insert(SqlDialect::Mysql, t, 0, StrView{"s", 1}, StrView{"t", 1}, out, &text));
    CHECK(eq(text, "INSERT INTO `s`.`t` (`id`, `na\"me`, `price`, `note`, `data`, `gone`) VALUES "
                   "(42, 'it''s a \\\\ \"test\"', 'NaN', 'a\tb\nc', X'00ff41', NULL);"));
    CHECK(copy_row_insert(SqlDialect::Sqlite, t, 1, StrView{"", 0}, StrView{"t", 1}, out, &text));
    CHECK(eq(text, "INSERT INTO \"t\" (\"id\", \"na\"\"me\", \"price\", \"note\", \"data\", \"gone\") VALUES "
                   "(-1.5e-3, '', '1e', CAST(X'610062' AS TEXT), NULL, NULL);"));
    static const char kMysqlTail[] = "'1e', 'a\\0b', NULL, NULL);";
    CHECK(copy_row_insert(SqlDialect::Mysql, t, 1, StrView{"", 0}, StrView{"t", 1}, out, &text) &&
          text.len > sizeof kMysqlTail &&
          std::memcmp(text.ptr + text.len - (sizeof kMysqlTail - 1), kMysqlTail, sizeof kMysqlTail - 1) == 0);

    EditSet edits;
    CHECK(edits.set(0, 0, StrView{"7", 1}, false) && edits.set(0, 1, StrView{nullptr, 0}, true) &&
          edits.set(0, 2, StrView{"cheap", 5}, false) && edits.set(0, 3, StrView{"x\ty", 3}, false) &&
          edits.set(1, 0, StrView{"", 0}, false));
    CHECK(copy_cell_text(t, 0, 0, out, &text, &edits) && eq(text, "7"));
    CHECK(copy_cell_text(t, 0, 1, out, &text, &edits) && text.len == 0);
    CHECK(copy_cell_text(t, 0, 5, out, &text, &edits) && text.len == 0);
    CHECK(copy_row_tsv(t, 0, out, &text, &edits) && eq(text, "7\t\tcheap\t\"x\ty\"\t0x00ff41\t"));
    CHECK(copy_row_insert(SqlDialect::Postgres, t, 0, StrView{"s", 1}, StrView{"t", 1}, out, &text, &edits));
    CHECK(eq(text, "INSERT INTO \"s\".\"t\" (\"id\", \"na\"\"me\", \"price\", \"note\", \"data\", \"gone\") VALUES "
                   "(7, NULL, 'cheap', 'x\ty', '\\x00ff41', NULL);"));
    CHECK(copy_row_insert(SqlDialect::Sqlite, t, 1, StrView{"", 0}, StrView{"t", 1}, out, &text, &edits) &&
          std::strncmp(text.ptr + std::strlen("INSERT INTO \"t\" (\"id\", \"na\"\"me\", \"price\", \"note\", \"data\", "
                                              "\"gone\") VALUES ("),
                       "'', '', '1e'", 12) == 0);
    edits.clear(true);

    const char* tmp = std::getenv("TMPDIR");
    char path[1024];
    std::snprintf(path, sizeof path, "%s/rova_row_format_%d.db", tmp != nullptr && *tmp != '\0' ? tmp : "/tmp",
                  static_cast<int>(getpid()));
    unlink(path);
    sqlite3* created = nullptr;
    CHECK(sqlite3_open_v2(path, &created, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nullptr) == SQLITE_OK);
    sqlite3_close(created);
    {
        SqliteSession s;
        CHECK(s.open(path));
        check_insert_roundtrip(s, SqlDialect::Sqlite, "",
                               "CREATE TABLE %st (id INTEGER, name TEXT, price REAL, note TEXT, data BLOB, gone TEXT, "
                               "zero TEXT)",
                               "INSERT INTO %st VALUES (42, 'it''s a \\ \"test\"', 1.5e-3, 'a' || char(9) || 'b' || "
                               "char(10) || 'c', X'00ff41', NULL, 'a' || char(0) || 'b')",
                               "CAST(X'610062' AS TEXT)");
        s.close();
    }
    unlink(path);

    const char* conninfo = std::getenv("ROVA_TEST_PG_CONNINFO");
    if (PgSession::available() && conninfo != nullptr && *conninfo != '\0') {
        char schema[64];
        std::snprintf(schema, sizeof schema, "rova_copy_%d", static_cast<int>(getpid()));
        char sql[256];
        PgSession s;
        TableStore store;
        CHECK(s.open(conninfo));
        std::snprintf(sql, sizeof sql, "CREATE SCHEMA %s", schema);
        CHECK(session_run(s, sql, &store) && store.load_state() == LoadState::Done);
        check_insert_roundtrip(s, SqlDialect::Postgres, schema,
                               "CREATE TABLE %s.t (id int, name text, price float8, note text, data bytea, gone text)",
                               "INSERT INTO %s.t VALUES (42, 'it''s a \\ \"test\"', 'NaN', E'a\\tb\\nc', "
                               "'\\x00ff41', NULL)");
        std::snprintf(sql, sizeof sql, "DROP SCHEMA %s CASCADE", schema);
        CHECK(session_run(s, sql, &store) && store.load_state() == LoadState::Done);
        s.close();
    } else {
        std::printf("pg copy: skipped\n");
    }

    const char* url = std::getenv("ROVA_TEST_MYSQL_URL");
    if (MysqlSession::available() && url != nullptr && *url != '\0') {
        char db[64];
        std::snprintf(db, sizeof db, "rova_copy_%d", static_cast<int>(getpid()));
        char sql[256];
        MysqlSession s;
        TableStore store;
        CHECK(s.open(url));
        std::snprintf(sql, sizeof sql, "CREATE DATABASE %s", db);
        CHECK(session_run(s, sql, &store) && store.load_state() == LoadState::Done);
        check_insert_roundtrip(s, SqlDialect::Mysql, db,
                               "CREATE TABLE %s.t (id int, name text, price double, note text, data blob, gone text)",
                               "INSERT INTO %s.t VALUES (42, 'it''s a \\\\ \"test\"', 1.5e-3, 'a\\tb\\nc', X'00ff41', "
                               "NULL)");
        std::snprintf(sql, sizeof sql, "DROP DATABASE %s", db);
        CHECK(session_run(s, sql, &store) && store.load_state() == LoadState::Done);
        s.close();
    } else {
        std::printf("mysql copy: skipped\n");
    }
}

// ---- schema browser ----

// nullptr stands for SQL NULL.
static bool fill_catalog(TableStore& t, const char* const (*rows)[kCatalogColumns], uint32_t count) {
    if (!t.begin_materialized(kCatalogColumns)) {
        return false;
    }
    for (uint32_t c = 0; c < kCatalogColumns; c++) {
        t.set_column(c, StrView{"c", 1}, CellKind::Text, 8);
    }
    t.publish_schema();
    for (uint32_t r = 0; r < count; r++) {
        CellSlice* row = t.append_row();
        if (row == nullptr) {
            return false;
        }
        for (uint32_t c = 0; c < kCatalogColumns; c++) {
            if (rows[r][c] == nullptr) {
                row[c] = make_cell(0, 0, CellKind::Null);
            } else if (!put_text(t, &row[c], rows[r][c], CellKind::Text)) {
                return false;
            }
        }
    }
    t.publish_rows();
    t.finish(LoadState::Done, StrView{"", 0});
    return true;
}

static uint32_t visible_labels(const SchemaModel& m, char* out, size_t cap) {
    size_t at = 0;
    out[0] = '\0';
    for (uint32_t row = 0; row < m.visible_count(); row++) {
        const SchemaNode& n = m.node(m.visible_node(row));
        const int w = std::snprintf(out + at, cap - at, "%s%u:%.*s", row == 0 ? "" : " ", n.depth,
                                    static_cast<int>(n.label.len), n.label.ptr);
        if (w < 0 || static_cast<size_t>(w) >= cap - at) {
            break;
        }
        at += static_cast<size_t>(w);
    }
    return m.visible_count();
}

static uint32_t find_node(const SchemaModel& m, const char* label, SchemaNodeKind kind) {
    for (uint32_t i = 0; i < m.node_count(); i++) {
        if (m.node(i).kind == kind && eq(m.node(i).label, label)) {
            return i;
        }
    }
    return kNoNode;
}

static void test_schema_model() {
    static const char* const rows[][kCatalogColumns] = {
        {"cat b", "t", "table", "x", "integer", "0", nullptr},
        {"cat_a", "Kunden \xC3\xA4", "table", "k", "integer", "1", "1"},
        {"cat_a", "Kunden \xC3\xA4", "table", "na\"me", "varchar(20)", "0", nullptr},
        {"cat_a", "mv", "matview", "one", "integer", "0", nullptr},
        {"cat_a", "orders", "table", "id", "bigint", "1", "2"},
        {"cat_a", "orders", "table", "line", "integer", "1", "1"},
        {"cat_a", "v_orders", "view", "id", "bigint", "0", nullptr},
        {"cat_a", "zero", "table", nullptr, nullptr, nullptr, nullptr},
        {"cat_empty", nullptr, nullptr, nullptr, nullptr, nullptr, nullptr},
    };
    TableStore store;
    CHECK(fill_catalog(store, rows, sizeof rows / sizeof rows[0]));
    SchemaModel m;
    CHECK(m.build(store, false));
    // 3 schemas, 3 groups, 6 objects, 7 columns.
    CHECK(m.node_count() == 3 + 3 + 6 + 7);
    CHECK(m.object_count() == 6 && m.match_count() == 6);

    char text[1024];
    // Schemas start expanded, groups collapsed because there are several schemas.
    CHECK(visible_labels(m, text, sizeof text) == 6);
    CHECK(std::strcmp(text, "0:cat b 1:Tables 0:cat_a 1:Tables 1:Views 0:cat_empty") == 0);

    const uint32_t tables = m.visible_node(3);
    CHECK(m.node(tables).kind == SchemaNodeKind::Tables && m.has_children(tables) && !m.expanded(tables));
    m.set_expanded(tables, true);
    visible_labels(m, text, sizeof text);
    CHECK(std::strcmp(text, "0:cat b 1:Tables 0:cat_a 1:Tables 2:Kunden \xC3\xA4 2:orders 2:zero 1:Views 0:cat_empty") ==
          0);
    const uint32_t orders = find_node(m, "orders", SchemaNodeKind::Table);
    CHECK(orders != kNoNode && m.row_of(orders) == 5);
    CHECK(m.node(orders).subtree == 3 && m.node(orders).depth == 2 && m.child_count(orders) == 2);
    CHECK(m.child_count(tables) == 3 && m.child_count(m.visible_node(2)) == 2 && m.child_count(kNoNode) == 0);
    m.set_expanded(orders, true);
    CHECK(m.visible_count() == 11);
    const uint32_t id = m.visible_node(6);
    const uint32_t line = m.visible_node(7);
    CHECK(eq(m.node(id).label, "id") && eq(m.node(id).detail, "bigint") && m.node(id).pk_position == 2);
    CHECK(m.node(id).not_null && m.node(line).pk_position == 1 && m.node(id).kind == SchemaNodeKind::Column);
    CHECK(m.object_of(id) == orders && m.object_of(orders) == orders && m.object_of(tables) == kNoNode);
    CHECK(eq(m.schema_of(id), "cat_a") && eq(m.schema_of(orders), "cat_a") && m.schema_of(m.visible_node(2)).len == 0);
    const uint32_t zero = find_node(m, "zero", SchemaNodeKind::Table);
    CHECK(zero != kNoNode && !m.has_children(zero));
    const uint32_t name = find_node(m, "na\"me", SchemaNodeKind::Column);
    CHECK(name != kNoNode && m.row_of(name) == kNoNode && !m.node(name).not_null && m.node(name).pk_position == 0);
    CHECK(find_node(m, "mv", SchemaNodeKind::MatView) != kNoNode && find_node(m, "v_orders", SchemaNodeKind::View) != kNoNode);
    // Collapsing a schema hides its subtree but keeps the expanded state below it.
    const uint32_t cat_a = find_node(m, "cat_a", SchemaNodeKind::Schema);
    m.set_expanded(cat_a, false);
    CHECK(m.visible_count() == 4 && m.row_of(orders) == kNoNode);
    m.set_expanded(cat_a, true);
    CHECK(m.visible_count() == 11 && m.row_of(orders) == 5);
    m.set_expanded(id, true);
    CHECK(m.visible_count() == 11);

    // The filter folds ASCII case, opens the way to each match and hides the rest.
    m.set_filter(StrView{"OR", 2});
    CHECK(m.match_count() == 2);
    visible_labels(m, text, sizeof text);
    CHECK(std::strcmp(text, "0:cat_a 1:Tables 2:orders 3:id 3:line 1:Views 2:v_orders") == 0);
    CHECK(eq(m.filter(), "OR") && m.expanded(find_node(m, "cat_a", SchemaNodeKind::Schema)));
    m.set_filter(StrView{"\xC3\xA4", 2});
    visible_labels(m, text, sizeof text);
    CHECK(std::strcmp(text, "0:cat_a 1:Tables 2:Kunden \xC3\xA4") == 0);
    m.set_filter(StrView{"nothing", 7});
    CHECK(m.visible_count() == 0 && m.match_count() == 0);
    m.set_filter(StrView{"", 0});
    CHECK(m.visible_count() == 11 && m.match_count() == 6);
    char long_filter[kMaxSchemaFilter + 8];
    std::memset(long_filter, 'a', sizeof long_filter);
    long_filter[kMaxSchemaFilter - 1] = '\xC3';
    long_filter[kMaxSchemaFilter] = '\xA4';
    m.set_filter(StrView{long_filter, static_cast<uint32_t>(sizeof long_filter)});
    CHECK(m.filter().len == kMaxSchemaFilter - 1);
    m.set_filter(StrView{"", 0});

    // Flat: no schema level, and the groups start open.
    static const char* const lite[][kCatalogColumns] = {
        {"main", "a", "table", "x", "INTEGER", "0", "1"},
        {"main", "b", "view", "y", "", "0", nullptr},
    };
    TableStore flat_store;
    CHECK(fill_catalog(flat_store, lite, 2));
    SchemaModel flat;
    CHECK(flat.build(flat_store, true));
    visible_labels(flat, text, sizeof text);
    CHECK(std::strcmp(text, "0:Tables 1:a 0:Views 1:b") == 0);
    CHECK(flat.schema_of(find_node(flat, "a", SchemaNodeKind::Table)).len == 0);

    // A single schema opens its groups too.
    static const char* const one[][kCatalogColumns] = {
        {"public", "t", "table", "x", "int", "1", "1"},
    };
    TableStore one_store;
    CHECK(fill_catalog(one_store, one, 1));
    SchemaModel single;
    CHECK(single.build(one_store, false));
    visible_labels(single, text, sizeof text);
    CHECK(std::strcmp(text, "0:public 1:Tables 2:t") == 0);

    // Not a finished catalog.
    TableStore narrow;
    CHECK(narrow.begin_materialized(3));
    narrow.publish_schema();
    narrow.finish(LoadState::Done, StrView{"", 0});
    CHECK(!single.build(narrow, false) && single.empty() && single.visible_count() == 0);
    TableStore empty;
    CHECK(fill_catalog(empty, one, 0));
    CHECK(single.build(empty, false) && single.empty() && single.visible_count() == 0);
    m.clear();
    CHECK(m.empty() && m.visible_count() == 0 && m.row_of(0) == kNoNode && m.object_of(0) == kNoNode);
}

static void test_edit_set() {
    using namespace rova;
    EditSet edits;
    CHECK(edits.count() == 0 && edits.find(0, 0) == nullptr && edits.lower_bound(5) == 0 && !edits.remove(1, 1));
    CHECK(edits.set(7, 2, {"b", 1}, false));
    CHECK(edits.set(3, 4, {"it's", 4}, false));
    CHECK(edits.set(7, 0, {nullptr, 0}, true));
    CHECK(edits.set(3, 1, {"", 0}, false));
    CHECK(edits.count() == 4 && edits.row_count() == 2);
    const uint64_t rows[] = {3, 3, 7, 7};
    const uint32_t cols[] = {1, 4, 0, 2};
    for (uint32_t i = 0; i < edits.count(); ++i) {
        CHECK(edits.edit(i).row == rows[i] && edits.edit(i).col == cols[i]);
        CHECK(edits.edit(i).value[edits.edit(i).len] == '\0');
    }
    const PendingEdit* null_edit = edits.find(7, 0);
    CHECK(null_edit != nullptr && null_edit->kind == CellKind::Null && null_edit->len == 0);
    const PendingEdit* empty = edits.find(3, 1);
    CHECK(empty != nullptr && empty->kind == CellKind::Text && empty->len == 0);
    CHECK(edits.set(3, 4, {"later", 5}, false) && edits.count() == 4);
    const PendingEdit* replaced = edits.find(3, 4);
    CHECK(replaced != nullptr && replaced->len == 5 && memcmp(replaced->value, "later", 6) == 0);
    CHECK(edits.lower_bound(4) == 2 && edits.lower_bound(7) == 2 && edits.lower_bound(8) == 4);
    CHECK(!edits.set(9, 0, {"a\0b", 3}, false) && edits.refusal() == EditRefusal::NulByte && edits.count() == 4);
    CHECK(edits.remove(3, 1) && edits.find(3, 1) == nullptr && edits.count() == 3 && edits.row_count() == 2);
    CHECK(edits.set(1, 0, {"x", 1}, false) && edits.refusal() == EditRefusal::None);
    edits.clear(false);
    CHECK(edits.count() == 0 && edits.find(1, 0) == nullptr);
    CHECK(edits.set(2, 2, {"again", 5}, false) && edits.find(2, 2) != nullptr);
    edits.clear(true);
    CHECK(edits.count() == 0 && edits.set(5, 5, {"after purge", 11}, false) && edits.count() == 1);
    edits.clear(true);
    for (uint32_t i = 0; i < kMaxPendingEdits; ++i) {
        if (!edits.set(i, 0, {"v", 1}, false)) {
            CHECK(false);
            break;
        }
    }
    CHECK(edits.count() == kMaxPendingEdits && !edits.set(kMaxPendingEdits, 0, {"v", 1}, false) &&
          edits.refusal() == EditRefusal::Full);
    CHECK(edits.set(0, 0, {"replace still works", 19}, false));
    edits.clear(true);
}

static void test_catalog_sql() {
    char out[64];
    uint32_t len = 0;
    CHECK(quote_identifier(SqlDialect::Postgres, StrView{"na\"me", 5}, out, sizeof out, &len));
    CHECK(std::strcmp(out, "\"na\"\"me\"") == 0 && len == 8);
    CHECK(quote_identifier(SqlDialect::Mysql, StrView{"na`me", 5}, out, sizeof out, &len));
    CHECK(std::strcmp(out, "`na``me`") == 0 && len == 8);
    CHECK(quote_identifier(SqlDialect::Sqlite, StrView{"", 0}, out, sizeof out, &len) && std::strcmp(out, "\"\"") == 0);
    CHECK(!quote_identifier(SqlDialect::Postgres, StrView{"a\0b", 3}, out, sizeof out, &len));
    // Exactly full: two quotes, the name and the NUL.
    CHECK(quote_identifier(SqlDialect::Postgres, StrView{"abc", 3}, out, 6, &len) && len == 5);
    CHECK(!quote_identifier(SqlDialect::Postgres, StrView{"abcd", 4}, out, 6, &len));
    CHECK(!quote_identifier(SqlDialect::Postgres, StrView{"a\"", 2}, out, 5, &len));

    char sql[128];
    CHECK(select_all_sql(SqlDialect::Postgres, StrView{"cat b", 5}, StrView{"Kunden \xC3\xA4", 9}, sql, sizeof sql, &len));
    CHECK(std::strcmp(sql, "SELECT * FROM \"cat b\".\"Kunden \xC3\xA4\"") == 0 && len == std::strlen(sql));
    CHECK(select_all_sql(SqlDialect::Mysql, StrView{"db", 2}, StrView{"t`1", 3}, sql, sizeof sql, &len));
    CHECK(std::strcmp(sql, "SELECT * FROM `db`.`t``1`") == 0);
    CHECK(select_all_sql(SqlDialect::Sqlite, StrView{"", 0}, StrView{"orders", 6}, sql, sizeof sql, &len));
    CHECK(std::strcmp(sql, "SELECT * FROM \"orders\"") == 0);
    CHECK(!select_all_sql(SqlDialect::Sqlite, StrView{"", 0}, StrView{"orders", 6}, sql, 20, &len));
    CHECK(!select_all_sql(SqlDialect::Postgres, StrView{"schema", 6}, StrView{"t", 1}, sql, 24, &len));
    CHECK(select_all_sql(SqlDialect::Postgres, StrView{"schema", 6}, StrView{"t", 1}, sql, 27, &len) && len == 26);

    auto sv = [](const char* text) { return StrView{text, static_cast<uint32_t>(std::strlen(text))}; };
    CHECK(check_table_condition(SqlDialect::Postgres, sv("")) == TableCondition::Blank);
    CHECK(check_table_condition(SqlDialect::Postgres, StrView{nullptr, 0}) == TableCondition::Blank);
    CHECK(check_table_condition(SqlDialect::Postgres, sv("  -- all rows\n /* none */ ")) == TableCondition::Blank);
    CHECK(check_table_condition(SqlDialect::Postgres, sv("id > 2 -- note")) == TableCondition::Single);
    CHECK(check_table_condition(SqlDialect::Postgres, sv("name = 'a;b'")) == TableCondition::Single);
    CHECK(check_table_condition(SqlDialect::Postgres, sv("body = $x$;$x$")) == TableCondition::Single);
    CHECK(check_table_condition(SqlDialect::Mysql, sv("`a;b` = 1 /* ; */")) == TableCondition::Single);
    CHECK(check_table_condition(SqlDialect::Postgres, sv("id = 1;")) == TableCondition::SecondStatement);
    CHECK(check_table_condition(SqlDialect::Sqlite, sv("1; DROP TABLE t")) == TableCondition::SecondStatement);

    CHECK(table_query_sql(SqlDialect::Postgres, sv("s"), sv("t"), sv("a = 1 -- x"), sv("na\"me"), true, sql,
                          sizeof sql, &len));
    CHECK(std::strcmp(sql, "SELECT * FROM \"s\".\"t\" WHERE (a = 1 -- x\n) ORDER BY \"na\"\"me\" DESC") == 0 &&
          len == std::strlen(sql));
    CHECK(table_query_sql(SqlDialect::Mysql, sv("db"), sv("t"), sv(""), sv("id"), false, sql, sizeof sql, &len));
    CHECK(std::strcmp(sql, "SELECT * FROM `db`.`t` ORDER BY `id`") == 0);
    CHECK(table_query_sql(SqlDialect::Sqlite, sv("main"), sv("t"), sv("x IS NULL"), sv(""), true, sql, sizeof sql,
                          &len));
    CHECK(std::strcmp(sql, "SELECT * FROM \"main\".\"t\" WHERE (x IS NULL\n)") == 0);

    // SQLite reads an unclosed block comment to the end of the text, which would drop the ORDER BY without an error.
    sqlite3* db = nullptr;
    CHECK(sqlite3_open_v2(":memory:", &db, SQLITE_OPEN_READWRITE, nullptr) == SQLITE_OK &&
          sqlite3_exec(db, "CREATE TABLE t(id INTEGER)", nullptr, nullptr, nullptr) == SQLITE_OK);
    auto prepares = [&](const char* condition) {
        sqlite3_stmt* st = nullptr;
        const bool built = table_query_sql(SqlDialect::Sqlite, sv(""), sv("t"), sv(condition), sv("id"), true, sql,
                                           sizeof sql, &len);
        const bool ok = built && sqlite3_prepare_v2(db, sql, static_cast<int>(len), &st, nullptr) == SQLITE_OK;
        sqlite3_finalize(st);
        return ok;
    };
    CHECK(prepares("id > 1 -- note"));
    CHECK(prepares("id > 1 /* note */"));
    CHECK(!prepares("id > 1 /* note"));
    CHECK(!prepares("id > '1"));
    sqlite3_close(db);
    // The longest that fits, then one byte short of the NUL.
    const char* full = "SELECT * FROM \"t\" ORDER BY \"id\" DESC";
    const uint32_t full_len = static_cast<uint32_t>(std::strlen(full));
    CHECK(table_query_sql(SqlDialect::Sqlite, sv(""), sv("t"), sv(""), sv("id"), true, sql, full_len + 1, &len) &&
          std::strcmp(sql, full) == 0);
    CHECK(!table_query_sql(SqlDialect::Sqlite, sv(""), sv("t"), sv(""), sv("id"), true, sql, full_len, &len) &&
          sql[0] == '\0');
    CHECK(!table_query_sql(SqlDialect::Sqlite, sv(""), sv("t"), sv("a = 1"), sv(""), false, sql, 24, &len));
}

template <class Make>
static bool load_catalog(CatalogLoader& loader, Make start, SchemaModel& model, bool flat) {
    if (!start()) {
        std::fprintf(stderr, "catalog: %.*s\n", static_cast<int>(loader.error().len), loader.error().ptr);
        return false;
    }
    if (!wait_done(loader, 30000) || loader.state() != LoadState::Done) {
        std::fprintf(stderr, "catalog: %.*s\n", static_cast<int>(loader.error().len), loader.error().ptr);
        return false;
    }
    return model.build(loader.store(), flat);
}

static void test_catalog_sqlite() {
    const char* tmp = std::getenv("TMPDIR");
    char path[1024];
    std::snprintf(path, sizeof path, "%s/rova_catalog_test_%d.db", tmp != nullptr && *tmp != '\0' ? tmp : "/tmp",
                  static_cast<int>(getpid()));
    unlink(path);
    sqlite3* db = nullptr;
    CHECK(sqlite3_open(path, &db) == SQLITE_OK);
    exec_ok(db, "CREATE TABLE orders (id INTEGER, line INT, note TEXT NOT NULL, PRIMARY KEY (line, id))");
    exec_ok(db, "CREATE TABLE \"Kunden \xC3\xA4\" (k INTEGER PRIMARY KEY, \"na\"\"me\" VARCHAR(20))");
    exec_ok(db, "CREATE VIEW v_orders AS SELECT id, note FROM orders");
    exec_ok(db, "CREATE INDEX orders_note ON orders(note)");
    exec_ok(db, "CREATE TABLE Zeta (z INT)");
    sqlite3_close(db);

    CatalogLoader loader;
    SchemaModel m;
    CHECK(load_catalog(loader, [&] { return loader.load_sqlite(path); }, m, true));
    char text[512];
    visible_labels(m, text, sizeof text);
    CHECK(std::strcmp(text, "0:Tables 1:Kunden \xC3\xA4 1:orders 1:Zeta 0:Views 1:v_orders") == 0);
    // The same order as the table list of the database tab, which ⌘] steps through.
    SqliteSource source;
    CHECK(source.open(path) && source.table_count() == 4);
    if (source.table_count() == 4) {
        CHECK(eq(source.table_name(0), "Kunden \xC3\xA4") && eq(source.table_name(1), "orders"));
        CHECK(eq(source.table_name(2), "v_orders") && eq(source.table_name(3), "Zeta"));
    }
    source.close();
    const uint32_t orders = find_node(m, "orders", SchemaNodeKind::Table);
    CHECK(orders != kNoNode && m.node(orders).subtree == 4);
    if (orders != kNoNode) {
        const SchemaNode& id = m.node(orders + 1);
        const SchemaNode& line = m.node(orders + 2);
        const SchemaNode& note = m.node(orders + 3);
        CHECK(eq(id.label, "id") && id.pk_position == 2 && eq(id.detail, "INTEGER"));
        CHECK(eq(line.label, "line") && line.pk_position == 1 && eq(note.label, "note") && note.not_null);
    }
    CHECK(find_node(m, "na\"me", SchemaNodeKind::Column) != kNoNode);
    char sql[128];
    uint32_t len = 0;
    CHECK(select_all_sql(loader.dialect(), m.schema_of(orders), m.node(orders).label, sql, sizeof sql, &len));
    CHECK(std::strcmp(sql, "SELECT * FROM \"orders\"") == 0);

    // A reload replaces the rows; the model must be cleared first because it points into them.
    m.clear();
    CHECK(load_catalog(loader, [&] { return loader.load_sqlite(path); }, m, true) && m.object_count() == 4);
    m.clear();
    loader.close();
    CHECK(loader.state() == LoadState::Idle && loader.store().row_count() == 0);
    CHECK(!loader.load_sqlite("/nonexistent/rova.db") && loader.error().len > 0);
    unlink(path);

    // A broken view and a virtual table of an unknown module fail the catalog query; the retry lists them without
    // columns and keeps the columns of the tables.
    CHECK(sqlite3_open(path, &db) == SQLITE_OK);
    CHECK(sqlite3_db_config(db, SQLITE_DBCONFIG_DEFENSIVE, 0, nullptr) == SQLITE_OK);
    exec_ok(db, "CREATE TABLE a (x INTEGER PRIMARY KEY, y TEXT); CREATE TABLE gone (z); "
                "CREATE VIEW broken AS SELECT z FROM gone; DROP TABLE gone; PRAGMA writable_schema = ON; "
                "INSERT INTO sqlite_master VALUES ('table', 'vt', 'vt', 0, 'CREATE VIRTUAL TABLE vt USING rova_nope(c)')");
    sqlite3_close(db);
    CHECK(!load_catalog(loader, [&] { return loader.load_sqlite(path); }, m, true) &&
          loader.state() == LoadState::Failed);
    CHECK(loader.retry_without_view_columns() && wait_done(loader, 30000) && loader.state() == LoadState::Done);
    CHECK(m.build(loader.store(), true));
    visible_labels(m, text, sizeof text);
    CHECK(std::strcmp(text, "0:Tables 1:a 1:vt 0:Views 1:broken") == 0);
    CHECK(m.child_count(find_node(m, "a", SchemaNodeKind::Table)) == 2);
    CHECK(m.child_count(find_node(m, "vt", SchemaNodeKind::Table)) == 0);
    CHECK(m.child_count(find_node(m, "broken", SchemaNodeKind::View)) == 0);
    CHECK(!loader.retry_without_view_columns());
    m.clear();
    loader.close();
    unlink(path);
}

static void test_catalog_pg() {
    const char* conninfo = std::getenv("ROVA_TEST_PG_CONNINFO");
    if (!PgSession::available() || conninfo == nullptr || *conninfo == '\0') {
        std::printf("pg catalog: skipped\n");
        return;
    }
    char schema[64];
    std::snprintf(schema, sizeof schema, "rova_catalog_%d", static_cast<int>(getpid()));
    char sql[512];
    PgSession s;
    TableStore store;
    CHECK(s.open(conninfo));
    auto run = [&](const char* format) {
        std::snprintf(sql, sizeof sql, format, schema, schema, schema);
        return session_run(s, sql, &store) && store.load_state() == LoadState::Done;
    };
    CHECK(run("DROP SCHEMA IF EXISTS %s CASCADE"));
    CHECK(run("CREATE SCHEMA %s"));
    CHECK(run("CREATE TABLE %s.orders (id bigint, line int, note text NOT NULL, PRIMARY KEY (line, id))"));
    CHECK(run("CREATE VIEW %s.v_orders AS SELECT id FROM %s.orders"));
    CHECK(run("CREATE MATERIALIZED VIEW %s.mv AS SELECT 1 AS one"));
    CHECK(run("CREATE TABLE %s.parted (id int, d date) PARTITION BY RANGE (d)"));
    CHECK(run("CREATE TABLE %s.parted_2026 PARTITION OF %s.parted FOR VALUES FROM ('2026-01-01') TO ('2027-01-01')"));
    CHECK(run("CREATE TABLE %s.\"Kunden \xC3\xA4\" ()"));

    CatalogLoader loader;
    SchemaModel m;
    CHECK(load_catalog(loader, [&] { return loader.load_postgres(conninfo); }, m, false));
    const uint32_t node = find_node(m, schema, SchemaNodeKind::Schema);
    CHECK(node != kNoNode && find_node(m, "information_schema", SchemaNodeKind::Schema) == kNoNode);
    CHECK(find_node(m, "pg_catalog", SchemaNodeKind::Schema) == kNoNode);
    if (node != kNoNode) {
        m.set_filter(StrView{"", 0});
        // Children of the schema, in pre-order: Tables (Kunden, orders, parted), Views (mv, v_orders).
        const SchemaNode& tables = m.node(node + 1);
        CHECK(tables.kind == SchemaNodeKind::Tables && eq(m.node(node + 2).label, "Kunden \xC3\xA4"));
        CHECK(m.node(node + 2).subtree == 1);
        CHECK(eq(m.node(node + 3).label, "orders") && m.node(node + 3).subtree == 4);
        CHECK(eq(m.node(node + 4).label, "id") && m.node(node + 4).pk_position == 2 && eq(m.node(node + 4).detail, "bigint"));
        CHECK(eq(m.node(node + 5).label, "line") && m.node(node + 5).pk_position == 1 && m.node(node + 5).not_null);
        CHECK(eq(m.node(node + 6).label, "note") && m.node(node + 6).pk_position == 0 && m.node(node + 6).not_null);
        CHECK(eq(m.node(node + 7).label, "parted") && find_node(m, "parted_2026", SchemaNodeKind::Table) == kNoNode);
        const uint32_t views = node + 1 + tables.subtree;
        CHECK(m.node(views).kind == SchemaNodeKind::Views);
        CHECK(m.node(views + 1).kind == SchemaNodeKind::MatView && eq(m.node(views + 1).label, "mv"));
        CHECK(m.node(views + 3).kind == SchemaNodeKind::View && eq(m.node(views + 3).label, "v_orders"));
        CHECK(eq(m.schema_of(node + 4), schema));
        char select[256];
        uint32_t len = 0;
        CHECK(select_all_sql(loader.dialect(), m.schema_of(node + 3), m.node(node + 3).label, select, sizeof select, &len));
        TableStore rows;
        CHECK(session_run(s, select, &rows) && rows.load_state() == LoadState::Done && rows.column_count() == 3);
    }
    m.clear();
    loader.close();
    CHECK(run("DROP SCHEMA %s CASCADE"));
    s.close();
}

static void test_catalog_mysql() {
    const char* url = std::getenv("ROVA_TEST_MYSQL_URL");
    if (!MysqlSession::available() || url == nullptr || *url == '\0') {
        std::printf("mysql catalog: skipped\n");
        return;
    }
    char db[64];
    std::snprintf(db, sizeof db, "rova_catalog_%d", static_cast<int>(getpid()));
    char sql[512];
    MysqlSession s;
    TableStore store;
    CHECK(s.open(url));
    auto run = [&](const char* format) {
        std::snprintf(sql, sizeof sql, format, db, db, db);
        return session_run(s, sql, &store) && store.load_state() == LoadState::Done;
    };
    CHECK(run("DROP DATABASE IF EXISTS %s"));
    CHECK(run("CREATE DATABASE %s"));
    CHECK(run("CREATE TABLE %s.orders (id bigint, line int, note text NOT NULL, PRIMARY KEY (line, id))"));
    CHECK(run("CREATE TABLE %s.`na``me \xC3\xA4` (k int PRIMARY KEY)"));
    CHECK(run("CREATE VIEW %s.v_orders AS SELECT id FROM %s.orders"));
    // A view whose table is gone only warns in information_schema, so it shows without columns.
    CHECK(run("CREATE TABLE %s.gone (z int)"));
    CHECK(run("CREATE VIEW %s.broken AS SELECT z FROM %s.gone"));
    CHECK(run("DROP TABLE %s.gone"));

    CatalogLoader loader;
    SchemaModel m;
    CHECK(load_catalog(loader, [&] { return loader.load_mysql(url); }, m, false));
    const uint32_t node = find_node(m, db, SchemaNodeKind::Schema);
    CHECK(node != kNoNode && find_node(m, "mysql", SchemaNodeKind::Schema) == kNoNode);
    CHECK(find_node(m, "information_schema", SchemaNodeKind::Schema) == kNoNode);
    if (node != kNoNode) {
        CHECK(m.node(node + 1).kind == SchemaNodeKind::Tables && eq(m.node(node + 2).label, "na`me \xC3\xA4"));
        CHECK(eq(m.node(node + 4).label, "orders") && m.node(node + 4).subtree == 4);
        CHECK(eq(m.node(node + 5).label, "id") && m.node(node + 5).pk_position == 2 && eq(m.node(node + 5).detail, "bigint"));
        CHECK(m.node(node + 6).pk_position == 1 && m.node(node + 7).not_null && m.node(node + 7).pk_position == 0);
        CHECK(m.node(node + 8).kind == SchemaNodeKind::Views && eq(m.node(node + 9).label, "broken"));
        CHECK(m.node(node + 9).subtree == 1 && eq(m.node(node + 10).label, "v_orders") && m.node(node + 10).subtree == 2);
        char select[256];
        uint32_t len = 0;
        CHECK(select_all_sql(loader.dialect(), m.schema_of(node + 2), m.node(node + 2).label, select, sizeof select, &len));
        TableStore rows;
        CHECK(session_run(s, select, &rows) && rows.load_state() == LoadState::Done && rows.column_count() == 1);
    }
    m.clear();
    loader.close();
    CHECK(run("DROP DATABASE %s"));
    s.close();
}

// ---- ER diagrams ----

// nullptr stands for SQL NULL.
static bool fill_keys(TableStore& t, const char* const (*rows)[kKeysColumns], uint32_t count,
                      LoadState state = LoadState::Done) {
    if (!t.begin_materialized(kKeysColumns)) {
        return false;
    }
    for (uint32_t c = 0; c < kKeysColumns; c++) {
        t.set_column(c, StrView{"k", 1}, CellKind::Text, 8);
    }
    t.publish_schema();
    for (uint32_t r = 0; r < count; r++) {
        CellSlice* row = t.append_row();
        if (row == nullptr) {
            return false;
        }
        for (uint32_t c = 0; c < kKeysColumns; c++) {
            if (rows[r][c] == nullptr) {
                row[c] = make_cell(0, 0, CellKind::Null);
            } else if (!put_text(t, &row[c], rows[r][c], CellKind::Text)) {
                return false;
            }
        }
    }
    t.publish_rows();
    t.finish(state, StrView{"", 0});
    return true;
}

static uint32_t er_entity(const ErModel& m, const char* name) {
    for (uint32_t i = 0; i < m.entity_count(); i++) {
        if (eq(m.entity(i).name, name)) {
            return i;
        }
    }
    return kNoEntity;
}

static uint32_t er_relation(const ErModel& m, const char* child, const char* parent) {
    for (uint32_t i = 0; i < m.relation_count(); i++) {
        const ErRelation& r = m.relation(i);
        if (eq(m.entity(r.child).name, child) && eq(m.entity(r.parent).name, parent)) {
            return i;
        }
    }
    return UINT32_MAX;
}

static bool er_pair_is(const ErModel& m, uint32_t relation, uint32_t index, const char* child, const char* parent) {
    if (relation == UINT32_MAX || index >= m.relation(relation).pair_count) {
        return false;
    }
    const ErPair& p = m.pair(m.relation(relation).first_pair + index);
    return p.child_column != kNoColumn && p.parent_column != kNoColumn && eq(m.column(p.child_column).name, child) &&
           eq(m.column(p.parent_column).name, parent);
}

// An edge may touch a box at its border but never run through it.
static bool segment_enters(const ErSegment& s, const ErBox& b) {
    const double x0 = b.x + 0.5;
    const double x1 = b.x + b.w - 0.5;
    const double y0 = b.y + 0.5;
    const double y1 = b.y + b.h - 0.5;
    if (s.y0 == s.y1) {
        return s.y0 > y0 && s.y0 < y1 && std::max(s.x0, s.x1) > x0 && std::min(s.x0, s.x1) < x1;
    }
    if (s.x0 == s.x1) {
        return s.x0 > x0 && s.x0 < x1 && std::max(s.y0, s.y1) > y0 && std::min(s.y0, s.y1) < y1;
    }
    for (int i = 0; i <= 32; i++) {
        const double t = i / 32.0;
        const double x = s.x0 + (s.x1 - s.x0) * t;
        const double y = s.y0 + (s.y1 - s.y0) * t;
        if (x > x0 && x < x1 && y > y0 && y < y1) {
            return true;
        }
    }
    return false;
}

static void check_layout(const ErModel& m, const ErDiagram& d, const char* what) {
    const int failures = g_failures;
    CHECK(d.box_count() == m.entity_count() && d.edge_count() == m.relation_count());
    uint32_t overlaps = 0;
    uint32_t cuts = 0;
    uint32_t empty = 0;
    uint32_t outside = 0;
    for (uint32_t i = 0; i < d.box_count(); i++) {
        const ErBox& a = d.box(i);
        outside += a.x < 0 || a.y < 0 || a.x + a.w > d.width() || a.y + a.h > d.height() ? 1 : 0;
        for (uint32_t j = i + 1; j < d.box_count(); j++) {
            const ErBox& b = d.box(j);
            overlaps += a.x < b.x + b.w && b.x < a.x + a.w && a.y < b.y + b.h && b.y < a.y + a.h ? 1 : 0;
        }
    }
    for (uint32_t i = 0; i < d.edge_count(); i++) {
        const ErEdge& e = d.edge(i);
        empty += e.segment_count == 0 ? 1 : 0;
        outside += e.x0 < 0 || e.y0 < 0 || e.x1 > d.width() || e.y1 > d.height() ? 1 : 0;
        for (uint32_t s = 0; s < e.segment_count; s++) {
            for (uint32_t b = 0; b < d.box_count(); b++) {
                cuts += segment_enters(d.segment(e.first_segment + s), d.box(b)) ? 1 : 0;
            }
        }
    }
    CHECK(overlaps == 0);
    CHECK(cuts == 0);
    CHECK(empty == 0);
    CHECK(outside == 0);
    if (g_failures != failures) {
        std::fprintf(stderr, "layout %s: %u overlaps, %u cuts, %u empty edges, %u outside\n", what, overlaps, cuts,
                     empty, outside);
    }
}

static bool same_layout(const ErDiagram& a, const ErDiagram& b) {
    if (a.box_count() != b.box_count() || a.edge_count() != b.edge_count() || a.width() != b.width() ||
        a.height() != b.height()) {
        return false;
    }
    for (uint32_t i = 0; i < a.box_count(); i++) {
        const ErBox& x = a.box(i);
        const ErBox& y = b.box(i);
        if (x.x != y.x || x.y != y.y || x.w != y.w || x.h != y.h || x.text_count != y.text_count) {
            return false;
        }
        for (uint32_t t = 0; t < x.text_count; t++) {
            const ErText& p = a.text(x.first_text + t);
            const ErText& q = b.text(y.first_text + t);
            if (p.x != q.x || p.y != q.y || p.text.ptr != q.text.ptr || p.text.len != q.text.len || p.style != q.style) {
                return false;
            }
        }
    }
    for (uint32_t i = 0; i < a.edge_count(); i++) {
        const ErEdge& x = a.edge(i);
        const ErEdge& y = b.edge(i);
        if (x.segment_count != y.segment_count) {
            return false;
        }
        for (uint32_t s = 0; s < x.segment_count; s++) {
            const ErSegment& p = a.segment(x.first_segment + s);
            const ErSegment& q = b.segment(y.first_segment + s);
            if (p.x0 != q.x0 || p.y0 != q.y0 || p.x1 != q.x1 || p.y1 != q.y1) {
                return false;
            }
        }
    }
    return true;
}

static void check_parents_left(const ErModel& m, const ErDiagram& d) {
    uint32_t backwards = 0;
    for (uint32_t i = 0; i < m.relation_count(); i++) {
        const ErRelation& r = m.relation(i);
        if (r.child != r.parent && d.box(r.parent).x + d.box(r.parent).w > d.box(r.child).x) {
            ++backwards;
        }
    }
    CHECK(backwards == 0);
}

static void test_er_model() {
    static const char* const cat[][kCatalogColumns] = {
        {"a", "boss", "table", "id", "integer", "1", "1"},
        {"a", "boss", "table", "boss_id", "integer", "0", nullptr},
        {"a", "child", "table", "id", "integer", "1", "1"},
        {"a", "child", "table", "parent_id", "integer", "1", nullptr},
        {"a", "comp_child", "table", "id", "integer", "1", "1"},
        {"a", "comp_child", "table", "cy", "integer", "0", nullptr},
        {"a", "comp_child", "table", "cx", "integer", "0", nullptr},
        {"a", "comp_parent", "table", "x", "integer", "1", "1"},
        {"a", "comp_parent", "table", "y", "integer", "1", "2"},
        {"a", "lone", "table", "v", "text", "0", nullptr},
        {"a", "one", "table", "id", "integer", "1", "1"},
        {"a", "parent", "table", "id", "integer", "1", "1"},
        {"a", "parent", "table", "name", "text", "0", nullptr},
        {"a", "uses_b", "table", "id", "integer", "1", "1"},
        {"a", "uses_b", "table", "t_id", "integer", "0", nullptr},
        {"a", "v", "view", "id", "integer", "0", nullptr},
        {"b", "other", "table", "id", "integer", "1", "1"},
        {"b", "other", "table", "a_parent", "integer", "0", nullptr},
        {"b", "target", "table", "id", "integer", "1", "1"},
    };
    static const char* const keys[][kKeysColumns] = {
        {"a", "boss", "boss_fk", "1", "boss_id", "a", "boss", "id"},
        {"a", "child", "child_fk", "1", "parent_id", "a", "parent", "id"},
        {"a", "child", "gone_fk", "1", "parent_id", "a", "gone", "id"},
        {"a", "comp_child", "comp_fk", "1", "cx", "a", "comp_parent", nullptr},
        {"a", "comp_child", "comp_fk", "2", "cy", "a", "comp_parent", nullptr},
        {"a", "one", "one_fk", "1", "ID", "a", "PARENT", "ID"},
        {"a", "uses_b", "uses_fk", "1", "t_id", "b", "target", "id"},
        {"b", "other", "other_fk", "1", "a_parent", "a", "parent", "id"},
    };
    TableStore catalog;
    TableStore key_store;
    CHECK(fill_catalog(catalog, cat, sizeof cat / sizeof cat[0]));
    CHECK(fill_keys(key_store, keys, sizeof keys / sizeof keys[0]));
    SchemaModel schema;
    CHECK(schema.build(catalog, false));

    ErModel m;
    CHECK(m.build(schema, &key_store, sv("a"), false, true));
    // The tables of a in catalog order, not its view, then b.target, which a key of a references.
    CHECK(m.entity_count() == 9);
    static const char* const order[] = {"boss", "child", "comp_child", "comp_parent", "lone",
                                        "one",  "parent", "uses_b",   "target"};
    for (uint32_t i = 0; i < 9 && i < m.entity_count(); i++) {
        CHECK(eq(m.entity(i).name, order[i]));
        CHECK(m.entity(i).external == (i == 8));
    }
    CHECK(m.entity_count() == 9 && eq(m.entity(8).schema, "b") && eq(m.entity(0).schema, "a"));
    CHECK(m.relation_count() == 5 && m.dangling_count() == 1);
    const uint32_t boss = er_relation(m, "boss", "boss");
    const uint32_t child = er_relation(m, "child", "parent");
    const uint32_t comp = er_relation(m, "comp_child", "comp_parent");
    const uint32_t one = er_relation(m, "one", "parent");
    const uint32_t uses = er_relation(m, "uses_b", "target");
    CHECK(boss != UINT32_MAX && m.relation(boss).optional && !m.relation(boss).one_to_one);
    CHECK(child != UINT32_MAX && !m.relation(child).optional && !m.relation(child).one_to_one);
    CHECK(child != UINT32_MAX && eq(m.relation(child).name, "child_fk") && er_pair_is(m, child, 0, "parent_id", "id"));
    // A NULL parent column means the parent's primary key column at that position.
    CHECK(comp != UINT32_MAX && m.relation(comp).pair_count == 2 && m.relation(comp).optional);
    CHECK(er_pair_is(m, comp, 0, "cx", "x") && er_pair_is(m, comp, 1, "cy", "y"));
    // Names that differ only in case match with fold_case.
    CHECK(one != UINT32_MAX && m.relation(one).one_to_one && !m.relation(one).optional);
    CHECK(er_pair_is(m, one, 0, "id", "id"));
    CHECK(uses != UINT32_MAX && m.entity(m.relation(uses).parent).external);
    const ErEntity& kid = m.entity(er_entity(m, "child"));
    CHECK(!m.column(kid.first_column).foreign && m.column(kid.first_column + 1).foreign);
    const ErEntity& par = m.entity(er_entity(m, "parent"));
    CHECK(!m.column(par.first_column).foreign && m.column(par.first_column).pk_position == 1);
    CHECK(m.entity_of_node(find_node(schema, "v", SchemaNodeKind::View)) == kNoEntity);
    CHECK(m.entity_of_node(find_node(schema, "parent", SchemaNodeKind::Table)) == er_entity(m, "parent"));
    CHECK(m.entity_of_node(UINT32_MAX) == kNoEntity);

    ErModel exact;
    CHECK(exact.build(schema, &key_store, sv("a"), false, false));
    CHECK(exact.relation_count() == 4 && exact.dangling_count() == 2 && exact.entity_count() == 9);
    ErModel other;
    CHECK(other.build(schema, &key_store, sv("b"), false, false));
    CHECK(other.entity_count() == 3 && eq(other.entity(2).name, "parent") && other.entity(2).external);
    CHECK(other.relation_count() == 1 && er_relation(other, "other", "parent") != UINT32_MAX);
    ErModel no_keys;
    CHECK(no_keys.build(schema, nullptr, sv("a"), false, true));
    CHECK(no_keys.entity_count() == 8 && no_keys.relation_count() == 0);
    // A keys read stopped or failed after some rows draws no edges rather than some of them.
    static const LoadState cut_states[] = {LoadState::Cancelled, LoadState::Failed};
    for (const LoadState state : cut_states) {
        TableStore cut;
        CHECK(fill_keys(cut, keys, sizeof keys / sizeof keys[0], state) && cut.row_count() == 8);
        ErModel boxes_only;
        CHECK(boxes_only.build(schema, &cut, sv("a"), false, true));
        CHECK(boxes_only.entity_count() == 8 && boxes_only.relation_count() == 0 && boxes_only.dangling_count() == 0);
    }
    ErModel none;
    CHECK(none.build(schema, &key_store, sv("missing"), false, true) && none.empty());

    // Layout: the same model lays out the same way, nothing overlaps, parents sit left of their children, and the
    // tables without keys to others come in rows under the groups.
    ErMetrics metrics;
    ErDiagram d1;
    ErDiagram d2;
    CHECK(d1.layout(m, metrics) && d2.layout(m, metrics));
    CHECK(same_layout(d1, d2));
    check_layout(m, d1, "model");
    check_parents_left(m, d1);
    double groups_bottom = 0;
    for (uint32_t i = 0; i < d1.box_count(); i++) {
        const StrView n = m.entity(i).name;
        if (!eq(n, "lone") && !eq(n, "boss")) {
            groups_bottom = std::max(groups_bottom, d1.box(i).y + d1.box(i).h);
        }
    }
    CHECK(d1.box(er_entity(m, "lone")).y >= groups_bottom && d1.box(er_entity(m, "boss")).y >= groups_bottom);
    const ErBox& target = d1.box(er_entity(m, "target"));
    CHECK(target.text_count == 5);
    CHECK(d1.text(target.first_text).style == ErTextStyle::ExternalSchema && eq(d1.text(target.first_text).text, "b"));
    CHECK(eq(d1.text(target.first_text + 1).text, ".") && eq(d1.text(target.first_text + 2).text, "target"));
    CHECK(d1.text(target.first_text + 2).style == ErTextStyle::Title);
    CHECK(d1.text(target.first_text + 3).style == ErTextStyle::KeyColumn && eq(d1.text(target.first_text + 3).text, "id"));
    CHECK(d1.text(target.first_text + 1).x > d1.text(target.first_text).x);
    CHECK(d1.text(target.first_text + 2).x > d1.text(target.first_text + 1).x);
    const ErBox& kid_box = d1.box(er_entity(m, "child"));
    CHECK(d1.text(kid_box.first_text + 1).style == ErTextStyle::KeyColumn);
    CHECK(d1.text(kid_box.first_text + 3).style == ErTextStyle::ForeignColumn);
    CHECK(d1.text(kid_box.first_text + 4).style == ErTextStyle::Type && eq(d1.text(kid_box.first_text + 4).text, "integer"));
    CHECK(d1.box_at(kid_box.x + 1, kid_box.y + 1) == er_entity(m, "child"));
    CHECK(d1.box_at(-1, -1) == kNoBox);
    // The self reference loops right of its box.
    const ErEdge& loop = d1.edge(boss);
    const ErBox& boss_box = d1.box(er_entity(m, "boss"));
    CHECK(loop.segment_count >= 3 && loop.x0 >= boss_box.x + boss_box.w - 0.001 && loop.x1 > boss_box.x + boss_box.w);

    ErDiagram empty;
    CHECK(empty.layout(none, metrics) && empty.box_count() == 0 && empty.edge_count() == 0);
    d1.clear();
    CHECK(d1.box_count() == 0 && d1.box_at(0, 0) == kNoBox);
}

// Many tables with keys to earlier tables, some to later ones (cycles) and some to themselves.
static void test_er_layout_random() {
    constexpr uint32_t kTables = 140;
    static char names[kTables][8];
    static char key_names[kTables * 3][12];
    static const char* const columns[] = {"id", "c1", "c2", "c3", "c4", "c5"};
    static const char* cat[kTables * 6][kCatalogColumns];
    static const char* keys[kTables * 3][kKeysColumns];
    uint32_t cat_rows = 0;
    uint32_t key_rows = 0;
    uint32_t seed = 12345;
    auto next = [&](uint32_t bound) {
        seed = seed * 1103515245u + 12345u;
        return (seed >> 16) % bound;
    };
    for (uint32_t t = 0; t < kTables; t++) {
        std::snprintf(names[t], sizeof names[t], "t%03u", t);
        const uint32_t cols = 2 + t % 5;
        for (uint32_t c = 0; c < cols; c++) {
            cat[cat_rows][0] = "s";
            cat[cat_rows][1] = names[t];
            cat[cat_rows][2] = "table";
            cat[cat_rows][3] = columns[c];
            cat[cat_rows][4] = c == 0 ? "integer" : "bigint";
            cat[cat_rows][5] = c == 0 ? "1" : (c % 2 == 0 ? "1" : "0");
            cat[cat_rows][6] = c == 0 ? "1" : nullptr;
            ++cat_rows;
        }
    }
    for (uint32_t t = 0; t < kTables; t++) {
        // A tenth of the tables have no keys at all.
        if (t % 10 == 7) {
            continue;
        }
        const uint32_t count = next(3) + (t > 0 ? 1 : 0);
        const uint32_t cols = 2 + t % 5;
        for (uint32_t k = 0; k < count && key_rows < kTables * 3; k++) {
            uint32_t parent = 0;
            const uint32_t pick = next(20);
            if (pick == 0) {
                parent = t;
            } else if (pick == 1) {
                parent = next(kTables);
            } else {
                parent = t > 0 ? next(t) : 0;
            }
            if (parent % 10 == 7) {
                parent = t;
            }
            std::snprintf(key_names[key_rows], sizeof key_names[key_rows], "f%03u_%u", t, k);
            keys[key_rows][0] = "s";
            keys[key_rows][1] = names[t];
            keys[key_rows][2] = key_names[key_rows];
            keys[key_rows][3] = "1";
            keys[key_rows][4] = columns[1 + next(cols - 1)];
            keys[key_rows][5] = "s";
            keys[key_rows][6] = names[parent];
            keys[key_rows][7] = "id";
            ++key_rows;
        }
    }
    TableStore catalog;
    TableStore key_store;
    CHECK(fill_catalog(catalog, cat, cat_rows) && fill_keys(key_store, keys, key_rows));
    SchemaModel schema;
    CHECK(schema.build(catalog, false));
    ErModel m;
    CHECK(m.build(schema, &key_store, sv("s"), false, false));
    CHECK(m.entity_count() == kTables && m.relation_count() == key_rows && m.dangling_count() == 0);
    ErMetrics metrics;
    ErDiagram d1;
    ErDiagram d2;
    CHECK(d1.layout(m, metrics) && d2.layout(m, metrics));
    CHECK(same_layout(d1, d2));
    check_layout(m, d1, "random");
    // A wider font lays out without overlaps too.
    metrics.char_w = 9.0;
    metrics.row_h = 24;
    CHECK(d2.layout(m, metrics));
    check_layout(m, d2, "random, wide font");
}

static bool run_both(TableStore* catalog, TableStore* keys, SqlDialect dialect, auto& session) {
    const char* catalog_query = catalog_sql(dialect);
    const char* keys_query = keys_sql(dialect);
    bool ok = session_run(session, catalog_query, catalog, 30000) && catalog->load_state() == LoadState::Done;
    if (!ok && dialect == SqlDialect::Sqlite) {
        ok = session_run(session, catalog_tables_only_sql(), catalog, 30000) &&
             catalog->load_state() == LoadState::Done;
    }
    const bool keys_ok = session_run(session, keys_query, keys, 30000) && keys->load_state() == LoadState::Done;
    if (!keys_ok) {
        std::fprintf(stderr, "keys: %.*s\n", static_cast<int>(keys->status_message().len), keys->status_message().ptr);
    }
    return ok && keys_ok;
}

static void test_er_sqlite() {
    const char* tmp = std::getenv("TMPDIR");
    char path[1024];
    std::snprintf(path, sizeof path, "%s/rova_er_test_%d.db", tmp != nullptr && *tmp != '\0' ? tmp : "/tmp",
                  static_cast<int>(getpid()));
    unlink(path);
    sqlite3* db = nullptr;
    CHECK(sqlite3_open(path, &db) == SQLITE_OK);
    exec_ok(db, "CREATE TABLE parent (id INTEGER PRIMARY KEY, name TEXT)");
    exec_ok(db, "CREATE TABLE child (id INTEGER PRIMARY KEY, parent_id INTEGER NOT NULL REFERENCES Parent(ID))");
    exec_ok(db, "CREATE TABLE boss (id INTEGER PRIMARY KEY, boss_id INTEGER REFERENCES boss)");
    exec_ok(db, "CREATE TABLE comp_parent (x INTEGER, y INTEGER, PRIMARY KEY (x, y))");
    exec_ok(db, "CREATE TABLE comp_child (id INTEGER PRIMARY KEY, cy INTEGER, cx INTEGER, "
                "CONSTRAINT comp_fk FOREIGN KEY (cx, cy) REFERENCES comp_parent)");
    exec_ok(db, "CREATE TABLE dangling (id INTEGER PRIMARY KEY, gone_id INTEGER REFERENCES gone(id))");
    exec_ok(db, "CREATE TABLE dropped (z INTEGER)");
    exec_ok(db, "CREATE VIEW broken AS SELECT z FROM dropped");
    exec_ok(db, "DROP TABLE dropped");
    CHECK(sqlite3_db_config(db, SQLITE_DBCONFIG_DEFENSIVE, 0, nullptr) == SQLITE_OK);
    exec_ok(db, "PRAGMA writable_schema = ON");
    exec_ok(db, "INSERT INTO sqlite_master (type, name, tbl_name, rootpage, sql) "
                "VALUES ('table', 'vt', 'vt', 0, 'CREATE VIRTUAL TABLE vt USING nosuchmod(a)')");
    sqlite3_close(db);

    SqliteSession s;
    CHECK(s.open(path));
    TableStore catalog;
    TableStore keys;
    // The broken view and the unknown module fail the catalog, so it loads without their columns; the keys load.
    CHECK(run_both(&catalog, &keys, SqlDialect::Sqlite, s));
    SchemaModel schema;
    CHECK(schema.build(catalog, true));
    ErModel m;
    CHECK(m.build(schema, &keys, sv(""), true, true));
    CHECK(m.dangling_count() == 1);
    const uint32_t child = er_relation(m, "child", "parent");
    const uint32_t boss = er_relation(m, "boss", "boss");
    const uint32_t comp = er_relation(m, "comp_child", "comp_parent");
    CHECK(m.relation_count() == 3 && child != UINT32_MAX && boss != UINT32_MAX && comp != UINT32_MAX);
    CHECK(er_pair_is(m, child, 0, "parent_id", "id") && !m.relation(child).optional);
    CHECK(er_pair_is(m, boss, 0, "boss_id", "id"));
    CHECK(er_pair_is(m, comp, 0, "cx", "x") && er_pair_is(m, comp, 1, "cy", "y"));
    ErDiagram d;
    CHECK(d.layout(m, ErMetrics{}));
    check_layout(m, d, "sqlite");
    check_parents_left(m, d);
    d.clear();
    m.clear();
    schema.clear();
    s.close();
    unlink(path);
}

static void test_er_pg() {
    const char* conninfo = std::getenv("ROVA_TEST_PG_CONNINFO");
    if (!PgSession::available() || conninfo == nullptr || *conninfo == '\0') {
        std::printf("pg er: skipped\n");
        return;
    }
    char a[64];
    char b[64];
    std::snprintf(a, sizeof a, "rova_er_%d_a", static_cast<int>(getpid()));
    std::snprintf(b, sizeof b, "rova_er_%d_b", static_cast<int>(getpid()));
    char sql[1024];
    PgSession s;
    TableStore store;
    CHECK(s.open(conninfo));
    auto run = [&](const char* format) {
        std::snprintf(sql, sizeof sql, format, a, a, a);
        return session_run(s, sql, &store) && store.load_state() == LoadState::Done;
    };
    CHECK(run("DROP SCHEMA IF EXISTS %s CASCADE"));
    std::snprintf(sql, sizeof sql, "DROP SCHEMA IF EXISTS %s CASCADE", b);
    CHECK(session_run(s, sql, &store));
    CHECK(run("CREATE SCHEMA %s"));
    std::snprintf(sql, sizeof sql, "CREATE SCHEMA %s", b);
    CHECK(session_run(s, sql, &store) && store.load_state() == LoadState::Done);
    CHECK(run("CREATE TABLE %s.parent (id int PRIMARY KEY, name text)"));
    CHECK(run("CREATE TABLE %s.child (id int PRIMARY KEY, parent_id int NOT NULL REFERENCES %s.parent(id))"));
    CHECK(run("CREATE TABLE %s.boss (id int PRIMARY KEY, boss_id int REFERENCES %s.boss(id))"));
    CHECK(run("CREATE TABLE %s.comp_parent (x int, y int, PRIMARY KEY (x, y))"));
    CHECK(run("CREATE TABLE %s.comp_child (id int PRIMARY KEY, cy int, cx int, CONSTRAINT comp_fk "
              "FOREIGN KEY (cx, cy) REFERENCES %s.comp_parent (x, y))"));
    CHECK(run("CREATE TABLE %s.part (id int, at date, parent_id int REFERENCES %s.parent(id), "
              "PRIMARY KEY (id, at)) PARTITION BY RANGE (at)"));
    CHECK(run("CREATE TABLE %s.part_2026 PARTITION OF %s.part FOR VALUES FROM ('2026-01-01') TO ('2027-01-01')"));
    CHECK(run("CREATE TABLE %s.refs_part (id int PRIMARY KEY, pid int, pat date, "
              "FOREIGN KEY (pid, pat) REFERENCES %s.part (id, at))"));
    std::snprintf(sql, sizeof sql, "CREATE TABLE %s.other (id int PRIMARY KEY, a_parent int REFERENCES %s.parent(id))",
                  b, a);
    CHECK(session_run(s, sql, &store) && store.load_state() == LoadState::Done);

    TableStore catalog;
    TableStore keys;
    CHECK(run_both(&catalog, &keys, SqlDialect::Postgres, s));
    SchemaModel schema;
    CHECK(schema.build(catalog, false));
    ErModel m;
    CHECK(m.build(schema, &keys, StrView{a, static_cast<uint32_t>(std::strlen(a))}, false, false));
    // The partition is no table of its own, and a key referencing a partitioned table counts once.
    CHECK(m.entity_count() == 7 && er_entity(m, "part_2026") == kNoEntity && m.dangling_count() == 0);
    CHECK(m.relation_count() == 5);
    const uint32_t comp = er_relation(m, "comp_child", "comp_parent");
    CHECK(er_pair_is(m, comp, 0, "cx", "x") && er_pair_is(m, comp, 1, "cy", "y"));
    CHECK(er_relation(m, "boss", "boss") != UINT32_MAX && er_relation(m, "part", "parent") != UINT32_MAX);
    const uint32_t refs = er_relation(m, "refs_part", "part");
    CHECK(er_pair_is(m, refs, 0, "pid", "id") && er_pair_is(m, refs, 1, "pat", "at"));
    const uint32_t child = er_relation(m, "child", "parent");
    CHECK(child != UINT32_MAX && !m.relation(child).optional && eq(m.relation(child).name, "child_parent_id_fkey"));
    ErModel other;
    CHECK(other.build(schema, &keys, StrView{b, static_cast<uint32_t>(std::strlen(b))}, false, false));
    CHECK(other.entity_count() == 2 && other.relation_count() == 1 && other.entity(1).external);
    CHECK(eq(other.entity(1).schema, a) && eq(other.entity(1).name, "parent"));
    ErDiagram d;
    CHECK(d.layout(m, ErMetrics{}));
    check_layout(m, d, "pg");
    check_parents_left(m, d);
    d.clear();
    m.clear();
    other.clear();
    schema.clear();
    std::snprintf(sql, sizeof sql, "DROP SCHEMA %s CASCADE", b);
    CHECK(session_run(s, sql, &store) && store.load_state() == LoadState::Done);
    CHECK(run("DROP SCHEMA %s CASCADE"));
    s.close();
}

static void test_er_mysql() {
    const char* url = std::getenv("ROVA_TEST_MYSQL_URL");
    if (!MysqlSession::available() || url == nullptr || *url == '\0') {
        std::printf("mysql er: skipped\n");
        return;
    }
    char a[64];
    char b[64];
    std::snprintf(a, sizeof a, "rova_er_%d_a", static_cast<int>(getpid()));
    std::snprintf(b, sizeof b, "rova_er_%d_b", static_cast<int>(getpid()));
    char sql[1024];
    MysqlSession s;
    TableStore store;
    CHECK(s.open(url));
    auto run = [&](const char* format) {
        std::snprintf(sql, sizeof sql, format, a, a, a);
        return session_run(s, sql, &store) && store.load_state() == LoadState::Done;
    };
    auto run_b = [&](const char* format) {
        std::snprintf(sql, sizeof sql, format, b, a);
        return session_run(s, sql, &store) && store.load_state() == LoadState::Done;
    };
    CHECK(run("DROP DATABASE IF EXISTS %s"));
    CHECK(run_b("DROP DATABASE IF EXISTS %s"));
    CHECK(run("CREATE DATABASE %s"));
    CHECK(run_b("CREATE DATABASE %s"));
    CHECK(run("CREATE TABLE %s.parent (id int PRIMARY KEY, name text)"));
    CHECK(run("CREATE TABLE %s.child (id int PRIMARY KEY, parent_id int NOT NULL, "
              "FOREIGN KEY (parent_id) REFERENCES %s.parent(id))"));
    CHECK(run("CREATE TABLE %s.boss (id int PRIMARY KEY, boss_id int, FOREIGN KEY (boss_id) REFERENCES %s.boss(id))"));
    CHECK(run("CREATE TABLE %s.comp_parent (x int, y int, PRIMARY KEY (x, y))"));
    CHECK(run("CREATE TABLE %s.comp_child (id int PRIMARY KEY, cy int, cx int, CONSTRAINT comp_fk "
              "FOREIGN KEY (cx, cy) REFERENCES %s.comp_parent (x, y))"));
    CHECK(run_b("CREATE TABLE %s.other (id int PRIMARY KEY, a_parent int, FOREIGN KEY (a_parent) REFERENCES %s.parent(id))"));

    TableStore catalog;
    TableStore keys;
    CHECK(run_both(&catalog, &keys, SqlDialect::Mysql, s));
    SchemaModel schema;
    CHECK(schema.build(catalog, false));
    ErModel m;
    CHECK(m.build(schema, &keys, StrView{a, static_cast<uint32_t>(std::strlen(a))}, false, true));
    CHECK(m.entity_count() == 5 && m.relation_count() == 3 && m.dangling_count() == 0);
    const uint32_t comp = er_relation(m, "comp_child", "comp_parent");
    CHECK(er_pair_is(m, comp, 0, "cx", "x") && er_pair_is(m, comp, 1, "cy", "y"));
    const uint32_t child = er_relation(m, "child", "parent");
    CHECK(child != UINT32_MAX && !m.relation(child).optional && er_relation(m, "boss", "boss") != UINT32_MAX);
    ErModel other;
    CHECK(other.build(schema, &keys, StrView{b, static_cast<uint32_t>(std::strlen(b))}, false, true));
    CHECK(other.entity_count() == 2 && other.relation_count() == 1 && other.entity(1).external);
    ErDiagram d;
    CHECK(d.layout(m, ErMetrics{}));
    check_layout(m, d, "mysql");
    check_parents_left(m, d);
    d.clear();
    m.clear();
    other.clear();
    schema.clear();
    CHECK(run_b("DROP DATABASE %s"));
    CHECK(run("DROP DATABASE %s"));
    s.close();
}

// ---- applying cell edits ----

struct ResultCols {
    const char* name;
    CellKind kind;
};

// nullptr is SQL NULL.
static bool fill_result(TableStore& t, const ResultCols* cols, uint32_t ncols, const char* const* cells, uint32_t nrows) {
    if (!t.begin_materialized(ncols)) {
        return false;
    }
    for (uint32_t c = 0; c < ncols; c++) {
        t.set_column(c, sv(cols[c].name), cols[c].kind, 8);
    }
    t.publish_schema();
    for (uint32_t r = 0; r < nrows; r++) {
        CellSlice* row = t.append_row();
        if (row == nullptr) {
            return false;
        }
        for (uint32_t c = 0; c < ncols; c++) {
            const char* text = cells[r * ncols + c];
            if (text == nullptr) {
                row[c] = make_cell(0, 0, CellKind::Null);
            } else if (!put_text(t, &row[c], text, cols[c].kind)) {
                return false;
            }
        }
    }
    t.publish_rows();
    t.finish(LoadState::Done, StrView{"", 0});
    return true;
}

static bool statement_is(const EditStatement& st, const char* sql, size_t n) {
    return eq_bytes(st.sql, sql, n) && st.sql.ptr[st.sql.len] == '\0';
}

static bool param_is(const EditParam& p, const char* text, CellKind kind) {
    return p.kind == kind && p.len == std::strlen(text) && std::memcmp(p.ptr, text, p.len) == 0 && p.ptr[p.len] == '\0';
}

// Answers run_edit_batch from a script and records the calls, so its control flow runs without a server.
struct ScriptedEdit {
    const detail::EditExec* answers;
    const int64_t* counts;
    uint32_t stop_after = UINT32_MAX;
    uint32_t calls = 0;
    uint32_t updates = 0;
    char log[128] = {};

    bool stop_requested() const { return updates >= stop_after; }
    detail::EditExec next(const char* what, char* err, size_t cap) {
        const size_t used = std::strlen(log);
        std::snprintf(log + used, sizeof log - used, "%s ", what);
        std::snprintf(err, cap, "%s failed\n", what);
        return answers[calls++];
    }
    detail::EditExec command(const char* sql, char* err, size_t cap) { return next(sql, err, cap); }
    detail::EditExec update(const EditStatement&, int64_t* count, char* err, size_t cap) {
        *count = counts[updates++];
        return next("UPDATE", err, cap);
    }
};

static void test_run_edit_batch(const EditBatch& batch) {
    using detail::EditExec;
    constexpr EditExec Ok = EditExec::Ok;
    constexpr EditExec Error = EditExec::Error;
    constexpr EditExec Lost = EditExec::Lost;
    const int64_t ones[] = {1, 1};
    EditResult r;
    {
        const EditExec a[] = {Ok, Ok, Ok, Ok};
        ScriptedEdit e{a, ones};
        detail::run_edit_batch(batch, e, &r);
        CHECK(r.committed && r.applied == 2 && r.failed == -1 && std::strcmp(e.log, "BEGIN UPDATE UPDATE COMMIT ") == 0);
    }
    {
        const EditExec a[] = {Ok, Ok, Ok, Ok};
        const int64_t gone[] = {1, 0};
        ScriptedEdit e{a, gone};
        detail::run_edit_batch(batch, e, &r);
        CHECK(!r.committed && r.applied == 0 && r.failed == 1 &&
              std::strcmp(r.message, "Nothing applied, row 2 changed or is gone") == 0 &&
              std::strcmp(e.log, "BEGIN UPDATE UPDATE ROLLBACK ") == 0);
    }
    {
        const EditExec a[] = {Ok, Error, Ok};
        ScriptedEdit e{a, ones};
        detail::run_edit_batch(batch, e, &r);
        CHECK(!r.committed && r.failed == 0 && std::strcmp(r.message, "Nothing applied, row 1: UPDATE failed") == 0 &&
              std::strcmp(e.log, "BEGIN UPDATE ROLLBACK ") == 0);
    }
    {
        const EditExec a[] = {Ok, Lost};
        ScriptedEdit e{a, ones};
        detail::run_edit_batch(batch, e, &r);
        CHECK(!r.committed && r.failed == 0 && std::strcmp(e.log, "BEGIN UPDATE ") == 0);
    }
    {
        const EditExec a[] = {Error};
        ScriptedEdit e{a, ones};
        detail::run_edit_batch(batch, e, &r);
        CHECK(!r.committed && r.failed == -1 && std::strcmp(r.message, "Nothing applied: BEGIN failed") == 0 &&
              std::strcmp(e.log, "BEGIN ") == 0);
    }
    {
        const EditExec a[] = {Ok, Ok, Ok};
        ScriptedEdit e{a, ones};
        e.stop_after = 1;
        detail::run_edit_batch(batch, e, &r);
        CHECK(!r.committed && r.cancelled && r.failed == -1 && std::strcmp(e.log, "BEGIN UPDATE ROLLBACK ") == 0);
    }
    {
        const EditExec a[] = {Ok, Ok, Ok, Lost};
        ScriptedEdit e{a, ones};
        detail::run_edit_batch(batch, e, &r);
        CHECK(!r.committed && r.failed == -1 && std::strncmp(r.message, "Connection lost during COMMIT", 29) == 0 &&
              std::strcmp(e.log, "BEGIN UPDATE UPDATE COMMIT ") == 0);
    }
    {
        const EditExec a[] = {Ok, Ok, Ok, Error, Ok};
        ScriptedEdit e{a, ones};
        detail::run_edit_batch(batch, e, &r);
        CHECK(!r.committed && std::strcmp(r.message, "Nothing applied: COMMIT failed") == 0 &&
              std::strcmp(e.log, "BEGIN UPDATE UPDATE COMMIT ROLLBACK ") == 0);
    }
}

static void test_edit_sql() {
    const char* const q = "sch\"x y";
    const char* const t = "t\"q x";
    static const char* const rows[][kCatalogColumns] = {
        {q, t, "table", "k1", "integer", "1", "2"},
        {q, t, "table", "k2", "text", "0", "1"},
        {q, t, "table", "na\"me", "text", "0", nullptr},
        {q, t, "table", "bin", "blob", "0", nullptr},
        {q, "nopk", "table", "a", "integer", "0", nullptr},
        {q, "mv", "matview", "a", "integer", "1", "1"},
        {q, "v", "view", "a", "integer", "0", nullptr},
    };
    TableStore cat;
    CHECK(fill_catalog(cat, rows, sizeof rows / sizeof rows[0]));
    SchemaModel model;
    CHECK(model.build(cat, false));
    const uint32_t table = find_node(model, t, SchemaNodeKind::Table);
    const uint32_t nopk = find_node(model, "nopk", SchemaNodeKind::Table);
    const uint32_t view = find_node(model, "v", SchemaNodeKind::View);
    CHECK(table != kNoNode && nopk != kNoNode && view != kNoNode);

    static const ResultCols cols[] = {
        {"k1", CellKind::Integer}, {"k2", CellKind::Text}, {"na\"me", CellKind::Text}, {"bin", CellKind::Blob}};
    static const char* const cells[] = {"7", "a'b", "old", "\x01\x02", "8", nullptr, "o2", nullptr};
    TableStore result;
    CHECK(fill_result(result, cols, 4, cells, 2));

    EditTarget target;
    CHECK(!target.assigned() && !target.bound() && !target.bind_result(result));
    CHECK(!target.assign(SqlDialect::Postgres, model, kNoNode) && target.reason()[0] != '\0');
    CHECK(!target.assign(SqlDialect::Postgres, model, model.node_count()));
    CHECK(target.assign(SqlDialect::Postgres, model, table));
    CHECK(target.assign(SqlDialect::Postgres, model, table + 1) && eq(target.object(), t) && eq(target.schema(), q));
    CHECK(target.key_count() == 2 && eq(target.key_name(0), "k2") && eq(target.key_name(1), "k1"));
    CHECK(target.bind_result(result) && target.bound() && target.key_column(0) == 1 && target.key_column(1) == 0);
    CHECK(EditTarget::column_editable(result, 0) && EditTarget::column_editable(result, 2) &&
          !EditTarget::column_editable(result, 3) && !EditTarget::column_editable(result, 4));

    EditTarget refused;
    CHECK(refused.assign(SqlDialect::Postgres, model, view) && !refused.bind_result(result) && refused.reason()[0] != '\0');
    const uint32_t matview = find_node(model, "mv", SchemaNodeKind::MatView);
    CHECK(matview != kNoNode && refused.assign(SqlDialect::Postgres, model, matview) && !refused.bind_result(result));
    CHECK(std::strstr(refused.reason(), "view") != nullptr);
    CHECK(refused.assign(SqlDialect::Postgres, model, nopk) && refused.key_count() == 0 && !refused.bind_result(result));
    CHECK(std::strstr(refused.reason(), "primary key") != nullptr);
    static const ResultCols lacking[] = {{"k1", CellKind::Integer}, {"na\"me", CellKind::Text}};
    static const char* const lacking_cells[] = {"1", "a"};
    TableStore partial;
    CHECK(fill_result(partial, lacking, 2, lacking_cells, 1));
    CHECK(target.bind_result(partial) == false && !target.bound() && std::strstr(target.reason(), "missing") != nullptr);
    static const ResultCols twice[] = {{"k1", CellKind::Integer}, {"k2", CellKind::Text}, {"k1", CellKind::Integer}};
    static const char* const twice_cells[] = {"1", "a", "1"};
    TableStore dup;
    CHECK(fill_result(dup, twice, 3, twice_cells, 1) && !target.bind_result(dup));
    CHECK(target.bind_result(result));
    {
        static char long_key[300];
        std::memset(long_key, 'k', sizeof long_key - 1);
        const char* const long_rows[][kCatalogColumns] = {{q, "long", "table", long_key, "integer", "1", "1"}};
        TableStore long_cat;
        SchemaModel long_model;
        CHECK(fill_catalog(long_cat, long_rows, 1) && long_model.build(long_cat, false));
        EditTarget too_long;
        CHECK(!too_long.assign(SqlDialect::Sqlite, long_model, find_node(long_model, "long", SchemaNodeKind::Table)) &&
              !too_long.bind_result(result) && std::strstr(too_long.reason(), "too large") != nullptr);
        long_cat.release();
    }

    EditSet edits;
    CHECK(edits.set(0, 2, sv("it's \\ x"), false));
    CHECK(edits.set(1, 2, StrView{nullptr, 0}, true));
    CHECK(edits.set(1, 0, sv("9"), false));
    Arena arena;
    EditBatch batch;
    CHECK(build_edit_batch(target, edits, result, arena, &batch) && batch.count == 2 && batch.dialect == SqlDialect::Postgres);
    if (batch.count == 2) {
        EditResult note;
        detail::edit_note_error(&note, &batch, 1, "ERROR:  boom\nDETAIL:  x\n");
        CHECK(std::strcmp(note.message, "Nothing applied, row 2: ERROR:  boom\nDETAIL:  x") == 0 && note.failed == 1);
        detail::edit_note_error(&note, nullptr, -1, "could not connect");
        CHECK(std::strcmp(note.message, "Nothing applied: could not connect") == 0 && note.failed == -1);
        detail::edit_note_count(&note, batch, 0, 2);
        CHECK(std::strcmp(note.message, "Nothing applied, row 1 matches 2 rows") == 0 && note.failed == 0);
        // Two-byte characters cut at the end of the message keep whole characters.
        char wide[701];
        for (int i = 0; i < 350; ++i) {
            wide[2 * i] = '\xC3';
            wide[2 * i + 1] = '\xA9';
        }
        wide[700] = '\0';
        detail::edit_note_error(&note, nullptr, -1, wide);
        const size_t n = std::strlen(note.message);
        CHECK(n > 400 && n < sizeof note.message && (n - std::strlen("Nothing applied: ")) % 2 == 0);
        test_run_edit_batch(batch);
    }
    if (batch.count == 2) {
        const char* s0 = "UPDATE \"sch\"\"x y\".\"t\"\"q x\" SET \"na\"\"me\" = $1 WHERE \"k2\" = $2 AND \"k1\" = $3";
        const char* s1 = "UPDATE \"sch\"\"x y\".\"t\"\"q x\" SET \"k1\" = $1, \"na\"\"me\" = $2 WHERE \"k2\" IS NULL AND \"k1\" = $3";
        CHECK(statement_is(batch.statements[0], s0, std::strlen(s0)) && batch.statements[0].row == 0);
        CHECK(statement_is(batch.statements[1], s1, std::strlen(s1)) && batch.statements[1].row == 1);
        const EditStatement& a = batch.statements[0];
        CHECK(a.param_count == 3 && param_is(a.params[0], "it's \\ x", CellKind::Text) &&
              param_is(a.params[1], "a'b", CellKind::Text) && param_is(a.params[2], "7", CellKind::Integer));
        CHECK(a.params[0].ptr == edits.find(0, 2)->value);
        CHECK(a.params[1].ptr != result.cell(0, 1).text.ptr);
        const EditStatement& b = batch.statements[1];
        CHECK(b.param_count == 3 && param_is(b.params[0], "9", CellKind::Text) && b.params[1].kind == CellKind::Null &&
              param_is(b.params[2], "8", CellKind::Integer));
    }

    CHECK(target.assign(SqlDialect::Sqlite, model, table) && eq(target.schema(), "") && target.bind_result(result));
    CHECK(build_edit_batch(target, edits, result, arena, &batch) && batch.count == 2 && batch.dialect == SqlDialect::Sqlite);
    if (batch.count == 2) {
        const char* s1 = "UPDATE \"t\"\"q x\" SET \"k1\" = ?1, \"na\"\"me\" = ?2 WHERE \"k2\" IS NULL AND \"k1\" = ?3";
        CHECK(statement_is(batch.statements[1], s1, std::strlen(s1)));
        CHECK(param_is(batch.statements[1].params[2], "8", CellKind::Integer));
    }

    TableStore mcat;
    static const char* const mrows[][kCatalogColumns] = {
        {"d b", "t`q", "table", "id", "int", "1", "1"},
        {"d b", "t`q", "table", "co`l x", "text", "0", nullptr},
    };
    CHECK(fill_catalog(mcat, mrows, 2));
    SchemaModel mmodel;
    CHECK(mmodel.build(mcat, false));
    static const ResultCols mcols[] = {{"id", CellKind::Integer}, {"co`l x", CellKind::Text}};
    static const char* const mcells[] = {"5", "a", nullptr, "b"};
    TableStore mresult;
    CHECK(fill_result(mresult, mcols, 2, mcells, 2));
    EditTarget mt;
    CHECK(mt.assign(SqlDialect::Mysql, mmodel, find_node(mmodel, "t`q", SchemaNodeKind::Table)) && mt.bind_result(mresult));
    EditSet medits;
    CHECK(medits.set(0, 1, sv("v"), false));
    CHECK(medits.set(1, 0, sv("6"), false));
    CHECK(build_edit_batch(mt, medits, mresult, arena, &batch) && batch.count == 2 && batch.dialect == SqlDialect::Mysql);
    if (batch.count == 2) {
        static const char head[] = "UPDATE `d b`.`t``q` SET `co``l x` = ";
        static const char mid[] = " WHERE `id` = ";
        const size_t hl = sizeof head - 1;
        const size_t ml = sizeof mid - 1;
        const StrView s0 = batch.statements[0].sql;
        CHECK(s0.len == hl + 1 + ml + 1 && std::memcmp(s0.ptr, head, hl) == 0 && s0.ptr[hl] == '\0');
        CHECK(std::memcmp(s0.ptr + hl + 1, mid, ml) == 0 && s0.ptr[s0.len - 1] == '\0' && s0.ptr[s0.len] == '\0');
        CHECK(batch.statements[0].param_count == 2 && param_is(batch.statements[0].params[0], "v", CellKind::Text) &&
              param_is(batch.statements[0].params[1], "5", CellKind::Integer));
        static const char tail[] = "UPDATE `d b`.`t``q` SET `id` = ";
        static const char nul[] = " WHERE `id` IS NULL";
        const StrView s1 = batch.statements[1].sql;
        CHECK(s1.len == sizeof tail - 1 + 1 + sizeof nul - 1 && std::memcmp(s1.ptr, tail, sizeof tail - 1) == 0);
        CHECK(std::memcmp(s1.ptr + sizeof tail, nul, sizeof nul - 1) == 0 && batch.statements[1].param_count == 1);
    }

    EditSet none;
    CHECK(target.assign(SqlDialect::Postgres, model, table) && target.bind_result(result));
    CHECK(!build_edit_batch(target, none, result, arena, &batch) && batch.count == 0 && batch.error[0] != '\0');
    EditSet blob;
    CHECK(blob.set(0, 3, sv("x"), false) && !build_edit_batch(target, blob, result, arena, &batch));
    EditSet far;
    CHECK(far.set(2, 0, sv("x"), false) && !build_edit_batch(target, far, result, arena, &batch));
    CHECK(far.remove(2, 0) && far.set(0, 9, sv("x"), false) && !build_edit_batch(target, far, result, arena, &batch));
    EditTarget unbound;
    CHECK(!build_edit_batch(unbound, edits, result, arena, &batch));
    CHECK(refused.assign(SqlDialect::Postgres, model, view) && !build_edit_batch(refused, edits, result, arena, &batch));

    model.clear();
    cat.release();
    CHECK(target.bind_result(result) && eq(target.object(), t) && eq(target.key_name(0), "k2"));

    char longname[300];
    std::memset(longname, 'n', sizeof longname - 1);
    longname[sizeof longname - 1] = '\0';
    const char* const lrows[][kCatalogColumns] = {{"s", longname, "table", "id", "int", "1", "1"}};
    TableStore lcat;
    SchemaModel lmodel;
    CHECK(fill_catalog(lcat, lrows, 1) && lmodel.build(lcat, false));
    CHECK(!target.assign(SqlDialect::Postgres, lmodel, find_node(lmodel, longname, SchemaNodeKind::Table)));
    lmodel.clear();
    arena.release();
}

template <class Session>
static bool apply_wait(Session& s, const EditBatch& batch, int max_ms = 30000) {
    if (!s.apply_async(&batch)) {
        return false;
    }
    for (int i = 0; i < max_ms && s.running(); i++) {
        usleep(1000);
    }
    return !s.running();
}

static uint32_t col_of(const TableStore& st, const char* name) {
    for (uint32_t c = 0; c < st.column_count(); c++) {
        if (eq(st.column(c).name, name)) {
            return c;
        }
    }
    return UINT32_MAX;
}

static bool text_is(TableStore& st, uint64_t row, uint32_t col, const char* want) {
    const Cell c = st.cell(row, col);
    return c.kind != CellKind::Null && eq(c.text, want);
}

static bool null_at(TableStore& st, uint64_t row, uint32_t col) { return st.cell(row, col).kind == CellKind::Null; }

struct EditLive {
    SqlDialect dialect;
    // Quoted and qualified; columns id (key), name, note, n.
    const char* table;
    // Rows: (1, one, NULL, 10), (2, two, '', 20), (3, three, x, 30).
    bool mysql;
    bool pg;
    // A statement that runs for a while, or null.
    const char* sleep_sql;
};

template <class Session>
static void edit_flow(Session& s, Session& other, EditTarget& target, const EditLive& live) {
    char sql[512];
    TableStore shown;
    TableStore check;
    auto load = [&] {
        std::snprintf(sql, sizeof sql, "SELECT * FROM %s ORDER BY id", live.table);
        CHECK(session_run(s, sql, &shown) && shown.load_state() == LoadState::Done);
        CHECK(target.bind_result(shown));
    };
    auto fresh = [&] {
        std::snprintf(sql, sizeof sql, "SELECT id, name, note, n FROM %s ORDER BY id", live.table);
        CHECK(session_run(other, sql, &check) && check.load_state() == LoadState::Done);
    };
    Arena arena;
    EditSet edits;
    EditBatch batch;

    load();
    const uint32_t name = col_of(shown, "name");
    const uint32_t note = col_of(shown, "note");
    const uint32_t id = col_of(shown, "id");
    const uint32_t n = col_of(shown, "n");
    CHECK(name != UINT32_MAX && note != UINT32_MAX && id != UINT32_MAX && n != UINT32_MAX && shown.row_count() == 3);
    CHECK(target.key_count() == 1 && target.key_column(0) == id);

    const char* tricky = "O'Brien \\ \"q\" \\' x";
    CHECK(edits.set(0, name, sv(tricky), false) && edits.set(0, note, sv(""), false) &&
          edits.set(1, note, StrView{nullptr, 0}, true));
    CHECK(build_edit_batch(target, edits, shown, arena, &batch) && batch.count == 2);
    CHECK(apply_wait(s, batch));
    CHECK(s.edit_result().committed && s.edit_result().failed == -1 && s.edit_result().applied == 2 &&
          !s.edit_result().cancelled);
    CHECK(s.summary().tx == TxState::Idle && !s.summary().connection_lost);
    fresh();
    CHECK(text_is(check, 0, 1, tricky) && text_is(check, 0, 2, "") && null_at(check, 1, 2));
    CHECK(text_is(check, 1, 1, "two") && text_is(check, 2, 1, "three") && text_is(check, 2, 2, "x"));

    if (live.mysql) {
        // The escaping follows the sql_mode the last OK packet reported.
        CHECK(session_run(s, "SET SESSION sql_mode = CONCAT(@@sql_mode, ',NO_BACKSLASH_ESCAPES')", &shown));
        CHECK(session_run(s, "SELECT @@sql_mode LIKE '%NO_BACKSLASH_ESCAPES%'", &shown) && text_is(shown, 0, 0, "1"));
        load();
        edits.clear(false);
        const char* nb = "a\\b\\'c\\\\d'e";
        CHECK(edits.set(1, name, sv(nb), false) && build_edit_batch(target, edits, shown, arena, &batch));
        CHECK(apply_wait(s, batch) && s.edit_result().committed);
        fresh();
        CHECK(text_is(check, 1, 1, nb));
        CHECK(session_run(s, "SET SESSION sql_mode = REPLACE(@@sql_mode, 'NO_BACKSLASH_ESCAPES', '')", &shown));
        load();
        edits.clear(false);
        CHECK(edits.set(1, name, sv("two"), false) && build_edit_batch(target, edits, shown, arena, &batch));
        CHECK(apply_wait(s, batch) && s.edit_result().committed);
    }

    load();
    edits.clear(false);
    CHECK(edits.set(2, n, sv("30"), false) && build_edit_batch(target, edits, shown, arena, &batch));
    CHECK(apply_wait(s, batch) && s.edit_result().committed && s.edit_result().applied == 1);
    edits.clear(false);
    CHECK(edits.set(2, id, sv("30"), false) && edits.set(2, name, sv("thirty"), false));
    CHECK(build_edit_batch(target, edits, shown, arena, &batch) && batch.count == 1);
    CHECK(apply_wait(s, batch) && s.edit_result().committed && s.edit_result().applied == 1);
    fresh();
    CHECK(check.row_count() == 3 && text_is(check, 2, 0, "30") && text_is(check, 2, 1, "thirty"));

    load();
    edits.clear(false);
    CHECK(edits.set(0, name, sv("changed"), false) && edits.set(1, name, sv("lost"), false));
    CHECK(build_edit_batch(target, edits, shown, arena, &batch) && batch.count == 2);
    std::snprintf(sql, sizeof sql, "DELETE FROM %s WHERE id = 2", live.table);
    CHECK(session_run(other, sql, &check) && check.load_state() == LoadState::Done);
    CHECK(apply_wait(s, batch));
    const EditResult& gone = s.edit_result();
    CHECK(!gone.committed && gone.failed == 1 && gone.applied == 0 && !gone.cancelled);
    CHECK(std::strcmp(gone.message, "Nothing applied, row 2 changed or is gone") == 0);
    CHECK(s.summary().tx == TxState::Idle);
    fresh();
    CHECK(check.row_count() == 2 && !text_is(check, 0, 1, "changed") && text_is(check, 0, 1, tricky));

    std::snprintf(sql, sizeof sql, "INSERT INTO %s (id, name, note, n) VALUES (2, 'two', NULL, 20)", live.table);
    CHECK(session_run(other, sql, &check) && check.load_state() == LoadState::Done);
    load();
    edits.clear(false);
    CHECK(edits.set(0, name, sv("first"), false) && edits.set(1, id, sv("1"), false));
    CHECK(build_edit_batch(target, edits, shown, arena, &batch) && batch.count == 2);
    CHECK(apply_wait(s, batch));
    const EditResult& dup = s.edit_result();
    CHECK(!dup.committed && dup.failed == 1 && dup.applied == 0 && !dup.cancelled);
    CHECK(std::strncmp(dup.message, "Nothing applied, row 2: ", 24) == 0 &&
          (std::strstr(dup.message, "uplicate") != nullptr || std::strstr(dup.message, "UNIQUE") != nullptr));
    CHECK(s.summary().tx == TxState::Idle);
    fresh();
    CHECK(check.row_count() == 3 && text_is(check, 0, 1, tricky) && text_is(check, 1, 0, "2"));
    std::printf("edit: duplicate key: %s\n", dup.message);

    if (live.pg) {
        load();
        edits.clear(false);
        CHECK(edits.set(0, name, sv("first"), false) && edits.set(1, n, sv(""), false));
        CHECK(build_edit_batch(target, edits, shown, arena, &batch));
        CHECK(apply_wait(s, batch));
        CHECK(!s.edit_result().committed && s.edit_result().failed == 1 &&
              std::strstr(s.edit_result().message, "integer") != nullptr);
        fresh();
        CHECK(text_is(check, 0, 1, tricky) && text_is(check, 1, 3, "20"));
        std::printf("edit: empty text into an integer: %s\n", s.edit_result().message);
    }

    load();
    edits.clear(false);
    CHECK(edits.set(0, name, sv("t"), false) && build_edit_batch(target, edits, shown, arena, &batch));
    CHECK(session_run(s, "BEGIN", &check) && s.summary().tx == TxState::Open);
    CHECK(!s.apply_async(&batch) && s.error().len > 0);
    CHECK(session_run(s, "ROLLBACK", &check) && s.summary().tx == TxState::Idle);
    if (live.sleep_sql != nullptr) {
        CHECK(s.run_async(sv(live.sleep_sql), &check));
        CHECK(!s.apply_async(&batch) && s.error().len > 0);
        s.cancel();
        for (int i = 0; i < 10000 && s.running(); i++) {
            usleep(1000);
        }
        CHECK(!s.running());
    }
    CHECK(!s.apply_async(nullptr));

    load();
    edits.clear(false);
    CHECK(edits.set(0, name, sv("blocked"), false) && build_edit_batch(target, edits, shown, arena, &batch));
    CHECK(session_run(other, "BEGIN", &check));
    std::snprintf(sql, sizeof sql, "UPDATE %s SET name = name WHERE id = 1", live.table);
    CHECK(session_run(other, sql, &check));
    CHECK(s.apply_async(&batch));
    usleep(400000);
    CHECK(s.running());
    const auto t0 = std::chrono::steady_clock::now();
    s.cancel();
    for (int i = 0; i < 5000 && s.running(); i++) {
        usleep(1000);
    }
    const double ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
    CHECK(!s.running() && ms < 3000);
    CHECK(s.edit_result().cancelled && !s.edit_result().committed && s.edit_result().applied == 0);
    CHECK(s.summary().tx == TxState::Idle);
    CHECK(session_run(other, "ROLLBACK", &check));
    std::printf("edit: cancel of a blocked update took %.1f ms\n", ms);
    fresh();
    CHECK(text_is(check, 0, 1, tricky));
    CHECK(apply_wait(s, batch) && s.edit_result().committed);
    fresh();
    CHECK(text_is(check, 0, 1, "blocked"));

    shown.release();
    check.release();
    arena.release();
}

// Kills the session's own connection from another one; the next apply reconnects.
template <class Session>
static void edit_lost(Session& s, Session& other, EditTarget& target, const EditLive& live, const char* id_sql,
                      const char* kill_format) {
    char sql[512];
    TableStore shown;
    TableStore scratch;
    Arena arena;
    EditSet edits;
    EditBatch batch;
    std::snprintf(sql, sizeof sql, "SELECT * FROM %s ORDER BY id", live.table);
    CHECK(session_run(s, sql, &shown) && target.bind_result(shown));
    CHECK(edits.set(0, col_of(shown, "name"), sv("after kill"), false) && build_edit_batch(target, edits, shown, arena, &batch));
    CHECK(session_run(s, id_sql, &scratch) && scratch.row_count() == 1);
    std::snprintf(sql, sizeof sql, kill_format, static_cast<int>(scratch.cell(0, 0).text.len),
                  scratch.cell(0, 0).text.ptr);
    CHECK(session_run(other, sql, &scratch));
    usleep(300000);
    CHECK(apply_wait(s, batch));
    CHECK(!s.edit_result().committed && s.edit_result().failed == -1 && s.edit_result().message[0] != '\0');
    CHECK(s.summary().connection_lost);
    std::printf("edit: connection killed: %s\n", s.edit_result().message);
    CHECK(apply_wait(s, batch) && s.edit_result().committed && !s.summary().connection_lost);
    shown.release();
    scratch.release();
    arena.release();
}

static void test_edit_sqlite() {
    const char* tmp = std::getenv("TMPDIR");
    char path[1024];
    std::snprintf(path, sizeof path, "%s/rova_edit_test_%d.db", tmp != nullptr && *tmp != '\0' ? tmp : "/tmp",
                  static_cast<int>(getpid()));
    unlink(path);
    sqlite3* db = nullptr;
    CHECK(sqlite3_open(path, &db) == SQLITE_OK);
    exec_ok(db, "CREATE TABLE \"rova edit\" (id INTEGER PRIMARY KEY, name TEXT, note TEXT, n INTEGER); "
                "INSERT INTO \"rova edit\" VALUES (1, 'one', NULL, 10), (2, 'two', '', 20), (3, 'three', 'x', 30)");
    sqlite3_close(db);

    CatalogLoader loader;
    SchemaModel model;
    CHECK(load_catalog(loader, [&] { return loader.load_sqlite(path); }, model, true));
    EditTarget target;
    CHECK(target.assign(SqlDialect::Sqlite, model, find_node(model, "rova edit", SchemaNodeKind::Table)));
    model.clear();
    loader.close();

    SqliteSession s;
    SqliteSession other;
    CHECK(s.open(path) && other.open(path));
    EditLive live = {SqlDialect::Sqlite, "\"rova edit\"", false, false, nullptr};
    edit_flow(s, other, target, live);

    // The progress handler stops an UPDATE whose trigger runs for minutes; SQLite rolls the transaction back itself.
    TableStore slow;
    CHECK(sqlite3_open(path, &db) == SQLITE_OK);
    exec_ok(db, "CREATE TABLE sink (c); CREATE TABLE big (x); "
                "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 3000) "
                "INSERT INTO big SELECT x FROM c; "
                "CREATE TRIGGER slow AFTER UPDATE ON \"rova edit\" BEGIN "
                "INSERT INTO sink SELECT count(*) FROM big a, big b, big c; END");
    sqlite3_close(db);
    CHECK(session_run(s, "SELECT * FROM \"rova edit\" ORDER BY id", &slow) && target.bind_result(slow));
    {
        EditSet edits;
        Arena arena;
        EditBatch batch;
        CHECK(edits.set(0, col_of(slow, "name"), sv("slow"), false) && build_edit_batch(target, edits, slow, arena, &batch));
        CHECK(s.apply_async(&batch));
        usleep(300000);
        CHECK(s.running());
        const auto t0 = std::chrono::steady_clock::now();
        s.cancel();
        for (int i = 0; i < 5000 && s.running(); i++) {
            usleep(1000);
        }
        const double ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
        CHECK(!s.running() && ms < 3000);
        CHECK(s.edit_result().cancelled && !s.edit_result().committed && s.edit_result().applied == 0);
        CHECK(s.summary().tx == TxState::Idle);
        std::printf("edit: cancel of a running sqlite update took %.1f ms\n", ms);
        CHECK(session_run(other, "SELECT name FROM \"rova edit\" WHERE id = 1", &slow) && !text_is(slow, 0, 0, "slow"));
        CHECK(session_run(other, "DROP TRIGGER slow", &slow));
        CHECK(apply_wait(s, batch) && s.edit_result().committed);
        arena.release();
    }
    slow.release();

    TableStore store;
    CHECK(session_run(s, "CREATE TABLE kinds (a, b, v TEXT, PRIMARY KEY (a, b))", &store));
    CHECK(session_run(s, "INSERT INTO kinds VALUES (1.5, x'00ff', 'p'), (2, NULL, 'q'), ('t', 3, 'r')", &store));
    CHECK(session_run(s, "SELECT * FROM kinds ORDER BY v", &store) && store.row_count() == 3);
    TableStore kcat;
    static const char* const krows[][kCatalogColumns] = {
        {nullptr, "kinds", "table", "a", "", "0", "1"}, {nullptr, "kinds", "table", "b", "", "0", "2"},
        {nullptr, "kinds", "table", "v", "TEXT", "0", nullptr}};
    CHECK(fill_catalog(kcat, krows, 3));
    SchemaModel kmodel;
    CHECK(kmodel.build(kcat, true));
    EditTarget kt;
    CHECK(kt.assign(SqlDialect::Sqlite, kmodel, find_node(kmodel, "kinds", SchemaNodeKind::Table)) && kt.bind_result(store));
    EditSet edits;
    Arena arena;
    EditBatch batch;
    for (uint64_t r = 0; r < 3; r++) {
        CHECK(edits.set(r, 2, sv("done"), false));
    }
    CHECK(build_edit_batch(kt, edits, store, arena, &batch) && batch.count == 3);
    CHECK(apply_wait(s, batch) && s.edit_result().committed && s.edit_result().applied == 3);
    CHECK(session_run(s, "SELECT count(*) FROM kinds WHERE v = 'done'", &store) && text_is(store, 0, 0, "3"));
    arena.release();
    kmodel.clear();
    store.release();
    s.close();
    other.close();
    unlink(path);
}

static void test_edit_pg() {
    const char* conninfo = std::getenv("ROVA_TEST_PG_CONNINFO");
    if (!PgSession::available() || conninfo == nullptr || *conninfo == '\0') {
        std::printf("pg edit: skipped\n");
        return;
    }
    char table[64];
    std::snprintf(table, sizeof table, "rova_edit_%d", static_cast<int>(getpid()));
    char sql[512];
    PgSession s;
    PgSession other;
    TableStore store;
    CHECK(s.open(conninfo) && other.open(conninfo));
    std::snprintf(sql, sizeof sql, "DROP TABLE IF EXISTS %s", table);
    CHECK(session_run(other, sql, &store));
    std::snprintf(sql, sizeof sql,
                  "CREATE TABLE %s (id int PRIMARY KEY, name text, note text, n int); "
                  "INSERT INTO %s VALUES (1, 'one', NULL, 10), (2, 'two', '', 20), (3, 'three', 'x', 30)",
                  table, table);
    CHECK(session_run(other, sql, &store) && store.load_state() == LoadState::Done);

    CatalogLoader loader;
    SchemaModel model;
    CHECK(load_catalog(loader, [&] { return loader.load_postgres(conninfo); }, model, false));
    EditTarget target;
    CHECK(target.assign(SqlDialect::Postgres, model, find_node(model, table, SchemaNodeKind::Table)));
    model.clear();
    loader.close();
    char quoted[96];
    std::snprintf(quoted, sizeof quoted, "public.%s", table);
    EditLive live = {SqlDialect::Postgres, quoted, false, true, "SELECT pg_sleep(30)"};
    edit_flow(s, other, target, live);
    edit_lost(s, other, target, live, "SELECT pg_backend_pid()", "SELECT pg_terminate_backend(%.*s)");

    std::snprintf(sql, sizeof sql, "DROP TABLE %s", table);
    CHECK(session_run(other, sql, &store) && store.load_state() == LoadState::Done);
    store.release();
    s.close();
    other.close();
}

static void test_edit_mysql() {
    const char* url = std::getenv("ROVA_TEST_MYSQL_URL");
    if (!MysqlSession::available() || url == nullptr || *url == '\0') {
        std::printf("mysql edit: skipped\n");
        return;
    }
    char table[64];
    std::snprintf(table, sizeof table, "rova_edit_%d", static_cast<int>(getpid()));
    char sql[512];
    MysqlSession s;
    MysqlSession other;
    TableStore store;
    CHECK(s.open(url) && other.open(url));
    std::snprintf(sql, sizeof sql, "DROP TABLE IF EXISTS %s", table);
    CHECK(session_run(other, sql, &store));
    std::snprintf(sql, sizeof sql,
                  "CREATE TABLE %s (id int PRIMARY KEY, name text, note text, n int); "
                  "INSERT INTO %s VALUES (1, 'one', NULL, 10), (2, 'two', '', 20), (3, 'three', 'x', 30)",
                  table, table);
    CHECK(session_run(other, sql, &store) && store.load_state() == LoadState::Done);

    CatalogLoader loader;
    SchemaModel model;
    CHECK(load_catalog(loader, [&] { return loader.load_mysql(url); }, model, false));
    EditTarget target;
    CHECK(target.assign(SqlDialect::Mysql, model, find_node(model, table, SchemaNodeKind::Table)));
    model.clear();
    loader.close();
    EditLive live = {SqlDialect::Mysql, table, true, false, "SELECT SLEEP(30)"};
    edit_flow(s, other, target, live);
    edit_lost(s, other, target, live, "SELECT CONNECTION_ID()", "KILL %.*s");

    std::snprintf(sql, sizeof sql, "DROP TABLE %s", table);
    CHECK(session_run(other, sql, &store) && store.load_state() == LoadState::Done);
    store.release();
    s.close();
    other.close();
}

static void test_table_design() {
    TableDesign d;
    CHECK(!d.ready() && !d.set_name(sv("x")));
    CHECK(d.reset(sv("bigint"), true) && d.ready() && d.column_count() == 1);
    const DesignColumn& id = d.column(0);
    CHECK(eq(id.name, "id") && eq(id.type, "bigint") && id.key == 1 && id.not_null && id.auto_increment);
    CHECK(id.name.ptr[id.name.len] == '\0' && d.name().len == 0 && d.key_count() == 1 && d.key_column(1) == 0);
    const uint64_t before = d.revision();
    CHECK(!d.set_name(StrView{"a\0b", 3}) && d.refusal() == DesignRefusal::NulByte && d.revision() == before);
    CHECK(d.set_name(sv("orders")) && eq(d.name(), "orders") && d.refusal() == DesignRefusal::None);
    CHECK(d.revision() > before);
    CHECK(d.insert_column(1, sv("text")) && d.column_count() == 2);
    CHECK(d.column(1).name.len == 0 && eq(d.column(1).type, "text") && d.column(1).key == 0 && !d.column(1).not_null);
    CHECK(d.set_text(1, DesignText::Name, sv("b")) && d.set_text(1, DesignText::Default, sv("'x'")));
    CHECK(d.set_text(1, DesignText::Comment, sv("note")) && eq(d.column(1).comment, "note"));
    CHECK(!d.set_text(2, DesignText::Name, sv("c")) && !d.set_text(1, DesignText::Type, StrView{"\0", 1}));
    CHECK(eq(d.column(1).type, "text"));
    d.toggle_key(1);
    CHECK(d.column(1).key == 2 && d.column(1).not_null && d.key_count() == 2 && d.key_column(2) == 1);
    d.toggle_key(0);
    CHECK(d.column(0).key == 0 && d.column(1).key == 1 && d.key_column(1) == 1 && d.key_column(2) == 2);
    d.toggle_key(0);
    CHECK(d.column(0).key == 2 && d.key_column(2) == 0);
    CHECK(d.insert_column(0, sv("int")) && d.set_text(0, DesignText::Name, sv("a")));
    CHECK(eq(d.column(0).name, "a") && eq(d.column(1).name, "id") && eq(d.column(2).name, "b"));
    CHECK(d.move_column(0, 2) && eq(d.column(0).name, "id") && eq(d.column(1).name, "b") && eq(d.column(2).name, "a"));
    CHECK(d.move_column(2, 0) && eq(d.column(0).name, "a") && eq(d.column(2).name, "b"));
    CHECK(!d.move_column(3, 0) && d.move_column(1, 1));
    CHECK(d.column(1).key == 2 && d.column(2).key == 1);
    CHECK(d.remove_column(2) && d.column_count() == 2 && d.column(1).key == 1 && d.key_count() == 1);
    CHECK(!d.remove_column(2));
    d.toggle_not_null(0);
    CHECK(d.column(0).not_null);
    d.toggle_auto_increment(0);
    CHECK(d.column(0).auto_increment && d.column(0).not_null);
    d.toggle_not_null(0);
    d.toggle_auto_increment(0);
    CHECK(!d.column(0).auto_increment && !d.column(0).not_null);
    while (d.column_count() < kMaxDesignColumns) {
        if (!d.insert_column(d.column_count(), sv("int"))) {
            break;
        }
    }
    CHECK(d.column_count() == kMaxDesignColumns && !d.insert_column(0, sv("int")));
    CHECK(!d.insert_column(kMaxDesignColumns + 1, sv("int")));
    CHECK(d.reset(sv("INTEGER"), false) && d.column_count() == 1 && !d.column(0).auto_increment && d.name().len == 0);
    d.release();
    CHECK(!d.ready() && d.column_count() == 0);
}

// orders-like design: id key and auto increment with a comment, a NOT NULL column with a default, a plain one.
static void fill_design(TableDesign& d, SqlDialect dialect, const char* name, const char* text_type) {
    CHECK(d.reset(design_id_type(dialect), true) && d.set_name(sv(name)));
    CHECK(d.set_text(0, DesignText::Comment, sv("it's a \\ path")));
    CHECK(d.insert_column(1, sv(text_type)) && d.set_text(1, DesignText::Name, sv("na\"me")));
    CHECK(d.set_text(1, DesignText::Default, sv("  'x'  ")));
    d.toggle_not_null(1);
    CHECK(d.insert_column(2, sv("int")) && d.set_text(2, DesignText::Name, sv("n")) &&
          d.set_text(2, DesignText::Default, sv("0")));
}

static bool problem_is(SqlDialect dialect, StrView schema, const TableDesign& d, Arena& arena, const char* want) {
    EditBatch batch;
    char problem[kDesignProblemCap];
    const bool built = build_create_table(dialect, schema, d, arena, &batch, problem, sizeof problem);
    if (built || std::strcmp(problem, want) != 0) {
        std::printf("  problem: built %d, got \"%s\", want \"%s\"\n", built ? 1 : 0, problem, want);
        return false;
    }
    return batch.count == 0 && batch.statements == nullptr;
}

static bool builds(SqlDialect dialect, StrView schema, const TableDesign& d, Arena& arena) {
    EditBatch batch;
    char problem[kDesignProblemCap];
    const bool built = build_create_table(dialect, schema, d, arena, &batch, problem, sizeof problem);
    if (!built) {
        std::printf("  build failed: %s\n", problem);
    }
    return built;
}

static void test_ddl() {
    Arena arena;
    TableDesign d;
    EditBatch batch;
    char problem[kDesignProblemCap];

    fill_design(d, SqlDialect::Postgres, "o\"r", "text");
    CHECK(build_create_table(SqlDialect::Postgres, sv("s\"x"), d, arena, &batch, problem, sizeof problem));
    CHECK(batch.schema_change && batch.dialect == SqlDialect::Postgres && batch.count == 2 && problem[0] == '\0');
    CHECK(eq(batch.statements[0].sql, "CREATE TABLE \"s\"\"x\".\"o\"\"r\" (\n"
                                      "  \"id\" bigint NOT NULL GENERATED BY DEFAULT AS IDENTITY,\n"
                                      "  \"na\"\"me\" text NOT NULL DEFAULT 'x',\n"
                                      "  \"n\" int DEFAULT 0,\n"
                                      "  PRIMARY KEY (\"id\")\n"
                                      ")"));
    CHECK(eq(batch.statements[1].sql, "COMMENT ON COLUMN \"s\"\"x\".\"o\"\"r\".\"id\" IS E'it''s a \\\\ path'"));
    CHECK(batch.statements[0].param_count == 0 && batch.statements[1].param_count == 0);
    CHECK(batch.statements[0].sql.ptr[batch.statements[0].sql.len] == '\0');
    CHECK(d.set_text(0, DesignText::Comment, sv("plain 'one'")));
    CHECK(build_create_table(SqlDialect::Postgres, sv("public"), d, arena, &batch, problem, sizeof problem));
    CHECK(eq(batch.statements[1].sql, "COMMENT ON COLUMN \"public\".\"o\"\"r\".\"id\" IS 'plain ''one'''"));
    StrView text{};
    CHECK(format_batch_sql(batch, arena, &text));
    CHECK(eq(text, "CREATE TABLE \"public\".\"o\"\"r\" (\n"
                   "  \"id\" bigint NOT NULL GENERATED BY DEFAULT AS IDENTITY,\n"
                   "  \"na\"\"me\" text NOT NULL DEFAULT 'x',\n"
                   "  \"n\" int DEFAULT 0,\n"
                   "  PRIMARY KEY (\"id\")\n"
                   ");\n"
                   "COMMENT ON COLUMN \"public\".\"o\"\"r\".\"id\" IS 'plain ''one''';\n"));

    fill_design(d, SqlDialect::Mysql, "o`r", "varchar(20)");
    CHECK(build_create_table(SqlDialect::Mysql, sv("s`x"), d, arena, &batch, problem, sizeof problem));
    CHECK(batch.count == 1 && batch.statements[0].param_count == 1);
    CHECK(eq_bytes(batch.statements[0].sql,
                   "CREATE TABLE `s``x`.`o``r` (\n"
                   "  `id` bigint NOT NULL AUTO_INCREMENT COMMENT \0,\n"
                   "  `na\"me` varchar(20) NOT NULL DEFAULT 'x',\n"
                   "  `n` int DEFAULT 0,\n"
                   "  PRIMARY KEY (`id`)\n"
                   ")",
                   batch.statements[0].sql.len));
    const EditParam& comment = batch.statements[0].params[0];
    CHECK(eq(StrView{comment.ptr, comment.len}, "it's a \\ path") && comment.ptr[comment.len] == '\0');
    CHECK(comment.kind == CellKind::Text && comment.ptr != d.column(0).comment.ptr);
    CHECK(format_batch_sql(batch, arena, &text));
    CHECK(eq(text, "CREATE TABLE `s``x`.`o``r` (\n"
                   "  `id` bigint NOT NULL AUTO_INCREMENT COMMENT 'it''s a \\\\ path',\n"
                   "  `na\"me` varchar(20) NOT NULL DEFAULT 'x',\n"
                   "  `n` int DEFAULT 0,\n"
                   "  PRIMARY KEY (`id`)\n"
                   ");\n"));

    fill_design(d, SqlDialect::Sqlite, "o\"r", "TEXT");
    CHECK(build_create_table(SqlDialect::Sqlite, sv("ignored"), d, arena, &batch, problem, sizeof problem));
    CHECK(batch.count == 1 && batch.statements[0].param_count == 0);
    CHECK(eq(batch.statements[0].sql, "CREATE TABLE \"o\"\"r\" (\n"
                                      "  \"id\" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,\n"
                                      "  \"na\"\"me\" TEXT NOT NULL DEFAULT 'x',\n"
                                      "  \"n\" int DEFAULT 0\n"
                                      ")"));
    d.toggle_auto_increment(0);
    d.toggle_key(2);
    CHECK(build_create_table(SqlDialect::Sqlite, sv(""), d, arena, &batch, problem, sizeof problem));
    CHECK(eq(batch.statements[0].sql, "CREATE TABLE \"o\"\"r\" (\n"
                                      "  \"id\" INTEGER NOT NULL,\n"
                                      "  \"na\"\"me\" TEXT NOT NULL DEFAULT 'x',\n"
                                      "  \"n\" int NOT NULL DEFAULT 0,\n"
                                      "  PRIMARY KEY (\"id\", \"n\")\n"
                                      ")"));
    d.toggle_auto_increment(0);
    CHECK(problem_is(SqlDialect::Sqlite, sv(""), d, arena,
                     "Column id can auto increment only as the only key column, of type INTEGER"));
    d.toggle_key(2);
    CHECK(builds(SqlDialect::Sqlite, sv(""), d, arena));
    CHECK(d.set_text(0, DesignText::Type, sv("int")));
    CHECK(problem_is(SqlDialect::Sqlite, sv(""), d, arena,
                     "Column id can auto increment only as the only key column, of type INTEGER"));
    CHECK(d.set_text(0, DesignText::Type, sv(" integer ")) && builds(SqlDialect::Sqlite, sv(""), d, arena));
    CHECK(d.set_text(2, DesignText::Type, sv("")));
    CHECK(build_create_table(SqlDialect::Sqlite, sv(""), d, arena, &batch, problem, sizeof problem));
    CHECK(eq(batch.statements[0].sql, "CREATE TABLE \"o\"\"r\" (\n"
                                      "  \"id\" integer NOT NULL PRIMARY KEY AUTOINCREMENT,\n"
                                      "  \"na\"\"me\" TEXT NOT NULL DEFAULT 'x',\n"
                                      "  \"n\" NOT NULL DEFAULT 0\n"
                                      ")"));

    fill_design(d, SqlDialect::Postgres, "t", "text");
    CHECK(problem_is(SqlDialect::Postgres, sv(""), d, arena, "There is no schema for the table"));
    CHECK(d.set_name(sv("")) && problem_is(SqlDialect::Postgres, sv("s"), d, arena, "Name the table"));
    char longname[80];
    std::memset(longname, 'n', 64);
    longname[64] = '\0';
    CHECK(d.set_name(sv(longname)) &&
          problem_is(SqlDialect::Postgres, sv("s"), d, arena, "The name is longer than the 63 bytes PostgreSQL keeps"));
    CHECK(builds(SqlDialect::Mysql, sv("s"), d, arena));
    longname[63] = '\0';
    CHECK(d.set_name(sv(longname)) && builds(SqlDialect::Postgres, sv("s"), d, arena));
    CHECK(d.set_name(sv("t")) && d.set_text(2, DesignText::Name, sv("")));
    CHECK(problem_is(SqlDialect::Postgres, sv("s"), d, arena, "Column 3 has no name"));
    CHECK(d.set_text(2, DesignText::Name, sv("N")) && builds(SqlDialect::Postgres, sv("s"), d, arena));
    CHECK(d.set_text(2, DesignText::Name, sv("NA\"ME")) && builds(SqlDialect::Postgres, sv("s"), d, arena));
    CHECK(problem_is(SqlDialect::Mysql, sv("s"), d, arena, "Column NA\"ME appears twice"));
    CHECK(problem_is(SqlDialect::Sqlite, sv(""), d, arena, "Column NA\"ME appears twice"));
    CHECK(d.set_text(2, DesignText::Name, sv("n")) && d.set_text(2, DesignText::Type, sv("  ")));
    CHECK(problem_is(SqlDialect::Postgres, sv("s"), d, arena, "Column n has no type"));
    CHECK(problem_is(SqlDialect::Mysql, sv("s"), d, arena, "Column n has no type"));
    CHECK(d.set_text(2, DesignText::Type, sv("int")));
    d.toggle_auto_increment(2);
    CHECK(builds(SqlDialect::Postgres, sv("s"), d, arena));
    CHECK(problem_is(SqlDialect::Mysql, sv("s"), d, arena, "Only one column can auto increment"));
    d.toggle_auto_increment(0);
    CHECK(problem_is(SqlDialect::Mysql, sv("s"), d, arena, "Column n must be in the key to auto increment"));
    d.toggle_key(2);
    CHECK(builds(SqlDialect::Mysql, sv("s"), d, arena));
    CHECK(d.remove_column(2) && d.remove_column(1) && d.remove_column(0) && d.column_count() == 0);
    CHECK(problem_is(SqlDialect::Postgres, sv("s"), d, arena, "Add a column"));
    char longcol[300];
    std::memset(longcol, 'c', 299);
    longcol[299] = '\0';
    CHECK(d.insert_column(0, sv("int")) && d.set_text(0, DesignText::Name, sv(longcol)));
    char want[128];
    std::snprintf(want, sizeof want, "Column %.48s\xE2\x80\xA6 has a name that is too long", longcol);
    CHECK(problem_is(SqlDialect::Mysql, sv("s"), d, arena, want));

    struct Fragment {
        SqlDialect dialect;
        DesignText field;
        const char* text;
        const char* problem;
    };
    const Fragment fragments[] = {
        {SqlDialect::Postgres, DesignText::Type, "int; DROP TABLE x", "Column v has a type with a semicolon"},
        {SqlDialect::Mysql, DesignText::Type, "int; DROP TABLE x", "Column v has a type with a semicolon"},
        {SqlDialect::Sqlite, DesignText::Default, "1; DROP TABLE x", "Column v has a default with a semicolon"},
        {SqlDialect::Postgres, DesignText::Default, "'a;b'", nullptr},
        {SqlDialect::Postgres, DesignText::Default, "0 -- note", "Column v has a default with a comment"},
        {SqlDialect::Mysql, DesignText::Default, "0 # note", "Column v has a default with a comment"},
        {SqlDialect::Sqlite, DesignText::Default, "0 /* x */", "Column v has a default with a comment"},
        {SqlDialect::Sqlite, DesignText::Default, "0 /* x", "Column v has a default with a comment"},
        {SqlDialect::Postgres, DesignText::Default, "'abc", "Column v has a default with an unclosed quote"},
        {SqlDialect::Postgres, DesignText::Type, "\"my type", "Column v has a type with an unclosed quote"},
        {SqlDialect::Mysql, DesignText::Default, "'it\\'s'", nullptr},
        {SqlDialect::Mysql, DesignText::Default, "'it\\'", "Column v has a default with an unclosed quote"},
        {SqlDialect::Postgres, DesignText::Default, "$$a;b$$", nullptr},
        {SqlDialect::Postgres, DesignText::Default, "$$abc", "Column v has a default with an unclosed quote"},
        {SqlDialect::Postgres, DesignText::Default, "E'a\\'b'", nullptr},
        {SqlDialect::Postgres, DesignText::Type, "varchar(10", "Column v has a type with unbalanced parentheses"},
        {SqlDialect::Mysql, DesignText::Default, "(1))", "Column v has a default with unbalanced parentheses"},
        {SqlDialect::Mysql, DesignText::Default, ")(", "Column v has a default with unbalanced parentheses"},
        {SqlDialect::Mysql, DesignText::Default, "(uuid())", nullptr},
        {SqlDialect::Postgres, DesignText::Type, "numeric(10, 2)", nullptr},
        {SqlDialect::Sqlite, DesignText::Type, "[weird type", "Column v has a type with an unclosed quote"},
        {SqlDialect::Postgres, DesignText::Type, "int, other int", "Column v has a type with a comma outside parentheses"},
        {SqlDialect::Sqlite, DesignText::Type, "int,x", "Column v has a type with a comma outside parentheses"},
        {SqlDialect::Mysql, DesignText::Default, "1, x int", "Column v has a default with a comma outside parentheses"},
        {SqlDialect::Mysql, DesignText::Type, "enum('a', 'b')", nullptr},
        {SqlDialect::Postgres, DesignText::Default, "'a,b'", nullptr},
        {SqlDialect::Sqlite, DesignText::Default, "(1, 2)", nullptr},
        {SqlDialect::Postgres, DesignText::Default, "ARRAY[1, 2]", nullptr},
        {SqlDialect::Postgres, DesignText::Type, "int[]", nullptr},
        {SqlDialect::Postgres, DesignText::Default, "ARRAY[1, 2", "Column v has a default with unbalanced parentheses"},
        {SqlDialect::Postgres, DesignText::Default, "1], [2", "Column v has a default with unbalanced parentheses"},
    };
    for (const Fragment& f : fragments) {
        CHECK(d.reset(design_id_type(f.dialect), false) && d.set_name(sv("t")));
        CHECK(d.insert_column(1, sv("int")) && d.set_text(1, DesignText::Name, sv("v")) &&
              d.set_text(1, f.field, sv(f.text)));
        if (f.problem == nullptr) {
            CHECK(builds(f.dialect, sv("s"), d, arena));
        } else {
            CHECK(problem_is(f.dialect, sv("s"), d, arena, f.problem));
        }
    }
    d.release();
    arena.release();
}

static void test_schema_change_batch() {
    using detail::EditExec;
    constexpr EditExec Ok = EditExec::Ok;
    constexpr EditExec Error = EditExec::Error;
    constexpr EditExec Lost = EditExec::Lost;
    const EditStatement statements[2] = {{sv("CREATE"), nullptr, 0, 0}, {sv("COMMENT"), nullptr, 0, 0}};
    EditBatch batch;
    batch.dialect = SqlDialect::Postgres;
    batch.statements = statements;
    batch.count = 2;
    batch.schema_change = true;
    const int64_t none[] = {-1, 0};
    EditResult r;
    {
        const EditExec a[] = {Ok, Ok, Ok, Ok};
        ScriptedEdit e{a, none};
        detail::run_edit_batch(batch, e, &r);
        CHECK(r.committed && r.applied == 2 && std::strcmp(e.log, "BEGIN UPDATE UPDATE COMMIT ") == 0);
    }
    {
        const EditExec a[] = {Ok, Ok, Error, Ok};
        ScriptedEdit e{a, none};
        detail::run_edit_batch(batch, e, &r);
        CHECK(!r.committed && r.failed == 1 && std::strcmp(r.message, "Nothing changed: UPDATE failed") == 0 &&
              std::strcmp(e.log, "BEGIN UPDATE UPDATE ROLLBACK ") == 0);
    }
    {
        const EditExec a[] = {Error};
        ScriptedEdit e{a, none};
        detail::run_edit_batch(batch, e, &r);
        CHECK(!r.committed && std::strcmp(r.message, "Nothing changed: BEGIN failed") == 0);
    }
    {
        const EditExec a[] = {Ok, Ok, Ok, Error, Ok};
        ScriptedEdit e{a, none};
        detail::run_edit_batch(batch, e, &r);
        CHECK(!r.committed && std::strcmp(r.message, "Nothing changed: COMMIT failed") == 0);
    }
    {
        const EditExec a[] = {Ok, Lost};
        ScriptedEdit e{a, none};
        detail::run_edit_batch(batch, e, &r);
        CHECK(!r.committed && std::strcmp(r.message, "Nothing changed: UPDATE failed") == 0);
    }
    batch.dialect = SqlDialect::Mysql;
    {
        const EditExec a[] = {Ok, Lost};
        ScriptedEdit e{a, none};
        detail::run_edit_batch(batch, e, &r);
        CHECK(!r.committed && std::strcmp(r.message, "Connection lost, the change may have been applied: UPDATE failed") == 0 &&
              std::strcmp(e.log, "BEGIN UPDATE ") == 0);
    }
    EditResult plain;
    EditBatch rows;
    rows.statements = statements;
    rows.count = 1;
    detail::edit_note_error(&plain, &rows, -1, "BEGIN failed");
    CHECK(std::strcmp(plain.message, "Nothing applied: BEGIN failed") == 0);
}

struct DesignLive {
    SqlDialect dialect;
    const char* text_type;
    // printf formats taking the table name.
    const char* exists_sql;
    const char* comment_sql;
    // Switches the session to the other way of escaping strings, and back; null when the engine has one.
    const char* escape_on;
    const char* escape_off;
    // A type and a default with commas that stay inside the column, and the default's value as text.
    const char* list_type;
    const char* list_default;
    const char* list_want;
};

template <class Session>
static bool table_exists(Session& other, const DesignLive& live, const char* table) {
    char sql[512];
    TableStore st;
    std::snprintf(sql, sizeof sql, live.exists_sql, table);
    return session_run(other, sql, &st) && st.row_count() == 1 && text_is(st, 0, 0, "1");
}

template <class Session>
static bool comment_is(Session& other, const DesignLive& live, const char* table, const char* want) {
    char sql[512];
    TableStore st;
    std::snprintf(sql, sizeof sql, live.comment_sql, table);
    return session_run(other, sql, &st) && st.row_count() == 1 && text_is(st, 0, 0, want);
}

template <class Session>
static void design_live(Session& s, Session& other, const DesignLive& live, StrView schema) {
    char t1[64];
    char t2[64];
    char t3[64];
    char t4[64];
    char t5[64];
    const int pid = static_cast<int>(getpid());
    std::snprintf(t1, sizeof t1, "rova_design_%d", pid);
    std::snprintf(t2, sizeof t2, "rova_design_%d_bad", pid);
    std::snprintf(t3, sizeof t3, "rova_design_%d_undo", pid);
    std::snprintf(t4, sizeof t4, "rova_design_%d_esc", pid);
    std::snprintf(t5, sizeof t5, "rova_design_%d_list", pid);
    char sql[1024];
    TableStore st;
    const char* const tables[] = {t1, t2, t3, t4, t5};
    for (const char* t : tables) {
        char q[160];
        uint32_t qlen = 0;
        CHECK(quote_identifier(live.dialect, sv(t), q, sizeof q, &qlen));
        std::snprintf(sql, sizeof sql, "DROP TABLE IF EXISTS %s", q);
        CHECK(session_run(other, sql, &st));
    }
    Arena arena;
    TableDesign d;
    EditBatch batch;
    char problem[kDesignProblemCap];

    fill_design(d, live.dialect, t1, live.text_type);
    CHECK(build_create_table(live.dialect, schema, d, arena, &batch, problem, sizeof problem));
    CHECK(apply_wait(s, batch) && s.edit_result().committed && s.edit_result().applied == batch.count);
    CHECK(table_exists(other, live, t1));
    char q1[160];
    uint32_t q1len = 0;
    CHECK(quote_identifier(live.dialect, sv(t1), q1, sizeof q1, &q1len));
    char qname[32];
    uint32_t qnamelen = 0;
    CHECK(quote_identifier(live.dialect, sv("na\"me"), qname, sizeof qname, &qnamelen));
    std::snprintf(sql, sizeof sql, "INSERT INTO %s (n) VALUES (5)", q1);
    CHECK(session_run(other, sql, &st) && st.load_state() == LoadState::Done);
    std::snprintf(sql, sizeof sql, "SELECT id, %s, n FROM %s", qname, q1);
    CHECK(session_run(other, sql, &st) && st.row_count() == 1 && text_is(st, 0, 0, "1") && text_is(st, 0, 1, "x") &&
          text_is(st, 0, 2, "5"));
    std::snprintf(sql, sizeof sql, "INSERT INTO %s (%s) VALUES (NULL)", q1, qname);
    CHECK(session_run(other, sql, &st) && st.load_state() == LoadState::Failed);
    if (live.comment_sql != nullptr) {
        CHECK(comment_is(other, live, t1, "it's a \\ path"));
    }

    // The same table again fails on the server and changes nothing.
    CHECK(apply_wait(s, batch) && !s.edit_result().committed && !s.edit_result().cancelled);
    CHECK(std::strncmp(s.edit_result().message, "Nothing changed: ", 17) == 0);
    std::snprintf(sql, sizeof sql, "SELECT count(*) FROM %s", q1);
    CHECK(session_run(other, sql, &st) && text_is(st, 0, 0, "1"));

    CHECK(d.reset(design_id_type(live.dialect), false) && d.set_name(sv(t2)));
    CHECK(d.insert_column(1, sv("rova_no_such_type")) && d.set_text(1, DesignText::Name, sv("v")));
    CHECK(d.set_text(1, DesignText::Comment, sv("never")));
    CHECK(build_create_table(live.dialect, schema, d, arena, &batch, problem, sizeof problem));
    if (live.dialect == SqlDialect::Sqlite) {
        // SQLite takes any type name.
        CHECK(apply_wait(s, batch) && s.edit_result().committed && table_exists(other, live, t2));
    } else {
        CHECK(apply_wait(s, batch) && !s.edit_result().committed &&
              std::strncmp(s.edit_result().message, "Nothing changed: ", 17) == 0);
        CHECK(!table_exists(other, live, t2));
    }

    // A failure after the CREATE rolls it back where DDL is transactional; MySQL commits it on its own.
    CHECK(d.reset(design_id_type(live.dialect), false) && d.set_name(sv(t3)));
    CHECK(build_create_table(live.dialect, schema, d, arena, &batch, problem, sizeof problem) && batch.count == 1);
    EditStatement two[2] = {batch.statements[0], {sv("SELECT * FROM rova_no_such_table"), nullptr, 0, 0}};
    EditBatch failing = batch;
    failing.statements = two;
    failing.count = 2;
    CHECK(apply_wait(s, failing) && !s.edit_result().committed && s.edit_result().failed == 1);
    CHECK(table_exists(other, live, t3) == (live.dialect == SqlDialect::Mysql));

    if (live.escape_on != nullptr) {
        CHECK(session_run(s, live.escape_on, &st) && st.load_state() == LoadState::Done);
        CHECK(d.reset(design_id_type(live.dialect), true) && d.set_name(sv(t4)));
        CHECK(d.set_text(0, DesignText::Comment, sv("a \\ b 'c' \\'")));
        CHECK(build_create_table(live.dialect, schema, d, arena, &batch, problem, sizeof problem));
        CHECK(apply_wait(s, batch) && s.edit_result().committed);
        CHECK(comment_is(other, live, t4, "a \\ b 'c' \\'"));
        CHECK(session_run(s, live.escape_off, &st) && st.load_state() == LoadState::Done);
    }

    CHECK(d.reset(design_id_type(live.dialect), false) && d.set_name(sv(t5)));
    CHECK(d.insert_column(1, sv(live.list_type)) && d.set_text(1, DesignText::Name, sv("v")) &&
          d.set_text(1, DesignText::Default, sv(live.list_default)));
    CHECK(build_create_table(live.dialect, schema, d, arena, &batch, problem, sizeof problem));
    CHECK(apply_wait(s, batch) && s.edit_result().committed);
    char q5[160];
    uint32_t q5len = 0;
    CHECK(quote_identifier(live.dialect, sv(t5), q5, sizeof q5, &q5len));
    std::snprintf(sql, sizeof sql, "INSERT INTO %s (id) VALUES (1)", q5);
    CHECK(session_run(other, sql, &st) && st.load_state() == LoadState::Done);
    std::snprintf(sql, sizeof sql, "SELECT v FROM %s", q5);
    CHECK(session_run(other, sql, &st) && st.row_count() == 1 && text_is(st, 0, 0, live.list_want));

    for (const char* t : tables) {
        char q[160];
        uint32_t qlen = 0;
        CHECK(quote_identifier(live.dialect, sv(t), q, sizeof q, &qlen));
        std::snprintf(sql, sizeof sql, "DROP TABLE IF EXISTS %s", q);
        CHECK(session_run(other, sql, &st) && st.load_state() == LoadState::Done);
    }
    d.release();
    arena.release();
}

static void test_design_sqlite() {
    const char* tmp = std::getenv("TMPDIR");
    char path[1024];
    std::snprintf(path, sizeof path, "%s/rova_design_test_%d.db", tmp != nullptr && *tmp != '\0' ? tmp : "/tmp",
                  static_cast<int>(getpid()));
    unlink(path);
    sqlite3* db = nullptr;
    CHECK(sqlite3_open(path, &db) == SQLITE_OK);
    sqlite3_close(db);
    SqliteSession s;
    SqliteSession other;
    CHECK(s.open(path) && other.open(path));
    const DesignLive live = {SqlDialect::Sqlite, "TEXT", "SELECT count(*) FROM sqlite_master WHERE name = '%s'",
                             nullptr, nullptr, nullptr, "NUMERIC(10, 2)", "(max(1, 3))", "3"};
    design_live(s, other, live, sv(""));
    s.close();
    other.close();
    unlink(path);
}

static void test_design_pg() {
    const char* conninfo = std::getenv("ROVA_TEST_PG_CONNINFO");
    if (!PgSession::available() || conninfo == nullptr || *conninfo == '\0') {
        std::printf("pg design: skipped\n");
        return;
    }
    PgSession s;
    PgSession other;
    CHECK(s.open(conninfo) && other.open(conninfo));
    const DesignLive live = {
        SqlDialect::Postgres, "text",
        "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace "
        "WHERE n.nspname = 'public' AND c.relname = '%s'",
        "SELECT col_description(('public.' || quote_ident('%s'))::regclass, 1)", "SET standard_conforming_strings = off",
        "RESET standard_conforming_strings", "int[]", "ARRAY[1, 2]", "{1,2}"};
    design_live(s, other, live, sv("public"));
    s.close();
    other.close();
}

static void test_design_mysql() {
    const char* url = std::getenv("ROVA_TEST_MYSQL_URL");
    if (!MysqlSession::available() || url == nullptr || *url == '\0') {
        std::printf("mysql design: skipped\n");
        return;
    }
    MysqlSession s;
    MysqlSession other;
    TableStore st;
    CHECK(s.open(url) && other.open(url));
    CHECK(session_run(other, "SELECT DATABASE()", &st) && st.row_count() == 1);
    char database[128] = {};
    const Cell cell = st.cell(0, 0);
    CHECK(cell.kind != CellKind::Null && cell.text.len < sizeof database);
    if (cell.kind != CellKind::Null && cell.text.len < sizeof database) {
        std::memcpy(database, cell.text.ptr, cell.text.len);
    }
    const DesignLive live = {
        SqlDialect::Mysql, "varchar(20)",
        "SELECT count(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = '%s'",
        "SELECT COLUMN_COMMENT FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = DATABASE() "
        "AND TABLE_NAME = '%s' AND COLUMN_NAME = 'id'",
        "SET SESSION sql_mode = CONCAT(@@SESSION.sql_mode, ',NO_BACKSLASH_ESCAPES')", "SET SESSION sql_mode = DEFAULT",
        "enum('a', 'b')", "'b'", "b"};
    design_live(s, other, live, sv(database));
    s.close();
    other.close();
}

int main() {
    // A connection that falls back to the client's default socket must never reach a developer's own server.
    setenv("MYSQL_UNIX_PORT", "/nonexistent/rova-core-tests.sock", 1);
    test_arena();
    test_text();
    test_procedural();
    test_materialized();
    test_sqlite();
    test_sqlite_internal_tables();
    test_sqlite_session();
    test_pg_cancel_during_connect();
    test_pg();
    test_pg_session();
    test_mysql_url();
    test_connection_url();
    test_sql_lexer();
    test_mysql_cancel_during_connect();
    test_mysql();
    test_mysql_session();
    test_schema_model();
    test_catalog_sql();
    test_catalog_sqlite();
    test_catalog_pg();
    test_catalog_mysql();
    test_er_model();
    test_er_layout_random();
    test_er_sqlite();
    test_er_pg();
    test_er_mysql();
    test_row_format();
    test_edit_set();
    test_edit_sql();
    test_edit_sqlite();
    test_edit_pg();
    test_edit_mysql();
    test_table_design();
    test_ddl();
    test_schema_change_batch();
    test_design_sqlite();
    test_design_pg();
    test_design_mysql();
    std::printf("core_tests: %d checks, %d failures\n", g_checks, g_failures);
    return g_failures == 0 ? 0 : 1;
}
