#import "connections.hpp"

#include "app_state.hpp"
#include "db/connection_url.hpp"
#include "keychain.hpp"

#include <cstdlib>
#include <cstring>
#include <initializer_list>

using namespace rova;

namespace {

constexpr uint32_t kPasswordCap = 1024;
NSString* const kDefaultName = @"New Connection";

NSString* kind_key(RovaConnectionKind kind) {
    switch (kind) {
        case RovaConnectionKindMysql:
            return @"mysql";
        case RovaConnectionKindSqlite:
            return @"sqlite";
        case RovaConnectionKindPostgres:
            return @"postgresql";
    }
    return @"postgresql";
}

bool kind_from_key(id key, RovaConnectionKind* out) {
    for (RovaConnectionKind kind : {RovaConnectionKindPostgres, RovaConnectionKindMysql, RovaConnectionKindSqlite}) {
        if ([kind_key(kind) isEqual:key]) {
            *out = kind;
            return true;
        }
    }
    return false;
}

NSString* string_value(NSDictionary* d, NSString* key) {
    id value = d[key];
    return [value isKindOfClass:[NSString class]] ? value : @"";
}

const char* keychain_service() {
    const char* service = getenv("ROVA_KEYCHAIN_SERVICE");
    return service && *service ? service : "dev.rova.Rova";
}

NSURL* store_url() {
    const char* path = getenv("ROVA_CONNECTIONS_FILE");
    NSString* override_path = path && *path ? [NSString stringWithUTF8String:path] : nil;
    if (override_path) {
        return [NSURL fileURLWithPath:override_path.stringByExpandingTildeInPath];
    }
    NSURL* support = [[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory
                                                            inDomains:NSUserDomainMask]
                         .firstObject;
    return [[support URLByAppendingPathComponent:@"Rova" isDirectory:YES] URLByAppendingPathComponent:@"Connections.plist"];
}

void wipe(void* p, size_t n) {
    volatile unsigned char* bytes = static_cast<volatile unsigned char*>(p);
    while (n--) {
        *bytes++ = 0;
    }
}

StrView view(NSString* s) {
    const char* utf8 = s.UTF8String;
    return utf8 ? StrView{utf8, static_cast<uint32_t>(strlen(utf8))} : StrView{"", 0};
}

NSString* message(const char* text, NSString* fallback) {
    NSString* s = text && *text ? [NSString stringWithUTF8String:text] : nil;
    return s ?: fallback;
}

void set_error(NSString** error, NSString* text) {
    if (error) {
        *error = text;
    }
}

}  // namespace

@implementation RovaConnection

- (instancetype)init {
    self = [super init];
    if (self) {
        _identifier = [NSUUID UUID].UUIDString;
        _name = kDefaultName;
        _host = _user = _database = _sslMode = _socket = _path = _sql = @"";
    }
    return self;
}

+ (instancetype)connectionOfKind:(RovaConnectionKind)kind {
    RovaConnection* c = [[RovaConnection alloc] init];
    c.kind = kind;
    c.sql = [self defaultSQLForKind:kind];
    return c;
}

- (id)copyWithZone:(NSZone*)zone {
    RovaConnection* c = [[RovaConnection allocWithZone:zone] init];
    c.identifier = _identifier;
    c.name = _name;
    c.kind = _kind;
    c.host = _host;
    c.port = _port;
    c.user = _user;
    c.database = _database;
    c.sslMode = _sslMode;
    c.socket = _socket;
    c.path = _path;
    c.sql = _sql;
    c.savedPassword = _savedPassword;
    return c;
}

+ (NSString*)titleForKind:(RovaConnectionKind)kind {
    switch (kind) {
        case RovaConnectionKindMysql:
            return @"MySQL";
        case RovaConnectionKindSqlite:
            return @"SQLite";
        case RovaConnectionKindPostgres:
            return @"PostgreSQL";
    }
    return @"PostgreSQL";
}

+ (NSString*)defaultSQLForKind:(RovaConnectionKind)kind {
    switch (kind) {
        case RovaConnectionKindMysql:
            return @"SELECT table_schema, table_name, table_type,\n"
                   @"       table_rows\n"
                   @"FROM information_schema.tables\n"
                   @"WHERE table_schema NOT IN ('mysql', 'sys',\n"
                   @"    'information_schema', 'performance_schema')\n"
                   @"  AND (DATABASE() IS NULL\n"
                   @"       OR table_schema = DATABASE())\n"
                   @"ORDER BY table_schema, table_name";
        case RovaConnectionKindPostgres:
            return @"SELECT table_schema, table_name, table_type\n"
                   @"FROM information_schema.tables\n"
                   @"WHERE table_schema NOT IN ('pg_catalog',\n"
                   @"                           'information_schema')\n"
                   @"ORDER BY table_schema, table_name";
        case RovaConnectionKindSqlite:
            return @"";
    }
    return @"";
}

+ (NSInteger)defaultPortForKind:(RovaConnectionKind)kind {
    switch (kind) {
        case RovaConnectionKindMysql:
            return 3306;
        case RovaConnectionKindPostgres:
            return 5432;
        case RovaConnectionKindSqlite:
            return 0;
    }
    return 0;
}

+ (NSArray<NSString*>*)sslModesForKind:(RovaConnectionKind)kind {
    switch (kind) {
        case RovaConnectionKindMysql:
            return @[@"disabled", @"preferred", @"required", @"verify_ca", @"verify_identity"];
        case RovaConnectionKindPostgres:
            return @[@"disable", @"allow", @"prefer", @"require", @"verify-ca", @"verify-full"];
        case RovaConnectionKindSqlite:
            return @[];
    }
    return @[];
}

- (NSString*)summary {
    if (_kind == RovaConnectionKindSqlite) {
        return _path.length ? _path.lastPathComponent : @"No file chosen";
    }
    NSMutableString* s = [NSMutableString string];
    if (_user.length) {
        [s appendFormat:@"%@@", _user];
    }
    // The client library takes the socket only for an empty host or localhost; any other host goes over TCP.
    if (_kind == RovaConnectionKindMysql && _socket.length && (!_host.length || [_host isEqualToString:@"localhost"])) {
        [s appendString:_socket.lastPathComponent];
    } else {
        [s appendString:_host.length ? _host : @"localhost"];
        if (_port) {
            [s appendFormat:@":%ld", static_cast<long>(_port)];
        }
    }
    if (_database.length) {
        [s appendFormat:@"/%@", _database];
    }
    return s;
}

- (BOOL)isBlank {
    return [_name isEqualToString:kDefaultName] && !_host.length && !_port && !_user.length && !_database.length &&
           !_sslMode.length && !_socket.length && !_path.length && !_savedPassword &&
           [_sql isEqualToString:[RovaConnection defaultSQLForKind:_kind]];
}

@end

@implementation RovaConnectionStore {
    NSMutableArray<RovaConnection*>* _items;
    NSURL* _url;
    bool _unreadable;
}

+ (RovaConnectionStore*)shared {
    static RovaConnectionStore* store;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        store = [[RovaConnectionStore alloc] init];
    });
    return store;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _url = store_url();
        _items = [NSMutableArray array];
        [self load];
    }
    return self;
}

- (void)load {
    NSData* data = [NSData dataWithContentsOfURL:_url];
    if (!data) {
        _unreadable = [[NSFileManager defaultManager] fileExistsAtPath:_url.path];
        return;
    }
    id root = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:nil error:nil];
    NSArray* list = [root isKindOfClass:[NSDictionary class]] ? root[@"connections"] : nil;
    if (![list isKindOfClass:[NSArray class]]) {
        _unreadable = true;
        return;
    }
    for (NSDictionary* d in list) {
        RovaConnectionKind kind;
        if (![d isKindOfClass:[NSDictionary class]] || !kind_from_key(d[@"kind"], &kind)) {
            continue;
        }
        RovaConnection* c = [[RovaConnection alloc] init];
        NSString* identifier = string_value(d, @"id");
        if (identifier.length) {
            c.identifier = identifier;
        }
        c.name = string_value(d, @"name");
        c.kind = kind;
        c.host = string_value(d, @"host");
        id port = d[@"port"];
        NSInteger port_value = [port isKindOfClass:[NSNumber class]] ? [port integerValue] : 0;
        c.port = port_value > 0 && port_value <= 65535 ? port_value : 0;
        c.user = string_value(d, @"user");
        c.database = string_value(d, @"database");
        c.sslMode = string_value(d, @"sslMode");
        c.socket = string_value(d, @"socket");
        c.path = string_value(d, @"path");
        c.sql = string_value(d, @"sql");
        id saved = d[@"savedPassword"];
        c.savedPassword = [saved isKindOfClass:[NSNumber class]] && [saved boolValue];
        [_items addObject:c];
    }
}

- (BOOL)write:(NSString**)error {
    NSMutableArray* list = [NSMutableArray arrayWithCapacity:_items.count];
    for (RovaConnection* c in _items) {
        [list addObject:@{
            @"id": c.identifier,
            @"name": c.name,
            @"kind": kind_key(c.kind),
            @"host": c.host,
            @"port": @(c.port),
            @"user": c.user,
            @"database": c.database,
            @"sslMode": c.sslMode,
            @"socket": c.socket,
            @"path": c.path,
            @"sql": c.sql,
            @"savedPassword": @(c.savedPassword),
        }];
    }
    NSData* data = [NSPropertyListSerialization dataWithPropertyList:@{@"version": @1, @"connections": list}
                                                              format:NSPropertyListXMLFormat_v1_0
                                                             options:0
                                                               error:nil];
    NSFileManager* fm = [NSFileManager defaultManager];
    NSURL* dir = _url.URLByDeletingLastPathComponent;
    [fm createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @0700} error:nil];
    if (_unreadable) {
        // Keep a file this build could not read instead of overwriting it.
        NSURL* aside = [dir URLByAppendingPathComponent:@"Connections-unreadable.plist"];
        [fm removeItemAtURL:aside error:nil];
        [fm moveItemAtURL:_url toURL:aside error:nil];
        _unreadable = false;
    }
    if (!data || ![data writeToURL:_url options:NSDataWritingAtomic error:nil]) {
        set_error(error, [NSString stringWithFormat:@"Could not save the connections to %@", _url.path]);
        return NO;
    }
    [fm setAttributes:@{NSFilePosixPermissions: @0600} ofItemAtPath:_url.path error:nil];
    return YES;
}

- (NSArray<RovaConnection*>*)connections {
    return [[NSArray alloc] initWithArray:_items copyItems:YES];
}

- (NSUInteger)indexOf:(NSString*)identifier {
    return [_items indexOfObjectPassingTest:^BOOL(RovaConnection* c, NSUInteger, BOOL*) {
        return [c.identifier isEqualToString:identifier];
    }];
}

- (RovaConnection*)connectionWithIdentifier:(NSString*)identifier {
    NSUInteger i = [self indexOf:identifier];
    return i == NSNotFound ? nil : [_items[i] copy];
}

- (RovaConnection*)connectionNamed:(NSString*)name error:(NSString**)error {
    for (BOOL exact : {YES, NO}) {
        NSIndexSet* found = [_items indexesOfObjectsPassingTest:^BOOL(RovaConnection* c, NSUInteger, BOOL*) {
            return exact ? [c.name isEqualToString:name] : [c.name caseInsensitiveCompare:name] == NSOrderedSame;
        }];
        if (found.count == 1) {
            return [_items[found.firstIndex] copy];
        }
        if (found.count > 1) {
            set_error(error, [NSString stringWithFormat:@"%lu saved connections are named “%@”; rename one of them",
                                                        static_cast<unsigned long>(found.count), name]);
            return nil;
        }
    }
    set_error(error, [NSString stringWithFormat:@"No saved connection is named “%@”", name]);
    return nil;
}

- (BOOL)saveConnection:(RovaConnection*)connection error:(NSString**)error {
    NSUInteger i = [self indexOf:connection.identifier];
    if (i == NSNotFound) {
        [_items addObject:[connection copy]];
    } else {
        _items[i] = [connection copy];
    }
    return [self write:error];
}

- (BOOL)removeConnection:(RovaConnection*)connection error:(NSString**)error {
    NSUInteger i = [self indexOf:connection.identifier];
    if (i == NSNotFound) {
        return YES;
    }
    RovaConnection* removed = _items[i];
    [_items removeObjectAtIndex:i];
    if (![self write:error]) {
        [_items insertObject:removed atIndex:i];
        return NO;
    }
    if (!keychain_delete(keychain_service(), connection.identifier.UTF8String)) {
        set_error(error, @"The connection is deleted, but its password could not be removed from the Keychain");
        return NO;
    }
    return YES;
}

- (BOOL)setPassword:(NSString*)password forConnection:(RovaConnection*)connection error:(NSString**)error {
    const char* account = connection.identifier.UTF8String;
    if (password.length) {
        const char* secret = password.UTF8String;
        NSString* label = [@"Rova: " stringByAppendingString:connection.name.length ? connection.name : kDefaultName];
        if (!secret || !keychain_store(keychain_service(), account, label.UTF8String, secret, strlen(secret))) {
            set_error(error, @"Could not save the password in the Keychain");
            return NO;
        }
        connection.savedPassword = YES;
    } else {
        if (!keychain_delete(keychain_service(), account)) {
            set_error(error, @"Could not remove the password from the Keychain");
            return NO;
        }
        connection.savedPassword = NO;
    }
    return [self saveConnection:connection error:error];
}

@end

BOOL RovaBuildConnectionURL(RovaConnection* c, NSString* typedPassword, char* out, uint32_t cap, NSString** error) {
    if (c.kind == RovaConnectionKindSqlite) {
        set_error(error, @"A SQLite connection has no server URL");
        return NO;
    }
    char password[kPasswordCap];
    uint32_t password_len = 0;
    const char* typed = typedPassword.length ? typedPassword.UTF8String : nullptr;
    if (typed) {
        size_t n = strlen(typed);
        if (n >= sizeof(password)) {
            set_error(error, @"The password is too long");
            return NO;
        }
        memcpy(password, typed, n);
        password_len = static_cast<uint32_t>(n);
    } else if (c.savedPassword) {
        int64_t n = keychain_load(keychain_service(), c.identifier.UTF8String, password, sizeof(password));
        if (n < 0) {
            set_error(error, @"Could not read the saved password from the Keychain");
            return NO;
        }
        password_len = static_cast<uint32_t>(n);
    }
    ServerLogin login = {view(c.host),
                         view(c.user),
                         StrView{password, password_len},
                         view(c.database),
                         c.kind == RovaConnectionKindMysql ? view(c.socket) : StrView{"", 0},
                         view(c.sslMode),
                         c.port > 0 && c.port <= 65535 ? static_cast<uint32_t>(c.port) : 0};
    bool ok = c.kind == RovaConnectionKindPostgres ? format_pg_conninfo(login, out, cap) : format_mysql_url(login, out, cap);
    wipe(password, sizeof(password));
    if (!ok) {
        set_error(error, @"The connection details are too long");
    }
    return ok;
}

BOOL RovaOpenConnection(RovaConnection* c, NSString* typedPassword, NSString* sql, const char* table, NSString** error) {
    Session& session = app().session;
    if (c.kind == RovaConnectionKindSqlite) {
        if (!c.path.length) {
            set_error(error, @"Choose a SQLite database file");
            return NO;
        }
        if (!session.open_sqlite(c.path.fileSystemRepresentation, table)) {
            set_error(error, message(session.error(), @"Could not open the database"));
            return NO;
        }
        return YES;
    }
    NSString* query = sql.length ? sql : c.sql.length ? c.sql : [RovaConnection defaultSQLForKind:c.kind];
    const char* query_utf8 = query.UTF8String;
    if (!query_utf8) {
        set_error(error, @"The query is not valid text");
        return NO;
    }
    char url[Session::kServerUrlCap];
    if (!RovaBuildConnectionURL(c, typedPassword, url, sizeof(url), error)) {
        return NO;
    }
    bool opened = c.kind == RovaConnectionKindPostgres ? session.open_postgres(url, query_utf8)
                                                        : session.open_mysql(url, query_utf8);
    wipe(url, sizeof(url));
    if (!opened) {
        set_error(error, message(session.error(), @"Could not open the connection"));
        return NO;
    }
    session.set_server_label(c.name.UTF8String);
    return YES;
}
