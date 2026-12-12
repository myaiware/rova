#pragma once

#include <cstdint>

namespace rova {

// Transaction state of a kept connection after its last run. Failed is PostgreSQL's aborted transaction, which
// accepts only ROLLBACK (or a COMMIT that rolls back).
enum class TxState : uint8_t { Unknown, Idle, Open, Failed };

// What a finished run left behind. The worker writes it before it clears running() with a release store, so it
// is read only after running() returned false.
//
// PgSession, MysqlSession and SqliteSession share this contract:
//   open(target)            copies the conninfo, URL or path; no I/O, the first run connects
//   run_async(sql, store)   one statement into the store; false with error() set while a run is in flight
//   cancel()                asks the run to stop and returns at once; the worker drains, the session stays
//   running(), summary()    acquire load, then the summary of the run that ended
//   close()                 cancels, joins, disconnects (an open transaction rolls back) and wipes the copy
// A run reconnects when the previous one lost the connection; it never retries a statement.
struct RunSummary {
    // Rows the command changed or matched; -1 when it returned rows or the server gave no count.
    int64_t affected_rows = -1;
    TxState tx = TxState::Unknown;
    // The connection dropped during the run, taking any open transaction with it.
    bool connection_lost = false;
    // Upper case command tag such as SELECT, INSERT or COMMIT; PostgreSQL says ROLLBACK for a COMMIT that rolled back.
    char tag[32] = {};
};

}  // namespace rova
