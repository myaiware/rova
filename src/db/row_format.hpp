#pragma once

#include "core/arena.hpp"
#include "core/edit_set.hpp"
#include "core/table_store.hpp"
#include "db/sql_lexer.hpp"

#include <cstdint>

namespace rova {

// Each writes into out, which it releases and reserves again to fit, and points text into it; false when a row or
// column is out of range or the memory cannot be reserved. NULL copies as empty text and a blob as 0x hex. A
// pending edit in edits replaces the stored value of its cell, as the grid shows it.
bool copy_cell_text(TableStore& store, uint64_t row, uint32_t col, Arena& out, StrView* text,
                    const EditSet* edits = nullptr);
// The cells joined by tabs; a field with a tab, line break or double quote is quoted with doubled quotes.
bool copy_row_tsv(TableStore& store, uint64_t row, Arena& out, StrView* text, const EditSet* edits = nullptr);
// INSERT INTO the quoted table, qualified by the schema unless it is empty, with the column names. MySQL literals
// escape backslashes, as its default sql_mode reads them.
bool copy_row_insert(SqlDialect dialect, TableStore& store, uint64_t row, StrView schema, StrView table, Arena& out,
                     StrView* text, const EditSet* edits = nullptr);

}  // namespace rova
