#pragma once

#import <Foundation/Foundation.h>

#include <cstdint>

typedef NS_ENUM(NSInteger, RovaConnectionKind) {
    RovaConnectionKindPostgres = 0,
    RovaConnectionKindMysql = 1,
    RovaConnectionKindSqlite = 2,
};

// Everything but the password, which only the Keychain holds.
@interface RovaConnection : NSObject <NSCopying>
@property(nonatomic, copy) NSString* identifier;
@property(nonatomic, copy) NSString* name;
@property(nonatomic) RovaConnectionKind kind;
@property(nonatomic, copy) NSString* host;
@property(nonatomic) NSInteger port;
@property(nonatomic, copy) NSString* user;
@property(nonatomic, copy) NSString* database;
@property(nonatomic, copy) NSString* sslMode;
@property(nonatomic, copy) NSString* socket;
@property(nonatomic, copy) NSString* path;
@property(nonatomic, copy) NSString* sql;
@property(nonatomic) BOOL savedPassword;

+ (instancetype)connectionOfKind:(RovaConnectionKind)kind;
+ (NSString*)titleForKind:(RovaConnectionKind)kind;
+ (NSString*)defaultSQLForKind:(RovaConnectionKind)kind;
+ (NSInteger)defaultPortForKind:(RovaConnectionKind)kind;
+ (NSArray<NSString*>*)sslModesForKind:(RovaConnectionKind)kind;
- (NSString*)summary;
- (BOOL)isBlank;
@end

// Saved in ROVA_CONNECTIONS_FILE, or ~/Library/Application Support/Rova/Connections.plist.
@interface RovaConnectionStore : NSObject
+ (RovaConnectionStore*)shared;
- (NSArray<RovaConnection*>*)connections;
- (RovaConnection*)connectionWithIdentifier:(NSString*)identifier;
// Exact name first, then ignoring case; nil with an error when none or several match.
- (RovaConnection*)connectionNamed:(NSString*)name error:(NSString**)error;
- (BOOL)saveConnection:(RovaConnection*)connection error:(NSString**)error;
// Removes the Keychain item only once the file no longer lists the connection.
- (BOOL)removeConnection:(RovaConnection*)connection error:(NSString**)error;
// An empty password removes the Keychain item.
- (BOOL)setPassword:(NSString*)password forConnection:(RovaConnection*)connection error:(NSString**)error;
@end

// Writes the conninfo or URL for a server connection; a non-empty typed password wins over the Keychain.
BOOL RovaBuildConnectionURL(RovaConnection* connection, NSString* typedPassword, char* out, uint32_t cap, NSString** error);

// Opens the connection in the session; a nil sql runs the saved query, table picks a SQLite table.
BOOL RovaOpenConnection(RovaConnection* connection, NSString* typedPassword, NSString* sql, const char* table,
                        NSString** error);
