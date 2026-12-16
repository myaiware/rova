#pragma once

#include "core/arena.hpp"
#include "core/table_design.hpp"
#include "db/edit_sql.hpp"
#include "db/sql_lexer.hpp"

#include <cstdint>

namespace rova {

inline constexpr uint32_t kDesignProblemCap = 256;
// PostgreSQL cuts a longer name to 63 bytes with only a notice.
inline constexpr uint32_t kPostgresNameMax = 63;

// The first column of a new design, and the type a column added to it gets.
StrView design_id_type(SqlDialect dialect);
bool design_id_auto_increment(SqlDialect dialect);
StrView design_column_type(SqlDialect dialect);
// SQLite keeps no column comments.
bool design_has_comments(SqlDialect dialect);

// CREATE TABLE, and on PostgreSQL a COMMENT ON per comment, as a schema-change batch written into arena after
// resetting it. Each typed type and default must be one piece of SQL: no semicolon, no comment, no open quote, no
// comma outside parentheses and balanced parentheses. False with the first problem in `problem`.
bool build_create_table(SqlDialect dialect, StrView schema, const TableDesign& design, Arena& arena, EditBatch* out,
                        char* problem, uint32_t problem_cap);

// The statements as SQL text, each ending in ";\n", appended to arena. A MySQL comment parameter shows as the literal
// the default sql_mode reads.
bool format_batch_sql(const EditBatch& batch, Arena& arena, StrView* out);

}  // namespace rova
