#pragma once

#include "core/table_store.hpp"

#include <cstdint>

namespace rova {

// One saved server login. Empty views and port 0 leave the driver default; socket is MySQL only.
struct ServerLogin {
    StrView host;
    StrView user;
    StrView password;
    StrView database;
    StrView socket;
    StrView ssl_mode;
    uint32_t port;
};

// libpq keyword/value string with every value quoted. False for a NUL byte, a port over 65535 or a result that does not fit.
bool format_pg_conninfo(const ServerLogin& login, char* out, uint32_t cap);

// mysql:// URL that parse_mysql_url reads back to the same fields. Same failure rules.
bool format_mysql_url(const ServerLogin& login, char* out, uint32_t cap);

}  // namespace rova
