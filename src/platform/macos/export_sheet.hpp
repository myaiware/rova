#pragma once

#import <Cocoa/Cocoa.h>

#include <cstdint>

// Exports a diagram tab as PNG, JPEG, SVG or PDF, with a preview of the file.
@interface RovaExportSheet : NSObject <NSWindowDelegate>
- (void)beginForWindow:(NSWindow*)parent tab:(uint32_t)index;
// Writes what Export… would write to path, without the save panel; for the UI harness.
- (BOOL)exportToPath:(NSString*)path;
@end
