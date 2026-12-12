#pragma once

#import <Cocoa/Cocoa.h>

#import "connection_sheet.hpp"

@interface RovaAppDelegate : NSObject <NSApplicationDelegate, NSMenuItemValidation, NSMenuDelegate, RovaSheetDelegate>
@end
