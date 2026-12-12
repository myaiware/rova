#include "db/connection_url.hpp"

#include <cstring>

namespace rova {

namespace {

struct Out {
    char* buf;
    uint32_t cap;
    uint32_t len;
    bool ok;

    void put(char c) {
        if (!ok || len + 1 >= cap) {
            ok = false;
            return;
        }
        buf[len++] = c;
    }
    void str(const char* s) {
        while (*s != '\0') {
            put(*s++);
        }
    }
    void number(uint32_t value) {
        char digits[10];
        uint32_t n = 0;
        do {
            digits[n++] = static_cast<char>('0' + value % 10);
            value /= 10;
        } while (value != 0);
        while (n > 0) {
            put(digits[--n]);
        }
    }
    bool finish() {
        if (cap > 0) {
            buf[ok ? len : 0] = '\0';
        }
        return ok;
    }
};

bool has_nul(StrView v) { return v.len > 0 && memchr(v.ptr, '\0', v.len) != nullptr; }

bool valid(const ServerLogin& l) {
    return l.port <= 65535 && !has_nul(l.host) && !has_nul(l.user) && !has_nul(l.password) && !has_nul(l.database) &&
           !has_nul(l.socket) && !has_nul(l.ssl_mode);
}

void pg_pair(Out& o, const char* key, StrView value) {
    if (value.len == 0) {
        return;
    }
    if (o.len > 0) {
        o.put(' ');
    }
    o.str(key);
    o.str("='");
    for (uint32_t i = 0; i < value.len; i++) {
        const char c = value.ptr[i];
        if (c == '\'' || c == '\\') {
            o.put('\\');
        }
        o.put(c);
    }
    o.put('\'');
}

bool unreserved(unsigned char c) {
    return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-' || c == '.' ||
           c == '_' || c == '~';
}

void encoded(Out& o, StrView v, bool keep_colon) {
    static const char kHex[] = "0123456789ABCDEF";
    for (uint32_t i = 0; i < v.len; i++) {
        const auto c = static_cast<unsigned char>(v.ptr[i]);
        if (unreserved(c) || (keep_colon && c == ':')) {
            o.put(static_cast<char>(c));
        } else {
            o.put('%');
            o.put(kHex[c >> 4]);
            o.put(kHex[c & 15]);
        }
    }
}

}  // namespace

bool format_pg_conninfo(const ServerLogin& login, char* out, uint32_t cap) {
    Out o{out, cap, 0, cap > 0 && valid(login)};
    pg_pair(o, "host", login.host);
    if (login.port != 0) {
        if (o.len > 0) {
            o.put(' ');
        }
        o.str("port='");
        o.number(login.port);
        o.put('\'');
    }
    pg_pair(o, "user", login.user);
    pg_pair(o, "password", login.password);
    pg_pair(o, "dbname", login.database);
    pg_pair(o, "sslmode", login.ssl_mode);
    // Also guarantees an '=', so libpq never reads the whole string as a database name.
    pg_pair(o, "fallback_application_name", StrView{"Rova", 4});
    return o.finish();
}

bool format_mysql_url(const ServerLogin& login, char* out, uint32_t cap) {
    Out o{out, cap, 0, cap > 0 && valid(login)};
    o.str("mysql://");
    if (login.user.len > 0 || login.password.len > 0) {
        encoded(o, login.user, false);
        if (login.password.len > 0) {
            o.put(':');
            encoded(o, login.password, false);
        }
        o.put('@');
    }
    const bool ipv6 = login.host.len > 0 && memchr(login.host.ptr, ':', login.host.len) != nullptr;
    if (ipv6) {
        o.put('[');
    }
    encoded(o, login.host, ipv6);
    if (ipv6) {
        o.put(']');
    }
    if (login.port != 0) {
        o.put(':');
        o.number(login.port);
    }
    if (login.database.len > 0) {
        o.put('/');
        encoded(o, login.database, false);
    }
    char sep = '?';
    if (login.ssl_mode.len > 0) {
        o.put(sep);
        o.str("ssl-mode=");
        encoded(o, login.ssl_mode, false);
        sep = '&';
    }
    if (login.socket.len > 0) {
        o.put(sep);
        o.str("socket=");
        encoded(o, login.socket, false);
    }
    return o.finish();
}

}  // namespace rova
