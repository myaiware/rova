#pragma once

#import <Cocoa/Cocoa.h>

@interface RovaGridView : NSView <NSTextInputClient>
- (void)wake;
- (void)beginGoToRow;
- (void)reloadGeometry;
@end
