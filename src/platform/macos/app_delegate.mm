#import "app_delegate.hpp"

#import "connections.hpp"
#import "export_sheet.hpp"

#include "app_state.hpp"
#include "grid_host_view.hpp"
#include "render/hud.hpp"

#include <cstdio>
#include <cstdlib>
#include <cstring>

using namespace rova;

namespace {

constexpr NSInteger kTagBenchmark = 1;
constexpr NSInteger kTagDatabase = 2;
constexpr NSInteger kTagNext = 3;
constexpr NSInteger kTagPrevious = 4;
constexpr NSInteger kTagRun = 5;
constexpr NSInteger kTagGoToRow = 6;
constexpr NSInteger kTagCloseDatabase = 7;
constexpr NSInteger kTagNewConnection = 8;
constexpr NSInteger kTagManageConnections = 9;
constexpr NSInteger kTagConnectTo = 10;
constexpr NSInteger kTagSavedConnection = 11;
constexpr NSInteger kTagRunSql = 12;
constexpr NSInteger kTagOpenSqlite = 13;
constexpr NSInteger kTagNewQuery = 14;
constexpr NSInteger kTagStop = 15;
constexpr NSInteger kTagClose = 16;
constexpr NSInteger kTagNextTab = 17;
constexpr NSInteger kTagPreviousTab = 18;
constexpr NSInteger kTagBegin = 19;
constexpr NSInteger kTagCommit = 20;
constexpr NSInteger kTagRollback = 21;
constexpr NSInteger kTagToggleSidebar = 22;
constexpr NSInteger kTagRefreshObjects = 23;
constexpr NSInteger kTagFilterObjects = 24;
constexpr NSInteger kTagApplyChanges = 25;
constexpr NSInteger kTagDiscardChanges = 26;
constexpr NSInteger kTagShowDiagram = 27;
constexpr NSInteger kTagExportDiagram = 28;
constexpr NSInteger kTagNewTable = 29;
constexpr NSInteger kTagDesignColumn = 30;

NSMenuItem* add_item(NSMenu* menu, NSString* title, SEL action, NSString* key, NSEventModifierFlags mask = NSEventModifierFlagCommand,
                     id target = nil, NSInteger tag = 0) {
    NSMenuItem* item = [menu addItemWithTitle:title action:action keyEquivalent:key];
    item.keyEquivalentModifierMask = mask;
    item.target = target;
    item.tag = tag;
    return item;
}

NSMenuItem* add_submenu(NSMenu* bar, NSString* title, NSMenu* submenu) {
    NSMenuItem* item = [bar addItemWithTitle:title action:nil keyEquivalent:@""];
    item.submenu = submenu;
    return item;
}

}  // namespace

@implementation RovaAppDelegate {
    NSWindow* _window;
    RovaGridView* _view;
    NSString* _pendingPath;
    RovaConnectionsSheet* _connections;
    RovaSqlSheet* _sqlSheet;
    RovaExportSheet* _exportSheet;
    bool _launched;
    NSTimer* _quitCommit;
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication*)sender { return YES; }

- (void)applicationWillFinishLaunching:(NSNotification*)note {
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    NSApp.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    [self buildMenus];
}

- (void)application:(NSApplication*)application openURLs:(NSArray<NSURL*>*)urls {
    NSURL* url = urls.firstObject;
    if (!url.isFileURL) {
        return;
    }
    if (!_launched) {
        _pendingPath = url.path;
        return;
    }
    [self openDatabaseAtPath:url.path.fileSystemRepresentation table:nullptr];
}

- (void)applicationDidFinishLaunching:(NSNotification*)note {
    App& a = app();
    Options& options = a.options;

    if (!metal_context_init(a.metal)) {
        exit(1);
    }
    a.session.init_benchmark();

    NSRect content = NSMakeRect(0, 0, 1280, 800);
    NSWindowStyleMask style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable |
                              NSWindowStyleMaskResizable | NSWindowStyleMaskFullSizeContentView;
    _window = [[NSWindow alloc] initWithContentRect:content styleMask:style backing:NSBackingStoreBuffered defer:NO];
    _window.releasedWhenClosed = NO;
    _window.titlebarAppearsTransparent = YES;
    _window.titleVisibility = NSWindowTitleHidden;
    _window.title = @"Rova";
    _window.minSize = NSMakeSize(720, 420);
    _window.backgroundColor = [NSColor colorWithSRGBRed:30.0 / 255 green:31.0 / 255 blue:35.0 / 255 alpha:1];
    [_window center];

    float scale = static_cast<float>(_window.backingScaleFactor);
    if (!renderer_init(a.metal, a.renderer, scale)) {
        exit(1);
    }
    a.session.set_char_width_all(a.renderer.atlas().advance_pt());

    _view = [[RovaGridView alloc] initWithFrame:content];
    _window.contentView = _view;
    _window.delegate = self;
    [_window makeFirstResponder:_view];

    _launched = true;
    if (options.connection) {
        [self openSavedConnectionNamed:options.connection sql:options.sql table:options.table];
    } else if (options.pg_conninfo || options.mysql_url) {
        bool opened = options.mysql_url ? a.session.open_mysql(options.mysql_url, options.sql)
                                        : a.session.open_postgres(options.pg_conninfo, options.sql);
        if (!opened) {
            [self reportError:a.session.error()];
        }
    } else if (options.path) {
        [self openDatabaseAtPath:options.path table:options.table];
    } else if (_pendingPath) {
        [self openDatabaseAtPath:_pendingPath.fileSystemRepresentation table:nullptr];
        _pendingPath = nil;
    }
    if (options.diagram && a.session.db_kind() != DbKind::None &&
        a.session.open_diagram(StrView{options.diagram, static_cast<uint32_t>(strlen(options.diagram))},
                               StrView{nullptr, 0}) < 0) {
        [self reportError:a.session.error() title:@"Could not open the diagram"];
    }
    [self refreshTitle];

    [_window makeKeyAndOrderFront:nil];
    // Started from a terminal the app may not be allowed to activate; still put the window on screen.
    [_window orderFrontRegardless];
    [NSApp activate];

    if (options.exit_after_seconds > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, static_cast<int64_t>(options.exit_after_seconds * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
                           printf("footprint %.1f MB\n", process_footprint_mb());
                           fflush(stdout);
                           [NSApp terminate:nil];
                       });
    }
}

#pragma mark Menus

- (void)buildMenus {
    NSMenu* bar = [[NSMenu alloc] initWithTitle:@""];

    NSMenu* app_menu = [[NSMenu alloc] initWithTitle:@"Rova"];
    add_item(app_menu, @"About Rova", @selector(orderFrontStandardAboutPanel:), @"", 0, NSApp);
    [app_menu addItem:[NSMenuItem separatorItem]];
    add_item(app_menu, @"Hide Rova", @selector(hide:), @"h", NSEventModifierFlagCommand, NSApp);
    add_item(app_menu, @"Hide Others", @selector(hideOtherApplications:), @"h",
             NSEventModifierFlagCommand | NSEventModifierFlagOption, NSApp);
    add_item(app_menu, @"Show All", @selector(unhideAllApplications:), @"", 0, NSApp);
    [app_menu addItem:[NSMenuItem separatorItem]];
    add_item(app_menu, @"Quit Rova", @selector(terminate:), @"q", NSEventModifierFlagCommand, NSApp);
    add_submenu(bar, @"Rova", app_menu);

    NSMenu* file = [[NSMenu alloc] initWithTitle:@"File"];
    add_item(file, @"New Connection…", @selector(newConnection:), @"n", NSEventModifierFlagCommand, self, kTagNewConnection);
    add_item(file, @"Manage Connections…", @selector(manageConnections:), @"k", NSEventModifierFlagCommand, self,
             kTagManageConnections);
    NSMenu* connect_to = [[NSMenu alloc] initWithTitle:@"Connect To"];
    connect_to.delegate = self;
    add_submenu(file, @"Connect To", connect_to).tag = kTagConnectTo;
    [file addItem:[NSMenuItem separatorItem]];
    add_item(file, @"Open SQLite DB…", @selector(openDocument:), @"o", NSEventModifierFlagCommand, self, kTagOpenSqlite);
    [file addItem:[NSMenuItem separatorItem]];
    add_item(file, @"New Table…", @selector(newTable:), @"", 0, self, kTagNewTable);
    [file addItem:[NSMenuItem separatorItem]];
    add_item(file, @"Export Diagram…", @selector(exportDiagram:), @"e", NSEventModifierFlagCommand | NSEventModifierFlagShift,
             self, kTagExportDiagram);
    [file addItem:[NSMenuItem separatorItem]];
    add_item(file, @"Close Database", @selector(closeDatabase:), @"w", NSEventModifierFlagCommand | NSEventModifierFlagShift,
             self, kTagCloseDatabase);
    add_item(file, @"Close Window", @selector(closeTabOrWindow:), @"w", NSEventModifierFlagCommand, self, kTagClose);
    add_submenu(bar, @"File", file);

    NSMenu* edit = [[NSMenu alloc] initWithTitle:@"Edit"];
    add_item(edit, @"Undo", @selector(undo:), @"z");
    add_item(edit, @"Redo", @selector(redo:), @"z", NSEventModifierFlagCommand | NSEventModifierFlagShift);
    [edit addItem:[NSMenuItem separatorItem]];
    add_item(edit, @"Cut", @selector(cut:), @"x");
    add_item(edit, @"Copy", @selector(copy:), @"c");
    add_item(edit, @"Paste", @selector(paste:), @"v");
    add_item(edit, @"Select All", @selector(selectAll:), @"a");
    [edit addItem:[NSMenuItem separatorItem]];
    add_item(edit, @"Find…", @selector(performTextFinderAction:), @"f").tag = NSTextFinderActionShowFindInterface;
    add_item(edit, @"Comment Lines", @selector(toggleComment:), @"/");
    add_submenu(bar, @"Edit", edit);

    NSMenu* query = [[NSMenu alloc] initWithTitle:@"Query"];
    add_item(query, @"New Query", @selector(newQuery:), @"t", NSEventModifierFlagCommand, self, kTagNewQuery);
    add_item(query, @"Run Query", @selector(runQuery:), @"r", NSEventModifierFlagCommand, self, kTagRun);
    add_item(query, @"Stop Query", @selector(stopQuery:), @".", NSEventModifierFlagCommand, self, kTagStop);
    [query addItem:[NSMenuItem separatorItem]];
    add_item(query, @"Apply Changes", @selector(applyChanges:), @"s", NSEventModifierFlagCommand, self, kTagApplyChanges);
    add_item(query, @"Discard Changes", @selector(discardChanges:), @"", 0, self, kTagDiscardChanges);
    [query addItem:[NSMenuItem separatorItem]];
    add_item(query, @"Add Column", @selector(addDesignColumn:), @"", 0, self, kTagDesignColumn);
    add_item(query, @"Insert Column", @selector(insertDesignColumn:), @"", 0, self, kTagDesignColumn);
    add_item(query, @"Delete Column", @selector(deleteDesignColumn:), @"", 0, self, kTagDesignColumn);
    add_item(query, @"Move Column Up", @selector(moveDesignColumnUp:), @"", 0, self, kTagDesignColumn);
    add_item(query, @"Move Column Down", @selector(moveDesignColumnDown:), @"", 0, self, kTagDesignColumn);
    [query addItem:[NSMenuItem separatorItem]];
    add_item(query, @"Begin Transaction", @selector(beginTransaction:), @"", 0, self, kTagBegin);
    add_item(query, @"Commit", @selector(commitTransaction:), @"", 0, self, kTagCommit);
    add_item(query, @"Rollback", @selector(rollbackTransaction:), @"", 0, self, kTagRollback);
    [query addItem:[NSMenuItem separatorItem]];
    add_item(query, @"Benchmark: 10,000,000 Rows", @selector(showBenchmark:), @"1", NSEventModifierFlagCommand, self, kTagBenchmark);
    add_item(query, @"Database Table", @selector(showDatabase:), @"2", NSEventModifierFlagCommand, self, kTagDatabase);
    add_item(query, @"Next Table", @selector(nextTable:), @"]", NSEventModifierFlagCommand, self, kTagNext);
    add_item(query, @"Previous Table", @selector(previousTable:), @"[", NSEventModifierFlagCommand, self, kTagPrevious);
    add_item(query, @"Go to Row…", @selector(goToRow:), @"g", NSEventModifierFlagCommand, self, kTagGoToRow);
    [query addItem:[NSMenuItem separatorItem]];
    add_item(query, @"Run SQL…", @selector(runSql:), @"e", NSEventModifierFlagCommand, self, kTagRunSql);
    add_submenu(bar, @"Query", query);

    NSMenu* view = [[NSMenu alloc] initWithTitle:@"View"];
    add_item(view, @"Hide Sidebar", @selector(toggleSidebar:), @"s", NSEventModifierFlagCommand | NSEventModifierFlagControl,
             self, kTagToggleSidebar);
    add_item(view, @"Filter Objects", @selector(filterObjects:), @"f", NSEventModifierFlagCommand | NSEventModifierFlagOption,
             self, kTagFilterObjects);
    add_item(view, @"Refresh Objects", @selector(refreshObjects:), @"r", NSEventModifierFlagCommand | NSEventModifierFlagOption,
             self, kTagRefreshObjects);
    [view addItem:[NSMenuItem separatorItem]];
    add_item(view, @"Show ER Diagram", @selector(showDiagram:), @"", 0, self, kTagShowDiagram);
    add_submenu(bar, @"View", view);

    NSMenu* window = [[NSMenu alloc] initWithTitle:@"Window"];
    add_item(window, @"Minimize", @selector(performMiniaturize:), @"m");
    add_item(window, @"Zoom", @selector(performZoom:), @"", 0);
    add_item(window, @"Enter Full Screen", @selector(toggleFullScreen:), @"f",
             NSEventModifierFlagCommand | NSEventModifierFlagControl);
    [window addItem:[NSMenuItem separatorItem]];
    add_item(window, @"Show Next Tab", @selector(nextTab:), @"]", NSEventModifierFlagCommand | NSEventModifierFlagShift,
             self, kTagNextTab);
    add_item(window, @"Show Previous Tab", @selector(previousTab:), @"[",
             NSEventModifierFlagCommand | NSEventModifierFlagShift, self, kTagPreviousTab);
    [window addItem:[NSMenuItem separatorItem]];
    add_item(window, @"Bring All to Front", @selector(arrangeInFront:), @"", 0, NSApp);
    add_submenu(bar, @"Window", window);

    NSApp.mainMenu = bar;
    NSApp.windowsMenu = window;
}

- (void)menuNeedsUpdate:(NSMenu*)menu {
    [menu removeAllItems];
    NSArray<RovaConnection*>* saved = [[RovaConnectionStore shared] connections];
    for (RovaConnection* c in saved) {
        NSString* title = c.name.length ? c.name : c.summary;
        NSMenuItem* item = add_item(menu, title, @selector(connectSaved:), @"", 0, self, kTagSavedConnection);
        item.representedObject = c.identifier;
        item.toolTip = [NSString stringWithFormat:@"%@ · %@", [RovaConnection titleForKind:c.kind], c.summary];
    }
    if (saved.count == 0) {
        [menu addItemWithTitle:@"No Saved Connections" action:nil keyEquivalent:@""].enabled = NO;
    }
}

- (BOOL)validateMenuItem:(NSMenuItem*)item {
    Session& session = app().session;
    bool has_db = session.db_kind() != DbKind::None;
    // One sheet at a time, and no database swap under an open sheet.
    if (_window.attachedSheet && item.tag > 0) {
        return NO;
    }
    switch (item.tag) {
        case kTagBenchmark:
            item.state = session.active() == kBenchmarkTab ? NSControlStateValueOn : NSControlStateValueOff;
            return YES;
        case kTagDatabase:
            item.state = session.active() == kDatabaseTab ? NSControlStateValueOn : NSControlStateValueOff;
            return has_db;
        case kTagNext:
        case kTagPrevious:
            return session.db_kind() == DbKind::Sqlite && session.table_count() > 1 && session.active() == kDatabaseTab;
        case kTagRun:
            if (session.has_editor(session.active())) {
                item.title = @"Run Query";
                return YES;
            }
            if (session.is_diagram_tab(session.active())) {
                item.title = @"Reload Diagram";
                return YES;
            }
            item.title = @"Reload Table";
            return session.is_table_tab(session.active()) || (has_db && session.active() == kDatabaseTab);
        case kTagStop:
            return session.query_running(session.active());
        case kTagApplyChanges:
        case kTagDiscardChanges:
            // An open cell field counts, so ⌘S while typing keeps the text and applies it.
            if (session.is_designer_tab(session.active())) {
                const bool ready = item.tag == kTagApplyChanges ? session.can_apply(session.active())
                                                                : session.can_discard(session.active());
                return (ready || [_view editingCell]) && !session.applying_edits(session.active());
            }
            return (session.pending_edits(session.active()) > 0 || [_view editingCell]) &&
                   !session.query_running(session.active());
        case kTagBegin:
            return session.has_editor(session.active()) && !session.query_running(session.active()) &&
                   !session.has_open_transaction(session.active());
        case kTagCommit:
            return !session.query_running(session.active()) && session.has_open_transaction(session.active()) &&
                   !session.transaction_failed(session.active());
        case kTagRollback:
            return !session.query_running(session.active()) && session.has_open_transaction(session.active());
        case kTagNewQuery:
            return session.can_open_query_tab();
        case kTagToggleSidebar:
            item.title = session.sidebar_visible() ? @"Hide Sidebar" : @"Show Sidebar";
            return has_db;
        case kTagFilterObjects:
            return has_db;
        case kTagRefreshObjects:
            return has_db && !session.schema_loading();
        case kTagShowDiagram:
            return has_db;
        case kTagNewTable:
            return has_db && session.can_open_query_tab();
        case kTagDesignColumn:
            return [_view validateDesignAction:item.action];
        case kTagExportDiagram: {
            uint64_t generation = 0;
            return session.drawn_diagram(session.active(), &generation) != nullptr;
        }
        case kTagClose:
            item.title = (NSApp.keyWindow && NSApp.keyWindow != _window) || !session.is_query_tab(session.active())
                             ? @"Close Window"
                         : !session.has_editor(session.active()) ? @"Close Tab"
                                                                 : @"Close Query";
            return YES;
        case kTagNextTab:
        case kTagPreviousTab:
            return session.visible_tab_count() > 1;
        case kTagGoToRow:
            return session.active_tab().store.row_count() > 0;
        case kTagCloseDatabase:
            return has_db;
        case kTagRunSql:
            return session.db_kind() == DbKind::Postgres || session.db_kind() == DbKind::Mysql;
        default:
            return YES;
    }
}

#pragma mark Actions

- (void)refreshTitle {
    Session& session = app().session;
    StrView file = session.db_file_name();
    StrView label = session.server_label();
    StrView shown = file.len ? file : label;
    NSString* title = @"Rova";
    if (shown.len) {
        NSString* name = [[NSString alloc] initWithBytes:shown.ptr length:shown.len encoding:NSUTF8StringEncoding];
        title = [@"Rova · " stringByAppendingString:name ?: @""];
    }
    _window.title = title;
}

- (void)sheetDidOpenDatabase {
    [self refreshTitle];
    [_view syncWorkspace];
}

- (void)newConnection:(id)sender {
    [self showConnections:YES];
}

- (void)manageConnections:(id)sender {
    [self showConnections:NO];
}

- (void)showConnections:(BOOL)create {
    if (!_connections) {
        _connections = [[RovaConnectionsSheet alloc] initWithDelegate:self];
    }
    [_connections beginForWindow:_window newConnection:create];
}

- (void)exportDiagram:(id)sender {
    Session& session = app().session;
    uint64_t generation = 0;
    if (_window.attachedSheet || session.drawn_diagram(session.active(), &generation) == nullptr) {
        return;
    }
    if (!_exportSheet) {
        _exportSheet = [[RovaExportSheet alloc] init];
    }
    [_exportSheet beginForWindow:_window tab:session.active()];
}

- (void)runSql:(id)sender {
    if (!_sqlSheet) {
        _sqlSheet = [[RovaSqlSheet alloc] initWithDelegate:self];
    }
    [_sqlSheet beginForWindow:_window];
}

- (void)connectSaved:(NSMenuItem*)sender {
    RovaConnection* c = [[RovaConnectionStore shared] connectionWithIdentifier:sender.representedObject];
    NSString* error = nil;
    if (!c) {
        error = @"The connection was deleted";
    } else if (!RovaOpenConnection(c, nil, nil, nullptr, &error)) {
        error = error ?: @"Could not open the connection";
    }
    if (error) {
        [self reportError:error.UTF8String];
    }
    [self sheetDidOpenDatabase];
}

- (void)openSavedConnectionNamed:(const char*)name sql:(const char*)sql table:(const char*)table {
    NSString* wanted = [NSString stringWithUTF8String:name] ?: @"";
    NSString* error = nil;
    RovaConnection* c = [[RovaConnectionStore shared] connectionNamed:wanted error:&error];
    if (c && !RovaOpenConnection(c, nil, sql ? [NSString stringWithUTF8String:sql] : nil, table, &error)) {
        error = error ?: @"Could not open the connection";
    }
    if (error) {
        [self reportError:error.UTF8String];
    }
}

- (void)reportError:(const char*)message {
    [self reportError:message title:@"Could not open the database"];
}

- (void)reportError:(const char*)message title:(NSString*)title {
    fprintf(stderr, "rova: %s\n", message);
    NSAlert* alert = [[NSAlert alloc] init];
    alert.alertStyle = NSAlertStyleWarning;
    alert.messageText = title;
    alert.informativeText = [NSString stringWithUTF8String:message] ?: @"";
    if (_window.isVisible) {
        [alert beginSheetModalForWindow:_window completionHandler:nil];
    } else {
        [alert runModal];
    }
}

- (void)openDatabaseAtPath:(const char*)path table:(const char*)table {
    Session& session = app().session;
    if (!session.open_sqlite(path, table)) {
        [self reportError:session.error()];
    }
    [self refreshTitle];
    [_view syncWorkspace];
}

- (void)openDocument:(id)sender {
    NSOpenPanel* panel = [NSOpenPanel openPanel];
    NSArray<UTType*>* types = RovaSQLiteContentTypes();
    if (types.count) {
        panel.allowedContentTypes = types;
    }
    panel.allowsOtherFileTypes = YES;
    panel.canChooseDirectories = NO;
    panel.allowsMultipleSelection = NO;
    [panel beginSheetModalForWindow:_window completionHandler:^(NSModalResponse response) {
        if (response == NSModalResponseOK && panel.URL.isFileURL) {
            [self openDatabaseAtPath:panel.URL.path.fileSystemRepresentation table:nullptr];
        }
    }];
}

- (void)closeDatabase:(id)sender {
    app().session.close_database();
    [self refreshTitle];
    [_view syncWorkspace];
}

- (void)showBenchmark:(id)sender {
    app().session.select_tab(kBenchmarkTab);
    [_view syncWorkspace];
}

- (void)showDatabase:(id)sender {
    app().session.select_tab(kDatabaseTab);
    [_view syncWorkspace];
}

- (void)newQuery:(id)sender {
    Session& session = app().session;
    if (session.open_query_tab() < 0) {
        [self reportError:session.error() title:@"Could not open a query tab"];
        return;
    }
    [_view syncWorkspace];
}

- (void)runQuery:(id)sender {
    Session& session = app().session;
    if (session.is_query_tab(session.active())) {
        [_view runActiveQuery:sender];
    } else {
        [self reloadTable:sender];
    }
}

- (void)stopQuery:(id)sender {
    Session& session = app().session;
    session.stop_query(session.active());
    [_view wake];
}

- (void)runTransactionCommand:(TxCommand)command {
    Session& session = app().session;
    session.run_transaction_command(session.active(), command);
    [_view wake];
}

- (void)applyChanges:(id)sender {
    [_view endCellEdit:YES];
    Session& session = app().session;
    session.apply_edits(session.active());
    [_view wake];
}

- (void)discardChanges:(id)sender {
    [_view endCellEdit:NO];
    Session& session = app().session;
    session.discard_edits(session.active());
    [_view syncWorkspace];
    [_view wake];
}

- (void)addDesignColumn:(id)sender {
    [_view addDesignColumn:sender];
}

- (void)insertDesignColumn:(id)sender {
    [_view insertDesignColumn:sender];
}

- (void)deleteDesignColumn:(id)sender {
    [_view deleteDesignColumn:sender];
}

- (void)moveDesignColumnUp:(id)sender {
    [_view moveDesignColumnUp:sender];
}

- (void)moveDesignColumnDown:(id)sender {
    [_view moveDesignColumnDown:sender];
}

- (void)beginTransaction:(id)sender {
    [self runTransactionCommand:TxCommand::Begin];
}

- (void)commitTransaction:(id)sender {
    [self runTransactionCommand:TxCommand::Commit];
}

- (void)rollbackTransaction:(id)sender {
    [self runTransactionCommand:TxCommand::Rollback];
}

// Closing the window quits, so open transactions get the quit question while the window can still stay.
- (BOOL)windowShouldClose:(NSWindow*)sender {
    Session& session = app().session;
    if (sender == _window && (session.open_transaction_count() > 0 || session.tabs_with_pending_edits() > 0 ||
                              session.tabs_applying_edits() > 0)) {
        [NSApp terminate:sender];
        return NO;
    }
    return YES;
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication*)sender {
    Session& session = app().session;
    // A hidden window gets no display link ticks, so an apply that ended may not be collected yet.
    session.refresh();
    [_view endCellEdit:YES];
    // Quitting now would race the COMMIT, so neither "discards" nor "applies" would be true.
    const uint32_t applying = session.tabs_applying_edits();
    if (applying > 0) {
        NSAlert* alert = [[NSAlert alloc] init];
        NSString* kind = session.tabs_applying_designs() > 0 ? @"" : @"table ";
        alert.messageText = applying == 1 ? [NSString stringWithFormat:@"A %@tab is still applying its changes", kind]
                                          : [NSString stringWithFormat:@"%u %@tabs are still applying their changes", applying, kind];
        alert.informativeText = @"Quit once they are written, or stop them with Stop Query (⌘.) in their tab.";
        [alert addButtonWithTitle:@"OK"];
        alert.window.identifier = @"edits.applying.alert";
        [alert runModal];
        return NSTerminateCancel;
    }
    const uint32_t edited = session.tabs_with_pending_edits();
    if (edited > 0) {
        NSAlert* alert = [[NSAlert alloc] init];
        NSString* kind = session.tabs_with_pending_designs() > 0 ? @"" : @"table ";
        alert.messageText = edited == 1 ? [NSString stringWithFormat:@"A %@tab has changes that were not applied", kind]
                                        : [NSString stringWithFormat:@"%u %@tabs have changes that were not applied", edited, kind];
        alert.informativeText = @"Quitting discards them. Apply Changes (\u2318S) writes them to the database.";
        [alert addButtonWithTitle:@"Discard and Quit"];
        [alert addButtonWithTitle:@"Cancel"];
        alert.window.identifier = @"edits.quit.alert";
        if ([alert runModal] != NSAlertFirstButtonReturn) {
            return NSTerminateCancel;
        }
    }
    uint32_t open = session.open_transaction_count();
    if (open == 0) {
        return NSTerminateNow;
    }
    uint32_t failed = session.failed_transaction_count();
    bool can_commit = failed < open;
    NSAlert* alert = [[NSAlert alloc] init];
    alert.messageText = open == 1 ? @"A query tab has an open transaction"
                                  : [NSString stringWithFormat:@"%u query tabs have open transactions", open];
    if (!can_commit) {
        alert.informativeText = open == 1 ? @"It failed, so it can only roll back." : @"They failed, so they can only roll back.";
    } else if (failed == 0) {
        alert.informativeText = @"Commit before Rova quits, or roll back.";
    } else {
        alert.informativeText = [NSString
            stringWithFormat:@"Commit before Rova quits, or roll back. %u of them failed and roll back either way.", failed];
    }
    if (can_commit) {
        [alert addButtonWithTitle:@"Commit and Quit"];
    }
    [alert addButtonWithTitle:@"Roll Back and Quit"];
    [alert addButtonWithTitle:@"Cancel"];
    NSModalResponse response = [alert runModal];
    NSModalResponse rollback = can_commit ? NSAlertSecondButtonReturn : NSAlertFirstButtonReturn;
    if (response == rollback) {
        return NSTerminateNow;
    }
    if (!can_commit || response != NSAlertFirstButtonReturn) {
        return NSTerminateCancel;
    }
    if (!session.commit_all()) {
        [self reportError:"Stop the running queries first, then quit again." title:@"Could not commit"];
        return NSTerminateCancel;
    }
    // NSTerminateLater runs the loop in the modal panel mode, which the common modes include.
    _quitCommit = [NSTimer timerWithTimeInterval:0.05 target:self selector:@selector(checkQuitCommit:) userInfo:nil
                                         repeats:YES];
    [NSRunLoop.mainRunLoop addTimer:_quitCommit forMode:NSRunLoopCommonModes];
    return NSTerminateLater;
}

- (void)checkQuitCommit:(NSTimer*)timer {
    Session& session = app().session;
    uint32_t failed = 0;
    CommitState state = session.commit_state(&failed);
    if (state == CommitState::Running) {
        return;
    }
    [_quitCommit invalidate];
    _quitCommit = nil;
    if (state != CommitState::Failed) {
        [NSApp replyToApplicationShouldTerminate:YES];
        return;
    }
    [NSApp replyToApplicationShouldTerminate:NO];
    session.select_tab(failed);
    [_view syncWorkspace];
    StrView why = session.tab(failed).store.status_message();
    NSString* text = why.len ? [[NSString alloc] initWithBytes:why.ptr length:why.len encoding:NSUTF8StringEncoding] : nil;
    NSString* fallback = session.has_open_transaction(failed) ? @"The transaction is still open."
                                                               : @"The server rolled the transaction back.";
    [self reportError:(text ?: fallback).UTF8String
                title:[NSString stringWithFormat:@"Could not commit Query %u", session.query_number(failed)]];
}

- (void)closeTabOrWindow:(id)sender {
    Session& session = app().session;
    NSWindow* key = NSApp.keyWindow;
    if (key && key != _window) {
        [key performClose:sender];
    } else if (session.is_query_tab(session.active())) {
        [_view requestCloseQueryAtIndex:session.active()];
    } else {
        [_window performClose:sender];
    }
}

- (void)nextTab:(id)sender {
    app().session.step_tab(1);
    [_view syncWorkspace];
}

- (void)previousTab:(id)sender {
    app().session.step_tab(-1);
    [_view syncWorkspace];
}

- (void)toggleSidebar:(id)sender {
    Session& session = app().session;
    session.set_sidebar_visible(!session.sidebar_visible());
    [_view syncWorkspace];
}

- (void)filterObjects:(id)sender {
    Session& session = app().session;
    if (!session.sidebar_visible()) {
        session.set_sidebar_visible(true);
    }
    [_window makeFirstResponder:_view];
    session.set_sidebar_focused(true);
    [_view syncWorkspace];
}

- (void)refreshObjects:(id)sender {
    app().session.reload_schema();
    [_view syncWorkspace];
}

// In the schema of the sidebar selection, else the home schema.
- (void)newTable:(id)sender {
    Session& session = app().session;
    if (session.open_designer_tab(session.sidebar_selection()) < 0) {
        [self reportError:session.error() title:@"Could not open a new table"];
        return;
    }
    [_view syncWorkspace];
    [_view focusDesignName];
}

// The schema of the sidebar selection, else the home schema; SQLite draws the whole file.
- (void)showDiagram:(id)sender {
    Session& session = app().session;
    if (session.open_diagram_tab(session.sidebar_selection()) < 0) {
        [self reportError:session.error() title:@"Could not open the diagram"];
        return;
    }
    [_view syncWorkspace];
}

- (void)nextTable:(id)sender {
    app().session.step_table(1);
    [_view wake];
}

- (void)previousTable:(id)sender {
    app().session.step_table(-1);
    [_view wake];
}

- (void)reloadTable:(id)sender {
    app().session.reload();
    [_view wake];
}

- (void)goToRow:(id)sender {
    [_window makeFirstResponder:_view];
    [_view beginGoToRow];
}

@end
