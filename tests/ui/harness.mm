// Drives Rova's connection and Run SQL sheets and the query tabs from inside the app, so it needs no Accessibility permission.
// scripts/ui_harness.sh injects it with DYLD_INSERT_LIBRARIES; its usage text lists the scenarios and variables.
#import <Cocoa/Cocoa.h>
#import <Security/Security.h>
#import <objc/message.h>
#include <netinet/in.h>
#include <sqlite3.h>
#include <sys/socket.h>
#include <sys/stat.h>

#include "app_state.hpp"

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
        for (NSString* title in @[ @"Commit and Quit", @"Roll Back and Quit", @"Cancel" ]) {
            ok = ok && (buttonTitled(alert.contentView, title) != nil) == [buttons containsObject:title];
        }
        expect(ok, what);
        if ([answer isEqualToString:@"Commit and Quit"]) {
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
