#pragma once

#import <Cocoa/Cocoa.h>

#include "db/sql_lexer.hpp"

#include <cstdint>

// ⌘↩ sends runAction, ⌃⇥ and ⌃⇧⇥ send nextTab: and previousTab:, ⌘/ comments the selected lines.
@interface RovaSqlTextView : NSTextView
@property(nonatomic, weak) id runTarget;
@property(nonatomic) SEL runAction;
- (void)toggleComment:(id)sender;
@end

// One text view for every query tab, so only one editor backing store exists; each tab keeps its own text,
// undo history, selection and scroll point.
@interface RovaSqlEditor : NSObject <NSTextViewDelegate, NSTextStorageDelegate>
@property(nonatomic, readonly) NSScrollView* scrollView;
@property(nonatomic, readonly) RovaSqlTextView* textView;

- (instancetype)initWithHost:(NSView*)host target:(id)target runAction:(SEL)action;
// Shows the text of query tab `number`, empty the first time.
- (void)showQuery:(uint32_t)number dialect:(rova::SqlDialect)dialect frame:(NSRect)frame;
- (void)hide;
- (BOOL)isShowing;
- (void)forgetQuery:(uint32_t)number;
// The selected statement, or the statement at the cursor; nil with a reason when there is none to run.
- (NSString*)sqlToRun:(NSString**)reason;
@end
