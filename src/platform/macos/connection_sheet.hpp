#pragma once

#import <Cocoa/Cocoa.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

@protocol RovaSheetDelegate <NSObject>
- (void)sheetDidOpenDatabase;
@end

// Saved connections: a list on the left, the selected connection's fields on the right.
@interface RovaConnectionsSheet : NSObject
- (instancetype)initWithDelegate:(id<RovaSheetDelegate>)delegate;
- (void)beginForWindow:(NSWindow*)parent newConnection:(BOOL)create;
@end

// Edits and reruns the query of the open server connection.
@interface RovaSqlSheet : NSObject
- (instancetype)initWithDelegate:(id<RovaSheetDelegate>)delegate;
- (void)beginForWindow:(NSWindow*)parent;
@end

NSArray<UTType*>* RovaSQLiteContentTypes(void);
