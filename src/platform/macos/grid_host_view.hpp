#pragma once

#import <Cocoa/Cocoa.h>

#include <cstdint>

@interface RovaGridView : NSView <NSTextInputClient>
- (void)wake;
- (void)beginGoToRow;
- (void)reloadGeometry;
// Shows the editor of the active query tab, or hides it, and redraws; call after the active tab changes.
- (void)syncWorkspace;
- (void)runActiveQuery:(id)sender;
- (void)closeQueryAtIndex:(uint32_t)index;
// Asks first when the tab holds an open transaction: commit, roll back or keep the tab.
- (void)requestCloseQueryAtIndex:(uint32_t)index;
// The field over a cell of a table tab is open.
- (BOOL)editingCell;
// Ends an edit in the field over a cell, recording the text when commit is set.
- (void)endCellEdit:(BOOL)commit;
// Gives the table name field of the active designer tab the keyboard.
- (void)focusDesignName;
// The column commands of a designer tab, at the cursor row.
- (BOOL)validateDesignAction:(SEL)action;
- (void)addDesignColumn:(id)sender;
- (void)insertDesignColumn:(id)sender;
- (void)deleteDesignColumn:(id)sender;
- (void)moveDesignColumnUp:(id)sender;
- (void)moveDesignColumnDown:(id)sender;
@end
