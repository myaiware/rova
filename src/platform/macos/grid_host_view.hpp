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
@end
