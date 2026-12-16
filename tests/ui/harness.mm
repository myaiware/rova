// Drives Rova's connection and Run SQL sheets and the query tabs from inside the app, so it needs no Accessibility permission.
// scripts/ui_harness.sh injects it with DYLD_INSERT_LIBRARIES; its usage text lists the scenarios and variables.
#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#import <Security/Security.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/message.h>
#include <netinet/in.h>
#include <algorithm>
#include <cmath>
#include <sqlite3.h>
#include <sys/socket.h>
#include <sys/stat.h>

#include "app_state.hpp"
#include "frame.hpp"
#include "render/hud.hpp"

typedef BOOL (^Step)(void);
typedef NSDictionary<NSString*, NSString*> Server;

static NSMutableArray<Step>* gSteps;
static NSMutableArray<NSString*>* gNames;
static NSUInteger gIndex;
static int gTries;
static int gWait;
static int gFailures;
static int gSkipped;
static NSString* gDir;
static NSMutableDictionary* gVars;

static NSString* const kWrongPassword = @"rova-ui-wrong-password";

static void say(NSString* format, ...) NS_FORMAT_FUNCTION(1, 2);

static void say(NSString* format, ...) {
    va_list args;
    va_start(args, format);
    NSString* line = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    printf("H %s\n", line.UTF8String);
    fflush(stdout);
    FILE* log = fopen([gDir stringByAppendingPathComponent:@"harness.log"].fileSystemRepresentation, "a");
    if (log) {
        fprintf(log, "H %s\n", line.UTF8String);
        fclose(log);
    }
}

static void expect(BOOL ok, NSString* what) {
    if (!ok) {
        gFailures++;
    }
    say(@"%@ %@", ok ? @"PASS" : @"FAIL", what);
}

static void skip(NSString* what, NSString* why) {
    gSkipped++;
    say(@"SKIP %@ (%@)", what, why);
}

static void add(NSString* name, Step step) {
    [gNames addObject:name];
    [gSteps addObject:step];
}

// Runs the current step every 50 ms until it returns YES; a step that waits 30 s ends the run.
static void pump(void) {
    if (gIndex >= gSteps.count) {
        say(@"DONE failures=%d skipped=%d", gFailures, gSkipped);
        exit(gFailures ? 1 : 0);
    }
    if (gSteps[gIndex]()) {
        gIndex++;
        gTries = 0;
    } else if (++gTries > 600) {
        say(@"TIMEOUT in step %@", gNames[gIndex]);
        exit(3);
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        pump();
    });
}

static BOOL ticks(int count) {
    if (++gWait < count) {
        return NO;
    }
    gWait = 0;
    return YES;
}

static NSView* find(NSView* root, NSString* identifier) {
    if ([root.identifier isEqualToString:identifier]) {
        return root;
    }
    for (NSView* child in root.subviews) {
        NSView* found = find(child, identifier);
        if (found) {
            return found;
        }
    }
    return nil;
}

static NSButton* buttonTitled(NSView* root, NSString* title) {
    if ([root isKindOfClass:[NSButton class]] && [((NSButton*)root).title isEqualToString:title]) {
        return (NSButton*)root;
    }
    for (NSView* child in root.subviews) {
        NSButton* found = buttonTitled(child, title);
        if (found) {
            return found;
        }
    }
    return nil;
}

static NSWindow* mainWindow(void) {
    for (NSWindow* window in NSApp.windows) {
        if ([NSStringFromClass([window.contentView class]) isEqualToString:@"RovaGridView"]) {
            return window;
        }
    }
    return nil;
}

static NSWindow* sheetNamed(NSString* identifier) {
    NSWindow* sheet = mainWindow().attachedSheet;
    return [sheet.identifier isEqualToString:identifier] ? sheet : nil;
}

static id control(NSString* identifier) {
    NSWindow* sheet = mainWindow().attachedSheet;
    return sheet ? find(sheet.contentView, identifier) : nil;
}

static void click(NSString* identifier) {
    [(NSButton*)control(identifier) performClick:nil];
}

static void typeInto(NSString* identifier, NSString* text) {
    NSWindow* sheet = mainWindow().attachedSheet;
    NSTextField* field = control(identifier);
    [sheet makeFirstResponder:field];
    NSTextView* editor = (NSTextView*)[sheet fieldEditor:YES forObject:field];
    [editor selectAll:nil];
    [editor insertText:text replacementRange:NSMakeRange(NSNotFound, 0)];
}

static void endEditing(void) {
    [mainWindow().attachedSheet makeFirstResponder:nil];
}

static void choosePopup(NSString* identifier, NSString* title) {
    NSPopUpButton* popup = control(identifier);
    [popup selectItemWithTitle:title];
    [NSApp sendAction:popup.action to:popup.target from:popup];
}

static NSString* statusText(void) {
    return [control(@"connections.status") stringValue] ?: @"";
}

static BOOL settled(void) {
    NSString* status = statusText();
    return status.length > 0 && ![status hasPrefix:@"Testing"] && ![status hasPrefix:@"Connecting"];
}

static BOOL menuAction(NSString* menuTitle, NSString* itemTitle) {
    NSMenu* menu = [NSApp.mainMenu itemWithTitle:menuTitle].submenu;
    [menu update];
    NSInteger index = [menu indexOfItemWithTitle:itemTitle];
    if (index < 0) {
        say(@"no menu item %@ > %@", menuTitle, itemTitle);
        return NO;
    }
    if (![menu itemAtIndex:index].isEnabled) {
        say(@"menu item disabled %@ > %@", menuTitle, itemTitle);
        return NO;
    }
    [menu performActionForItemAtIndex:index];
    return YES;
}

static NSEvent* returnEvent(NSEventType type, NSWindow* window, NSEventModifierFlags modifiers) {
    return [NSEvent keyEventWithType:type location:NSZeroPoint modifierFlags:modifiers
                           timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:window.windowNumber context:nil
                          characters:@"\r" charactersIgnoringModifiers:@"\r" isARepeat:NO keyCode:36];
}

static void pressEscape(NSWindow* window) {
    say(@"Esc sent to %@ (app active %d, key window %@)", window.identifier, NSApp.isActive, NSApp.keyWindow.identifier);
    NSEvent* (^escape)(NSEventType) = ^NSEvent*(NSEventType type) {
        return [NSEvent keyEventWithType:type location:NSZeroPoint modifierFlags:0
                               timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:window.windowNumber
                                 context:nil characters:@"\e" charactersIgnoringModifiers:@"\e" isARepeat:NO keyCode:53];
    };
    if (NSApp.keyWindow == window) {
        [NSApp postEvent:escape(NSEventTypeKeyDown) atStart:NO];
        [NSApp postEvent:escape(NSEventTypeKeyUp) atStart:NO];
    } else {
        [window sendEvent:escape(NSEventTypeKeyDown)];
    }
}

// A key window gets the key through the event queue like a real key press, so AppKit also sees it as the current
// event; without one the event can only go to the window directly.
static void pressReturn(NSWindow* window, NSEventModifierFlags modifiers) {
    say(@"Return sent to %@ (app active %d, key window %@)", window.identifier, NSApp.isActive, NSApp.keyWindow.identifier);
    if (NSApp.keyWindow == window) {
        [NSApp postEvent:returnEvent(NSEventTypeKeyDown, window, modifiers) atStart:NO];
        [NSApp postEvent:returnEvent(NSEventTypeKeyUp, window, modifiers) atStart:NO];
    } else if (modifiers) {
        [window performKeyEquivalent:returnEvent(NSEventTypeKeyDown, window, modifiers)];
    } else {
        [window sendEvent:returnEvent(NSEventTypeKeyDown, window, modifiers)];
    }
}

static NSUInteger listCount(void) {
    return [[control(@"connections.list") valueForKey:@"items"] count];
}

static void selectRowNamed(NSString* name) {
    NSView* list = control(@"connections.list");
    NSArray* items = [list valueForKey:@"items"];
    NSUInteger index = [items indexOfObjectPassingTest:^BOOL(id item, NSUInteger, BOOL*) {
        return [[item valueForKey:@"name"] isEqual:name];
    }];
    id delegate = [list valueForKey:@"delegate"];
    ((void (*)(id, SEL, id, NSInteger))objc_msgSend)(delegate, sel_registerName("connectionList:didSelect:"), list,
                                                     (NSInteger)index);
}

// Writes the in-app renders; with ROVA_UI_CAPTURE=1 the runner also captures the window with screencapture.
static void shoot(NSWindow* window, NSString* name) {
    if (!window) {
        say(@"shot %@: no window", name);
        return;
    }
    const char* capture = getenv("ROVA_UI_CAPTURE");
    if (capture && !strcmp(capture, "1")) {
        // A window behind other apps gets no display link ticks, so draw the frame the capture should show.
        if ([window.contentView respondsToSelector:sel_registerName("renderMain:")]) {
            ((void (*)(id, SEL, uint64_t))objc_msgSend)(window.contentView, sel_registerName("renderMain:"),
                                                       rova::monotonic_ns());
        }
        NSString* request = [gDir stringByAppendingPathComponent:@"shot.req"];
        NSString* ack = [gDir stringByAppendingPathComponent:@"shot.ack"];
        [[NSFileManager defaultManager] removeItemAtPath:ack error:nil];
        NSString* line = [NSString stringWithFormat:@"%@ %ld\n", name, (long)window.windowNumber];
        [line writeToFile:request atomically:YES encoding:NSUTF8StringEncoding error:nil];
        NSDate* until = [NSDate dateWithTimeIntervalSinceNow:10];
        while (![[NSFileManager defaultManager] fileExistsAtPath:ack] && until.timeIntervalSinceNow > 0) {
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        }
        [[NSFileManager defaultManager] removeItemAtPath:ack error:nil];
    }
    NSView* view = window.contentView;
    [view displayIfNeeded];
    NSBitmapImageRep* views = [view bitmapImageRepForCachingDisplayInRect:view.bounds];
    [view cacheDisplayInRect:view.bounds toBitmapImageRep:views];
    [[views representationUsingType:NSBitmapImageFileTypePNG properties:@{}]
        writeToFile:[gDir stringByAppendingPathComponent:[name stringByAppendingString:@"-views.png"]] atomically:YES];
    // The layer tree render also shows controls that draw through their layers.
    CGFloat scale = window.backingScaleFactor > 0 ? window.backingScaleFactor : 2;
    size_t width = (size_t)(view.bounds.size.width * scale);
    size_t height = (size_t)(view.bounds.size.height * scale);
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef context =
        CGBitmapContextCreate(NULL, width, height, 8, 0, space, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGContextSetFillColorWithColor(context, (window.backgroundColor ?: NSColor.windowBackgroundColor).CGColor);
    CGContextFillRect(context, CGRectMake(0, 0, width, height));
    CGContextScaleCTM(context, scale, scale);
    if (view.layer.geometryFlipped || view.isFlipped) {
        CGContextTranslateCTM(context, 0, view.bounds.size.height);
        CGContextScaleCTM(context, 1, -1);
    }
    [view.layer renderInContext:context];
    CGImageRef image = CGBitmapContextCreateImage(context);
    NSBitmapImageRep* layers = [[NSBitmapImageRep alloc] initWithCGImage:image];
    [[layers representationUsingType:NSBitmapImageFileTypePNG properties:@{}]
        writeToFile:[gDir stringByAppendingPathComponent:[name stringByAppendingString:@"-layers.png"]] atomically:YES];
    CGImageRelease(image);
    CGContextRelease(context);

    // The frame Metal draws, which the renders above leave out, with the layer tree over it.
    rova::App& a = rova::app();
    MTLTextureDescriptor* desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                    width:width
                                                                                   height:height
                                                                                mipmapped:NO];
    desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    desc.storageMode = MTLStorageModeShared;
    id<MTLTexture> texture = [a.metal.device newTextureWithDescriptor:desc];
    rova::GridFrameInfo info{};
    a.session.refresh();
    if (texture && rova::render_grid_frame(a.renderer, a.session, texture, nil, (uint32_t)width, (uint32_t)height, true,
                                           &info)) {
        NSMutableData* pixels = [NSMutableData dataWithLength:width * height * 4];
        [texture getBytes:pixels.mutableBytes bytesPerRow:width * 4 fromRegion:MTLRegionMake2D(0, 0, width, height)
              mipmapLevel:0];
        CGContextRef frame = CGBitmapContextCreate(pixels.mutableBytes, width, height, 8, width * 4, space,
                                                   (CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
        CGContextScaleCTM(frame, scale, scale);
        if (view.layer.geometryFlipped || view.isFlipped) {
            CGContextTranslateCTM(frame, 0, view.bounds.size.height);
            CGContextScaleCTM(frame, 1, -1);
        }
        [view.layer renderInContext:frame];
        CGImageRef composed = CGBitmapContextCreateImage(frame);
        [[[[NSBitmapImageRep alloc] initWithCGImage:composed] representationUsingType:NSBitmapImageFileTypePNG
                                                                           properties:@{}]
            writeToFile:[gDir stringByAppendingPathComponent:[name stringByAppendingString:@"-frame.png"]]
             atomically:YES];
        CGImageRelease(composed);
        CGContextRelease(frame);
    } else {
        say(@"shot %@: no frame", name);
    }
    CGColorSpaceRelease(space);
    say(@"shot %@ window %ld", name, (long)window.windowNumber);
}

static NSString* storePath(void) {
    return @(getenv("ROVA_CONNECTIONS_FILE"));
}

static NSDictionary* storeFile(void) {
    NSData* data = [NSData dataWithContentsOfFile:storePath()];
    return data ? [NSPropertyListSerialization propertyListWithData:data options:0 format:nil error:nil] : nil;
}

static NSUInteger savedCount(void) {
    return [storeFile()[@"connections"] count];
}

static NSDictionary* storedNamed(NSString* name) {
    for (NSDictionary* connection in storeFile()[@"connections"]) {
        if ([connection[@"name"] isEqual:name]) {
            return connection;
        }
    }
    return nil;
}

// Short texts only count as whole values, so a short password does not match unrelated strings.
static BOOL plistHolds(id node, NSString* text) {
    if ([node isKindOfClass:[NSString class]]) {
        return [node isEqualToString:text] || (text.length >= 8 && [node containsString:text]);
    }
    if ([node isKindOfClass:[NSDictionary class]]) {
        for (id key in node) {
            if (plistHolds(key, text) || plistHolds(node[key], text)) {
                return YES;
            }
        }
    }
    if ([node isKindOfClass:[NSArray class]]) {
        for (id value in node) {
            if (plistHolds(value, text)) {
                return YES;
            }
        }
    }
    return NO;
}

// Attributes only, so reading them never asks for Keychain access.
static NSDictionary* keychainItem(id account) {
    if (![account isKindOfClass:[NSString class]] || ![account length]) {
        return nil;
    }
    NSDictionary* query = @{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
                            (__bridge id)kSecAttrService: @(getenv("ROVA_KEYCHAIN_SERVICE")),
                            (__bridge id)kSecAttrAccount: account,
                            (__bridge id)kSecReturnAttributes: @YES};
    CFTypeRef found = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)query, &found) != errSecSuccess) {
        return nil;
    }
    return (__bridge_transfer NSDictionary*)found;
}

static rova::TableStore& dbStore(void) {
    return rova::app().session.tab(rova::kDatabaseTab).store;
}

static NSString* columnName(uint32_t col) {
    if (col >= dbStore().column_count()) {
        return @"";
    }
    rova::StrView name = dbStore().column(col).name;
    return [[NSString alloc] initWithBytes:name.ptr length:name.len encoding:NSUTF8StringEncoding] ?: @"";
}

static NSString* cellText(uint64_t row, uint32_t col) {
    if (row >= dbStore().row_count() || col >= dbStore().column_count()) {
        return @"";
    }
    rova::StrView value = dbStore().cell(row, col).text;
    return [[NSString alloc] initWithBytes:value.ptr length:value.len encoding:NSUTF8StringEncoding] ?: @"";
}

static BOOL loaded(void) {
    rova::LoadState state = dbStore().load_state();
    return !rova::app().session.busy() && (state == rova::LoadState::Done || state == rova::LoadState::Failed);
}

static BOOL listsTables(void) {
    return dbStore().load_state() == rova::LoadState::Done &&
           [columnName(1) caseInsensitiveCompare:@"table_name"] == NSOrderedSame;
}

static NSMutableDictionary<NSString*, NSString*>* emptyServer(void) {
    return [@{@"host": @"", @"port": @"", @"user": @"", @"password": @"", @"database": @"", @"socket": @"",
              @"ssl": @""} mutableCopy];
}

// postgresql:// or mysql:// URL; user, password and path come percent-decoded.
static Server* serverFromUrl(NSString* text) {
    NSURLComponents* url = [NSURLComponents componentsWithString:text];
    if (!url.scheme.length) {
        return nil;
    }
    NSMutableDictionary<NSString*, NSString*>* server = emptyServer();
    server[@"host"] = url.host ?: @"";
    server[@"port"] = url.port ? url.port.stringValue : @"";
    server[@"user"] = url.user ?: @"";
    server[@"password"] = url.password ?: @"";
    NSString* path = url.path ?: @"";
    server[@"database"] = [path hasPrefix:@"/"] ? [path substringFromIndex:1] : path;
    for (NSURLQueryItem* item in url.queryItems) {
        NSString* value = item.value ?: @"";
        if ([item.name isEqualToString:@"host"]) {
            server[@"host"] = value;
        } else if ([item.name isEqualToString:@"socket"]) {
            server[@"socket"] = value;
        } else if ([item.name isEqualToString:@"ssl-mode"] || [item.name isEqualToString:@"sslmode"]) {
            server[@"ssl"] = value.lowercaseString;
        }
    }
    return server;
}

// libpq conninfo: a URI, or key=value pairs whose values may be single quoted, with backslash escapes.
static Server* serverFromConninfo(NSString* text) {
    if ([text hasPrefix:@"postgresql://"] || [text hasPrefix:@"postgres://"]) {
        return serverFromUrl(text);
    }
    NSDictionary* fields = @{@"host": @"host", @"hostaddr": @"hostaddr", @"port": @"port", @"user": @"user",
                             @"password": @"password", @"dbname": @"database", @"sslmode": @"ssl"};
    NSMutableDictionary<NSString*, NSString*>* server = emptyServer();
    const char* p = text.UTF8String;
    while (true) {
        while (isspace((unsigned char)*p)) {
            p++;
        }
        if (!*p) {
            break;
        }
        const char* key = p;
        while (*p && *p != '=' && !isspace((unsigned char)*p)) {
            p++;
        }
        NSString* name = [[NSString alloc] initWithBytes:key length:(NSUInteger)(p - key) encoding:NSUTF8StringEncoding];
        while (isspace((unsigned char)*p)) {
            p++;
        }
        if (*p != '=') {
            return nil;
        }
        p++;
        while (isspace((unsigned char)*p)) {
            p++;
        }
        BOOL quoted = *p == '\'';
        if (quoted) {
            p++;
        }
        NSMutableData* value = [NSMutableData data];
        while (*p && (quoted ? *p != '\'' : !isspace((unsigned char)*p))) {
            if (*p == '\\' && p[1]) {
                p++;
            }
            [value appendBytes:p length:1];
            p++;
        }
        if (quoted) {
            if (*p != '\'') {
                return nil;
            }
            p++;
        }
        NSString* field = name ? fields[name] : nil;
        NSString* decoded = [[NSString alloc] initWithData:value encoding:NSUTF8StringEncoding];
        if (field && decoded) {
            server[field] = decoded;
        }
    }
    if (!server[@"host"].length && server[@"hostaddr"].length) {
        server[@"host"] = server[@"hostaddr"];
    }
    [server removeObjectForKey:@"hostaddr"];
    return server;
}

// Never prints the value: it may hold a password.
static Server* serverFromEnv(const char* variable, BOOL mysql) {
    const char* raw = getenv(variable);
    if (!raw || !*raw) {
        return nil;
    }
    NSString* text = [NSString stringWithUTF8String:raw];
    Server* server = text ? (mysql ? serverFromUrl(text) : serverFromConninfo(text)) : nil;
    if (!server) {
        say(@"%s cannot be read", variable);
        exit(2);
    }
    return server;
}

static void fillServer(Server* server) {
    typeInto(@"connections.host", server[@"host"]);
    typeInto(@"connections.port", server[@"port"]);
    typeInto(@"connections.user", server[@"user"]);
    typeInto(@"connections.password", server[@"password"]);
    typeInto(@"connections.database", server[@"database"]);
    if (server[@"socket"].length) {
        typeInto(@"connections.socket", server[@"socket"]);
    }
    if (server[@"ssl"].length && [control(@"connections.ssl") itemWithTitle:server[@"ssl"]]) {
        choosePopup(@"connections.ssl", server[@"ssl"]);
    }
}

static BOOL savedMatches(NSDictionary* saved, Server* server) {
    return [saved[@"host"] isEqual:server[@"host"]] && [saved[@"user"] isEqual:server[@"user"]] &&
           [saved[@"database"] isEqual:server[@"database"]] && [saved[@"port"] intValue] == server[@"port"].intValue;
}

// Accepts connections into the kernel backlog and never answers, so a Test against it stays busy.
static int silentPort(void) {
    static int port = 0;
    if (port) {
        return port;
    }
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in address = {};
    address.sin_len = sizeof address;
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    socklen_t length = sizeof address;
    if (fd < 0 || bind(fd, (struct sockaddr*)&address, sizeof address) != 0 || listen(fd, 16) != 0 ||
        getsockname(fd, (struct sockaddr*)&address, &length) != 0) {
        say(@"could not open a silent listener");
        exit(2);
    }
    port = ntohs(address.sin_port);
    return port;
}

// Deletes every saved connection through the sheet, confirming each alert; YES once the file lists none.
static BOOL deleteAll(void) {
    NSWindow* sheet = sheetNamed(@"connections.sheet");
    if (!sheet) {
        return NO;
    }
    if (sheet.attachedSheet) {
        [buttonTitled(sheet.attachedSheet.contentView, @"Delete") performClick:nil];
        return NO;
    }
    if (statusText().length) {
        say(@"status: %@", statusText());
    }
    if (savedCount() == 0) {
        return YES;
    }
    say(@"deleting %@", [control(@"connections.name") stringValue]);
    click(@"connections.remove");
    return NO;
}

static void addCloseSheet(void) {
    add(@"close", ^BOOL {
        click(@"connections.close");
        expect(mainWindow().attachedSheet == nil, @"Close ends the sheet");
        return YES;
    });
}

static void addCleanup(void) {
    add(@"manage for cleanup", ^BOOL {
        gVars[@"ids"] = [storeFile()[@"connections"] valueForKey:@"id"] ?: @[];
        return menuAction(@"File", @"Manage Connections…");
    });
    add(@"delete all", ^BOOL {
        return deleteAll();
    });
    add(@"verify cleanup", ^BOOL {
        say(@"deleted %lu saved connections", (unsigned long)[gVars[@"ids"] count]);
        for (id identifier in gVars[@"ids"]) {
            expect(keychainItem(identifier) == nil, [NSString stringWithFormat:@"Keychain item removed for %@", identifier]);
        }
        expect(savedCount() == 0, @"no saved connections left");
        return YES;
    });
    addCloseSheet();
}

static BOOL menuEnabled(NSString* menuTitle, NSString* itemTitle) {
    NSMenu* menu = [NSApp.mainMenu itemWithTitle:menuTitle].submenu;
    [menu update];
    NSInteger index = [menu indexOfItemWithTitle:itemTitle];
    return index >= 0 && [menu itemAtIndex:index].isEnabled;
}

static NSTextView* queryEditor(void) {
    return (NSTextView*)find(mainWindow().contentView, @"query.editor");
}

static BOOL editorShown(void) {
    NSTextView* editor = queryEditor();
    return editor && !editor.enclosingScrollView.hidden && mainWindow().firstResponder == editor;
}

static void setEditorText(NSString* text, NSRange selection) {
    NSTextView* editor = queryEditor();
    [editor selectAll:nil];
    [editor insertText:text replacementRange:editor.selectedRange];
    editor.selectedRange = selection;
}

static NSString* activeColumn(uint32_t col) {
    rova::TableStore& store = rova::app().session.active_tab().store;
    if (col >= store.column_count()) {
        return @"";
    }
    rova::StrView name = store.column(col).name;
    return [[NSString alloc] initWithBytes:name.ptr length:name.len encoding:NSUTF8StringEncoding] ?: @"";
}

static NSString* activeCell(uint64_t row, uint32_t col) {
    rova::TableStore& store = rova::app().session.active_tab().store;
    if (row >= store.row_count() || col >= store.column_count()) {
        return @"";
    }
    rova::StrView value = store.cell(row, col).text;
    return [[NSString alloc] initWithBytes:value.ptr length:value.len encoding:NSUTF8StringEncoding] ?: @"";
}

static NSString* workspaceStatus(void) {
    rova::app().session.refresh();
    rova::StrView status = rova::app().session.workspace_chrome().status;
    return [[NSString alloc] initWithBytes:status.ptr length:status.len encoding:NSUTF8StringEncoding] ?: @"";
}

static BOOL queryDone(void) {
    rova::Session& session = rova::app().session;
    rova::LoadState state = session.active_tab().store.load_state();
    session.refresh();
    return !session.query_running(session.active()) &&
           (state == rova::LoadState::Done || state == rova::LoadState::Failed);
}

// Waits for the editor of the active query tab, failing after about 2 s.
static Step waitEditor(NSString* what) {
    return ^BOOL {
        if (editorShown()) {
            gWait = 0;
            expect(YES, what);
            return YES;
        }
        if (!ticks(40)) {
            return NO;
        }
        expect(NO, what);
        return YES;
    };
}

static Step waitQuery(NSString* column, NSString* firstCell, uint64_t rows) {
    return ^BOOL {
        if (!queryDone()) {
            return NO;
        }
        uint64_t got = rova::app().session.active_tab().store.row_count();
        bool match = [activeColumn(0) isEqualToString:column] && [activeCell(0, 0) isEqualToString:firstCell] && got == rows;
        // A posted key event can still be in the queue, with the previous result on screen.
        if (!match && !ticks(20)) {
            return NO;
        }
        gWait = 0;
        say(@"result column %@, first cell %@, %llu rows, status %@", activeColumn(0), activeCell(0, 0),
            (unsigned long long)got, workspaceStatus());
        expect(match, [NSString stringWithFormat:@"the query returns %@ = %@ in %llu rows", column, firstCell,
                                          (unsigned long long)rows]);
        return YES;
    };
}

// A query tab on the open server connection: the statement at the cursor runs on the tab's own connection.
static void addServerQuery(NSString* name, NSString* sql, NSString* column, NSString* value) {
    NSString* rowsKey = [name stringByAppendingString:@" database rows"];
    add([name stringByAppendingString:@" new query"], ^BOOL {
        gVars[rowsKey] = @(dbStore().row_count());
        return menuAction(@"Query", @"New Query");
    });
    add([name stringByAppendingString:@" editor"], waitEditor([name stringByAppendingString:@" query tab shows its editor"]));
    add([name stringByAppendingString:@" run"], ^BOOL {
        setEditorText(sql, NSMakeRange(sql.length, 0));
        return menuAction(@"Query", @"Run Query");
    });
    add([name stringByAppendingString:@" result"], waitQuery(column, value, 1));
    add([name stringByAppendingString:@" close query"], ^BOOL {
        return menuAction(@"File", @"Close Query");
    });
    add([name stringByAppendingString:@" back to the database tab"], ^BOOL {
        expect(rova::app().session.active() == rova::kDatabaseTab && dbStore().load_state() == rova::LoadState::Done &&
                   dbStore().row_count() == [gVars[rowsKey] unsignedLongLongValue],
               [name stringByAppendingString:@" closing the query tab shows the database tab with its rows"]);
        return YES;
    });
}

static void addCreate(Server* pg, Server* my) {
    NSString* sqlitePath = @(getenv("ROVA_UI_SQLITE") ?: "");
    NSString* pgPassword = pg[@"password"];
    BOOL hasPassword = pgPassword.length > 0;
    gVars[@"pg_checks_password"] = @NO;
    add(@"menu new connection", ^BOOL {
        return menuAction(@"File", @"New Connection…");
    });
    add(@"sheet appears", ^BOOL {
        NSWindow* sheet = sheetNamed(@"connections.sheet");
        if (!sheet.isVisible) {
            return NO;
        }
        expect([[control(@"connections.name") stringValue] isEqual:@"New Connection"], @"new connection has the default name");
        expect([[control(@"connections.kind") titleOfSelectedItem] isEqual:@"PostgreSQL"], @"new connection is PostgreSQL");
        expect([[control(@"connections.sql") string] containsString:@"information_schema.tables"], @"default query lists tables");
        expect(savedCount() == 0, @"nothing is saved before an edit");
        expect([control(@"connections.socket") isHiddenOrHasHiddenAncestor], @"socket row hidden for PostgreSQL");
        expect([control(@"connections.path") isHiddenOrHasHiddenAncestor], @"file row hidden for PostgreSQL");
        expect(sheet.firstResponder == [sheet fieldEditor:NO forObject:control(@"connections.name")], @"name field has focus");
        return YES;
    });
    add(@"let it draw", ^BOOL {
        return ticks(10);
    });
    add(@"shot new", ^BOOL {
        shoot(mainWindow().attachedSheet, @"01_new_connection");
        return YES;
    });
    add(@"fill pg", ^BOOL {
        typeInto(@"connections.name", @"UI PG");
        fillServer(pg);
        endEditing();
        NSDictionary* saved = storedNamed(@"UI PG");
        expect(saved != nil, @"PG connection saved after editing");
        expect(savedMatches(saved, pg) && [saved[@"kind"] isEqual:@"postgresql"], @"PG fields saved");
        if (hasPassword) {
            expect([saved[@"savedPassword"] boolValue], @"PG password flagged as saved");
            expect(!plistHolds(storeFile(), pgPassword), @"password is not in the plist");
            NSDictionary* item = keychainItem(saved[@"id"]);
            expect(item != nil, @"PG password is in the Keychain");
            expect([item[(__bridge id)kSecAttrLabel] isEqual:@"Rova: UI PG"], @"Keychain item is labelled with the connection name");
            expect([[control(@"connections.password") stringValue] length] == 0 &&
                       [[control(@"connections.password") placeholderString] isEqual:@"Saved in Keychain"],
                   @"password field cleared, placeholder says saved");
            expect(![control(@"connections.forget") isHidden], @"Forget button shown");
        } else {
            skip(@"PG password goes to the Keychain, not the plist", @"ROVA_TEST_PG_CONNINFO has no password");
        }
        click(@"connections.test");
        return YES;
    });
    add(@"test pg", ^BOOL {
        if (!settled()) {
            return NO;
        }
        say(@"status: %@", statusText());
        expect([statusText() hasPrefix:@"Connected · PostgreSQL"], @"Test reports the PostgreSQL version");
        return YES;
    });
    add(@"shot pg", ^BOOL {
        shoot(mainWindow().attachedSheet, @"02_pg_tested");
        return YES;
    });
    add(@"wrong password", ^BOOL {
        if (!hasPassword) {
            skip(@"wrong password is reported", @"ROVA_TEST_PG_CONNINFO has no password");
            return YES;
        }
        typeInto(@"connections.password", kWrongPassword);
        click(@"connections.test");
        return YES;
    });
    add(@"wrong password result", ^BOOL {
        if (!hasPassword) {
            return YES;
        }
        if (!settled()) {
            return NO;
        }
        say(@"status: %@", statusText());
        if ([statusText() hasPrefix:@"Connected"]) {
            skip(@"wrong password is reported", @"the server accepted a wrong password");
        } else {
            expect([statusText() containsString:@"password authentication failed"], @"wrong password is reported");
            expect([[control(@"connections.status") textColor] isEqual:NSColor.systemRedColor], @"error shown in red");
            gVars[@"pg_checks_password"] = @YES;
        }
        typeInto(@"connections.password", pgPassword);
        endEditing();
        return YES;
    });
    add(@"add mysql", ^BOOL {
        click(@"connections.add");
        expect(listCount() == 2, @"plus adds a second row");
        choosePopup(@"connections.kind", @"MySQL");
        expect(![control(@"connections.socket") isHiddenOrHasHiddenAncestor], @"socket row shown for MySQL");
        expect([[control(@"connections.sql") string] containsString:@"DATABASE()"], @"query switched to the MySQL default");
        expect([[control(@"connections.port") placeholderString] isEqual:@"3306"], @"MySQL port placeholder");
        expect([[control(@"connections.ssl") itemTitles] containsObject:@"verify_identity"], @"MySQL SSL modes listed");
        typeInto(@"connections.name", @"UI MySQL");
        fillServer(my);
        endEditing();
        NSDictionary* saved = storedNamed(@"UI MySQL");
        expect(saved && savedMatches(saved, my) && [saved[@"kind"] isEqual:@"mysql"], @"MySQL connection saved");
        click(@"connections.test");
        return YES;
    });
    add(@"test mysql", ^BOOL {
        if (!settled()) {
            return NO;
        }
        say(@"status: %@", statusText());
        expect([statusText() hasPrefix:@"Connected · MySQL"], @"Test reports the MySQL version");
        return YES;
    });
    add(@"shot mysql", ^BOOL {
        shoot(mainWindow().attachedSheet, @"03_mysql_tested");
        return YES;
    });
    add(@"bad port", ^BOOL {
        id before = storedNamed(@"UI MySQL")[@"port"];
        typeInto(@"connections.port", @"99999");
        endEditing();
        expect([statusText() isEqual:@"Port must be a number from 1 to 65535"], @"bad port is rejected");
        expect([storedNamed(@"UI MySQL")[@"port"] isEqual:before], @"bad port is not saved");
        typeInto(@"connections.port", my[@"port"]);
        endEditing();
        return YES;
    });
    add(@"prune blank", ^BOOL {
        NSUInteger before = listCount();
        click(@"connections.add");
        NSUInteger middle = listCount();
        click(@"connections.add");
        expect(middle == before + 1 && listCount() == before + 1, @"an untouched new connection is dropped when another is added");
        return YES;
    });
    add(@"sqlite", ^BOOL {
        choosePopup(@"connections.kind", @"SQLite");
        expect([control(@"connections.host") isHiddenOrHasHiddenAncestor] &&
                   ![control(@"connections.path") isHiddenOrHasHiddenAncestor],
               @"SQLite shows the file row only");
        typeInto(@"connections.name", @"UI SQLite");
        typeInto(@"connections.path", sqlitePath);
        endEditing();
        click(@"connections.test");
        say(@"status: %@", statusText());
        expect([statusText() hasPrefix:@"Opened "], @"SQLite test opens the file");
        expect(listCount() == 3, @"three saved connections");
        return YES;
    });
    add(@"shot sqlite", ^BOOL {
        shoot(mainWindow().attachedSheet, @"04_sqlite");
        return YES;
    });
    add(@"select mysql", ^BOOL {
        selectRowNamed(@"UI MySQL");
        expect([[control(@"connections.name") stringValue] isEqual:@"UI MySQL"] &&
                   [[control(@"connections.host") stringValue] isEqual:my[@"host"]],
               @"selecting a row loads its fields");
        NSWindow* sheet = mainWindow().attachedSheet;
        NSTextView* sql = control(@"connections.sql");
        [sheet makeFirstResponder:sql];
        [sql setSelectedRange:NSMakeRange(sql.string.length, 0)];
        gVars[@"sql_length"] = @(sql.string.length);
        pressReturn(sheet, 0);
        return YES;
    });
    add(@"return in query", ^BOOL {
        if (!ticks(10)) {
            return NO;
        }
        NSTextView* sql = control(@"connections.sql");
        NSUInteger before = [gVars[@"sql_length"] unsignedIntegerValue];
        BOOL attached = sheetNamed(@"connections.sheet") != nil;
        say(@"after Return in the query: attached %d, length %lu -> %lu", attached, (unsigned long)before,
            (unsigned long)sql.string.length);
        expect(attached && ![statusText() hasPrefix:@"Connecting"], @"Return in the query does not connect");
        if (!attached) {
            return YES;
        }
        expect(sql.string.length == before + 1, @"Return in the query inserts a newline");
        if (sql.string.length > before) {
            [sql insertText:@"" replacementRange:NSMakeRange(before, sql.string.length - before)];
        }
        [mainWindow().attachedSheet makeFirstResponder:control(@"connections.name")];
        pressReturn(mainWindow().attachedSheet, 0);
        return YES;
    });
    add(@"return connects", ^BOOL {
        if (!sheetNamed(@"connections.sheet")) {
            gWait = 0;
            if (![gVars[@"connect_clicked"] boolValue]) {
                expect(YES, @"Return in a field connects and closes the sheet");
            }
            say(@"title: %@", mainWindow().title);
            expect([mainWindow().title isEqual:@"Rova · UI MySQL"], @"window title names the connection");
            return YES;
        }
        if ([statusText() hasPrefix:@"Connecting"] || [gVars[@"connect_clicked"] boolValue] || ++gWait < 40) {
            return NO;
        }
        gWait = 0;
        say(@"sheet still open after Return, status '%@'", statusText());
        if (NSApp.isActive) {
            expect(NO, @"Return in a field connects and closes the sheet");
        } else {
            skip(@"Return in a field connects and closes the sheet", @"the app is not active");
        }
        gVars[@"connect_clicked"] = @YES;
        click(@"connections.connect");
        return NO;
    });
    add(@"let rows arrive", ^BOOL {
        if (!loaded()) {
            return NO;
        }
        say(@"grid: %llu rows, columns %@, %@", (unsigned long long)dbStore().row_count(), columnName(0), columnName(1));
        expect(listsTables(), @"MySQL table list query ran");
        return YES;
    });
    add(@"shot mysql grid", ^BOOL {
        shoot(mainWindow(), @"05_mysql_grid");
        return YES;
    });
    add(@"run sql menu", ^BOOL {
        return menuAction(@"Query", @"Run SQL…");
    });
    add(@"run sql", ^BOOL {
        NSWindow* sheet = sheetNamed(@"sql.sheet");
        if (!sheet) {
            return NO;
        }
        NSTextView* text = (NSTextView*)find(sheet.contentView, @"sql.text");
        expect([text.string containsString:@"DATABASE()"], @"Run SQL starts from the current query");
        [text insertText:@"SELECT 1 AS id, 'Lan' AS name, 'Hà Nội' AS city UNION ALL SELECT 2, 'Minh', 'Đà Nẵng' "
                         @"UNION ALL SELECT 3, 'Chi', 'Huế' ORDER BY id"
            replacementRange:NSMakeRange(0, text.string.length)];
        return YES;
    });
    add(@"shot run sql", ^BOOL {
        if (!ticks(6)) {
            return NO;
        }
        shoot(sheetNamed(@"sql.sheet"), @"06_run_sql");
        return YES;
    });
    add(@"cmd return", ^BOOL {
        pressReturn(sheetNamed(@"sql.sheet"), NSEventModifierFlagCommand);
        return YES;
    });
    add(@"cmd return runs", ^BOOL {
        NSWindow* sheet = sheetNamed(@"sql.sheet");
        if (!sheet) {
            gWait = 0;
            expect(YES, @"Cmd+Return runs the query");
            return YES;
        }
        if (!ticks(20)) {
            return NO;
        }
        if (NSApp.isActive) {
            expect(NO, @"Cmd+Return runs the query");
        } else {
            skip(@"Cmd+Return runs the query", @"the app is not active");
        }
        [(NSButton*)find(sheet.contentView, @"sql.run") performClick:nil];
        return YES;
    });
    add(@"let sql rows arrive", ^BOOL {
        if (!loaded()) {
            return NO;
        }
        say(@"grid: %llu rows, cell(1,2) %@", (unsigned long long)dbStore().row_count(), cellText(1, 2));
        expect(dbStore().row_count() == 3 && [cellText(1, 2) isEqualToString:@"Đà Nẵng"], @"Run SQL result is in the grid");
        return YES;
    });
    add(@"shot sql grid", ^BOOL {
        shoot(mainWindow(), @"07_sql_result");
        return YES;
    });
    addServerQuery(@"mysql", @"SELECT 1;\nSELECT 'it\\'s;' AS quoted", @"quoted", @"it's;");
    add(@"connect to pg", ^BOOL {
        NSMenu* file = [NSApp.mainMenu itemWithTitle:@"File"].submenu;
        NSMenu* saved = [file itemWithTitle:@"Connect To"].submenu;
        [saved.delegate menuNeedsUpdate:saved];
        NSArray* titles = [saved.itemArray valueForKey:@"title"];
        say(@"Connect To: %@", [titles componentsJoinedByString:@", "]);
        expect(titles.count == 3 && [titles containsObject:@"UI PG"] && [titles containsObject:@"UI MySQL"] &&
                   [titles containsObject:@"UI SQLite"],
               @"Connect To lists the saved connections");
        [saved update];
        [saved performActionForItemAtIndex:[saved indexOfItemWithTitle:@"UI PG"]];
        expect([mainWindow().title isEqual:@"Rova · UI PG"], @"Connect To opens the connection");
        return YES;
    });
    add(@"let pg rows arrive", ^BOOL {
        if (!loaded()) {
            return NO;
        }
        say(@"grid: %llu rows, %u columns", (unsigned long long)dbStore().row_count(), dbStore().column_count());
        expect(rova::app().session.db_kind() == rova::DbKind::Postgres && dbStore().column_count() == 3 && listsTables(),
               @"PostgreSQL table list query ran");
        return YES;
    });
    add(@"shot pg grid", ^BOOL {
        shoot(mainWindow(), @"08_pg_grid");
        return YES;
    });
    addServerQuery(@"pg", @"SELECT 1;\nSELECT $fn$a;b$fn$ AS dollar", @"dollar", @"a;b");
    add(@"manage", ^BOOL {
        return menuAction(@"File", @"Manage Connections…");
    });
    add(@"manage sheet", ^BOOL {
        if (!sheetNamed(@"connections.sheet")) {
            return NO;
        }
        expect(listCount() == 3, @"manage shows the three saved connections");
        if (![gVars[@"pg_checks_password"] boolValue]) {
            skip(@"a failed connect keeps the sheet open with the error", @"no wrong password check ran");
            return YES;
        }
        selectRowNamed(@"UI PG");
        typeInto(@"connections.password", kWrongPassword);
        click(@"connections.connect");
        return YES;
    });
    add(@"failed connect", ^BOOL {
        if (![gVars[@"pg_checks_password"] boolValue]) {
            return YES;
        }
        if (!settled()) {
            return NO;
        }
        say(@"status: %@", statusText());
        expect(sheetNamed(@"connections.sheet") != nil && [statusText() containsString:@"password authentication failed"],
               @"a failed connect keeps the sheet open with the error");
        shoot(mainWindow().attachedSheet, @"09_connect_failed");
        typeInto(@"connections.password", pgPassword);
        endEditing();
        return YES;
    });
    addCloseSheet();
}

static void addStale(Server* pg) {
    NSString* emptyPath = @(getenv("ROVA_UI_EMPTY_SQLITE") ?: "");
    add(@"open", ^BOOL {
        return menuAction(@"File", @"New Connection…");
    });
    add(@"test pg", ^BOOL {
        if (!sheetNamed(@"connections.sheet")) {
            return NO;
        }
        typeInto(@"connections.name", @"Stale");
        fillServer(pg);
        endEditing();
        click(@"connections.test");
        return YES;
    });
    add(@"tested", ^BOOL {
        if (!settled()) {
            return NO;
        }
        say(@"status: %@", statusText());
        expect([statusText() hasPrefix:@"Connected · PostgreSQL"], @"test passes");
        typeInto(@"connections.name", @"Stale Renamed");
        expect([statusText() hasPrefix:@"Connected · PostgreSQL"], @"renaming keeps the result");
        typeInto(@"connections.host", @"bogus.invalid");
        say(@"after host edit: '%@'", statusText());
        expect(statusText().length == 0, @"editing the host clears the old result");
        endEditing();
        return YES;
    });
    add(@"edit during test", ^BOOL {
        typeInto(@"connections.host", @"127.0.0.1");
        typeInto(@"connections.port", [NSString stringWithFormat:@"%d", silentPort()]);
        endEditing();
        click(@"connections.test");
        expect([statusText() hasPrefix:@"Testing"], @"test against the silent port is running");
        return YES;
    });
    add(@"user during test", ^BOOL {
        if (!ticks(4)) {
            return NO;
        }
        typeInto(@"connections.user", @"someone");
        BOOL enabled = [control(@"connections.test") isEnabled];
        say(@"after user edit: status '%@', test enabled %d", statusText(), enabled);
        expect(statusText().length == 0 && enabled, @"editing a field stops the running test");
        endEditing();
        click(@"connections.test");
        expect([statusText() hasPrefix:@"Testing"], @"a new test runs");
        return YES;
    });
    add(@"kind during test", ^BOOL {
        if (!ticks(4)) {
            return NO;
        }
        choosePopup(@"connections.kind", @"MySQL");
        BOOL enabled = [control(@"connections.test") isEnabled];
        say(@"after kind change: status '%@', test enabled %d", statusText(), enabled);
        expect(statusText().length == 0 && enabled, @"switching kind stops the test");
        return YES;
    });
    add(@"long host", ^BOOL {
        typeInto(@"connections.host", [@"" stringByPaddingToLength:1100 withString:@"a" startingAtIndex:0]);
        endEditing();
        click(@"connections.test");
        say(@"status: %@", statusText());
        expect([statusText() isEqual:@"The connection details are too long"], @"Test refuses details Connect would refuse");
        return YES;
    });
    add(@"empty sqlite", ^BOOL {
        choosePopup(@"connections.kind", @"SQLite");
        typeInto(@"connections.path", emptyPath);
        endEditing();
        click(@"connections.test");
        say(@"status: %@", statusText());
        expect([statusText() isEqual:@"The database contains no tables"], @"Test of an empty SQLite file says what Connect says");
        return YES;
    });
    add(@"delete all", ^BOOL {
        return deleteAll();
    });
    addCloseSheet();
}

static void addUnreadable(void) {
    add(@"open", ^BOOL {
        return menuAction(@"File", @"New Connection…");
    });
    add(@"save one", ^BOOL {
        if (!sheetNamed(@"connections.sheet")) {
            return NO;
        }
        expect(listCount() == 1, @"an unreadable store opens with only the new connection");
        typeInto(@"connections.name", @"Fresh One");
        endEditing();
        NSString* aside = [storePath().stringByDeletingLastPathComponent
            stringByAppendingPathComponent:@"Connections-unreadable.plist"];
        expect([[NSFileManager defaultManager] fileExistsAtPath:aside], @"the unreadable file is kept as Connections-unreadable.plist");
        expect(storedNamed(@"Fresh One") != nil && savedCount() == 1, @"the new file holds the new connection");
        return YES;
    });
    add(@"delete all", ^BOOL {
        return deleteAll();
    });
    addCloseSheet();
}

static void addBadPort(void) {
    add(@"open", ^BOOL {
        return menuAction(@"File", @"New Connection…");
    });
    add(@"edit with a bad port", ^BOOL {
        if (!sheetNamed(@"connections.sheet")) {
            return NO;
        }
        typeInto(@"connections.name", @"Port Keeper");
        typeInto(@"connections.host", @"h1.example");
        typeInto(@"connections.port", @"5433");
        endEditing();
        NSDictionary* saved = storedNamed(@"Port Keeper");
        expect(saved && [saved[@"port"] intValue] == 5433 && [saved[@"host"] isEqual:@"h1.example"], @"valid port saved");
        gVars[@"id"] = saved[@"id"] ?: @"";
        typeInto(@"connections.port", @"99999");
        endEditing();
        expect([statusText() isEqual:@"Port must be a number from 1 to 65535"], @"bad port is reported");
        typeInto(@"connections.host", @"h2.example");
        typeInto(@"connections.password", @"pw-port");
        endEditing();
        say(@"status before close: %@", statusText());
        click(@"connections.close");
        expect(mainWindow().attachedSheet == nil, @"Close ends the sheet with a bad port");
        NSDictionary* after = storedNamed(@"Port Keeper");
        say(@"saved: host %@ port %@ savedPassword %@", after[@"host"], after[@"port"], after[@"savedPassword"]);
        expect([after[@"host"] isEqual:@"h2.example"], @"edits made while the port is bad are saved");
        expect([after[@"port"] intValue] == 5433, @"the bad port is not saved");
        expect([after[@"savedPassword"] boolValue] && keychainItem(gVars[@"id"]) != nil,
               @"a password typed while the port is bad is saved");
        return YES;
    });
    add(@"manage", ^BOOL {
        return menuAction(@"File", @"Manage Connections…");
    });
    add(@"delete all", ^BOOL {
        return deleteAll();
    });
    add(@"verify", ^BOOL {
        expect(keychainItem(gVars[@"id"]) == nil, @"Keychain item removed");
        return YES;
    });
    addCloseSheet();
}

static void addRemoveFail(void) {
    NSString* storeFolder = storePath().stringByDeletingLastPathComponent;
    add(@"open", ^BOOL {
        return menuAction(@"File", @"New Connection…");
    });
    add(@"save doomed", ^BOOL {
        if (!sheetNamed(@"connections.sheet")) {
            return NO;
        }
        typeInto(@"connections.name", @"Doomed");
        typeInto(@"connections.password", @"pw-doomed");
        endEditing();
        NSDictionary* saved = storedNamed(@"Doomed");
        gVars[@"id"] = saved[@"id"] ?: @"";
        expect(saved && [saved[@"savedPassword"] boolValue] && keychainItem(saved[@"id"]) != nil, @"Doomed saved with its password");
        chmod(storeFolder.fileSystemRepresentation, 0500);
        say(@"store folder is read-only now");
        click(@"connections.remove");
        return YES;
    });
    add(@"confirm delete", ^BOOL {
        NSWindow* sheet = sheetNamed(@"connections.sheet");
        if (!sheet.attachedSheet) {
            return NO;
        }
        [buttonTitled(sheet.attachedSheet.contentView, @"Delete") performClick:nil];
        return YES;
    });
    add(@"delete failed", ^BOOL {
        if (sheetNamed(@"connections.sheet").attachedSheet) {
            return NO;
        }
        say(@"status: %@", statusText());
        expect([statusText() hasPrefix:@"Could not save the connections"], @"a failed delete is reported");
        expect(listCount() == 1, @"a connection that could not be deleted stays in the list");
        expect(keychainItem(gVars[@"id"]) != nil, @"its password stays in the Keychain");
        expect(storedNamed(@"Doomed") != nil, @"it is still in the file");
        return YES;
    });
    add(@"fresh then forget", ^BOOL {
        click(@"connections.add");
        typeInto(@"connections.password", @"pw-fresh");
        endEditing();
        say(@"after password with a read-only store: %@", statusText());
        NSArray* items = [control(@"connections.list") valueForKey:@"items"];
        gVars[@"fresh"] = [items.lastObject valueForKey:@"identifier"] ?: @"";
        click(@"connections.forget");
        say(@"after forget: %@", statusText());
        click(@"connections.close");
        expect(mainWindow().attachedSheet == nil, @"closing with a read-only store does not crash");
        chmod(storeFolder.fileSystemRepresentation, 0700);
        expect(keychainItem(gVars[@"fresh"]) == nil, @"the forgotten password is gone");
        return YES;
    });
    add(@"manage", ^BOOL {
        return menuAction(@"File", @"Manage Connections…");
    });
    add(@"delete all", ^BOOL {
        return deleteAll();
    });
    add(@"verify", ^BOOL {
        expect(keychainItem(gVars[@"id"]) == nil, @"Doomed's Keychain item removed by the cleanup");
        return YES;
    });
    addCloseSheet();
}

static void addSummary(void) {
    add(@"open", ^BOOL {
        return menuAction(@"File", @"New Connection…");
    });
    add(@"summaries", ^BOOL {
        if (!sheetNamed(@"connections.sheet")) {
            return NO;
        }
        choosePopup(@"connections.kind", @"MySQL");
        // host, port, socket, and the list summary the client library's choice of socket or TCP implies.
        NSArray* cases = @[@[@"", @"", @"/tmp/x.sock", @"x.sock"],
                           @[@"localhost", @"3307", @"/tmp/x.sock", @"x.sock"],
                           @[@"10.1.2.3", @"3307", @"/tmp/x.sock", @"10.1.2.3:3307"],
                           @[@"127.0.0.1", @"", @"/tmp/x.sock", @"127.0.0.1"],
                           @[@"db.example", @"", @"", @"db.example"]];
        for (NSArray* c in cases) {
            typeInto(@"connections.host", c[0]);
            typeInto(@"connections.port", c[1]);
            typeInto(@"connections.socket", c[2]);
            endEditing();
            NSArray* items = [control(@"connections.list") valueForKey:@"items"];
            NSString* summary = [items.lastObject valueForKey:@"summary"];
            say(@"host '%@' port '%@' socket '%@' -> %@", c[0], c[1], c[2], summary);
            expect([summary isEqual:c[3]], [@"summary shows " stringByAppendingString:c[3]]);
        }
        return YES;
    });
    add(@"delete all", ^BOOL {
        return deleteAll();
    });
    add(@"escape", ^BOOL {
        NSWindow* sheet = sheetNamed(@"connections.sheet");
        [sheet makeFirstResponder:control(@"connections.name")];
        pressEscape(sheet);
        return YES;
    });
    add(@"escape closes", ^BOOL {
        if (!mainWindow().attachedSheet) {
            gWait = 0;
            expect(YES, @"Esc in a field closes the sheet");
            return YES;
        }
        if (!ticks(20)) {
            return NO;
        }
        expect(NO, @"Esc in a field closes the sheet");
        click(@"connections.close");
        return YES;
    });
}

static void pressControlTab(NSWindow* window, BOOL shift) {
    NSEventModifierFlags flags = NSEventModifierFlagControl | (shift ? NSEventModifierFlagShift : 0);
    NSEvent* (^key)(NSEventType) = ^NSEvent*(NSEventType type) {
        return [NSEvent keyEventWithType:type location:NSZeroPoint modifierFlags:flags
                               timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:window.windowNumber
                                 context:nil characters:@"\t" charactersIgnoringModifiers:@"\t" isARepeat:NO keyCode:48];
    };
    [NSApp postEvent:key(NSEventTypeKeyDown) atStart:NO];
    [NSApp postEvent:key(NSEventTypeKeyUp) atStart:NO];
}

// Waits until the active tab is gVars[key], failing after about 1 s.
static Step waitActive(NSString* key, NSString* what) {
    return ^BOOL {
        if (!gVars[@"pressed tab"]) {
            return YES;
        }
        bool there = rova::app().session.active() == [gVars[key] unsignedIntValue];
        if (!there && !ticks(20)) {
            return NO;
        }
        gWait = 0;
        expect(there, what);
        return YES;
    };
}

static NSString* const kTxInsert = @"INSERT INTO people (name, city) VALUES ('Tx', 'Huế')";
static NSString* const kTxCount = @"SELECT count(*) AS n FROM people WHERE name = 'Tx'";

static uint32_t activeQueryNumber(void) {
    rova::Session& session = rova::app().session;
    return session.query_number(session.active());
}

// Waits about 2 s for the query tab numbered gVars[@"tx tab"] to close.
static Step waitTabClosed(NSString* what) {
    return ^BOOL {
        rova::Session& session = rova::app().session;
        // refresh() closes the tab once the commit went through, which a display link tick does in the app.
        session.refresh();
        BOOL gone = YES;
        for (uint32_t i = rova::kFirstQueryTab; i < rova::kTabCount; i++) {
            if (session.is_query_tab(i) && session.query_number(i) == [gVars[@"tx tab"] unsignedIntValue]) {
                gone = NO;
            }
        }
        if (!gone && !ticks(40)) {
            return NO;
        }
        gWait = 0;
        expect(gone, what);
        return menuAction(@"Query", @"New Query");
    };
}

// Answers the close question with the button named by identifier, failing after about 2 s without it.
static Step answerClose(NSString* button, NSString* what) {
    return ^BOOL {
        if (!sheetNamed(@"query.close.alert") && !ticks(40)) {
            return NO;
        }
        gWait = 0;
        expect(sheetNamed(@"query.close.alert") && control(@"query.close.commit") && control(@"query.close.rollback"),
               what);
        click(button);
        return YES;
    };
}

static Step countTx(void) {
    return ^BOOL {
        setEditorText(kTxCount, NSMakeRange(0, 0));
        return menuAction(@"Query", @"Run Query");
    };
}

// A SQLite query tab writes through its own kept handle: an open transaction survives runs, and closing the tab
// asks whether to commit it.
static void addTransactions(void) {
    add(@"begin", ^BOOL {
        if (!queryDone()) {
            return NO;
        }
        NSString* status = workspaceStatus();
        expect([status containsString:@"in transaction"] && !menuEnabled(@"Query", @"Begin Transaction") &&
                   menuEnabled(@"Query", @"Commit") && menuEnabled(@"Query", @"Rollback"),
               [@"Begin Transaction opens a transaction: " stringByAppendingString:status]);
        setEditorText(kTxInsert, NSMakeRange(0, 0));
        return menuAction(@"Query", @"Run Query");
    });
    add(@"insert", ^BOOL {
        if (!queryDone()) {
            return NO;
        }
        NSString* status = workspaceStatus();
        expect([status containsString:@"INSERT \u00B7 1 row affected"] && [status containsString:@"in transaction"] &&
                   !rova::app().session.shows_grid(),
               [@"an INSERT reports its row and keeps the transaction: " stringByAppendingString:status]);
        shoot(mainWindow(), @"12_transaction");
        gVars[@"tx tab"] = @(activeQueryNumber());
        return menuAction(@"File", @"Close Query");
    });
    add(@"roll back", answerClose(@"query.close.rollback", @"closing a tab with an open transaction asks first"));
    add(@"rolled back", waitTabClosed(@"Roll Back and Close closes the tab"));
    add(@"rollback editor", waitEditor(@"a new query tab after the rollback"));
    add(@"count after rollback", countTx());
    add(@"rollback count", waitQuery(@"n", @"0", 1));
    add(@"begin again", ^BOOL {
        return menuAction(@"Query", @"Begin Transaction");
    });
    add(@"insert again", ^BOOL {
        if (!queryDone()) {
            return NO;
        }
        setEditorText(kTxInsert, NSMakeRange(0, 0));
        return menuAction(@"Query", @"Run Query");
    });
    add(@"close with commit", ^BOOL {
        if (!queryDone()) {
            return NO;
        }
        gVars[@"tx tab"] = @(activeQueryNumber());
        return menuAction(@"File", @"Close Query");
    });
    add(@"commit", answerClose(@"query.close.commit", @"the close question offers Commit and Close"));
    add(@"committed", waitTabClosed(@"Commit and Close commits, then closes the tab"));
    add(@"commit editor", waitEditor(@"a new query tab after the commit"));
    add(@"count after commit", countTx());
    add(@"commit count", waitQuery(@"n", @"1", 1));
    add(@"clean up", ^BOOL {
        setEditorText(@"DELETE FROM people WHERE name = 'Tx'", NSMakeRange(0, 0));
        return menuAction(@"Query", @"Run Query");
    });
    add(@"cleaned", ^BOOL {
        if (!queryDone()) {
            return NO;
        }
        NSString* status = workspaceStatus();
        expect([status containsString:@"DELETE \u00B7 1 row affected"] && ![status containsString:@"transaction"],
               [@"a DELETE outside a transaction commits on its own: " stringByAppendingString:status]);
        return YES;
    });
}

static void addQuery(void) {
    NSString* sqlitePath = @(getenv("ROVA_UI_SQLITE") ?: "");
    NSString* script = @"SELECT name FROM people ORDER BY id;\n\n-- count\nSELECT count(*) AS n FROM people;\n";
    add(@"open sqlite", ^BOOL {
        expect(!menuEnabled(@"Query", @"New Query"), @"New Query needs an open database");
        rova::Session& session = rova::app().session;
        expect(session.open_sqlite(sqlitePath.fileSystemRepresentation, nullptr), @"the SQLite file opens");
        ((void (*)(id, SEL))objc_msgSend)(NSApp.delegate, sel_registerName("sheetDidOpenDatabase"));
        return YES;
    });
    add(@"new query", ^BOOL {
        return menuAction(@"Query", @"New Query");
    });
    add(@"editor", waitEditor(@"New Query shows a focused editor"));
    add(@"hint", ^BOOL {
        rova::Session& session = rova::app().session;
        // The hint replaces the grid once refresh() built the text, which a display link tick does in the app.
        session.refresh();
        expect(session.is_query_tab(session.active()) && session.visible_tab_count() == 3 && !session.shows_grid(),
               @"the query tab is the third tab and shows the run hint");
        expect(menuEnabled(@"File", @"Close Query"), @"⌘W closes the query tab");
        setEditorText(script, NSMakeRange(script.length, 0));
        return menuAction(@"Query", @"Run Query");
    });
    add(@"statement at the cursor", waitQuery(@"n", @"3", 1));
    add(@"run the selection", ^BOOL {
        shoot(mainWindow(), @"10_query");
        queryEditor().selectedRange = [script rangeOfString:@"SELECT name FROM people ORDER BY id"];
        return menuAction(@"Query", @"Run Query");
    });
    add(@"selection result", waitQuery(@"name", @"Lan", 3));
    add(@"command return", ^BOOL {
        if (NSApp.keyWindow != mainWindow()) {
            skip(@"⌘↩ in the editor runs the query", @"Rova is not the active app");
            return YES;
        }
        queryEditor().selectedRange = NSMakeRange(script.length, 0);
        pressReturn(mainWindow(), NSEventModifierFlagCommand);
        gVars[@"pressed"] = @YES;
        return YES;
    });
    add(@"command return result", ^BOOL {
        if (!gVars[@"pressed"]) {
            return YES;
        }
        return waitQuery(@"n", @"3", 1)();
    });
    add(@"several statements", ^BOOL {
        setEditorText(@"SELECT 1; SELECT 2", NSMakeRange(0, 18));
        menuAction(@"Query", @"Run Query");
        NSString* status = workspaceStatus();
        expect([status containsString:@"2 statements"], [@"a selection of two statements is refused: " stringByAppendingString:status]);
        setEditorText(@"SELEC 1", NSMakeRange(0, 0));
        return menuAction(@"Query", @"Run Query");
    });
    add(@"syntax error", ^BOOL {
        if (!queryDone()) {
            return NO;
        }
        NSString* status = workspaceStatus();
        expect(rova::app().session.active_tab().store.load_state() == rova::LoadState::Failed &&
                   [status containsString:@"syntax error"],
               [@"a bad statement fails with the server message: " stringByAppendingString:status]);
        gVars[@"first"] = @(rova::app().session.active());
        return menuAction(@"Query", @"New Query");
    });
    add(@"second editor", waitEditor(@"a second query tab gets its own editor"));
    add(@"second query", ^BOOL {
        expect(queryEditor().string.length == 0, @"the second editor starts empty");
        setEditorText(@"SELECT city AS two FROM people WHERE id = 2", NSMakeRange(0, 0));
        return menuAction(@"Query", @"Run Query");
    });
    add(@"second result", waitQuery(@"two", @"Đà Nẵng", 1));
    add(@"control tab", ^BOOL {
        gVars[@"second"] = @(rova::app().session.active());
        gVars[@"undo"] = queryEditor().undoManager;
        gVars[@"bench"] = @(rova::kBenchmarkTab);
        if (NSApp.keyWindow != mainWindow()) {
            skip(@"⌃⇥ and ⌃⇧⇥ switch tabs", @"Rova is not the active app");
            return YES;
        }
        gVars[@"pressed tab"] = @YES;
        pressControlTab(mainWindow(), NO);
        return YES;
    });
    add(@"control tab wraps", waitActive(@"bench", @"⌃⇥ in the editor wraps from the last tab to the first"));
    add(@"control shift tab", ^BOOL {
        if (gVars[@"pressed tab"]) {
            pressControlTab(mainWindow(), YES);
        }
        return YES;
    });
    add(@"control shift tab back", waitActive(@"second", @"⌃⇧⇥ in the grid goes back to the last tab"));
    add(@"previous tab", ^BOOL {
        return menuAction(@"Window", @"Show Previous Tab");
    });
    add(@"first tab again", ^BOOL {
        rova::Session& session = rova::app().session;
        expect(session.active() == [gVars[@"first"] unsignedIntValue], @"Show Previous Tab goes back to the first query");
        expect([queryEditor().string isEqualToString:@"SELEC 1"], @"the first tab keeps its text");
        expect(queryEditor().undoManager != gVars[@"undo"] && queryEditor().undoManager.canUndo,
               @"each tab has its own undo history");
        expect(session.active_tab().store.load_state() == rova::LoadState::Failed, @"each tab keeps its own result");
        return menuAction(@"File", @"Close Query");
    });
    add(@"closed", ^BOOL {
        rova::Session& session = rova::app().session;
        expect(session.visible_tab_count() == 3 && session.active() == [gVars[@"second"] unsignedIntValue],
               @"closing a query tab shows its neighbour");
        return menuAction(@"Query", @"Begin Transaction");
    });
    addTransactions();
    add(@"close database", ^BOOL {
        return menuAction(@"File", @"Close Database");
    });
    add(@"query outlives the database tab", ^BOOL {
        rova::Session& session = rova::app().session;
        expect(session.is_query_tab(session.active()) && session.db_kind() == rova::DbKind::None,
               @"Close Database leaves the query tab open");
        setEditorText(@"SELECT 7 AS seven", NSMakeRange(0, 0));
        return menuAction(@"Query", @"Run Query");
    });
    add(@"query after close", waitQuery(@"seven", @"7", 1));
    add(@"close last", ^BOOL {
        shoot(mainWindow(), @"11_query");
        return menuAction(@"File", @"Close Query");
    });
    add(@"editor hidden", ^BOOL {
        rova::Session& session = rova::app().session;
        NSTextView* editor = queryEditor();
        expect(session.active() == rova::kBenchmarkTab && session.visible_tab_count() == 1 &&
                   editor.enclosingScrollView.hidden && mainWindow().firstResponder == mainWindow().contentView,
               @"closing the last query tab hides the editor and focuses the grid");
        expect(!menuEnabled(@"Query", @"New Query"), @"New Query is off again without a database");
        return YES;
    });
}

// Runs block from a default mode timer, so a modal alert it opens does not nest inside the harness pump.
static void later(void (^block)(void)) {
    [NSRunLoop.mainRunLoop addTimer:[NSTimer timerWithTimeInterval:0 repeats:NO block:^(NSTimer*) {
                               block();
                           }]
                            forMode:NSDefaultRunLoopMode];
}

static void quitFromMenu(void) {
    NSMenu* menu = [NSApp.mainMenu itemWithTitle:@"Rova"].submenu;
    NSInteger index = [menu indexOfItemWithTitle:@"Quit Rova"];
    NSMenuItem* item = index >= 0 ? [menu itemAtIndex:index] : nil;
    expect([item.keyEquivalent isEqualToString:@"q"] && item.keyEquivalentModifierMask == NSEventModifierFlagCommand,
           @"Quit Rova is ⌘Q");
    later(^{
        [menu performActionForItemAtIndex:index];
    });
}

static BOOL showsText(NSView* root, NSString* text) {
    if ([root isKindOfClass:[NSTextField class]] && [((NSTextField*)root).stringValue isEqualToString:text]) {
        return YES;
    }
    for (NSView* child in root.subviews) {
        if (showsText(child, text)) {
            return YES;
        }
    }
    return NO;
}

// Waits about 2 s for the modal quit question, checks its text and buttons, then clicks answer.
static Step answerQuit(NSString* message, NSString* info, NSArray<NSString*>* buttons, NSString* answer, NSString* what) {
    return ^BOOL {
        NSWindow* alert = NSApp.modalWindow;
        if (!alert && !ticks(40)) {
            return NO;
        }
        gWait = 0;
        BOOL ok = alert && showsText(alert.contentView, message) && showsText(alert.contentView, info);
        for (NSString* title in @[ @"Commit and Quit", @"Roll Back and Quit", @"Discard and Quit", @"Cancel" ]) {
            ok = ok && (buttonTitled(alert.contentView, title) != nil) == [buttons containsObject:title];
        }
        expect(ok && buttonTitled(alert.contentView, answer) != nil, what);
        if ([answer isEqualToString:@"Commit and Quit"] || [answer isEqualToString:@"Discard and Quit"]) {
            gVars[@"quit armed"] = @YES;
        }
        [buttonTitled(alert.contentView, answer) performClick:nil];
        return YES;
    };
}

// Counts the rows Commit and Quit wrote, then deletes them so the shared file stays as the script made it.
static int takeQuitRows(NSString* path) {
    sqlite3* db = nullptr;
    int rows = -1;
    if (sqlite3_open_v2(path.fileSystemRepresentation, &db, SQLITE_OPEN_READWRITE, nullptr) == SQLITE_OK) {
        sqlite3_busy_timeout(db, 2000);
        sqlite3_stmt* stmt = nullptr;
        if (sqlite3_prepare_v2(db, "SELECT count(*) FROM people WHERE name = 'Quit'", -1, &stmt, nullptr) == SQLITE_OK &&
            sqlite3_step(stmt) == SQLITE_ROW) {
            rows = sqlite3_column_int(stmt, 0);
        }
        sqlite3_finalize(stmt);
        sqlite3_exec(db, "DELETE FROM people WHERE name = 'Quit'", nullptr, nullptr, nullptr);
    }
    sqlite3_close(db);
    return rows;
}

// Quitting or closing the window with open transactions asks first; with ROVA_TEST_PG_CONNINFO a failed
// PostgreSQL transaction joins in, which can only roll back.
static void addQuit(void) {
    NSString* sqlitePath = @(getenv("ROVA_UI_SQLITE") ?: "");
    const char* conninfo = getenv("ROVA_TEST_PG_CONNINFO");
    BOOL pg = conninfo && *conninfo;
    NSString* commitInfo = pg ? @"Commit before Rova quits, or roll back. 1 of them failed and roll back either way."
                              : @"Commit before Rova quits, or roll back.";
    NSString* openMessage = pg ? @"2 query tabs have open transactions" : @"A query tab has an open transaction";
    NSArray* allButtons = @[ @"Commit and Quit", @"Roll Back and Quit", @"Cancel" ];
    [[NSNotificationCenter defaultCenter] addObserverForName:NSApplicationWillTerminateNotification object:nil
                                                       queue:nil
                                                  usingBlock:^(NSNotification*) {
                                                      expect(gVars[@"quit armed"] != nil,
                                                             @"Rova quits only after Commit and Quit");
                                                      int rows = takeQuitRows(sqlitePath);
                                                      expect(rows == 1, [NSString stringWithFormat:@"Commit and Quit "
                                                                                                   @"committed before "
                                                                                                   @"Rova quit (%d rows)",
                                                                                                   rows]);
                                                      say(@"DONE failures=%d skipped=%d", gFailures, gSkipped);
                                                      exit(gFailures ? 1 : 0);
                                                  }];
    if (pg) {
        add(@"open postgres", ^BOOL {
            rova::Session& session = rova::app().session;
            expect(session.open_postgres(conninfo, "SELECT 1 AS one"), @"the PostgreSQL connection opens");
            ((void (*)(id, SEL))objc_msgSend)(NSApp.delegate, sel_registerName("sheetDidOpenDatabase"));
            return YES;
        });
        add(@"postgres loaded", ^BOOL {
            return loaded() && menuAction(@"Query", @"New Query");
        });
        add(@"postgres editor", waitEditor(@"a query tab on PostgreSQL"));
        add(@"postgres begin", ^BOOL {
            return menuAction(@"Query", @"Begin Transaction");
        });
        add(@"postgres fail", ^BOOL {
            if (!queryDone()) {
                return NO;
            }
            setEditorText(@"SELECT 1/0", NSMakeRange(0, 0));
            return menuAction(@"Query", @"Run Query");
        });
        add(@"postgres failed", ^BOOL {
            if (!queryDone()) {
                return NO;
            }
            NSString* status = workspaceStatus();
            expect([status containsString:@"transaction failed"],
                   [@"a statement error fails the transaction: " stringByAppendingString:status]);
            quitFromMenu();
            return YES;
        });
        add(@"failed only", answerQuit(@"A query tab has an open transaction", @"It failed, so it can only roll back.",
                                       @[ @"Roll Back and Quit", @"Cancel" ], @"Cancel",
                                       @"a failed transaction gets no Commit and Quit"));
        add(@"failed kept", ^BOOL {
            rova::Session& session = rova::app().session;
            expect(mainWindow().isVisible && session.failed_transaction_count() == 1,
                   @"Cancel keeps Rova and the failed transaction");
            return YES;
        });
    }
    add(@"open sqlite", ^BOOL {
        rova::Session& session = rova::app().session;
        expect(session.open_sqlite(sqlitePath.fileSystemRepresentation, nullptr), @"the SQLite file opens");
        ((void (*)(id, SEL))objc_msgSend)(NSApp.delegate, sel_registerName("sheetDidOpenDatabase"));
        return menuAction(@"Query", @"New Query");
    });
    add(@"sqlite editor", waitEditor(@"a query tab on SQLite"));
    add(@"sqlite begin", ^BOOL {
        return menuAction(@"Query", @"Begin Transaction");
    });
    add(@"sqlite insert", ^BOOL {
        if (!queryDone()) {
            return NO;
        }
        setEditorText(@"INSERT INTO people (name, city) VALUES ('Quit', 'Huế')", NSMakeRange(0, 0));
        return menuAction(@"Query", @"Run Query");
    });
    add(@"close window", ^BOOL {
        if (!queryDone()) {
            return NO;
        }
        NSString* status = workspaceStatus();
        expect([status containsString:@"in transaction"], [@"the insert keeps the transaction: " stringByAppendingString:status]);
        later(^{
            [mainWindow() performClose:nil];
        });
        return YES;
    });
    add(@"window question", answerQuit(openMessage, commitInfo, allButtons, @"Cancel",
                                       @"closing the window asks about the open transactions"));
    add(@"window kept", ^BOOL {
        rova::Session& session = rova::app().session;
        expect(mainWindow().isVisible && session.open_transaction_count() == (pg ? 2u : 1u),
               @"Cancel keeps the window and the transactions");
        quitFromMenu();
        return YES;
    });
    add(@"quit question", answerQuit(openMessage, commitInfo, allButtons, @"Commit and Quit",
                                     @"quitting asks the same question"));
    add(@"quitting", ^BOOL {
        return NO;
    });
}

static NSString* viewText(rova::StrView text) {
    if (text.len == 0) {
        return @"";
    }
    return [[NSString alloc] initWithBytes:text.ptr length:text.len encoding:NSUTF8StringEncoding] ?: @"?";
}

static NSView<NSTextInputClient>* gridView(void) {
    return (NSView<NSTextInputClient>*)mainWindow().contentView;
}

// The sidebar rows from the top: label, detail, and * for a key column.
static NSString* sidebarText(void) {
    rova::Session& session = rova::app().session;
    session.refresh();
    rova::SidebarRow rows[64];
    const uint32_t count = session.sidebar_rows(rows, 64);
    NSMutableArray<NSString*>* out = [NSMutableArray array];
    for (uint32_t i = 0; i < count; i++) {
        NSMutableString* row = [viewText(rows[i].label) mutableCopy];
        if (rows[i].detail.len > 0) {
            [row appendFormat:@" %@", viewText(rows[i].detail)];
        }
        if (rows[i].icon == rova::SidebarIcon::KeyColumn) {
            [row appendString:@" *"];
        }
        [out addObject:row];
    }
    return [out componentsJoinedByString:@", "];
}

static NSString* sidebarSelection(void) {
    rova::Session& session = rova::app().session;
    const uint32_t node = session.sidebar_selection();
    return node == rova::kNoNode ? @"" : viewText(session.schema().node(node).label);
}

static NSString* sidebarMessage(void) {
    return viewText(rova::app().session.sidebar_chrome().message);
}

static NSString* shownTable(void) {
    return viewText(rova::app().session.table_title());
}

static NSString* tabLabel(uint32_t index) {
    rova::Session& session = rova::app().session;
    session.refresh();
    const rova::WorkspaceChrome chrome = session.workspace_chrome();
    for (uint32_t i = 0; i < chrome.tab_count; i++) {
        if (session.tab_at(i) == index) {
            return viewText(chrome.tabs[i].label);
        }
    }
    return @"";
}

// The first node of a kind named label, inside the subtree of node inside unless that is kNoNode.
static uint32_t findNode(NSString* label, rova::SchemaNodeKind kind, uint32_t inside) {
    const rova::SchemaModel& schema = rova::app().session.schema();
    const uint32_t begin = inside == rova::kNoNode ? 0 : inside + 1;
    const uint32_t end = inside == rova::kNoNode ? schema.node_count() : inside + schema.node(inside).subtree;
    for (uint32_t i = begin; i < end && i < schema.node_count(); i++) {
        if (schema.node(i).kind == kind && [viewText(schema.node(i).label) isEqualToString:label]) {
            return i;
        }
    }
    return rova::kNoNode;
}

typedef uint32_t (^NodeFinder)(void);

static NodeFinder tableNamed(NSString* label) {
    return ^uint32_t {
        return findNode(label, rova::SchemaNodeKind::Table, rova::kNoNode);
    };
}

static NSEvent* mouseAt(NSEventType type, NSPoint point, NSInteger clicks) {
    return [NSEvent mouseEventWithType:type location:[gridView() convertPoint:point toView:nil] modifierFlags:0
                             timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:mainWindow().windowNumber
                               context:nil eventNumber:0 clickCount:clicks
                              pressure:type == NSEventTypeLeftMouseUp ? 0 : 1];
}

// Builds a frame offscreen, so the sidebar and the tab bar hit test what the session shows now even when the
// window gets no display link ticks (behind another app, or on a display that sleeps).
static void drawOffscreen(void) {
    static id<MTLTexture> texture;
    rova::App& a = rova::app();
    NSView* view = gridView();
    const CGFloat scale = mainWindow().backingScaleFactor > 0 ? mainWindow().backingScaleFactor : 2;
    const NSUInteger width = (NSUInteger)(view.bounds.size.width * scale);
    const NSUInteger height = (NSUInteger)(view.bounds.size.height * scale);
    if (!texture || texture.width != width || texture.height != height) {
        MTLTextureDescriptor* desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                        width:width
                                                                                       height:height
                                                                                    mipmapped:NO];
        desc.usage = MTLTextureUsageRenderTarget;
        desc.storageMode = MTLStorageModePrivate;
        texture = [a.metal.device newTextureWithDescriptor:desc];
    }
    a.session.refresh();
    rova::GridFrameInfo info{};
    if (!texture || !rova::render_grid_frame(a.renderer, a.session, texture, nil, (uint32_t)width, (uint32_t)height,
                                             true, &info)) {
        say(@"no offscreen frame");
    }
}

// A point on the row of a node, on its disclosure triangle or its label; NO until a frame drew the row, since the
// sidebar finds triangles in what it drew last.
static BOOL nodePoint(uint32_t node, BOOL disclosure, NSPoint* point) {
    rova::Session& session = rova::app().session;
    const rova::SchemaModel& schema = session.schema();
    const uint32_t row = node == rova::kNoNode ? rova::kNoNode : schema.row_of(node);
    if (row == rova::kNoNode) {
        return NO;
    }
    const double y =
        rova::kSidebarFilterHeightPt + (row + 0.5) * rova::kSidebarRowHeightPt - session.sidebar_view().scroll_y();
    const double x = 8 + schema.node(node).depth * rova::kSidebarIndentPt + (disclosure ? 4 : 48);
    uint32_t hit = 0;
    bool onDisclosure = false;
    if (!session.sidebar_view().hit_test(static_cast<float>(x), static_cast<float>(y), &hit, &onDisclosure) ||
        hit != row || onDisclosure != static_cast<bool>(disclosure)) {
        return NO;
    }
    const rova::WorkspaceLayout layout = session.layout();
    *point = NSMakePoint(layout.sidebar.x + x, layout.sidebar.y + y);
    return YES;
}

// Clicks the row of a node once or twice like the mouse, scrolled into view first; fails after about 1 s without
// that row.
static Step clickNode(NodeFinder which, BOOL disclosure, NSInteger clicks, NSString* row) {
    return ^BOOL {
        rova::Session& session = rova::app().session;
        const uint32_t node = which();
        const uint32_t at = node == rova::kNoNode ? rova::kNoNode : session.schema().row_of(node);
        if (at != rova::kNoNode) {
            const double before = session.sidebar_view().scroll_y();
            session.sidebar_view().scroll_to_row(at);
            if (session.sidebar_view().scroll_y() != before) {
                session.active_grid().mark_dirty();
                ((void (*)(id, SEL))objc_msgSend)(gridView(), sel_registerName("wake"));
            }
        }
        NSPoint point;
        if (!nodePoint(node, disclosure, &point)) {
            drawOffscreen();
        }
        if (!nodePoint(node, disclosure, &point)) {
            if (!ticks(20)) {
                return NO;
            }
            gWait = 0;
            expect(NO, [NSString stringWithFormat:@"%@ to click (rows %@)", row, sidebarText()]);
            return YES;
        }
        gWait = 0;
        for (NSInteger click = 1; click <= clicks; click++) {
            [gridView() mouseDown:mouseAt(NSEventTypeLeftMouseDown, point, click)];
            [gridView() mouseUp:mouseAt(NSEventTypeLeftMouseUp, point, click)];
        }
        return YES;
    };
}

// Arrows, Return and Esc go through the event queue while the grid has the keyboard of the key window, like a key
// press; otherwise the command they stand for goes to the view.
static void pressKey(unichar key, unsigned short keyCode, SEL command) {
    NSWindow* window = mainWindow();
    if (NSApp.keyWindow != window || window.firstResponder != gridView()) {
        [gridView() doCommandBySelector:command];
        return;
    }
    NSString* text = [NSString stringWithCharacters:&key length:1];
    const NSEventModifierFlags flags = key >= 0xF700 ? NSEventModifierFlagFunction | NSEventModifierFlagNumericPad : 0;
    const NSEventType types[] = {NSEventTypeKeyDown, NSEventTypeKeyUp};
    for (NSEventType type : types) {
        [NSApp postEvent:[NSEvent keyEventWithType:type location:NSZeroPoint modifierFlags:flags
                                         timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:window.windowNumber
                                           context:nil characters:text charactersIgnoringModifiers:text isARepeat:NO
                                           keyCode:keyCode]
                 atStart:NO];
    }
}

// A key that types text, for a direct keyDown: call that works whether or not Rova is active.
static NSEvent* textKey(NSString* text, unsigned short keyCode) {
    return [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:0
                           timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:mainWindow().windowNumber
                             context:nil characters:text charactersIgnoringModifiers:text isARepeat:NO keyCode:keyCode];
}

static Step press(unichar key, unsigned short keyCode, SEL command) {
    return ^BOOL {
        pressKey(key, keyCode, command);
        return YES;
    };
}

// Waits about 1 s for the sidebar rows and selection, either nil to skip it, then checks them.
static Step waitSidebar(NSString* rows, NSString* selected, NSString* what) {
    return ^BOOL {
        const BOOL match = (!rows || [sidebarText() isEqualToString:rows]) &&
                           (!selected || [sidebarSelection() isEqualToString:selected]);
        if (!match && !ticks(20)) {
            return NO;
        }
        gWait = 0;
        if (!match) {
            say(@"sidebar rows %@, selected %@", sidebarText(), sidebarSelection());
        }
        expect(match, what);
        return YES;
    };
}

// Waits up to 10 s for the objects of the open database.
static Step waitCatalog(NSString* what) {
    return ^BOOL {
        rova::Session& session = rova::app().session;
        session.refresh();
        if (session.schema_loading() && !ticks(200)) {
            return NO;
        }
        gWait = 0;
        expect(!session.schema_loading() && session.schema().node_count() > 0 && sidebarMessage().length == 0,
               [NSString stringWithFormat:@"%@ (%@%@)", what, sidebarText(), sidebarMessage()]);
        return YES;
    };
}

// Waits for the active table tab to load, then checks its label, its first column and its row count.
static Step waitTableTab(NSString* object, NSString* column, uint64_t rows, NSString* what) {
    return ^BOOL {
        rova::Session& session = rova::app().session;
        session.refresh();
        const uint32_t active = session.active();
        rova::TableStore& store = session.active_tab().store;
        const rova::LoadState state = store.load_state();
        const BOOL done = session.is_table_tab(active) && !session.query_running(active) &&
                          (state == rova::LoadState::Done || state == rova::LoadState::Failed);
        NSString* first = store.schema_ready() && store.column_count() > 0 ? viewText(store.column(0).name) : @"";
        const BOOL match = done && [tabLabel(active) isEqualToString:object] && [first isEqualToString:column] &&
                           store.row_count() == rows && state == rova::LoadState::Done;
        if (!match && !ticks(done ? 20 : 200)) {
            return NO;
        }
        gWait = 0;
        say(@"table tab %@, column %@, %llu rows, %@", tabLabel(active), first,
            (unsigned long long)store.row_count(), workspaceStatus());
        expect(match, what);
        return YES;
    };
}

// Waits for the database tab to load, then checks the end of its label, its first column and its row count.
static Step waitDatabaseTab(NSString* label, NSString* column, uint64_t rows, NSString* what) {
    return ^BOOL {
        if (!loaded()) {
            return NO;
        }
        rova::Session& session = rova::app().session;
        NSString* shown = tabLabel(rova::kDatabaseTab);
        const BOOL match = session.active() == rova::kDatabaseTab && [shown hasSuffix:label] &&
                           [columnName(0) isEqualToString:column] && dbStore().row_count() == rows;
        if (!match && !ticks(20)) {
            return NO;
        }
        gWait = 0;
        say(@"database tab %@, column %@, %llu rows %s", shown, columnName(0), (unsigned long long)dbStore().row_count(),
            session.error());
        expect(match, what);
        return YES;
    };
}

// Drags the sidebar splitter by dx once a frame drew it where the layout puts it.
static Step dragSidebar(CGFloat dx) {
    return ^BOOL {
        rova::Session& session = rova::app().session;
        const rova::WorkspaceLayout layout = session.layout();
        const NSPoint grab = NSMakePoint(layout.sidebar_splitter.x + layout.sidebar_splitter.w / 2,
                                         layout.sidebar_splitter.y + layout.sidebar_splitter.h / 2);
        if (session.chrome_view().hit_test(static_cast<float>(grab.x), static_cast<float>(grab.y)).kind !=
            rova::ChromeHitKind::SidebarSplitter) {
            drawOffscreen();
        }
        if (session.chrome_view().hit_test(static_cast<float>(grab.x), static_cast<float>(grab.y)).kind !=
            rova::ChromeHitKind::SidebarSplitter) {
            if (!ticks(20)) {
                return NO;
            }
            gWait = 0;
            expect(NO, @"the sidebar splitter takes the mouse");
            return YES;
        }
        gWait = 0;
        const NSPoint to = NSMakePoint(grab.x + dx, grab.y);
        [gridView() mouseDown:mouseAt(NSEventTypeLeftMouseDown, grab, 1)];
        [gridView() mouseDragged:mouseAt(NSEventTypeLeftMouseDragged, to, 1)];
        [gridView() mouseUp:mouseAt(NSEventTypeLeftMouseUp, to, 1)];
        gVars[@"dragged from"] = @(layout.sidebar.w);
        return YES;
    };
}

static BOOL execSqlite(NSString* path, const char* sql) {
    sqlite3* db = nullptr;
    char* error = nullptr;
    BOOL ok = sqlite3_open_v2(path.fileSystemRepresentation, &db, SQLITE_OPEN_READWRITE, nullptr) == SQLITE_OK;
    if (ok) {
        sqlite3_busy_timeout(db, 2000);
        ok = sqlite3_exec(db, sql, nullptr, nullptr, &error) == SQLITE_OK;
    }
    if (!ok) {
        say(@"sqlite: %s", error ? error : sqlite3_errmsg(db));
    }
    sqlite3_free(error);
    sqlite3_close(db);
    return ok;
}

static sqlite3* gLockDb = nullptr;

// Holds the write lock of the file on a connection of the harness until releaseWriteLock.
static BOOL holdWriteLock(NSString* path) {
    if (sqlite3_open_v2(path.fileSystemRepresentation, &gLockDb, SQLITE_OPEN_READWRITE, nullptr) == SQLITE_OK &&
        sqlite3_exec(gLockDb, "BEGIN IMMEDIATE", nullptr, nullptr, nullptr) == SQLITE_OK) {
        return YES;
    }
    say(@"sqlite: %s", sqlite3_errmsg(gLockDb));
    sqlite3_close(gLockDb);
    gLockDb = nullptr;
    return NO;
}

static void releaseWriteLock(void) {
    if (gLockDb) {
        sqlite3_exec(gLockDb, "ROLLBACK", nullptr, nullptr, nullptr);
        sqlite3_close(gLockDb);
        gLockDb = nullptr;
    }
}

static NSString* mysqlUrlWithDatabase(NSString* url, NSString* database) {
    NSURLComponents* components = [NSURLComponents componentsWithString:url];
    NSMutableCharacterSet* allowed = [NSCharacterSet.URLPathAllowedCharacterSet mutableCopy];
    [allowed removeCharactersInString:@"/"];
    components.percentEncodedPath =
        [@"/" stringByAppendingString:[database stringByAddingPercentEncodingWithAllowedCharacters:allowed]];
    return components.string;
}

static NSTextField* cellField(void) {
    for (NSView* view in gridView().subviews) {
        if ([view.identifier isEqualToString:@"table.cell"] && [view isKindOfClass:[NSTextField class]]) {
            return (NSTextField*)view;
        }
    }
    return nil;
}

static BOOL cellPoint(uint64_t row, uint32_t col, NSPoint* point) {
    rova::Session& session = rova::app().session;
    rova::RectPt r{};
    if (!session.active_grid().cell_rect(row, col, &r)) {
        return NO;
    }
    const rova::WorkspaceLayout layout = session.layout();
    *point = NSMakePoint(layout.results.x + r.x + r.w / 2, layout.results.y + r.y + r.h / 2);
    return YES;
}

// Clicks a cell like the mouse, which also gives the grid the keyboard.
static BOOL clickCell(uint64_t row, uint32_t col, NSInteger clicks) {
    NSPoint point;
    if (!cellPoint(row, col, &point)) {
        say(@"no cell %llu,%u on screen", (unsigned long long)row, col);
        return NO;
    }
    for (NSInteger click = 1; click <= clicks; click++) {
        [gridView() mouseDown:mouseAt(NSEventTypeLeftMouseDown, point, click)];
        [gridView() mouseUp:mouseAt(NSEventTypeLeftMouseUp, point, click)];
    }
    return YES;
}

// The menu a right click on a cell shows, which also moves the cursor there.
static NSMenu* cellMenu(uint64_t row, uint32_t col) {
    NSPoint point;
    if (!cellPoint(row, col, &point)) {
        return nil;
    }
    return [gridView() menuForEvent:mouseAt(NSEventTypeRightMouseDown, point, 1)];
}

static NSArray<NSString*>* menuTitles(NSMenu* menu) {
    return menu ? [menu.itemArray valueForKey:@"title"] : @[];
}

static BOOL chooseInCellMenu(uint64_t row, uint32_t col, NSString* title) {
    NSMenu* menu = cellMenu(row, col);
    const NSInteger index = menu ? [menu indexOfItemWithTitle:title] : -1;
    if (index < 0) {
        say(@"no %@ in the menu of cell %llu,%u: %@", title, (unsigned long long)row, col,
            [menuTitles(menu) componentsJoinedByString:@", "]);
        return NO;
    }
    [menu performActionForItemAtIndex:index];
    return YES;
}

// Opens the field over a cell the way Return does, types text and ends with a command of the field editor.
static BOOL typeInCell(uint64_t row, uint32_t col, NSString* text, SEL command) {
    rova::app().session.active_grid().set_cursor(row, col);
    const BOOL began = ((BOOL (*)(id, SEL))objc_msgSend)(gridView(), sel_registerName("beginCellEdit"));
    NSTextView* editor = (NSTextView*)cellField().currentEditor;
    if (!began || !editor) {
        say(@"no field over cell %llu,%u (%@)", (unsigned long long)row, col, workspaceStatus());
        return NO;
    }
    [editor selectAll:nil];
    if (text.length > 0) {
        [editor insertText:text replacementRange:NSMakeRange(NSNotFound, 0)];
    } else {
        [editor deleteBackward:nil];
    }
    [editor doCommandBySelector:command];
    return YES;
}

// The rows of the active tab as fields joined by colons, NULL for a NULL cell.
static NSString* activeRows(void) {
    rova::TableStore& store = rova::app().session.active_tab().store;
    NSMutableArray<NSString*>* rows = [NSMutableArray array];
    for (uint64_t r = 0; r < store.row_count(); r++) {
        NSMutableArray<NSString*>* cells = [NSMutableArray array];
        for (uint32_t c = 0; c < store.column_count(); c++) {
            const rova::Cell cell = store.cell(r, c);
            [cells addObject:cell.kind == rova::CellKind::Null ? @"NULL" : viewText(cell.text)];
        }
        [rows addObject:[cells componentsJoinedByString:@":"]];
    }
    return [rows componentsJoinedByString:@","];
}

// The same for a query of the file, read on a connection of its own.
static NSString* fileRows(NSString* path, NSString* sql) {
    sqlite3* db = nullptr;
    NSMutableArray<NSString*>* rows = [NSMutableArray array];
    if (sqlite3_open_v2(path.fileSystemRepresentation, &db, SQLITE_OPEN_READONLY, nullptr) == SQLITE_OK) {
        sqlite3_busy_timeout(db, 2000);
        sqlite3_stmt* stmt = nullptr;
        if (sqlite3_prepare_v2(db, sql.UTF8String, -1, &stmt, nullptr) == SQLITE_OK) {
            while (sqlite3_step(stmt) == SQLITE_ROW) {
                NSMutableArray<NSString*>* cells = [NSMutableArray array];
                for (int c = 0; c < sqlite3_column_count(stmt); c++) {
                    const char* text = (const char*)sqlite3_column_text(stmt, c);
                    [cells addObject:sqlite3_column_type(stmt, c) == SQLITE_NULL ? @"NULL" : @(text ?: "")];
                }
                [rows addObject:[cells componentsJoinedByString:@":"]];
            }
        } else {
            say(@"sqlite: %s", sqlite3_errmsg(db));
        }
        sqlite3_finalize(stmt);
    }
    sqlite3_close(db);
    return [rows componentsJoinedByString:@","];
}

// Waits about 2 s for an apply and the load after it, then checks the rows of the tab and, with a path, of the file.
static Step waitApplied(NSString* path, NSString* sql, NSString* rows, NSString* what) {
    return ^BOOL {
        rova::Session& session = rova::app().session;
        session.refresh();
        const uint32_t active = session.active();
        const BOOL done = !session.applying_edits(active) && !session.query_running(active) &&
                          session.active_tab().store.load_state() == rova::LoadState::Done &&
                          session.pending_edits(active) == 0;
        NSString* file = path ? fileRows(path, sql) : rows;
        const BOOL match = done && [activeRows() isEqualToString:rows] && [file isEqualToString:rows];
        if (!match && !ticks(40)) {
            return NO;
        }
        gWait = 0;
        expect(match, [NSString stringWithFormat:@"%@ (tab %@, file %@; %@)", what, activeRows(), file, workspaceStatus()]);
        return YES;
    };
}

// Waits about 2 s for an apply that fails, then checks the note it leaves and that its edits wait on.
static Step waitApplyFailed(NSString* note, uint32_t pending, NSString* what) {
    return ^BOOL {
        rova::Session& session = rova::app().session;
        session.refresh();
        const uint32_t active = session.active();
        const BOOL done = !session.applying_edits(active) && !session.query_running(active);
        const BOOL match = done && [workspaceStatus() containsString:note] && session.pending_edits(active) == pending;
        if (!match && !ticks(40)) {
            return NO;
        }
        gWait = 0;
        expect(match, [NSString stringWithFormat:@"%@ (%@)", what, workspaceStatus()]);
        return YES;
    };
}

// Waits about 2 s for the discard question on the main window, checks it and answers with the button identifier.
static Step answerDiscard(NSString* message, NSString* discardTitle, NSString* button, NSString* what) {
    return ^BOOL {
        NSWindow* sheet = sheetNamed(@"edits.alert");
        if (!sheet && !ticks(40)) {
            return NO;
        }
        gWait = 0;
        NSButton* discard = control(@"edits.discard");
        expect(sheet && showsText(sheet.contentView, message) && [discard.title isEqualToString:discardTitle] &&
                   control(@"edits.cancel"),
               what);
        click(button);
        return YES;
    };
}

// A query tab creates a schema with a space in its name; the sidebar shows it, a double click runs SELECT * on its
// table in the database tab, and the query tab drops the schema again. MySQL reopens with the new database in the
// URL, whose groups then start open.
// Chooses a menu item once, failing the check instead of retrying the step when it is disabled.
static BOOL choose(NSString* menuTitle, NSString* itemTitle) {
    expect(menuAction(menuTitle, itemTitle), [NSString stringWithFormat:@"%@ > %@ is enabled", menuTitle, itemTitle]);
    return YES;
}

// Waits for the active diagram tab to be drawn, then checks its label, its tables and keys and the selected table.
static Step waitDiagram(NSString* label, uint32_t tables, uint32_t keys, NSString* selected, NSString* what) {
    return ^BOOL {
        rova::Session& session = rova::app().session;
        session.refresh();
        const uint32_t active = session.active();
        const rova::ErModel* model = session.is_diagram_tab(active) ? session.diagram_model(active) : nullptr;
        NSString* name = viewText(session.diagram_box_name(active, session.diagram_selection(active)));
        const BOOL match = model && [tabLabel(active) isEqualToString:label] && model->entity_count() == tables &&
                           model->relation_count() == keys && [name isEqualToString:selected];
        if (!match && !ticks(model ? 20 : 200)) {
            return NO;
        }
        gWait = 0;
        say(@"diagram tab %@, %u tables, %u keys, selected %@, %@", tabLabel(active), model ? model->entity_count() : 0,
            model ? model->relation_count() : 0, name, workspaceStatus());
        expect(match, what);
        return YES;
    };
}

static NSTextField* designNameField(void) {
    NSView* view = find(mainWindow().contentView, @"design.name");
    return [view isKindOfClass:[NSTextField class]] ? (NSTextField*)view : nil;
}

static NSString* designPreview(void) {
    NSView* view = find(mainWindow().contentView, @"design.preview");
    return [view isKindOfClass:[NSTextView class]] ? ((NSTextView*)view).string : @"";
}

// Replaces the name in the field of the active designer tab as typing would.
static BOOL typeDesignName(NSString* name) {
    NSTextField* field = designNameField();
    if (!field || field.hidden) {
        say(@"no table name field");
        return NO;
    }
    [mainWindow() makeFirstResponder:field];
    NSTextView* editor = (NSTextView*)field.currentEditor;
    if (!editor) {
        say(@"the table name field takes no keyboard");
        return NO;
    }
    [editor selectAll:nil];
    if (name.length > 0) {
        [editor insertText:name replacementRange:NSMakeRange(NSNotFound, 0)];
    } else {
        [editor deleteBackward:nil];
    }
    return YES;
}

// Types into the open cell field, keeping its text for nil, and ends it with a command of its field editor.
static BOOL typeInOpenCell(NSString* text, SEL command) {
    NSTextView* editor = (NSTextView*)cellField().currentEditor;
    if (!editor) {
        say(@"no open cell field (%@)", workspaceStatus());
        return NO;
    }
    if (text) {
        [editor selectAll:nil];
        [editor insertText:text replacementRange:NSMakeRange(NSNotFound, 0)];
    }
    [editor doCommandBySelector:command];
    return YES;
}

static void addServerBrowse(NSString* name, BOOL mysql, NSString* url) {
    NSString* schema = [NSString stringWithFormat:@"rova ui %d", getpid()];
    NSString* quoted = [NSString stringWithFormat:mysql ? @"`%@`" : @"\"%@\"", schema];
    NSArray<NSString*>* setup = @[
        [NSString stringWithFormat:@"CREATE %@ %@", mysql ? @"DATABASE" : @"SCHEMA", quoted],
        [NSString stringWithFormat:@"CREATE TABLE %@.people (id int PRIMARY KEY, name varchar(20) NOT NULL)", quoted],
        [NSString stringWithFormat:@"INSERT INTO %@.people VALUES (1, 'Lan'), (2, 'Minh')", quoted],
        [NSString stringWithFormat:@"CREATE TABLE %@.orders (id int PRIMARY KEY, person int NOT NULL, "
                                   @"FOREIGN KEY (person) REFERENCES %@.people (id))",
                                   quoted, quoted],
    ];
    NSString* drop = [NSString stringWithFormat:@"DROP %@ %@%@", mysql ? @"DATABASE" : @"SCHEMA", quoted,
                                                mysql ? @"" : @" CASCADE"];
    NSString* tabKey = [name stringByAppendingString:@" query tab"];
    BOOL (^open)(NSString*) = ^BOOL(NSString* target) {
        rova::Session& session = rova::app().session;
        const bool ok = mysql ? session.open_mysql(target.UTF8String, "SELECT 1 AS one")
                              : session.open_postgres(target.UTF8String, "SELECT 1 AS one");
        ((void (*)(id, SEL))objc_msgSend)(NSApp.delegate, sel_registerName("sheetDidOpenDatabase"));
        return ok;
    };
    NodeFinder schemaNode = ^uint32_t {
        return findNode(schema, rova::SchemaNodeKind::Schema, rova::kNoNode);
    };
    NodeFinder tablesGroup = ^uint32_t {
        const uint32_t at = schemaNode();
        return at == rova::kNoNode ? rova::kNoNode : findNode(@"Tables", rova::SchemaNodeKind::Tables, at);
    };
    NodeFinder people = ^uint32_t {
        const uint32_t at = schemaNode();
        return at == rova::kNoNode ? rova::kNoNode : findNode(@"people", rova::SchemaNodeKind::Table, at);
    };
    add([name stringByAppendingString:@" open"], ^BOOL {
        expect(open(url), [NSString stringWithFormat:@"the %@ connection opens", name]);
        return YES;
    });
    add([name stringByAppendingString:@" catalog"], waitCatalog([name stringByAppendingString:@" objects show"]));
    add([name stringByAppendingString:@" new query"], ^BOOL {
        return loaded() && menuAction(@"Query", @"New Query");
    });
    add([name stringByAppendingString:@" editor"], waitEditor([name stringByAppendingString:@" query tab for the setup"]));
    for (NSUInteger i = 0; i < setup.count; i++) {
        add([NSString stringWithFormat:@"%@ setup %lu", name, (unsigned long)i], ^BOOL {
            rova::Session& session = rova::app().session;
            if (i == 0) {
                gVars[tabKey] = @(session.active());
            } else if (!queryDone()) {
                return NO;
            } else {
                expect(session.active_tab().store.load_state() == rova::LoadState::Done,
                       [NSString stringWithFormat:@"%@: %@", setup[i - 1], workspaceStatus()]);
            }
            setEditorText(setup[i], NSMakeRange(0, 0));
            return menuAction(@"Query", @"Run Query");
        });
    }
    add([name stringByAppendingString:@" setup done"], ^BOOL {
        if (!queryDone()) {
            return NO;
        }
        expect(rova::app().session.active_tab().store.load_state() == rova::LoadState::Done,
               [NSString stringWithFormat:@"%@: %@", setup.lastObject, workspaceStatus()]);
        if (mysql) {
            expect(open(mysqlUrlWithDatabase(url, schema)), @"MySQL reopens on the new database");
            return YES;
        }
        return menuAction(@"View", @"Refresh Objects");
    });
    add([name stringByAppendingString:@" refreshed"], waitCatalog([name stringByAppendingString:@" objects again"]));
    add([name stringByAppendingString:@" schema"], ^BOOL {
        const rova::SchemaModel& tree = rova::app().session.schema();
        const uint32_t group = tablesGroup();
        expect(schemaNode() != rova::kNoNode && tree.expanded(schemaNode()) && group != rova::kNoNode &&
                   tree.child_count(group) == 2,
               [NSString stringWithFormat:@"the new schema shows with two tables (%@)", sidebarText()]);
        if (mysql) {
            expect(group != rova::kNoNode && tree.expanded(group), @"the database the URL names starts with its groups open");
        }
        return YES;
    });
    if (!mysql) {
        add([name stringByAppendingString:@" open group"], clickNode(tablesGroup, YES, 1, @"the Tables triangle"));
    }
    add([name stringByAppendingString:@" double click"], clickNode(people, NO, 2, @"the people row"));
    add([name stringByAppendingString:@" opened"],
        waitTableTab(@"people", @"id", 2, [name stringByAppendingString:@" double click opens the table in its tab"]));
    add([name stringByAppendingString:@" edit"], ^BOOL {
        expect(typeInCell(1, 1, @"Mai", @selector(insertNewline:)),
               [name stringByAppendingString:@" takes an edit in a table tab"]);
        expect(menuAction(@"Query", @"Apply Changes"), @"Query > Apply Changes is enabled");
        return YES;
    });
    add([name stringByAppendingString:@" applied"],
        waitApplied(nil, nil, @"1:Lan,2:Mai",
                    [name stringByAppendingString:@" applies it to the table of the schema with a space"]));
    add([name stringByAppendingString:@" select"], ^BOOL {
        expect([workspaceStatus() containsString:@" › people"],
               [NSString stringWithFormat:@"the status names the table (%@)", workspaceStatus()]);
        shoot(mainWindow(), [NSString stringWithFormat:@"23_%@", name]);
        return choose(@"View", @"Show ER Diagram");
    });
    add([name stringByAppendingString:@" diagram"],
        waitDiagram([schema stringByAppendingString:@" diagram"], 2, 1, @"people",
                    [name stringByAppendingString:@" draws the schema of the selected table with its key"]));
    add([name stringByAppendingString:@" diagram closed"], ^BOOL {
        rova::Session& session = rova::app().session;
        expect([workspaceStatus() containsString:[NSString stringWithFormat:@" › %@ · 2 tables · 1 key", schema]],
               [NSString stringWithFormat:@"the status names the schema (%@)", workspaceStatus()]);
        shoot(mainWindow(), [NSString stringWithFormat:@"24_%@_diagram", name]);
        choose(@"File", @"Close Tab");
        session.select_tab([gVars[tabKey] unsignedIntValue]);
        ((void (*)(id, SEL))objc_msgSend)(gridView(), sel_registerName("syncWorkspace"));
        return YES;
    });
    // A table designed in the schema of the selection, created only when the preview names that schema.
    NSString* skipKey = [name stringByAppendingString:@" design skipped"];
    add([name stringByAppendingString:@" new table"], ^BOOL {
        expect([sidebarSelection() isEqualToString:@"people"],
               [NSString stringWithFormat:@"%@ keeps people selected (%@)", name, sidebarSelection()]);
        return choose(@"File", @"New Table…");
    });
    add([name stringByAppendingString:@" design"], ^BOOL {
        rova::Session& session = rova::app().session;
        const uint32_t active = session.active();
        expect(session.is_designer_tab(active) && session.active_tab().store.column_count() == 7 &&
                   [activeRows() isEqualToString:@"id:bigint:✓::1:✓:"] &&
                   [workspaceStatus() containsString:[NSString stringWithFormat:@" › %@ · Name the table", schema]],
               [NSString stringWithFormat:@"%@ designs in the schema of the selection, with an identity key and comments "
                                          @"(%@; %@)",
                                          name, activeRows(), workspaceStatus()]);
        expect(typeDesignName(@"made") && menuAction(@"Query", @"Add Column") &&
                   typeInOpenCell(@"label", @selector(insertTab:)) && typeInOpenCell(nil, @selector(insertTab:)) &&
                   typeInOpenCell(nil, @selector(insertTab:)) &&
                   session.active_grid().cursor_col() == rova::kDesignComment &&
                   typeInOpenCell(@"it's a label", @selector(insertNewline:)),
               [name stringByAppendingString:@" takes a column with a comment, Tab passing over the switches"]);
        NSString* want =
            mysql ? [NSString stringWithFormat:@"CREATE TABLE %@.`made` (\n"
                                               @"  `id` bigint NOT NULL AUTO_INCREMENT,\n"
                                               @"  `label` varchar(255) COMMENT 'it''s a label',\n"
                                               @"  PRIMARY KEY (`id`)\n"
                                               @");\n",
                                               quoted]
                  : [NSString stringWithFormat:@"CREATE TABLE %@.\"made\" (\n"
                                               @"  \"id\" bigint NOT NULL GENERATED BY DEFAULT AS IDENTITY,\n"
                                               @"  \"label\" text,\n"
                                               @"  PRIMARY KEY (\"id\")\n"
                                               @");\n"
                                               @"COMMENT ON COLUMN %@.\"made\".\"label\" IS 'it''s a label';\n",
                                               quoted, quoted];
        expect([designPreview() isEqualToString:want],
               [NSString stringWithFormat:@"%@ previews the statements (%@)", name, designPreview()]);
        if (![designPreview() hasPrefix:[NSString stringWithFormat:@"CREATE TABLE %@.", quoted]]) {
            gVars[skipKey] = @YES;
            menuAction(@"Query", @"Discard Changes");
            return choose(@"File", @"Close Tab");
        }
        return choose(@"Query", @"Apply Changes");
    });
    Step created = waitTableTab(@"made", @"id", 0, [name stringByAppendingString:@" creates the table and shows its rows"]);
    add([name stringByAppendingString:@" created"], ^BOOL {
        return gVars[skipKey] ? YES : created();
    });
    add([name stringByAppendingString:@" made"], ^BOOL {
        if (!gVars[skipKey]) {
            expect([workspaceStatus() containsString:@" › made"] && [workspaceStatus() containsString:@"table created"],
                   [NSString stringWithFormat:@"the status names the new table (%@)", workspaceStatus()]);
        }
        return YES;
    });
    Step selected = waitSidebar(nil, @"made", [name stringByAppendingString:@" selects the new table in the sidebar"]);
    add([name stringByAppendingString:@" made selected"], ^BOOL {
        return gVars[skipKey] ? YES : selected();
    });
    add([name stringByAppendingString:@" made closed"], ^BOOL {
        rova::Session& session = rova::app().session;
        if (!gVars[skipKey]) {
            choose(@"File", @"Close Tab");
        }
        session.select_tab([gVars[tabKey] unsignedIntValue]);
        ((void (*)(id, SEL))objc_msgSend)(gridView(), sel_registerName("syncWorkspace"));
        return YES;
    });
    add([name stringByAppendingString:@" drop"], ^BOOL {
        if (!editorShown()) {
            return NO;
        }
        setEditorText(drop, NSMakeRange(0, 0));
        return menuAction(@"Query", @"Run Query");
    });
    add([name stringByAppendingString:@" dropped"], ^BOOL {
        if (!queryDone()) {
            return NO;
        }
        expect(rova::app().session.active_tab().store.load_state() == rova::LoadState::Done,
               [NSString stringWithFormat:@"%@: %@", drop, workspaceStatus()]);
        menuAction(@"File", @"Close Query");
        if (mysql) {
            expect(open(url), @"MySQL reopens on the database it started with");
            return YES;
        }
        return menuAction(@"View", @"Refresh Objects");
    });
    add([name stringByAppendingString:@" refreshed after drop"], waitCatalog([name stringByAppendingString:@" objects after the drop"]));
    add([name stringByAppendingString:@" gone"], ^BOOL {
        expect(schemaNode() == rova::kNoNode, @"Refresh Objects drops the schema from the tree");
        return menuAction(@"File", @"Close Database");
    });
}

// The schema browser on a copy of the SQLite file: mouse, keys, type to filter, the context menu, Refresh Objects,
// the View menu and the splitter; with ROVA_TEST_PG_CONNINFO or ROVA_TEST_MYSQL_URL also a schema on that server.
static void addBrowse(void) {
    NSString* path = [gDir stringByAppendingPathComponent:@"browse.db"];
    add(@"open sqlite", ^BOOL {
        rova::Session& session = rova::app().session;
        expect(!session.sidebar_shown() && session.layout().sidebar.w == 0, @"no sidebar without a database");
        expect(!menuEnabled(@"View", @"Hide Sidebar") && !menuEnabled(@"View", @"Refresh Objects"),
               @"the sidebar items need a database");
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        expect([[NSFileManager defaultManager] copyItemAtPath:@(getenv("ROVA_UI_SQLITE") ?: "") toPath:path error:nil],
               @"a copy of the SQLite file");
        expect(session.open_sqlite(path.fileSystemRepresentation, nullptr), @"the SQLite file opens");
        ((void (*)(id, SEL))objc_msgSend)(NSApp.delegate, sel_registerName("sheetDidOpenDatabase"));
        return YES;
    });
    add(@"catalog", waitCatalog(@"the sidebar reads the objects"));
    add(@"tree", ^BOOL {
        rova::Session& session = rova::app().session;
        const rova::WorkspaceLayout layout = session.layout();
        expect([sidebarText() isEqualToString:@"Tables 2, notes, people"],
               [@"a flat tree of the tables: " stringByAppendingString:sidebarText()]);
        expect([shownTable() isEqualToString:@"notes"] && [sidebarSelection() isEqualToString:@"notes"],
               @"the sidebar selects the table the database tab shows");
        expect(layout.sidebar.w == rova::kSidebarDefaultWidthPt && layout.results.x >= layout.sidebar.x + layout.sidebar.w,
               @"the results start right of the sidebar");
        expect(!session.sidebar_focused() && [viewText(session.sidebar_chrome().placeholder) isEqualToString:@"Filter"],
               @"the sidebar starts without the keyboard");
        shoot(mainWindow(), @"20_browse");
        return YES;
    });
    add(@"click", clickNode(tableNamed(@"people"), NO, 1, @"the people row"));
    add(@"selected", ^BOOL {
        rova::Session& session = rova::app().session;
        expect([sidebarSelection() isEqualToString:@"people"] && session.sidebar_focused() &&
                   mainWindow().firstResponder == gridView(),
               @"a click selects the row and gives the sidebar the keyboard");
        expect([shownTable() isEqualToString:@"notes"], @"a single click leaves the database tab alone");
        return YES;
    });
    add(@"double click", clickNode(tableNamed(@"people"), NO, 2, @"the people row"));
    add(@"opened", waitTableTab(@"people", @"id", 3, @"a double click opens the table in a tab of its own"));
    add(@"triangle", clickNode(tableNamed(@"people"), YES, 1, @"the people triangle"));
    add(@"columns", waitSidebar(@"Tables 2, notes, people, id INTEGER *, name TEXT, city TEXT", @"people",
                                @"the triangle shows the columns with their types and the key"));
    add(@"down", press(NSDownArrowFunctionKey, 125, @selector(moveDown:)));
    add(@"on a column", waitSidebar(nil, @"id", @"↓ moves to the first column"));
    add(@"left", press(NSLeftArrowFunctionKey, 123, @selector(moveLeft:)));
    add(@"on its table", waitSidebar(nil, @"people", @"← on a column goes to its table"));
    add(@"left again", press(NSLeftArrowFunctionKey, 123, @selector(moveLeft:)));
    add(@"closed", waitSidebar(@"Tables 2, notes, people", @"people", @"← on an open table closes it"));
    add(@"up", press(NSUpArrowFunctionKey, 126, @selector(moveUp:)));
    add(@"on notes", waitSidebar(nil, @"notes", @"↑ moves up a row"));
    add(@"return", press('\r', 36, @selector(insertNewline:)));
    add(@"notes opened", waitTableTab(@"notes", @"id", 0, @"Return opens the selected table"));
    add(@"type", ^BOOL {
        rova::Session& session = rova::app().session;
        [gridView() insertText:@"PEO" replacementRange:NSMakeRange(NSNotFound, 0)];
        expect([sidebarText() isEqualToString:@"Tables 2, people"] && [sidebarSelection() isEqualToString:@"people"],
               [@"typing filters by name, ignoring case, and selects the first match: " stringByAppendingString:sidebarText()]);
        expect([viewText(session.sidebar_chrome().filter) isEqualToString:@"PEO"] &&
                   [viewText(session.sidebar_chrome().placeholder) isEqualToString:@"Type to filter"],
               @"the filter line shows what was typed");
        [gridView() insertText:@"x" replacementRange:NSMakeRange(NSNotFound, 0)];
        expect(sidebarText().length == 0 && [sidebarMessage() isEqualToString:@"No matches"],
               @"a filter without matches says so");
        [gridView() doCommandBySelector:@selector(deleteBackward:)];
        expect([sidebarText() isEqualToString:@"Tables 2, people"], @"Backspace takes the last character back");
        shoot(mainWindow(), @"21_filter");
        pressKey(0x1B, 53, @selector(cancelOperation:));
        return YES;
    });
    add(@"esc", waitSidebar(@"Tables 2, notes, people", nil, @"Esc clears the filter"));
    add(@"esc again", ^BOOL {
        expect(rova::app().session.sidebar_focused(), @"the sidebar keeps the keyboard after clearing the filter");
        pressKey(0x1B, 53, @selector(cancelOperation:));
        return YES;
    });
    add(@"grid keyboard", ^BOOL {
        const bool focused = rova::app().session.sidebar_focused();
        if (focused && !ticks(20)) {
            return NO;
        }
        gWait = 0;
        expect(!focused, @"a second Esc gives the keyboard back to the grid");
        return menuAction(@"View", @"Filter Objects");
    });
    add(@"filter objects", ^BOOL {
        rova::Session& session = rova::app().session;
        expect(session.sidebar_focused() && mainWindow().firstResponder == gridView(),
               @"Filter Objects gives the sidebar the keyboard");
        [gridView() insertText:@"no" replacementRange:NSMakeRange(NSNotFound, 0)];
        expect([sidebarText() isEqualToString:@"Tables 2, notes"], @"typing then filters at once");
        [gridView() doCommandBySelector:@selector(cancelOperation:)];
        return YES;
    });
    add(@"context menu", ^BOOL {
        NSPoint point;
        if (!nodePoint(tableNamed(@"people")(), NO, &point)) {
            if (!ticks(20)) {
                return NO;
            }
            gWait = 0;
            expect(NO, [@"a people row for the context menu: " stringByAppendingString:sidebarText()]);
            return YES;
        }
        gWait = 0;
        NSMenu* menu = [gridView() menuForEvent:mouseAt(NSEventTypeRightMouseDown, point, 1)];
        NSArray<NSString*>* titles = [menu.itemArray valueForKey:@"title"];
        expect([titles isEqualToArray:@[ @"Open", @"Copy Name", @"New Table…", @"Show ER Diagram", @"", @"Refresh Objects" ]] &&
                   [sidebarSelection() isEqualToString:@"people"],
               [@"a right click selects the row and offers its actions: " stringByAppendingString:[titles componentsJoinedByString:@", "]]);
        NSMenuItem* item = [menu itemWithTitle:@"Open"];
        if (item) {
            [NSApp sendAction:item.action to:item.target from:item];
        }
        return YES;
    });
    add(@"opened from the menu", waitTableTab(@"people", @"id", 3, @"Open in the context menu selects the tab of the table"));
    add(@"no second tab", ^BOOL {
        expect(rova::app().session.visible_tab_count() == 4,
               [NSString stringWithFormat:@"a table opens once (%u tabs)", rova::app().session.visible_tab_count()]);
        return YES;
    });
    add(@"new objects", ^BOOL {
        expect(execSqlite(path, "CREATE TABLE Zeta (k INTEGER PRIMARY KEY); "
                                "CREATE VIEW adults AS SELECT name FROM people WHERE id > 1"),
               @"another connection adds a table and a view");
        return menuAction(@"View", @"Refresh Objects");
    });
    add(@"refreshed", waitCatalog(@"Refresh Objects reads the objects again"));
    add(@"new tree", ^BOOL {
        expect([sidebarText() isEqualToString:@"Tables 3, notes, people, Zeta, Views 1, adults"],
               [@"the new objects show, sorted as Next Table steps: " stringByAppendingString:sidebarText()]);
        expect([sidebarSelection() isEqualToString:@"people"], @"the selected table stays selected");
        return YES;
    });
    add(@"open new table", clickNode(tableNamed(@"Zeta"), NO, 2, @"the Zeta row"));
    add(@"new table opened", waitTableTab(@"Zeta", @"k", 0, @"a table created after the file was opened opens too"));
    add(@"pick notes", clickNode(tableNamed(@"notes"), NO, 1, @"the notes row"));
    add(@"database tab", ^BOOL {
        rova::Session& session = rova::app().session;
        session.select_tab(rova::kDatabaseTab);
        ((void (*)(id, SEL))objc_msgSend)(gridView(), sel_registerName("syncWorkspace"));
        return menuAction(@"Query", @"Next Table");
    });
    add(@"stepped", waitDatabaseTab(@"browse.db › people", @"id", 3, @"Next Table steps the database tab"));
    add(@"stepped selection", waitSidebar(nil, @"people", @"the sidebar selection follows Next Table"));
    add(@"drop objects", ^BOOL {
        expect(execSqlite(path, "DROP VIEW adults; DROP TABLE Zeta"), @"another connection drops them again");
        return menuAction(@"View", @"Refresh Objects");
    });
    add(@"refreshed again", waitCatalog(@"Refresh Objects reads the objects once more"));
    add(@"old tree", waitSidebar(@"Tables 2, notes, people", nil, @"the dropped objects leave the tree"));
    add(@"hide", ^BOOL {
        NSMenuItem* item = [[NSApp.mainMenu itemWithTitle:@"View"].submenu itemAtIndex:0];
        expect([item.keyEquivalent isEqualToString:@"s"] &&
                   item.keyEquivalentModifierMask == (NSEventModifierFlagCommand | NSEventModifierFlagControl),
               @"Hide Sidebar is ⌃⌘S");
        gVars[@"sidebar width"] = @(rova::app().session.layout().sidebar.w);
        return menuAction(@"View", @"Hide Sidebar");
    });
    add(@"hidden", ^BOOL {
        rova::Session& session = rova::app().session;
        const rova::WorkspaceLayout layout = session.layout();
        expect(!session.sidebar_shown() && layout.sidebar.w == 0 && layout.results.x == 0,
               @"Hide Sidebar gives the results the whole width");
        shoot(mainWindow(), @"22_hidden");
        return menuAction(@"View", @"Show Sidebar");
    });
    add(@"shown", ^BOOL {
        rova::Session& session = rova::app().session;
        expect(session.sidebar_shown() && session.layout().sidebar.w == [gVars[@"sidebar width"] floatValue],
               @"Show Sidebar brings it back at its width");
        return YES;
    });
    add(@"drag wider", dragSidebar(100));
    add(@"wider", ^BOOL {
        expect(rova::app().session.layout().sidebar.w == [gVars[@"dragged from"] floatValue] + 100,
               [NSString stringWithFormat:@"dragging the splitter widens the sidebar (%.1f)", rova::app().session.layout().sidebar.w]);
        return YES;
    });
    add(@"drag narrower", dragSidebar(-1000));
    add(@"narrowest", ^BOOL {
        expect(rova::app().session.layout().sidebar.w == rova::kSidebarMinWidthPt,
               [NSString stringWithFormat:@"the sidebar keeps its minimum width (%.1f)", rova::app().session.layout().sidebar.w]);
        return YES;
    });
    add(@"drag back", dragSidebar(rova::kSidebarDefaultWidthPt - rova::kSidebarMinWidthPt));
    add(@"close database", ^BOOL {
        expect(rova::app().session.layout().sidebar.w == rova::kSidebarDefaultWidthPt, @"the splitter drags back");
        return menuAction(@"File", @"Close Database");
    });
    add(@"no sidebar", ^BOOL {
        rova::Session& session = rova::app().session;
        expect(!session.sidebar_shown() && session.layout().sidebar.w == 0 && session.schema().node_count() == 0,
               @"Close Database takes the sidebar and its tree away");
        return YES;
    });
    const char* pg = getenv("ROVA_TEST_PG_CONNINFO");
    if (pg && *pg) {
        addServerBrowse(@"postgres", NO, @(pg));
    }
    const char* my = getenv("ROVA_TEST_MYSQL_URL");
    if (my && *my) {
        addServerBrowse(@"mysql", YES, @(my));
    }
}

static NSTextField* filterField(void) {
    for (NSView* view in gridView().subviews) {
        if ([view.identifier isEqualToString:@"table.filter"] && [view isKindOfClass:[NSTextField class]]) {
            return (NSTextField*)view;
        }
    }
    return nil;
}

// Types a filter into the field of the active table tab and ends it with a command of its field editor, such as
// insertNewline: for Return or cancelOperation: for Esc; text nil keeps what the field holds.
static Step filterCommand(NSString* text, SEL command) {
    return ^BOOL {
        NSTextField* field = filterField();
        if (!field || field.hidden) {
            expect(NO, @"the table tab shows its filter field");
            return YES;
        }
        [mainWindow() makeFirstResponder:field];
        if (text) {
            field.stringValue = text;
        }
        NSText* editor = field.currentEditor;
        expect(editor != nil, @"the filter field takes the keyboard");
        [editor doCommandBySelector:command];
        return YES;
    };
}

// Clicks the header of a column of the active grid, at a point the grid itself maps to that column.
static Step clickHeader(uint32_t col) {
    return ^BOOL {
        rova::Session& session = rova::app().session;
        rova::GridView& grid = session.active_grid();
        const rova::WorkspaceLayout layout = session.layout();
        const float top = grid.viewport().top_inset_pt;
        for (float x = 0; x < grid.viewport().width_pt; x += 2) {
            uint64_t row = 0;
            uint32_t at = 0;
            if (grid.hit_test_cell(x, top + rova::kHeaderHeightPt + 0.5f, &row, &at) && at == col) {
                const NSPoint point = NSMakePoint(layout.results.x + x + 4, layout.results.y + top + rova::kHeaderHeightPt / 2);
                [gridView() mouseDown:mouseAt(NSEventTypeLeftMouseDown, point, 1)];
                [gridView() mouseUp:mouseAt(NSEventTypeLeftMouseUp, point, 1)];
                return YES;
            }
        }
        expect(NO, [NSString stringWithFormat:@"a header for column %u", col]);
        return YES;
    };
}

// Waits about 1 s for the active tab to load, then checks the first column of its rows in order.
static Step waitIds(NSString* ids, NSString* what) {
    return ^BOOL {
        rova::Session& session = rova::app().session;
        session.refresh();
        rova::TableStore& store = session.active_tab().store;
        const BOOL done = !session.query_running(session.active()) && store.load_state() == rova::LoadState::Done;
        NSMutableArray<NSString*>* got = [NSMutableArray array];
        for (uint64_t r = 0; done && r < store.row_count(); r++) {
            [got addObject:viewText(store.cell(r, 0).text)];
        }
        NSString* text = [got componentsJoinedByString:@","];
        const BOOL match = done && [text isEqualToString:ids];
        if (!match && !ticks(20)) {
            return NO;
        }
        gWait = 0;
        expect(match, [NSString stringWithFormat:@"%@ (%@; %@)", what, text, workspaceStatus()]);
        return YES;
    };
}

static NSString* gridCopy(NSInteger what) {
    return ((NSString * (*)(id, SEL, NSInteger)) objc_msgSend)(gridView(), sel_registerName("gridCopyText:"), what);
}

// A table tab on a copy of the SQLite file: the header sorts, the filter field filters, rows copy, the menu reloads
// and closes it.
static void addTable(void) {
    NSString* path = [gDir stringByAppendingPathComponent:@"table.db"];
    add(@"open sqlite", ^BOOL {
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        expect([[NSFileManager defaultManager] copyItemAtPath:@(getenv("ROVA_UI_SQLITE") ?: "") toPath:path error:nil],
               @"a copy of the SQLite file");
        expect(rova::app().session.open_sqlite(path.fileSystemRepresentation, nullptr), @"the SQLite file opens");
        ((void (*)(id, SEL))objc_msgSend)(NSApp.delegate, sel_registerName("sheetDidOpenDatabase"));
        return YES;
    });
    add(@"catalog", waitCatalog(@"the sidebar reads the objects"));
    add(@"open people", clickNode(tableNamed(@"people"), NO, 2, @"the people row"));
    add(@"people", waitTableTab(@"people", @"id", 3, @"a double click opens a table tab"));
    add(@"bar", ^BOOL {
        rova::Session& session = rova::app().session;
        const rova::WorkspaceLayout layout = session.layout();
        NSTextField* field = filterField();
        expect(field && !field.hidden && NSMinY(field.frame) >= layout.results.y &&
                   NSMaxY(field.frame) <= layout.results.y + rova::kTableBarHeightPt,
               @"the filter field sits in the bar above the grid");
        expect(!queryEditor() || queryEditor().enclosingScrollView.hidden, @"a table tab has no editor");
        expect(menuEnabled(@"Query", @"Reload Table") && menuEnabled(@"File", @"Close Tab"),
               @"the menus offer Reload Table and Close Tab");
        expect(mainWindow().firstResponder == gridView(), @"the grid has the keyboard");
        expect([workspaceStatus() hasPrefix:@"table.db › people · 3 rows"],
               [NSString stringWithFormat:@"the status names the file and the table (%@)", workspaceStatus()]);
        shoot(mainWindow(), @"30_table");
        return YES;
    });
    add(@"sort", clickHeader(1));
    add(@"ascending", waitIds(@"3,1,2", @"a header click sorts by that column"));
    add(@"sort again", clickHeader(1));
    add(@"descending", waitIds(@"2,1,3", @"a second click sorts the other way"));
    add(@"sort status", ^BOOL {
        expect([workspaceStatus() containsString:@"by name ↓"],
               [NSString stringWithFormat:@"the status shows the order (%@)", workspaceStatus()]);
        return YES;
    });
    add(@"sort off", clickHeader(1));
    add(@"unsorted", waitIds(@"1,2,3", @"a third click goes back to the order of the table"));
    add(@"filter", filterCommand(@"id > 1 -- adults", @selector(insertNewline:)));
    add(@"filtered", waitIds(@"2,3", @"Return in the filter field applies it, a trailing comment included"));
    add(@"filtered status", ^BOOL {
        expect([workspaceStatus() containsString:@"2 rows · filtered"],
               [NSString stringWithFormat:@"the status says the rows are filtered (%@)", workspaceStatus()]);
        return YES;
    });
    add(@"sort filtered", clickHeader(2));
    add(@"filtered and sorted", waitIds(@"3,2", @"sorting keeps the filter (by bytes, Huế before Đà Nẵng)"));
    add(@"second statement", filterCommand(@"id = 1; DROP TABLE people", @selector(insertNewline:)));
    add(@"refused", ^BOOL {
        rova::Session& session = rova::app().session;
        expect([workspaceStatus() containsString:@"one condition"] && session.active_tab().store.row_count() == 2,
               [NSString stringWithFormat:@"a filter with a second statement does not run (%@)", workspaceStatus()]);
        expect(execSqlite(path, "SELECT 1 FROM people"), @"the people table is still there");
        return YES;
    });
    add(@"bad filter", filterCommand(@"id >", @selector(insertNewline:)));
    add(@"bad filter error", ^BOOL {
        rova::Session& session = rova::app().session;
        session.refresh();
        const BOOL failed = !session.query_running(session.active()) &&
                            session.active_tab().store.load_state() == rova::LoadState::Failed;
        if (!failed && !ticks(20)) {
            return NO;
        }
        gWait = 0;
        NSString* placeholder = viewText(session.workspace_chrome().placeholder);
        expect(failed && [placeholder containsString:@"syntax error"] && !session.shows_grid() &&
                   [workspaceStatus() containsString:@"syntax error"],
               [NSString stringWithFormat:@"a bad filter shows its error in place of the rows (%@)", placeholder]);
        shoot(mainWindow(), @"31_table_error");
        return YES;
    });
    add(@"esc", filterCommand(nil, @selector(cancelOperation:)));
    add(@"all again", waitIds(@"3,1,2", @"Esc clears the filter and shows every row, still sorted by city"));
    add(@"esc again", ^BOOL {
        filterCommand(nil, @selector(cancelOperation:))();
        expect(mainWindow().firstResponder == gridView(), @"Esc in an empty field hands the keyboard to the grid");
        return YES;
    });
    add(@"find", ^BOOL {
        if (NSApp.keyWindow == mainWindow()) {
            return menuAction(@"Edit", @"Find…");
        }
        // Without a key window AppKit finds no target for the item, so the grid gets it directly.
        NSMenuItem* item = [[NSApp.mainMenu itemWithTitle:@"Edit"].submenu itemWithTitle:@"Find…"];
        expect([(id<NSMenuItemValidation>)gridView() validateMenuItem:item], @"the grid offers Find in a table tab");
        ((void (*)(id, SEL, id))objc_msgSend)(gridView(), @selector(performTextFinderAction:), item);
        return YES;
    });
    add(@"tab", ^BOOL {
        NSTextField* field = filterField();
        expect(field.currentEditor != nil && mainWindow().firstResponder == field.currentEditor,
               @"Find gives the filter field the keyboard");
        return filterCommand(nil, @selector(insertTab:))();
    });
    add(@"copy", ^BOOL {
        expect(mainWindow().firstResponder == gridView(), @"Tab hands the keyboard back to the grid");
        rova::Session& session = rova::app().session;
        expect(filterField().stringValue.length == 0, @"Esc empties the field");
        session.active_grid().set_cursor(1, 2);
        expect([gridCopy(0) isEqualToString:@"Hà Nội"], [@"Copy takes the cell: " stringByAppendingString:gridCopy(0) ?: @"nil"]);
        expect([gridCopy(1) isEqualToString:@"1\tLan\tHà Nội"], [@"Copy Row takes the row as TSV: " stringByAppendingString:gridCopy(1) ?: @"nil"]);
        expect([gridCopy(2) isEqualToString:@"INSERT INTO \"people\" (\"id\", \"name\", \"city\") VALUES (1, 'Lan', 'Hà Nội');"],
               [@"Copy Row as INSERT: " stringByAppendingString:gridCopy(2) ?: @"nil"]);
        const uint64_t rows = session.active_tab().store.row_count();
        expect(!menuEnabled(@"Query", @"Begin Transaction") &&
                   !session.run_transaction_command(session.active(), rova::TxCommand::Begin) &&
                   !session.has_open_transaction(session.active()) && session.active_tab().store.row_count() == rows &&
                   rows == 3,
               @"a table tab offers no transaction, so its rows stay");
        return YES;
    });
    add(@"grid menu", ^BOOL {
        rova::Session& session = rova::app().session;
        rova::GridView& grid = session.active_grid();
        const rova::WorkspaceLayout layout = session.layout();
        const float top = grid.viewport().top_inset_pt;
        NSPoint point = NSZeroPoint;
        for (float x = 0; x < grid.viewport().width_pt; x += 2) {
            uint64_t row = 0;
            uint32_t col = 0;
            if (grid.hit_test_cell(x, top + rova::kHeaderHeightPt + rova::kRowHeightPt * 1.5f, &row, &col) && col == 1) {
                point = NSMakePoint(layout.results.x + x + 4, layout.results.y + top + rova::kHeaderHeightPt + rova::kRowHeightPt * 1.5f);
                break;
            }
        }
        NSMenu* menu = [gridView() menuForEvent:mouseAt(NSEventTypeRightMouseDown, point, 1)];
        NSArray<NSString*>* titles = [menu.itemArray valueForKey:@"title"];
        expect([titles isEqualToArray:@[ @"Copy", @"Copy Row", @"Copy Row as INSERT", @"", @"Edit Cell",
                                         @"Set to Empty String", @"Set to NULL" ]] &&
                   grid.cursor_row() == 1 && grid.cursor_col() == 1,
               [@"a right click on a cell selects it and offers to copy and edit: "
                   stringByAppendingString:[titles componentsJoinedByString:@", "]]);
        return YES;
    });
    add(@"open notes", clickNode(tableNamed(@"notes"), NO, 2, @"the notes row"));
    add(@"notes", waitTableTab(@"notes", @"id", 0, @"a second table opens in a tab of its own"));
    add(@"type", ^BOOL {
        NSTextField* field = filterField();
        [mainWindow() makeFirstResponder:field];
        field.stringValue = @"body IS NULL";
        expect(field.currentEditor != nil, @"the notes filter field takes the keyboard");
        return menuAction(@"Window", @"Show Previous Tab");
    });
    add(@"switched", ^BOOL {
        rova::Session& session = rova::app().session;
        NSTextField* field = filterField();
        expect([tabLabel(session.active()) isEqualToString:@"people"] && field.currentEditor == nil &&
                   field.stringValue.length == 0 && mainWindow().firstResponder == gridView(),
               [NSString stringWithFormat:@"a tab switch ends the edit and shows the filter of people (%@)",
                                          field.stringValue]);
        return menuAction(@"Window", @"Show Next Tab");
    });
    add(@"back", ^BOOL {
        rova::Session& session = rova::app().session;
        expect([tabLabel(session.active()) isEqualToString:@"notes"] && filterField().stringValue.length == 0 &&
                   session.table_filter(session.active()).len == 0,
               @"the typed text never became the filter of notes");
        return menuAction(@"File", @"Close Tab");
    });
    add(@"reload", ^BOOL {
        rova::Session& session = rova::app().session;
        expect([tabLabel(session.active()) isEqualToString:@"people"], @"closing notes selects people again");
        expect(execSqlite(path, "INSERT INTO people VALUES (4, 'Bao', 'Vinh')"), @"another connection adds a row");
        return menuAction(@"Query", @"Reload Table");
    });
    add(@"reloaded", waitIds(@"3,1,4,2", @"Reload Table reads the rows again"));
    // About a second of work on SQLite, which leaves only id 2.
    add(@"slow filter", filterCommand(@"id IN (WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE "
                                      @"x < 6000000) SELECT count(*) - 5999998 FROM c)",
                                      @selector(insertNewline:)));
    add(@"reload while running", ^BOOL {
        rova::Session& session = rova::app().session;
        expect(session.query_running(session.active()), @"the slow filter still runs");
        return menuAction(@"Query", @"Reload Table");
    });
    add(@"rerun", ^BOOL {
        rova::Session& session = rova::app().session;
        session.refresh();
        rova::TableStore& store = session.active_tab().store;
        const BOOL done = !session.query_running(session.active()) && store.load_state() == rova::LoadState::Done &&
                          store.row_count() == 1;
        if (!done && !ticks(200)) {
            return NO;
        }
        gWait = 0;
        expect(done && [viewText(store.cell(0, 0).text) isEqualToString:@"2"],
               [NSString stringWithFormat:@"Reload Table during a run stops it and runs it again (%@)",
                                          workspaceStatus()]);
        return YES;
    });
    add(@"clear slow filter", filterCommand(nil, @selector(cancelOperation:)));
    add(@"all after rerun", waitIds(@"3,1,4,2", @"Esc shows every row again"));
    add(@"again", clickNode(tableNamed(@"people"), NO, 2, @"the people row"));
    add(@"same tab", ^BOOL {
        rova::Session& session = rova::app().session;
        expect(session.is_table_tab(session.active()) && session.visible_tab_count() == 3,
               [NSString stringWithFormat:@"opening it again selects its tab (%u tabs)", session.visible_tab_count()]);
        return menuAction(@"File", @"Close Tab");
    });
    add(@"closed", ^BOOL {
        rova::Session& session = rova::app().session;
        expect(session.visible_tab_count() == 2 && !session.is_table_tab(session.active()) && filterField().hidden,
               @"Close Tab closes the table tab and its filter field");
        return menuAction(@"File", @"Close Database");
    });
}

// The box of the table named name in the active diagram, or kNoBox.
static uint32_t diagramBox(NSString* name) {
    rova::Session& session = rova::app().session;
    const rova::ErModel* model = session.diagram_model(session.active());
    for (uint32_t e = 0; model && e < model->entity_count(); e++) {
        if ([viewText(model->entity(e).name) isEqualToString:name]) {
            return e;
        }
    }
    return rova::kNoBox;
}

// A point on the title of a box, scrolled into the pane first, in view coordinates.
static BOOL boxPoint(uint32_t box, NSPoint* point) {
    rova::Session& session = rova::app().session;
    rova::ErView& view = session.diagram_view(session.active());
    if (box == rova::kNoBox || view.diagram() == nullptr) {
        return NO;
    }
    view.scroll_to_box(box);
    session.active_grid().mark_dirty();
    const rova::ErBox& b = view.diagram()->box(box);
    const float x = static_cast<float>(b.x + b.w / 2 - view.scroll_x());
    const float y = static_cast<float>(b.y + view.diagram()->metrics().header_h / 2 - view.scroll_y());
    const rova::WorkspaceLayout layout = session.layout();
    *point = NSMakePoint(layout.results.x + x, layout.results.y + y);
    return view.box_at(x, y) == box;
}

static Step clickBox(NSString* name, NSInteger clicks) {
    return ^BOOL {
        NSPoint point;
        if (!boxPoint(diagramBox(name), &point)) {
            expect(NO, [NSString stringWithFormat:@"the %@ box to click", name]);
            return YES;
        }
        for (NSInteger click = 1; click <= clicks; click++) {
            [gridView() mouseDown:mouseAt(NSEventTypeLeftMouseDown, point, click)];
            [gridView() mouseUp:mouseAt(NSEventTypeLeftMouseUp, point, click)];
        }
        return YES;
    };
}

static NSString* diagramSelection(void) {
    rova::Session& session = rova::app().session;
    return viewText(session.diagram_box_name(session.active(), session.diagram_selection(session.active())));
}

static NSArray<NSString*>* diagramMenu(NSPoint point) {
    NSMenu* menu = [gridView() menuForEvent:mouseAt(NSEventTypeRightMouseDown, point, 1)];
    return [menu.itemArray valueForKey:@"title"] ?: @[];
}

// The sRGB colour of a pixel of the export sheet's preview, 0xRRGGBB, or UINT32_MAX without one.
static uint32_t previewPixel(double fx, double fy) {
    NSWindow* sheet = sheetNamed(@"export.sheet");
    id layer = [find(sheet.contentView, @"export.preview").layer.sublayers firstObject];
    CGImageRef image = (__bridge CGImageRef)[layer contents];
    if (!image) {
        return UINT32_MAX;
    }
    const size_t x = std::min(CGImageGetWidth(image) - 1, (size_t)(fx * CGImageGetWidth(image)));
    const size_t y = std::min(CGImageGetHeight(image) - 1, (size_t)(fy * CGImageGetHeight(image)));
    CFDataRef data = CGDataProviderCopyData(CGImageGetDataProvider(image));
    const uint8_t* p = CFDataGetBytePtr(data) + y * CGImageGetBytesPerRow(image) + x * 4;
    const uint32_t rgb = (uint32_t(p[2]) << 16) | (uint32_t(p[1]) << 8) | p[0];
    CFRelease(data);
    return rgb;
}

static NSString* diagramPixels(double scale) {
    rova::Session& session = rova::app().session;
    uint64_t generation = 0;
    const rova::ErDiagram* d = session.drawn_diagram(session.active(), &generation);
    return d ? [NSString stringWithFormat:@"%u × %u px", (unsigned)std::ceil(d->width() * scale - 1e-6),
                                          (unsigned)std::ceil(d->height() * scale - 1e-6)]
             : @"";
}

static BOOL exportTo(NSString* file) {
    id controller = sheetNamed(@"export.sheet").delegate;
    return controller && ((BOOL (*)(id, SEL, id))objc_msgSend)(controller, sel_registerName("exportToPath:"), file);
}

// The export sheet of a diagram tab: its preview follows the theme, every format writes a file of the diagram's
// size, Export… asks for a file name, and a reload under the sheet holds the export until the new diagram is drawn.
static void addDiagramExport(NSString* path, NSString* label) {
    NSString* png = [gDir stringByAppendingPathComponent:@"export.png"];
    add(@"export menu", ^BOOL {
        NSMenuItem* item = [[NSApp.mainMenu itemWithTitle:@"File"].submenu itemWithTitle:@"Export Diagram…"];
        expect([item.keyEquivalent isEqualToString:@"e"] &&
                   item.keyEquivalentModifierMask == (NSEventModifierFlagCommand | NSEventModifierFlagShift),
               @"Export Diagram… is ⇧⌘E");
        return choose(@"File", @"Export Diagram…");
    });
    add(@"export sheet", ^BOOL {
        NSWindow* sheet = sheetNamed(@"export.sheet");
        if ((!sheet || previewPixel(0, 0) == UINT32_MAX) && !ticks(20)) {
            return NO;
        }
        gWait = 0;
        expect(sheet != nil, @"Export Diagram… opens the export sheet");
        NSString* plan = [control(@"export.plan") stringValue];
        expect([[control(@"export.plan") stringValue] isEqualToString:diagramPixels(2)] &&
                   [control(@"export.export") isEnabled] && !menuEnabled(@"Query", @"Reload Diagram") &&
                   !menuEnabled(@"File", @"Export Diagram…"),
               [NSString stringWithFormat:@"the sheet starts with a PNG at 200%% (%@) and holds the menus", plan]);
        expect([[control(@"export.title") stringValue] isEqualToString:[@"Export " stringByAppendingString:label]],
               @"the sheet names the diagram");
        const uint32_t dark = previewPixel(0.002, 0.002);
        expect(dark == 0x1E1F23, [NSString stringWithFormat:@"the preview shows the tab's colours (%06X)", dark]);
        choosePopup(@"export.theme", @"Light");
        const uint32_t light = previewPixel(0.002, 0.002);
        expect(light == 0xFFFFFF, [NSString stringWithFormat:@"the preview follows the Light theme (%06X)", light]);
        choosePopup(@"export.format", @"PDF");
        expect(![control(@"export.size") isEnabled] && [[control(@"export.plan") stringValue] hasSuffix:@"pt, 1 page"],
               [@"a PDF is one page in points and takes no size: " stringByAppendingString:[control(@"export.plan") stringValue]]);
        choosePopup(@"export.format", @"PNG");
        choosePopup(@"export.size", @"25%");
        expect([[control(@"export.plan") stringValue] isEqualToString:diagramPixels(0.25)],
               [@"the size sets the pixels: " stringByAppendingString:[control(@"export.plan") stringValue]]);
        shoot(sheet, @"41_export_sheet");
        choosePopup(@"export.size", @"200%");
        choosePopup(@"export.theme", @"Dark");
        click(@"export.export");
        return YES;
    });
    add(@"save panel", ^BOOL {
        NSWindow* sheet = sheetNamed(@"export.sheet");
        NSSavePanel* panel = (NSSavePanel*)sheet.attachedSheet;
        if (![panel isKindOfClass:[NSSavePanel class]] && !ticks(40)) {
            return NO;
        }
        gWait = 0;
        expect([panel isKindOfClass:[NSSavePanel class]] &&
                   [panel.nameFieldStringValue isEqualToString:[label stringByAppendingString:@".png"]] &&
                   [panel.allowedContentTypes isEqualToArray:@[ UTTypePNG ]],
               [NSString stringWithFormat:@"Export… asks where to save %@", panel.nameFieldStringValue]);
        [panel cancel:nil];
        return YES;
    });
    add(@"panel cancelled", ^BOOL {
        NSWindow* sheet = sheetNamed(@"export.sheet");
        if (sheet.attachedSheet && !ticks(40)) {
            return NO;
        }
        gWait = 0;
        expect(sheet && !sheet.attachedSheet, @"cancelling the save panel keeps the export sheet");
        NSString* locked = [gDir stringByAppendingPathComponent:@"locked"];
        mkdir(locked.fileSystemRepresentation, 0500);
        const BOOL refused = !exportTo([locked stringByAppendingPathComponent:@"export.png"]);
        chmod(locked.fileSystemRepresentation, 0700);
        NSString* why = [control(@"export.status") stringValue];
        expect(refused && sheetNamed(@"export.sheet") != nil &&
                   [why isEqualToString:@"Could not write the file: Permission denied"],
               [@"a folder it cannot write to keeps the sheet and says why: " stringByAppendingString:why]);
        choosePopup(@"export.theme", @"Dark");
        expect([control(@"export.status") stringValue].length == 0, @"changing an option clears the reason");
        expect(exportTo(png) && sheetNamed(@"export.sheet") == nil, @"exporting a PNG ends the sheet");
        NSBitmapImageRep* rep = (NSBitmapImageRep*)[NSBitmapImageRep imageRepWithContentsOfFile:png];
        NSString* size = [NSString stringWithFormat:@"%ld × %ld px", (long)rep.pixelsWide, (long)rep.pixelsHigh];
        // The samples as stored: colorAtX:y: tags them with a calibrated colour space, which a conversion then shifts.
        NSUInteger corner[4] = {};
        [rep getPixel:corner atX:1 y:1];
        expect(rep && [size isEqualToString:diagramPixels(2)] && std::fabs(rep.size.width * 2 - rep.pixelsWide) < 1 &&
                   rep.colorSpace.colorSpaceModel == NSColorSpaceModelRGB && corner[0] == 0x1E && corner[1] == 0x1F &&
                   corner[2] == 0x23,
               [NSString stringWithFormat:@"the PNG has the diagram at 200%% in the tab's colours, at 144 dpi (%@)", size]);
        expect([workspaceStatus() containsString:@" Exported export.png "],
               [@"the status bar names the file: " stringByAppendingString:workspaceStatus()]);
        return YES;
    });
    NSArray<NSArray<NSString*>*>* formats = @[ @[ @"JPEG", @"jpg", @"Dark" ], @[ @"SVG", @"svg", @"Dark" ],
                                                @[ @"PDF", @"pdf", @"Light" ] ];
    for (NSArray<NSString*>* format in formats) {
        NSString* file = [gDir stringByAppendingPathComponent:[@"export." stringByAppendingString:format[1]]];
        add([@"open for " stringByAppendingString:format[0]], ^BOOL {
            if (![format[0] isEqualToString:@"JPEG"]) {
                return choose(@"File", @"Export Diagram…");
            }
            rova::Session& session = rova::app().session;
            session.diagram_view(session.active()).scroll_to(0, 0);
            const rova::WorkspaceLayout layout = session.layout();
            NSMenu* menu = [gridView() menuForEvent:mouseAt(NSEventTypeRightMouseDown,
                                                            NSMakePoint(layout.results.x + 4, layout.results.y + 4), 1)];
            [menu update];
            const NSInteger i = [menu indexOfItemWithTitle:@"Export Diagram…"];
            expect(i >= 0 && [menu itemAtIndex:i].enabled, @"the diagram's context menu offers Export Diagram…");
            if (i >= 0) {
                [menu performActionForItemAtIndex:i];
            }
            return YES;
        });
        add([@"export " stringByAppendingString:format[0]], ^BOOL {
            if (!sheetNamed(@"export.sheet") && !ticks(20)) {
                return NO;
            }
            gWait = 0;
            choosePopup(@"export.format", format[0]);
            choosePopup(@"export.theme", format[2]);
            expect(exportTo(file) && sheetNamed(@"export.sheet") == nil,
                   [NSString stringWithFormat:@"exporting %@ writes %@", format[0], file.lastPathComponent]);
            rova::Session& session = rova::app().session;
            uint64_t generation = 0;
            const rova::ErDiagram* d = session.drawn_diagram(session.active(), &generation);
            const NSSize points = d ? NSMakeSize(std::ceil(d->width()), std::ceil(d->height())) : NSZeroSize;
            NSData* data = [NSData dataWithContentsOfFile:file];
            if ([format[0] isEqualToString:@"JPEG"]) {
                NSBitmapImageRep* rep = [NSBitmapImageRep imageRepWithData:data];
                const uint8_t* bytes = (const uint8_t*)data.bytes;
                expect(data.length > 2 && bytes[0] == 0xFF && bytes[1] == 0xD8 &&
                           [[NSString stringWithFormat:@"%ld × %ld px", (long)rep.pixelsWide, (long)rep.pixelsHigh]
                               isEqualToString:diagramPixels(2)],
                       @"the JPEG has the diagram at 200%");
            } else if ([format[0] isEqualToString:@"SVG"]) {
                NSXMLDocument* xml = data ? [[NSXMLDocument alloc] initWithData:data options:0 error:nil] : nil;
                NSArray* texts = [xml nodesForXPath:@"//*[local-name()='text'][.='customer']" error:nil];
                expect(xml && [[xml.rootElement attributeForName:@"width"].stringValue doubleValue] == points.width &&
                           texts.count == 1,
                       @"the SVG is the diagram's size in points and holds its names as text");
            } else {
                NSPDFImageRep* rep = data ? [NSPDFImageRep imageRepWithData:data] : nil;
                expect(rep.pageCount == 1 && NSEqualSizes(rep.bounds.size, points),
                       [NSString stringWithFormat:@"the PDF is one page of the diagram's size (%.0f × %.0f pt)",
                                                  rep.bounds.size.width, rep.bounds.size.height]);
            }
            return YES;
        });
    }
    add(@"open for reload", ^BOOL {
        return choose(@"File", @"Export Diagram…");
    });
    add(@"reload under the sheet", ^BOOL {
        if (!sheetNamed(@"export.sheet") && !ticks(20)) {
            return NO;
        }
        gWait = 0;
        choosePopup(@"export.format", @"SVG");
        rova::Session& session = rova::app().session;
        expect(execSqlite(path, "CREATE TABLE audit (id INTEGER PRIMARY KEY, refund_id INTEGER REFERENCES refund (id))"),
               @"another connection adds a table");
        expect(session.reload_diagram(session.active()), @"the diagram is read again under the sheet");
        expect(!exportTo([gDir stringByAppendingPathComponent:@"export-reading.svg"]) && sheetNamed(@"export.sheet") &&
                   [[control(@"export.status") stringValue] containsString:@"read again"],
               [@"the sheet exports nothing while the diagram is read: " stringByAppendingString:[control(@"export.status") stringValue]]);
        return YES;
    });
    add(@"redrawn under the sheet", ^BOOL {
        rova::Session& session = rova::app().session;
        session.refresh();
        const rova::ErModel* model = session.diagram_model(session.active());
        const BOOL drawn = model && model->entity_count() == 36 && [control(@"export.export") isEnabled] &&
                           [[control(@"export.plan") stringValue] hasSuffix:@", scalable"];
        if (!drawn && !ticks(200)) {
            return NO;
        }
        gWait = 0;
        expect(drawn, [NSString stringWithFormat:@"the sheet takes the new diagram once it is drawn (%@)",
                                                 [control(@"export.plan") stringValue]]);
        NSString* svg = [gDir stringByAppendingPathComponent:@"export-reloaded.svg"];
        expect(exportTo(svg), @"and exports it");
        NSData* data = [NSData dataWithContentsOfFile:svg];
        NSXMLDocument* xml = data ? [[NSXMLDocument alloc] initWithData:data options:0 error:nil] : nil;
        expect([xml nodesForXPath:@"//*[local-name()='text'][.='audit']" error:nil].count == 1,
               @"the file shows the new table");
        return YES;
    });
}

// ER diagram tabs on a new SQLite file with foreign keys: Show ER Diagram, the mouse and keys on boxes, the menus,
// opening a table, Reload Diagram after another connection added a table, the tab after Close Database.
static void addDiagram(void) {
    NSString* path = [gDir stringByAppendingPathComponent:@"diagram.db"];
    NSString* label = @"diagram.db diagram";
    add(@"open sqlite", ^BOOL {
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        NSMutableString* sql = [@"CREATE TABLE customer (id INTEGER PRIMARY KEY, name TEXT NOT NULL);"
                                @"CREATE TABLE \"order\" (id INTEGER PRIMARY KEY, customer_id INTEGER REFERENCES customer (id));"
                                @"CREATE TABLE order_item (order_id INTEGER NOT NULL REFERENCES \"order\" (id), "
                                @"line INTEGER NOT NULL, qty INTEGER, PRIMARY KEY (order_id, line));"
                                @"CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT);"
                                @"CREATE VIEW recent AS SELECT * FROM \"order\";"
                                @"CREATE TABLE t01 (id INTEGER PRIMARY KEY);" mutableCopy];
        // A chain of keys lays out wider than the window, so the diagram scrolls.
        for (int i = 2; i <= 30; i++) {
            [sql appendFormat:@"CREATE TABLE t%02d (id INTEGER PRIMARY KEY, up INTEGER REFERENCES t%02d (id));", i, i - 1];
        }
        sqlite3* db = nullptr;
        const BOOL created = sqlite3_open_v2(path.fileSystemRepresentation, &db,
                                             SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nullptr) == SQLITE_OK &&
                             sqlite3_exec(db, sql.UTF8String, nullptr, nullptr, nullptr) == SQLITE_OK;
        if (!created) {
            say(@"sqlite: %s", sqlite3_errmsg(db));
        }
        sqlite3_close(db);
        expect(created, @"a SQLite file with foreign keys");
        expect(rova::app().session.open_sqlite(path.fileSystemRepresentation, nullptr), @"the SQLite file opens");
        ((void (*)(id, SEL))objc_msgSend)(NSApp.delegate, sel_registerName("sheetDidOpenDatabase"));
        return YES;
    });
    add(@"catalog", waitCatalog(@"the sidebar reads the objects"));
    add(@"select order", clickNode(tableNamed(@"order"), NO, 1, @"the order row"));
    add(@"sidebar menu", ^BOOL {
        NSPoint point;
        expect(nodePoint(tableNamed(@"order")(), NO, &point), @"the order row is on screen");
        NSMenu* menu = [gridView() menuForEvent:mouseAt(NSEventTypeRightMouseDown, point, 1)];
        NSArray<NSString*>* titles = [menu.itemArray valueForKey:@"title"];
        expect([titles isEqualToArray:@[ @"Open", @"Copy Name", @"New Table…", @"Show ER Diagram", @"", @"Refresh Objects" ]],
               [@"the sidebar menu offers the diagram: " stringByAppendingString:[titles componentsJoinedByString:@", "]]);
        return choose(@"View", @"Show ER Diagram");
    });
    add(@"shown", waitDiagram(label, 34, 31, @"order",
                              @"Show ER Diagram draws the tables and keys of the file with the selected table selected"));
    add(@"diagram tab", ^BOOL {
        rova::Session& session = rova::app().session;
        const uint32_t active = session.active();
        expect([workspaceStatus() hasPrefix:@"diagram.db · 34 tables · 31 keys"],
               [NSString stringWithFormat:@"the status counts tables and keys (%@)", workspaceStatus()]);
        expect(menuEnabled(@"Query", @"Reload Diagram") && menuEnabled(@"File", @"Close Tab") &&
                   !menuEnabled(@"Query", @"Begin Transaction") && !menuEnabled(@"Query", @"Go to Row…"),
               @"the menus offer Reload Diagram and Close Tab, no transaction and no Go to Row");
        expect((!queryEditor() || queryEditor().enclosingScrollView.hidden) && filterField().hidden,
               @"a diagram tab has no editor and no filter field");
        expect(session.shows_diagram() && !session.shows_grid(), @"the results area shows the diagram");
        expect([sidebarSelection() isEqualToString:@"order"] && session.sidebar_focused(),
               @"the sidebar keeps the order table selected and the keyboard, as after opening a table");
        [gridView() doCommandBySelector:@selector(insertTab:)];
        expect(!session.sidebar_focused() && [diagramSelection() isEqualToString:@"order"],
               @"Tab hands the keyboard to the diagram and keeps its selection");
        [gridView() insertText:@"7" replacementRange:NSMakeRange(NSNotFound, 0)];
        expect(!session.prompt_active() && session.sidebar_chrome().filter.len == 0,
               @"a digit on the diagram opens no Go to Row prompt and filters nothing");
        const rova::ErView& view = session.diagram_view(active);
        const rova::ErBox& order = view.diagram()->box(diagramBox(@"order"));
        expect(order.x >= view.scroll_x() && order.y >= view.scroll_y() &&
                   order.x + order.w <= view.scroll_x() + view.viewport().width_pt &&
                   order.y + order.h <= view.scroll_y() + view.viewport().height_pt,
               @"the selected table is in view");
        drawOffscreen();
        shoot(mainWindow(), @"40_diagram");
        return YES;
    });
    add(@"drag", ^BOOL {
        rova::Session& session = rova::app().session;
        rova::ErView& view = session.diagram_view(session.active());
        view.scroll_to(0, 0);
        const rova::WorkspaceLayout layout = session.layout();
        const NSPoint from = NSMakePoint(layout.results.x + 600, layout.results.y + 4);
        const NSPoint to = NSMakePoint(from.x - 300, from.y);
        expect(view.max_scroll_x() > 300 && view.box_at(600, 4) == rova::kNoBox,
               [NSString stringWithFormat:@"the diagram is wider than the pane (%.0f pt more)", view.max_scroll_x()]);
        [gridView() mouseDown:mouseAt(NSEventTypeLeftMouseDown, from, 1)];
        [gridView() mouseDragged:mouseAt(NSEventTypeLeftMouseDragged, to, 1)];
        [gridView() mouseUp:mouseAt(NSEventTypeLeftMouseUp, to, 1)];
        expect(view.scroll_x() == 300 && view.scroll_y() == 0,
               [NSString stringWithFormat:@"a drag moves the diagram with the pointer (%.1f, %.1f)", view.scroll_x(),
                                          view.scroll_y()]);
        expect(diagramSelection().length == 0, @"a click beside the boxes selects nothing");
        pressKey(NSRightArrowFunctionKey, 124, @selector(moveRight:));
        return YES;
    });
    add(@"arrow", ^BOOL {
        rova::Session& session = rova::app().session;
        const rova::ErView& view = session.diagram_view(session.active());
        if (view.scroll_x() == 300 && !ticks(20)) {
            return NO;
        }
        gWait = 0;
        expect(view.scroll_x() > 300, [NSString stringWithFormat:@"→ scrolls right (%.1f)", view.scroll_x()]);
        return YES;
    });
    add(@"click customer", clickBox(@"customer", 1));
    add(@"customer", ^BOOL {
        expect([diagramSelection() isEqualToString:@"customer"] && [sidebarSelection() isEqualToString:@"customer"],
               [NSString stringWithFormat:@"a click selects the box and its table in the sidebar (%@, %@)",
                                          diagramSelection(), sidebarSelection()]);
        expect([(id<NSMenuItemValidation>)gridView()
                   validateMenuItem:[[NSApp.mainMenu itemWithTitle:@"Edit"].submenu itemWithTitle:@"Copy"]],
               @"Copy takes the name of the selected table");
        pressKey('\t', 48, @selector(insertTab:));
        return YES;
    });
    add(@"tab", ^BOOL {
        if (![diagramSelection() isEqualToString:@"order"] && !ticks(20)) {
            return NO;
        }
        gWait = 0;
        expect([diagramSelection() isEqualToString:@"order"], [@"Tab selects the next table: " stringByAppendingString:diagramSelection()]);
        rova::Session& session = rova::app().session;
        [gridView() doCommandBySelector:@selector(insertBacktab:)];
        [gridView() doCommandBySelector:@selector(insertBacktab:)];
        const rova::ErView& view = session.diagram_view(session.active());
        const rova::ErBox& last = view.diagram()->box(diagramBox(@"t30"));
        expect([diagramSelection() isEqualToString:@"t30"] && last.x >= view.scroll_x() &&
                   last.x + last.w <= view.scroll_x() + view.viewport().width_pt,
               [@"⇧Tab goes round to the last table and scrolls to it: " stringByAppendingString:diagramSelection()]);
        pressKey('\e', 53, @selector(cancelOperation:));
        return YES;
    });
    add(@"esc", ^BOOL {
        if (diagramSelection().length > 0 && !ticks(20)) {
            return NO;
        }
        gWait = 0;
        expect(diagramSelection().length == 0, @"Esc clears the selection");
        NSPoint point;
        expect(boxPoint(diagramBox(@"customer"), &point), @"the customer box is on screen");
        NSArray<NSString*>* titles = diagramMenu(point);
        expect([titles isEqualToArray:@[ @"Open Table", @"Copy Name", @"", @"Reload Diagram", @"Export Diagram…" ]] &&
                   [diagramSelection() isEqualToString:@"customer"],
               [@"a right click on a box selects it and offers to open it: "
                   stringByAppendingString:[titles componentsJoinedByString:@", "]]);
        rova::Session& session = rova::app().session;
        const rova::WorkspaceLayout layout = session.layout();
        session.diagram_view(session.active()).scroll_to(0, 0);
        titles = diagramMenu(NSMakePoint(layout.results.x + 4, layout.results.y + 4));
        expect([titles isEqualToArray:@[ @"Reload Diagram", @"Export Diagram…" ]] && diagramSelection().length == 0,
               [@"a right click beside the boxes offers Reload Diagram and Export Diagram…: "
                   stringByAppendingString:[titles componentsJoinedByString:@", "]]);
        return YES;
    });
    add(@"open customer", clickBox(@"customer", 2));
    add(@"customer tab", waitTableTab(@"customer", @"id", 0, @"a double click on a box opens its table"));
    add(@"back", ^BOOL {
        return choose(@"Window", @"Show Previous Tab");
    });
    add(@"reload", ^BOOL {
        rova::Session& session = rova::app().session;
        expect(session.is_diagram_tab(session.active()) && [diagramSelection() isEqualToString:@"customer"],
               @"the diagram tab is still there with customer selected");
        expect(execSqlite(path, "CREATE TABLE refund (id INTEGER PRIMARY KEY, "
                                "order_id INTEGER NOT NULL REFERENCES \"order\" (id))"),
               @"another connection adds a table with a key");
        choose(@"Query", @"Reload Diagram");
        const rova::WorkspaceLayout layout = session.layout();
        NSArray<NSString*>* titles = diagramMenu(NSMakePoint(layout.results.x + 4, layout.results.y + 4));
        expect(!menuEnabled(@"File", @"Export Diagram…") && ![titles containsObject:@"Export Diagram…"],
               @"while the diagram is read again, nothing offers to export it");
        return YES;
    });
    add(@"reloaded", waitDiagram(label, 35, 32, @"customer", @"Reload Diagram reads the new table and keeps the selection"));
    addDiagramExport(path, label);
    add(@"again", ^BOOL {
        rova::Session& session = rova::app().session;
        const uint32_t tabs = session.visible_tab_count();
        const uint32_t active = session.active();
        expect([sidebarSelection() isEqualToString:@"customer"], @"the sidebar follows the selected box");
        choose(@"View", @"Show ER Diagram");
        expect(session.active() == active && session.visible_tab_count() == tabs,
               @"Show ER Diagram again selects the tab that shows it");
        return choose(@"File", @"Close Database");
    });
    add(@"closed database", ^BOOL {
        rova::Session& session = rova::app().session;
        uint32_t diagram = rova::kNoNode;
        for (uint32_t i = 0; i < session.visible_tab_count(); i++) {
            if (session.is_diagram_tab(session.tab_at(i))) {
                diagram = session.tab_at(i);
            }
        }
        expect(diagram != rova::kNoNode, @"the diagram tab outlives Close Database");
        session.select_tab(diagram);
        ((void (*)(id, SEL))objc_msgSend)(gridView(), sel_registerName("syncWorkspace"));
        return YES;
    });
    add(@"open after close", clickBox(@"settings", 2));
    add(@"refused", ^BOOL {
        rova::Session& session = rova::app().session;
        session.refresh();
        expect(session.is_diagram_tab(session.active()) && [workspaceStatus() containsString:@"Connect to this database again"],
               [NSString stringWithFormat:@"a box of a closed database does not open (%@)", workspaceStatus()]);
        return choose(@"File", @"Close Tab");
    });
    add(@"closed", ^BOOL {
        rova::Session& session = rova::app().session;
        for (uint32_t i = 0; i < session.visible_tab_count(); i++) {
            expect(!session.is_diagram_tab(session.tab_at(i)), @"Close Tab closes the diagram tab");
        }
        expect(!session.busy(), @"nothing is left loading");
        return YES;
    });
}

static NSString* const kPeopleRows = @"SELECT * FROM people ORDER BY id";

// Cell edits in table tabs on a copy of the SQLite file: the field over a cell, the context menu, the question
// before a new result, Apply Changes and its failures, objects that take no edits, and the quit question.
static void addEdit(void) {
    NSString* path = [gDir stringByAppendingPathComponent:@"edit.db"];
    [[NSNotificationCenter defaultCenter] addObserverForName:NSApplicationWillTerminateNotification object:nil
                                                       queue:nil
                                                  usingBlock:^(NSNotification*) {
                                                      expect(gVars[@"quit armed"] != nil,
                                                             @"Rova quits only after Discard and Quit");
                                                      NSString* rows = fileRows(path, kPeopleRows);
                                                      expect([rows isEqualToString:@"3:NULL:Huế,20:Nam:"],
                                                             [@"quitting wrote no pending edit: "
                                                                 stringByAppendingString:rows]);
                                                      say(@"DONE failures=%d skipped=%d", gFailures, gSkipped);
                                                      exit(gFailures ? 1 : 0);
                                                  }];
    add(@"open sqlite", ^BOOL {
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        expect([[NSFileManager defaultManager] copyItemAtPath:@(getenv("ROVA_UI_SQLITE") ?: "") toPath:path error:nil],
               @"a copy of the SQLite file");
        expect(execSqlite(path, "CREATE VIEW grown AS SELECT id, name FROM people;"
                                "CREATE TABLE tags (label TEXT); INSERT INTO tags VALUES ('t');"
                                "CREATE TABLE pairs (a INTEGER, b TEXT, note TEXT, PRIMARY KEY (a, b));"
                                "INSERT INTO pairs VALUES (1, 'x', 'one'), (1, 'y', 'two');"
                                "CREATE TABLE files (id INTEGER PRIMARY KEY, data BLOB);"
                                "INSERT INTO files VALUES (1, X'00FF');"),
               @"a view and tables without a key, with two key columns and with a blob");
        expect(rova::app().session.open_sqlite(path.fileSystemRepresentation, nullptr), @"the SQLite file opens");
        ((void (*)(id, SEL))objc_msgSend)(NSApp.delegate, sel_registerName("sheetDidOpenDatabase"));
        return YES;
    });
    add(@"catalog", waitCatalog(@"the sidebar reads the objects"));
    add(@"open people", clickNode(tableNamed(@"people"), NO, 2, @"the people row"));
    add(@"people", waitTableTab(@"people", @"id", 3, @"people opens in a table tab"));
    add(@"return", ^BOOL {
        NSMenuItem* apply = [[NSApp.mainMenu itemWithTitle:@"Query"].submenu itemWithTitle:@"Apply Changes"];
        expect([apply.keyEquivalent isEqualToString:@"s"] && apply.keyEquivalentModifierMask == NSEventModifierFlagCommand &&
                   !menuEnabled(@"Query", @"Apply Changes") && !menuEnabled(@"Query", @"Discard Changes"),
               @"Apply Changes is ⌘S, and both commands wait for an edit");
        rova::Session& session = rova::app().session;
        expect(clickCell(0, 2, 1) && !session.sidebar_focused() && session.active_grid().cursor_row() == 0 &&
                   session.active_grid().cursor_col() == 2,
               @"a click on a cell gives the grid the keyboard");
        pressKey('\r', 36, @selector(insertNewline:));
        return YES;
    });
    add(@"field", ^BOOL {
        NSTextField* field = cellField();
        if ((!field || field.hidden || !field.currentEditor) && !ticks(20)) {
            return NO;
        }
        gWait = 0;
        rova::Session& session = rova::app().session;
        rova::RectPt r{};
        const BOOL shown = session.active_grid().cell_rect(0, 2, &r);
        const rova::WorkspaceLayout layout = session.layout();
        expect(shown && field && !field.hidden && field.currentEditor != nil &&
                   [field.stringValue isEqualToString:@"Hà Nội"] &&
                   NSEqualRects(field.frame, NSMakeRect(layout.results.x + r.x, layout.results.y + r.y, r.w, r.h)),
               [NSString stringWithFormat:@"Return opens a field over the cell with its text (%@)", field.stringValue]);
        shoot(mainWindow(), @"40_edit_field");
        NSTextView* editor = (NSTextView*)field.currentEditor;
        [editor selectAll:nil];
        [editor insertText:@"Huế Mới" replacementRange:NSMakeRange(NSNotFound, 0)];
        [editor doCommandBySelector:@selector(insertNewline:)];
        return YES;
    });
    add(@"pending", ^BOOL {
        rova::Session& session = rova::app().session;
        const uint32_t active = session.active();
        expect(cellField().hidden && mainWindow().firstResponder == gridView(),
               @"Return ends the edit and gives the keyboard back to the grid");
        expect(session.pending_edits(active) == 1 && session.cell_edited(active, 0, 2) &&
                   [activeRows() isEqualToString:@"1:Lan:Hà Nội,2:Minh:Đà Nẵng,3:Chi:Huế"],
               @"the edit waits and the rows keep the stored value");
        expect([workspaceStatus() containsString:@"1 change, ⌘S applies"],
               [@"the status counts the change: " stringByAppendingString:workspaceStatus()]);
        expect([fileRows(path, kPeopleRows) isEqualToString:@"1:Lan:Hà Nội,2:Minh:Đà Nẵng,3:Chi:Huế"],
               @"nothing is written yet");
        expect(menuEnabled(@"Query", @"Apply Changes") && menuEnabled(@"Query", @"Discard Changes"),
               @"an edit enables Apply Changes and Discard Changes");
        expect([gridCopy(0) isEqualToString:@"Huế Mới"] && [gridCopy(1) isEqualToString:@"1\tLan\tHuế Mới"] &&
                   [gridCopy(2) isEqualToString:@"INSERT INTO \"people\" (\"id\", \"name\", \"city\") VALUES (1, 'Lan', 'Huế Mới');"],
               [@"the copies take the values shown: " stringByAppendingString:gridCopy(2) ?: @"nil"]);
        shoot(mainWindow(), @"41_edit_pending");
        return YES;
    });
    add(@"esc", ^BOOL {
        rova::Session& session = rova::app().session;
        expect(typeInCell(1, 1, @"Nam", @selector(cancelOperation:)) && cellField().hidden &&
                   session.pending_edits(session.active()) == 1 && !session.cell_edited(session.active(), 1, 1),
               @"Esc closes the field and drops what was typed");
        return YES;
    });
    add(@"type", ^BOOL {
        rova::Session& session = rova::app().session;
        const uint32_t active = session.active();
        expect(clickCell(2, 2, 1), @"a click on a city");
        // Digits, since an input method such as Telex passes them through unchanged.
        [gridView() keyDown:textKey(@"4", 21)];
        NSTextField* field = cellField();
        NSTextView* editor = (NSTextView*)field.currentEditor;
        expect(field && !field.hidden && editor && [field.stringValue isEqualToString:@"4"],
               [NSString stringWithFormat:@"typing on a cell opens the field with the key (%@)", field.stringValue]);
        [editor keyDown:textKey(@"2", 19)];
        expect([field.stringValue isEqualToString:@"42"],
               [NSString stringWithFormat:@"the next key goes after it (%@)", field.stringValue]);
        [editor doCommandBySelector:@selector(cancelOperation:)];
        expect(field.hidden && !session.cell_edited(active, 2, 2) && session.pending_edits(active) == 1,
               @"Esc drops the typed value");
        return YES;
    });
    add(@"tab", ^BOOL {
        rova::Session& session = rova::app().session;
        const uint32_t active = session.active();
        expect(typeInCell(1, 1, @"Nam", @selector(insertTab:)), @"Tab in the field");
        NSTextField* field = cellField();
        expect(session.cell_edited(active, 1, 1) && !field.hidden && field.currentEditor != nil &&
                   [field.stringValue isEqualToString:@"Đà Nẵng"] && session.active_grid().cursor_col() == 2,
               @"Tab keeps the edit and opens the next cell");
        [field.currentEditor doCommandBySelector:@selector(cancelOperation:)];
        expect(session.pending_edits(active) == 2, @"Esc there keeps the edit before it");
        return YES;
    });
    add(@"menu", ^BOOL {
        rova::Session& session = rova::app().session;
        const uint32_t active = session.active();
        NSArray<NSString*>* titles = menuTitles(cellMenu(2, 1));
        expect([titles isEqualToArray:@[ @"Copy", @"Copy Row", @"Copy Row as INSERT", @"", @"Edit Cell",
                                         @"Set to Empty String", @"Set to NULL" ]],
               [@"the menu of a cell offers the edits: " stringByAppendingString:[titles componentsJoinedByString:@", "]]);
        expect(chooseInCellMenu(2, 1, @"Set to NULL"), @"Set to NULL");
        rova::StrView text{};
        bool null = false;
        expect(session.cell_edited(active, 2, 1) && session.cell_text(active, 2, 1, &text, &null) && null,
               @"Set to NULL gives the cell a NULL edit");
        expect(chooseInCellMenu(2, 1, @"Revert Change") && !session.cell_edited(active, 2, 1),
               @"Revert Change drops the edit of the cell");
        expect(chooseInCellMenu(2, 1, @"Set to NULL") && chooseInCellMenu(1, 2, @"Set to Empty String") &&
                   session.cell_text(active, 1, 2, &text, &null) && !null && text.len == 0,
               @"Set to Empty String gives the cell an empty text, not NULL");
        expect(session.pending_edits(active) == 4, @"four edits wait");
        return choose(@"Query", @"Reload Table");
    });
    add(@"reload question", answerDiscard(@"Discard 4 changes to people?", @"Discard and Reload", @"edits.cancel",
                                          @"Reload Table asks before it drops the edits"));
    add(@"reload kept", ^BOOL {
        rova::Session& session = rova::app().session;
        expect(session.pending_edits(session.active()) == 4 && !session.query_running(session.active()),
               @"Cancel keeps the edits and the rows");
        return filterCommand(@"id > 1", @selector(insertNewline:))();
    });
    add(@"filter question", answerDiscard(@"Discard 4 changes to people?", @"Discard and Filter", @"edits.cancel",
                                          @"a filter asks too"));
    add(@"filter kept", ^BOOL {
        rova::Session& session = rova::app().session;
        expect(session.pending_edits(session.active()) == 4 && session.table_filter(session.active()).len == 0 &&
                   filterField().stringValue.length == 0,
               [NSString stringWithFormat:@"Cancel keeps the edits and shows the filter in force (%@)",
                                          filterField().stringValue]);
        [mainWindow() makeFirstResponder:gridView()];
        return clickHeader(1)();
    });
    add(@"sort question", answerDiscard(@"Discard 4 changes to people?", @"Discard and Sort", @"edits.cancel",
                                        @"a header click asks too"));
    add(@"apply", ^BOOL {
        rova::Session& session = rova::app().session;
        expect(session.pending_edits(session.active()) == 4, @"the edits still wait");
        shoot(mainWindow(), @"42_edit_four");
        return choose(@"Query", @"Apply Changes");
    });
    add(@"applied", waitApplied(path, kPeopleRows, @"1:Lan:Huế Mới,2:Nam:,3:NULL:Huế",
                                @"Apply Changes writes every edit and loads the rows again"));
    add(@"applied status", ^BOOL {
        expect([workspaceStatus() containsString:@"3 rows updated"] && ![workspaceStatus() containsString:@"change"],
               [@"the status counts the rows: " stringByAppendingString:workspaceStatus()]);
        expect(typeInCell(0, 1, @"Lan 2", @selector(insertNewline:)), @"an edit of Lan");
        expect(execSqlite(path, "DELETE FROM people WHERE id = 1"), @"another connection deletes that row");
        return choose(@"Query", @"Apply Changes");
    });
    add(@"conflict", waitApplyFailed(@"Nothing applied, row 1 changed or is gone", 1,
                                     @"an edit of a row that is gone fails and keeps the edit"));
    add(@"discard", ^BOOL {
        rova::Session& session = rova::app().session;
        expect([fileRows(path, kPeopleRows) isEqualToString:@"2:Nam:,3:NULL:Huế"], @"the failed apply wrote nothing");
        expect(menuAction(@"Query", @"Discard Changes") && session.pending_edits(session.active()) == 0 &&
                   !session.cell_edited(session.active(), 0, 1),
               @"Discard Changes drops the edit without a question");
        return choose(@"Query", @"Reload Table");
    });
    add(@"reloaded", waitIds(@"2,3", @"Reload Table runs without a question once nothing waits"));
    add(@"key edit", ^BOOL {
        expect(typeInCell(0, 0, @"20", @selector(insertNewline:)), @"an edit of a key");
        return choose(@"Query", @"Apply Changes");
    });
    add(@"key applied", waitApplied(path, kPeopleRows, @"3:NULL:Huế,20:Nam:", @"a key edit finds its row by the old key"));
    add(@"duplicate", ^BOOL {
        expect(typeInCell(0, 0, @"20", @selector(insertNewline:)), @"a key that another row holds");
        return choose(@"Query", @"Apply Changes");
    });
    add(@"duplicate failed", waitApplyFailed(@"Nothing applied, row 1: UNIQUE constraint failed", 1,
                                             @"a duplicate key shows the error of the server"));
    add(@"view", ^BOOL {
        expect(menuAction(@"Query", @"Discard Changes"), @"Discard Changes");
        return clickNode(^uint32_t {
            return findNode(@"grown", rova::SchemaNodeKind::View, rova::kNoNode);
        }, NO, 2, @"the grown row")();
    });
    add(@"grown", waitTableTab(@"grown", @"id", 2, @"a view opens in a table tab"));
    add(@"view refused", ^BOOL {
        expect(clickCell(0, 1, 2), @"a double click on a cell of the view");
        const BOOL hidden = !cellField() || cellField().hidden;
        expect(hidden && [workspaceStatus() containsString:@"A view cannot be edited"] &&
                   ![menuTitles(cellMenu(0, 1)) containsObject:@"Edit Cell"],
               [@"a view takes no edits: " stringByAppendingString:workspaceStatus()]);
        return YES;
    });
    add(@"open tags", clickNode(tableNamed(@"tags"), NO, 2, @"the tags row"));
    add(@"tags", waitTableTab(@"tags", @"label", 1, @"a table without a primary key opens"));
    add(@"tags refused", ^BOOL {
        expect(clickCell(0, 0, 1), @"a click on a cell of tags");
        [gridView() doCommandBySelector:@selector(insertNewline:)];
        expect((!cellField() || cellField().hidden) && [workspaceStatus() containsString:@"no primary key"],
               [@"a table without a primary key takes no edits: " stringByAppendingString:workspaceStatus()]);
        rova::Session& session = rova::app().session;
        [gridView() keyDown:textKey(@"7", 26)];
        expect(session.prompt_active() && (!cellField() || cellField().hidden),
               @"a digit typed there opens Go to Row instead of an edit");
        [gridView() doCommandBySelector:@selector(cancelOperation:)];
        expect(!session.prompt_active(), @"Esc closes Go to Row");
        return YES;
    });
    add(@"open files", clickNode(tableNamed(@"files"), NO, 2, @"the files row"));
    add(@"files", waitTableTab(@"files", @"id", 1, @"a table with a blob opens"));
    add(@"blob refused", ^BOOL {
        rova::Session& session = rova::app().session;
        const uint32_t active = session.active();
        expect(!session.can_edit_cell(active, 0, 1) && session.can_edit_cell(active, 0, 0) &&
                   [@(session.edit_refusal(active, 0, 1) ?: "") containsString:@"blob"],
               @"a blob cell takes no edit, the other cells of its row do");
        return YES;
    });
    add(@"open pairs", clickNode(tableNamed(@"pairs"), NO, 2, @"the pairs row"));
    add(@"pairs", waitTableTab(@"pairs", @"a", 2, @"a table with two key columns opens"));
    add(@"pairs edit", ^BOOL {
        expect(typeInCell(1, 2, @"deux", @selector(insertNewline:)), @"an edit of a row with two key columns");
        return choose(@"Query", @"Apply Changes");
    });
    add(@"pairs applied", waitApplied(path, @"SELECT * FROM pairs ORDER BY a, b", @"1:x:one,1:y:deux",
                                      @"both key columns pick the row"));
    add(@"close", ^BOOL {
        expect(typeInCell(0, 2, @"uno", @selector(insertNewline:)), @"an edit before closing");
        return choose(@"File", @"Close Tab");
    });
    add(@"close question", answerDiscard(@"Discard 1 change to pairs?", @"Discard and Close", @"edits.discard",
                                         @"Close Tab asks before it drops the edit"));
    add(@"closed", ^BOOL {
        rova::Session& session = rova::app().session;
        BOOL open = NO;
        for (uint32_t i = rova::kFirstQueryTab; i < rova::kTabCount; i++) {
            open = open || (session.is_table_tab(i) && [tabLabel(i) isEqualToString:@"pairs"]);
        }
        if (open && !ticks(40)) {
            return NO;
        }
        gWait = 0;
        expect(!open && [fileRows(path, @"SELECT * FROM pairs ORDER BY a, b") isEqualToString:@"1:x:one,1:y:deux"],
               @"Discard and Close closes the tab and writes nothing");
        return clickNode(tableNamed(@"people"), NO, 2, @"the people row")();
    });
    add(@"people again", ^BOOL {
        rova::Session& session = rova::app().session;
        if (![tabLabel(session.active()) isEqualToString:@"people"] && !ticks(20)) {
            return NO;
        }
        gWait = 0;
        expect(typeInCell(0, 1, @"Bao", @selector(insertNewline:)) && session.pending_edits(session.active()) == 1,
               @"an edit before closing the window");
        expect(holdWriteLock(path), @"another connection takes the write lock");
        return choose(@"Query", @"Apply Changes");
    });
    add(@"apply waits", ^BOOL {
        rova::Session& session = rova::app().session;
        session.refresh();
        const BOOL waiting = session.applying_edits(session.active()) && session.query_running(session.active());
        if (!waiting && !ticks(20)) {
            return NO;
        }
        gWait = 0;
        expect(waiting, @"the apply waits for the lock");
        quitFromMenu();
        return YES;
    });
    add(@"applying question", answerQuit(@"A table tab is still applying its changes",
                                         @"Quit once they are written, or stop them with Stop Query (⌘.) in their tab.",
                                         @[], @"OK", @"quitting while an apply runs refuses"));
    add(@"stop apply", ^BOOL {
        rova::Session& session = rova::app().session;
        expect(mainWindow().isVisible && session.applying_edits(session.active()), @"OK keeps Rova and the apply");
        return choose(@"Query", @"Stop Query");
    });
    add(@"apply stopped", ^BOOL {
        rova::Session& session = rova::app().session;
        session.refresh();
        const uint32_t active = session.active();
        const BOOL stopped = !session.applying_edits(active) && !session.query_running(active);
        if (!stopped && !ticks(40)) {
            return NO;
        }
        gWait = 0;
        releaseWriteLock();
        expect(stopped && [workspaceStatus() containsString:@"Stopped, no change was applied"] &&
                   session.pending_edits(active) == 1,
               [NSString stringWithFormat:@"Stop Query ends the wait and keeps the edit (%@)", workspaceStatus()]);
        later(^{
            [mainWindow() performClose:nil];
        });
        return YES;
    });
    add(@"window question", answerQuit(@"A table tab has changes that were not applied",
                                       @"Quitting discards them. Apply Changes (⌘S) writes them to the database.",
                                       @[ @"Discard and Quit", @"Cancel" ], @"Cancel",
                                       @"closing the window asks about the edits"));
    add(@"window kept", ^BOOL {
        rova::Session& session = rova::app().session;
        expect(mainWindow().isVisible && session.tabs_with_pending_edits() == 1, @"Cancel keeps the window and the edit");
        quitFromMenu();
        return YES;
    });
    add(@"quit question", answerQuit(@"A table tab has changes that were not applied",
                                     @"Quitting discards them. Apply Changes (⌘S) writes them to the database.",
                                     @[ @"Discard and Quit", @"Cancel" ], @"Discard and Quit",
                                     @"quitting asks the same question"));
    add(@"quitting", ^BOOL {
        return NO;
    });
}

// Waits about 1 s for a tick to hide the name field of a designer that became a table tab; without ticks (a window
// behind another app) it syncs the view as the tick would.
static Step waitDesignerGone(NSString* what) {
    return ^BOOL {
        if (!designNameField().hidden && !ticks(20)) {
            return NO;
        }
        gWait = 0;
        if (!designNameField().hidden) {
            say(@"no tick hid the name field, so the harness syncs the view");
            ((void (*)(id, SEL))objc_msgSend)(gridView(), sel_registerName("syncWorkspace"));
        }
        NSView* preview = find(mainWindow().contentView, @"design.preview");
        expect(designNameField().hidden && preview.enclosingScrollView.hidden && filterField() && !filterField().hidden,
               what);
        return YES;
    };
}

static NSString* const kItemSql = @"CREATE TABLE \"item\" (\n"
                                  @"  \"id\" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,\n"
                                  @"  \"title\" TEXT NOT NULL DEFAULT 'untitled',\n"
                                  @"  \"note\" TEXT\n"
                                  @")";
static NSString* const kItemRows = @"id:INTEGER:✓::1:✓,title:TEXT:✓:'untitled'::,note:TEXT::::";

// The table designer on a new SQLite file: New Table… in the sidebar and File menus, the name field and the preview,
// cells, switches and column commands, refusals, the close and quit questions, Discard Changes, and Apply Changes
// failing, stopped and creating the table, which turns the tab into the table's tab.
static void addDesign(void) {
    NSString* path = [gDir stringByAppendingPathComponent:@"design.db"];
    NSString* itemSql = @"SELECT sql FROM sqlite_master WHERE name = 'item'";
    add(@"open sqlite", ^BOOL {
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        sqlite3* db = nullptr;
        const BOOL created =
            sqlite3_open_v2(path.fileSystemRepresentation, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nullptr) ==
                SQLITE_OK &&
            sqlite3_exec(db, "CREATE TABLE existing (id INTEGER PRIMARY KEY, name TEXT)", nullptr, nullptr, nullptr) ==
                SQLITE_OK;
        if (!created) {
            say(@"sqlite: %s", sqlite3_errmsg(db));
        }
        sqlite3_close(db);
        expect(created, @"a SQLite file with one table");
        expect(rova::app().session.open_sqlite(path.fileSystemRepresentation, nullptr), @"the SQLite file opens");
        ((void (*)(id, SEL))objc_msgSend)(NSApp.delegate, sel_registerName("sheetDidOpenDatabase"));
        return YES;
    });
    add(@"catalog", waitCatalog(@"the sidebar reads the objects"));
    add(@"select existing", clickNode(tableNamed(@"existing"), NO, 1, @"the existing row"));
    add(@"sidebar menu", ^BOOL {
        NSPoint point;
        expect(nodePoint(tableNamed(@"existing")(), NO, &point), @"the existing row is on screen");
        NSMenu* menu = [gridView() menuForEvent:mouseAt(NSEventTypeRightMouseDown, point, 1)];
        NSArray<NSString*>* titles = menuTitles(menu);
        expect([titles isEqualToArray:@[ @"Open", @"Copy Name", @"New Table…", @"Show ER Diagram", @"", @"Refresh Objects" ]],
               [@"the sidebar menu offers New Table…: " stringByAppendingString:[titles componentsJoinedByString:@", "]]);
        NSMenuItem* item = [menu itemWithTitle:@"New Table…"];
        expect(item && [NSApp sendAction:item.action to:item.target from:item], @"New Table… in the sidebar menu");
        return YES;
    });
    add(@"designer", ^BOOL {
        rova::Session& session = rova::app().session;
        const uint32_t active = session.active();
        NSTextField* field = designNameField();
        expect(session.is_designer_tab(active) && [tabLabel(active) isEqualToString:@"new table design"],
               [NSString stringWithFormat:@"New Table… opens a designer tab (%@)", tabLabel(active)]);
        expect(field && !field.hidden && field.currentEditor != nil && mainWindow().firstResponder == field.currentEditor &&
                   !session.sidebar_focused(),
               @"its name field takes the keyboard");
        expect((!queryEditor() || queryEditor().enclosingScrollView.hidden) && (!filterField() || filterField().hidden),
               @"a designer tab has no SQL editor and no filter field");
        expect([activeRows() isEqualToString:@"id:INTEGER:✓::1:"] && session.active_tab().store.column_count() == 6 &&
                   [activeColumn(rova::kDesignAutoIncrement) isEqualToString:@"Auto Increment"],
               [@"it starts with an id key column and no comments on SQLite: " stringByAppendingString:activeRows()]);
        expect([designPreview() isEqualToString:@"-- Name the table\n"] &&
                   [workspaceStatus() containsString:@"Name the table"],
               [NSString stringWithFormat:@"the preview and the status say what is missing (%@)", workspaceStatus()]);
        expect(!menuEnabled(@"Query", @"Apply Changes") && !menuEnabled(@"Query", @"Discard Changes") &&
                   !menuEnabled(@"Query", @"Begin Transaction") && !menuEnabled(@"Query", @"Reload Table") &&
                   menuEnabled(@"Query", @"Add Column") && menuEnabled(@"File", @"Close Tab"),
               @"Apply Changes waits for a name and Discard Changes for a change, with no transaction or reload");
        shoot(mainWindow(), @"50_design_new");
        expect(typeDesignName(@"item"), @"a name typed into the field");
        return YES;
    });
    add(@"named", ^BOOL {
        rova::Session& session = rova::app().session;
        const uint32_t active = session.active();
        expect([tabLabel(active) isEqualToString:@"item design"] &&
                   [designPreview() isEqualToString:@"CREATE TABLE \"item\" (\n  \"id\" INTEGER NOT NULL,\n"
                                                    @"  PRIMARY KEY (\"id\")\n);\n"],
               [NSString stringWithFormat:@"the name labels the tab and the preview shows the statement (%@)",
                                          designPreview()]);
        expect([workspaceStatus() containsString:@"1 column · ⌘S creates the table"] &&
                   menuEnabled(@"Query", @"Apply Changes") && menuEnabled(@"Query", @"Discard Changes"),
               [@"a named design can be applied: " stringByAppendingString:workspaceStatus()]);
        [designNameField().currentEditor doCommandBySelector:@selector(insertNewline:)];
        expect(mainWindow().firstResponder == gridView() && !session.sidebar_focused(),
               @"Return in the name field gives the grid the keyboard");
        return choose(@"Query", @"Add Column");
    });
    add(@"column", ^BOOL {
        rova::GridView& grid = rova::app().session.active_grid();
        NSTextField* field = cellField();
        expect(field && !field.hidden && field.currentEditor != nil && grid.cursor_row() == 1 &&
                   grid.cursor_col() == rova::kDesignName && [activeRows() isEqualToString:@"id:INTEGER:✓::1:,:TEXT::::"],
               [NSString stringWithFormat:@"Add Column adds a TEXT column and opens its name (%@)", activeRows()]);
        expect(typeInOpenCell(@"title", @selector(insertTab:)) && [cellField().stringValue isEqualToString:@"TEXT"] &&
                   grid.cursor_col() == rova::kDesignType,
               @"Tab keeps the name and opens the type");
        expect(typeInOpenCell(nil, @selector(insertTab:)) && cellField().stringValue.length == 0 &&
                   grid.cursor_col() == rova::kDesignDefault,
               @"Tab passes over Not Null to the default");
        expect(typeInOpenCell(@"'untitled'", @selector(insertNewline:)) && cellField().hidden &&
                   [activeRows() isEqualToString:@"id:INTEGER:✓::1:,title:TEXT::'untitled'::"],
               [@"Return keeps the default: " stringByAppendingString:activeRows()]);
        return YES;
    });
    add(@"switches", ^BOOL {
        rova::Session& session = rova::app().session;
        NSString* on = @"id:INTEGER:✓::1:,title:TEXT:✓:'untitled'::";
        session.active_grid().set_cursor(1, rova::kDesignNotNull);
        [gridView() keyDown:textKey(@" ", 49)];
        expect((!cellField() || cellField().hidden) && [activeRows() isEqualToString:on],
               [@"Space switches Not Null on: " stringByAppendingString:activeRows()]);
        [gridView() keyDown:textKey(@"x", 7)];
        expect((!cellField() || cellField().hidden) && [activeRows() isEqualToString:on],
               @"another key on a switch opens no field");
        NSMenu* menu = cellMenu(1, rova::kDesignName);
        NSArray<NSString*>* titles = menuTitles(menu);
        expect([titles isEqualToArray:@[ @"Edit Cell", @"Not Null", @"Key", @"Auto Increment", @"", @"Add Column",
                                         @"Insert Column", @"Delete Column", @"Move Column Up", @"Move Column Down", @"",
                                         @"Copy" ]],
               [@"the menu of a column offers its switches and the column commands: "
                   stringByAppendingString:[titles componentsJoinedByString:@", "]]);
        expect([menu itemWithTitle:@"Not Null"].state == NSControlStateValueOn &&
                   [menu itemWithTitle:@"Key"].state == NSControlStateValueOff,
               @"the switches show their state");
        expect(chooseInCellMenu(1, rova::kDesignName, @"Insert Column"), @"Insert Column");
        return YES;
    });
    add(@"insert", ^BOOL {
        rova::Session& session = rova::app().session;
        expect(session.active_grid().cursor_row() == 1 && typeInOpenCell(@"note", @selector(insertNewline:)) &&
                   [activeRows() isEqualToString:@"id:INTEGER:✓::1:,note:TEXT::::,title:TEXT:✓:'untitled'::"],
               [@"Insert Column adds a column at the cursor: " stringByAppendingString:activeRows()]);
        expect(menuAction(@"Query", @"Move Column Down") && session.active_grid().cursor_row() == 2 &&
                   [activeRows() isEqualToString:@"id:INTEGER:✓::1:,title:TEXT:✓:'untitled'::,note:TEXT::::"],
               [@"Move Column Down moves it and the cursor: " stringByAppendingString:activeRows()]);
        expect(!menuEnabled(@"Query", @"Move Column Down") && menuEnabled(@"Query", @"Move Column Up"),
               @"the last column only moves up");
        return YES;
    });
    add(@"refusals", ^BOOL {
        expect(typeInCell(2, rova::kDesignType, @"TEXT; DROP TABLE existing", @selector(insertNewline:)) &&
                   [workspaceStatus() containsString:@"Column note has a type with a semicolon"] &&
                   [designPreview() isEqualToString:@"-- Column note has a type with a semicolon\n"] &&
                   !menuEnabled(@"Query", @"Apply Changes"),
               [@"a type with a semicolon is refused before anything runs: " stringByAppendingString:workspaceStatus()]);
        expect(typeInCell(2, rova::kDesignType, @"TEXT", @selector(insertNewline:)) &&
                   typeInCell(2, rova::kDesignName, @"Title", @selector(insertNewline:)) &&
                   [workspaceStatus() containsString:@"Column Title appears twice"],
               [@"SQLite column names are compared ignoring case: " stringByAppendingString:workspaceStatus()]);
        expect(typeInCell(2, rova::kDesignName, @"note", @selector(insertNewline:)) &&
                   menuEnabled(@"Query", @"Apply Changes"),
               @"fixing both makes the design ready again");
        return YES;
    });
    add(@"key", ^BOOL {
        expect(chooseInCellMenu(1, rova::kDesignName, @"Key") &&
                   [activeRows() isEqualToString:@"id:INTEGER:✓::1:,title:TEXT:✓:'untitled':2:,note:TEXT::::"] &&
                   [designPreview() containsString:@"  PRIMARY KEY (\"id\", \"title\")\n"],
               [@"Key adds the column to the key: " stringByAppendingString:activeRows()]);
        expect(chooseInCellMenu(1, rova::kDesignName, @"Key") &&
                   [activeRows() isEqualToString:@"id:INTEGER:✓::1:,title:TEXT:✓:'untitled'::,note:TEXT::::"],
               @"Key again takes it out");
        rova::app().session.active_grid().set_cursor(0, rova::kDesignAutoIncrement);
        [gridView() doCommandBySelector:@selector(insertNewline:)];
        expect([activeRows() isEqualToString:kItemRows] &&
                   [designPreview() isEqualToString:[kItemSql stringByAppendingString:@";\n"]],
               [NSString stringWithFormat:@"Return switches Auto Increment, which SQLite writes on the key column (%@)",
                                          designPreview()]);
        return YES;
    });
    add(@"delete", ^BOOL {
        rova::Session& session = rova::app().session;
        expect(menuAction(@"Query", @"Add Column") && typeInOpenCell(nil, @selector(cancelOperation:)) &&
                   [workspaceStatus() containsString:@"Column 4 has no name"],
               [@"a column without a name is refused: " stringByAppendingString:workspaceStatus()]);
        expect(menuAction(@"Query", @"Delete Column") && [activeRows() isEqualToString:kItemRows] &&
                   session.active_grid().cursor_row() == 2 &&
                   [designPreview() isEqualToString:[kItemSql stringByAppendingString:@";\n"]],
               @"Delete Column removes it");
        return choose(@"File", @"Close Tab");
    });
    add(@"close question", answerDiscard(@"Discard the design of item?", @"Discard and Close", @"edits.cancel",
                                         @"Close Tab asks before it drops the design"));
    add(@"duplicate", ^BOOL {
        rova::Session& session = rova::app().session;
        expect(session.is_designer_tab(session.active()) && session.pending_edits(session.active()) == 1,
               @"Cancel keeps the tab and its design");
        expect(typeDesignName(@"existing"), @"the name of a table that exists");
        return choose(@"Query", @"Apply Changes");
    });
    add(@"duplicate failed", waitApplyFailed(@"Nothing changed: table \"existing\" already exists", 1,
                                             @"a table that exists fails, and the design waits"));
    add(@"lock", ^BOOL {
        rova::Session& session = rova::app().session;
        expect(session.is_designer_tab(session.active()) && typeDesignName(@"item") &&
                   ![workspaceStatus() containsString:@"already exists"] &&
                   [workspaceStatus() containsString:@"3 columns"],
               [@"a change clears the error: " stringByAppendingString:workspaceStatus()]);
        [designNameField().currentEditor doCommandBySelector:@selector(cancelOperation:)];
        expect(holdWriteLock(path), @"another connection takes the write lock");
        return choose(@"Query", @"Apply Changes");
    });
    add(@"apply waits", ^BOOL {
        rova::Session& session = rova::app().session;
        session.refresh();
        const uint32_t active = session.active();
        const BOOL waiting = session.applying_edits(active) && session.query_running(active);
        if (!waiting && !ticks(20)) {
            return NO;
        }
        gWait = 0;
        expect(waiting && [workspaceStatus() containsString:@"creating the table…"],
               [NSString stringWithFormat:@"the apply waits for the lock (%@)", workspaceStatus()]);
        expect(!session.toggle_design_cell(active, 2, rova::kDesignNotNull) && !session.set_design_name(active, rova::StrView{"x", 1}) &&
                   !menuEnabled(@"Query", @"Add Column") && !menuEnabled(@"Query", @"Apply Changes") &&
                   [activeRows() isEqualToString:kItemRows],
               @"the design takes no change while the table is created");
        quitFromMenu();
        return YES;
    });
    add(@"applying question", answerQuit(@"A tab is still applying its changes",
                                         @"Quit once they are written, or stop them with Stop Query (⌘.) in their tab.",
                                         @[], @"OK", @"quitting while the table is created refuses"));
    add(@"stop", ^BOOL {
        rova::Session& session = rova::app().session;
        expect(mainWindow().isVisible && session.applying_edits(session.active()), @"OK keeps Rova and the apply");
        return choose(@"Query", @"Stop Query");
    });
    add(@"stopped", ^BOOL {
        rova::Session& session = rova::app().session;
        session.refresh();
        const uint32_t active = session.active();
        const BOOL stopped = !session.applying_edits(active) && !session.query_running(active);
        if (!stopped && !ticks(40)) {
            return NO;
        }
        gWait = 0;
        releaseWriteLock();
        expect(stopped && session.is_designer_tab(active) && session.pending_edits(active) == 1 &&
                   [workspaceStatus() containsString:@"Stopped, nothing changed"] &&
                   [fileRows(path, itemSql) isEqualToString:@""],
               [NSString stringWithFormat:@"Stop Query ends the wait, creates nothing and keeps the design (%@)",
                                          workspaceStatus()]);
        shoot(mainWindow(), @"51_design_ready");
        return choose(@"Query", @"Apply Changes");
    });
    add(@"created", waitTableTab(@"item", @"id", 0, @"Apply Changes creates the table and the tab shows its rows"));
    add(@"table tab", waitDesignerGone(@"the designer's name field and preview give way to the filter field"));
    add(@"created status", ^BOOL {
        rova::Session& session = rova::app().session;
        const uint32_t active = session.active();
        expect(session.is_table_tab(active) && !session.is_designer_tab(active) &&
                   [workspaceStatus() containsString:@"table created"] && !menuEnabled(@"Query", @"Apply Changes"),
               [@"the designer became the table tab: " stringByAppendingString:workspaceStatus()]);
        NSString* status = workspaceStatus();
        const NSRange unit = [status rangeOfString:@" s · table created"];
        const NSRange dot = unit.location == NSNotFound
                                ? unit
                                : [status rangeOfString:@" · " options:NSBackwardsSearch
                                                  range:NSMakeRange(0, unit.location)];
        const double seconds =
            dot.location == NSNotFound
                ? -1
                : [status substringWithRange:NSMakeRange(NSMaxRange(dot), unit.location - NSMaxRange(dot))].doubleValue;
        expect(seconds >= 0 && seconds < 60,
               [@"the reload the create started shows a sane time: " stringByAppendingString:status]);
        expect([fileRows(path, itemSql) isEqualToString:kItemSql],
               [@"the file holds the table as the preview showed it: " stringByAppendingString:fileRows(path, itemSql)]);
        return YES;
    });
    add(@"sidebar", waitSidebar(nil, @"item", @"the sidebar reads the objects again and selects the new table"));
    add(@"reload", ^BOOL {
        shoot(mainWindow(), @"52_design_created");
        expect(execSqlite(path, "INSERT INTO item (title) VALUES ('first')"), @"another connection adds a row");
        return choose(@"Query", @"Reload Table");
    });
    add(@"reloaded", waitIds(@"1", @"Reload Table shows the row"));
    add(@"reloaded status", ^BOOL {
        rova::Session& session = rova::app().session;
        expect(![workspaceStatus() containsString:@"table created"] && [activeRows() isEqualToString:@"1:first:NULL"] &&
                   session.can_edit_cell(session.active(), 0, 1),
               [@"the next run drops the note, and the key makes the rows editable: "
                   stringByAppendingString:workspaceStatus()]);
        return choose(@"File", @"New Table…");
    });
    add(@"second designer", ^BOOL {
        rova::Session& session = rova::app().session;
        const uint32_t active = session.active();
        expect(session.is_designer_tab(active) && [tabLabel(active) isEqualToString:@"new table design"] &&
                   designNameField().stringValue.length == 0 && designNameField().currentEditor != nil,
               @"File > New Table… opens another designer with an empty name");
        expect(typeDesignName(@"draft") && menuAction(@"Query", @"Add Column") &&
                   typeInOpenCell(@"body", @selector(insertNewline:)) && [tabLabel(active) isEqualToString:@"draft design"] &&
                   session.pending_edits(active) == 1,
               @"a second design");
        expect(menuAction(@"Query", @"Discard Changes") && [tabLabel(active) isEqualToString:@"new table design"] &&
                   designNameField().stringValue.length == 0 && [activeRows() isEqualToString:@"id:INTEGER:✓::1:"] &&
                   [designPreview() isEqualToString:@"-- Name the table\n"] && session.pending_edits(active) == 0 &&
                   !menuEnabled(@"Query", @"Discard Changes"),
               [NSString stringWithFormat:@"Discard Changes starts the design again (%@, %@)",
                                          designNameField().stringValue, activeRows()]);
        expect(typeDesignName(@"later"), @"a name to quit with");
        quitFromMenu();
        return YES;
    });
    add(@"quit question", answerQuit(@"A tab has changes that were not applied",
                                     @"Quitting discards them. Apply Changes (⌘S) writes them to the database.",
                                     @[ @"Discard and Quit", @"Cancel" ], @"Cancel", @"quitting asks about the design"));
    add(@"close design", ^BOOL {
        rova::Session& session = rova::app().session;
        expect(mainWindow().isVisible && session.tabs_with_pending_edits() == 1, @"Cancel keeps Rova and the design");
        return choose(@"File", @"Close Tab");
    });
    add(@"close design question", answerDiscard(@"Discard the design of later?", @"Discard and Close", @"edits.discard",
                                                @"Close Tab asks about the design"));
    add(@"closed", ^BOOL {
        rova::Session& session = rova::app().session;
        BOOL open = NO;
        for (uint32_t i = rova::kFirstQueryTab; i < rova::kTabCount; i++) {
            open = open || session.is_designer_tab(i);
        }
        if (open && !ticks(40)) {
            return NO;
        }
        gWait = 0;
        expect(!open, @"Discard and Close closes the designer");
        return choose(@"File", @"New Table…");
    });
    add(@"unchanged", ^BOOL {
        expect(rova::app().session.is_designer_tab(rova::app().session.active()), @"one more designer");
        return choose(@"File", @"Close Tab");
    });
    add(@"unchanged closed", ^BOOL {
        rova::Session& session = rova::app().session;
        BOOL open = NO;
        for (uint32_t i = rova::kFirstQueryTab; i < rova::kTabCount; i++) {
            open = open || session.is_designer_tab(i);
        }
        if (open && !ticks(20)) {
            return NO;
        }
        gWait = 0;
        expect(!open && !sheetNamed(@"edits.alert"), @"a designer without changes closes without a question");
        return YES;
    });
}

// Removes what failed runs left under the scratch service; it fails instead of showing a Keychain prompt.
static void purgeKeychain(void) {
    NSString* service = @(getenv("ROVA_KEYCHAIN_SERVICE"));
    NSDictionary* query = @{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
                            (__bridge id)kSecAttrService: service,
                            (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitAll,
                            (__bridge id)kSecReturnAttributes: @YES};
    CFTypeRef found = NULL;
    NSArray* items = SecItemCopyMatching((__bridge CFDictionaryRef)query, &found) == errSecSuccess
                         ? (__bridge_transfer NSArray*)found
                         : @[];
    for (NSDictionary* item in items) {
        if (!item[(__bridge id)kSecAttrAccount]) {
            continue;
        }
        say(@"leftover Keychain item %@ (%@)", item[(__bridge id)kSecAttrAccount], item[(__bridge id)kSecAttrLabel]);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        NSDictionary* remove = @{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
                                 (__bridge id)kSecAttrService: service,
                                 (__bridge id)kSecAttrAccount: item[(__bridge id)kSecAttrAccount],
                                 (__bridge id)kSecUseAuthenticationUI: (__bridge id)kSecUseAuthenticationUIFail};
#pragma clang diagnostic pop
        OSStatus status = SecItemDelete((__bridge CFDictionaryRef)remove);
        expect(status == errSecSuccess, [NSString stringWithFormat:@"leftover removed (status %d)", (int)status]);
    }
    say(@"DONE failures=%d skipped=%d", gFailures, gSkipped);
    exit(gFailures ? 1 : 0);
}

static BOOL buildScenario(NSString* which) {
    say(@"scenario %@", which);
    if ([which isEqualToString:@"purge"]) {
        purgeKeychain();
    }
    add(@"launch", ^BOOL {
        return mainWindow().isVisible;
    });
    add(@"activate", ^BOOL {
        if (NSApp.isActive) {
            say(@"app is active");
            gWait = 0;
            return YES;
        }
        if (gWait == 0) {
            [NSApp activate];
        } else if (gWait == 20) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            [NSApp activateIgnoringOtherApps:YES];
#pragma clang diagnostic pop
        }
        if (++gWait < 40) {
            return NO;
        }
        gWait = 0;
        say(@"app could not activate, so key equivalent checks are skipped");
        return YES;
    });
    if ([which isEqualToString:@"create"]) {
        Server* pg = serverFromEnv("ROVA_TEST_PG_CONNINFO", NO);
        Server* my = serverFromEnv("ROVA_TEST_MYSQL_URL", YES);
        if (!pg || !my) {
            say(@"create needs ROVA_TEST_PG_CONNINFO and ROVA_TEST_MYSQL_URL");
            return NO;
        }
        addCreate(pg, my);
        addCleanup();
    } else if ([which isEqualToString:@"stale"]) {
        Server* pg = serverFromEnv("ROVA_TEST_PG_CONNINFO", NO);
        if (!pg) {
            say(@"stale needs ROVA_TEST_PG_CONNINFO");
            return NO;
        }
        addStale(pg);
    } else if ([which isEqualToString:@"unreadable"]) {
        addUnreadable();
    } else if ([which isEqualToString:@"badport"]) {
        addBadPort();
    } else if ([which isEqualToString:@"removefail"]) {
        addRemoveFail();
    } else if ([which isEqualToString:@"summary"]) {
        addSummary();
    } else if ([which isEqualToString:@"query"]) {
        addQuery();
    } else if ([which isEqualToString:@"quit"]) {
        addQuit();
    } else if ([which isEqualToString:@"browse"]) {
        addBrowse();
    } else if ([which isEqualToString:@"table"]) {
        addTable();
    } else if ([which isEqualToString:@"edit"]) {
        addEdit();
    } else if ([which isEqualToString:@"diagram"]) {
        addDiagram();
    } else if ([which isEqualToString:@"design"]) {
        addDesign();
    } else if ([which isEqualToString:@"cleanup"]) {
        addCleanup();
    } else {
        say(@"unknown scenario %@", which);
        return NO;
    }
    return YES;
}

__attribute__((constructor)) static void harnessInit(void) {
    const char* dir = getenv("ROVA_UI_DIR");
    if (!dir) {
        return;
    }
    gDir = @(dir);
    // Scenarios delete every saved connection, so they never run against the real list or Keychain items.
    NSString* store = @(getenv("ROVA_CONNECTIONS_FILE") ?: "").stringByResolvingSymlinksInPath;
    NSString* realStore = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Rova/Connections.plist"]
                              .stringByResolvingSymlinksInPath;
    const char* service = getenv("ROVA_KEYCHAIN_SERVICE");
    if (!store.length || [store isEqualToString:realStore] || !service || !*service || !strcmp(service, "dev.rova.Rova")) {
        say(@"refusing to run without a scratch ROVA_CONNECTIONS_FILE and ROVA_KEYCHAIN_SERVICE");
        exit(2);
    }
    gSteps = [NSMutableArray array];
    gNames = [NSMutableArray array];
    gVars = [NSMutableDictionary dictionary];
    NSString* scenario = @(getenv("ROVA_UI_SCENARIO") ?: "");
    [[NSNotificationCenter defaultCenter] addObserverForName:NSApplicationDidFinishLaunchingNotification object:nil
                                                       queue:nil
                                                  usingBlock:^(NSNotification*) {
                                                      if (!buildScenario(scenario)) {
                                                          exit(2);
                                                      }
                                                      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC),
                                                                     dispatch_get_main_queue(), ^{
                                                                         pump();
                                                                     });
                                                  }];
}
