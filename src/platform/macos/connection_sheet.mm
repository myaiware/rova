#import "connection_sheet.hpp"

#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#import "connections.hpp"

#include "app_state.hpp"
#include "db/sqlite_source.hpp"

#include <cfloat>
#include <cmath>
#include <cstring>
#include <initializer_list>

using namespace rova;

namespace {

constexpr CGFloat kSheetWidth = 760;
constexpr CGFloat kSheetHeight = 520;
constexpr CGFloat kListWidth = 220;
constexpr CGFloat kListRowHeight = 40;
constexpr CGFloat kLabelColumnWidth = 64;
constexpr CGFloat kFieldColumnWidth = 400;
constexpr NSTimeInterval kPollSeconds = 0.05;

enum FormRow : NSInteger { kRowName, kRowKind, kRowHost, kRowUser, kRowPassword, kRowDatabase, kRowSsl, kRowSocket, kRowFile, kRowSql };

NSString* text(StrView v) {
    if (!v.ptr || !v.len) {
        return @"";
    }
    return [[NSString alloc] initWithBytes:v.ptr length:v.len encoding:NSUTF8StringEncoding] ?: @"";
}

NSString* trimmed(NSString* s) { return [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]; }

NSTextField* make_label(NSString* title) {
    NSTextField* label = [NSTextField labelWithString:title];
    label.alignment = NSTextAlignmentRight;
    label.textColor = NSColor.secondaryLabelColor;
    return label;
}

NSTextField* make_field(NSTextField* field, NSString* identifier, id<NSTextFieldDelegate> delegate) {
    field.identifier = identifier;
    field.delegate = delegate;
    field.usesSingleLineMode = YES;
    field.lineBreakMode = NSLineBreakByTruncatingTail;
    field.translatesAutoresizingMaskIntoConstraints = NO;
    return field;
}

NSStackView* make_row(NSArray<NSView*>* views) {
    NSStackView* row = [NSStackView stackViewWithViews:views];
    row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    row.spacing = 8;
    row.alignment = NSLayoutAttributeFirstBaseline;
    return row;
}

NSColor* kind_color(RovaConnectionKind kind) {
    switch (kind) {
        case RovaConnectionKindMysql:
            return NSColor.systemOrangeColor;
        case RovaConnectionKindSqlite:
            return NSColor.systemTealColor;
        case RovaConnectionKindPostgres:
            return NSColor.systemBlueColor;
    }
    return NSColor.systemBlueColor;
}

// Takes "8.0.43" and "PostgreSQL 16.4 (Homebrew) on aarch64-apple-darwin..., compiled by ..." down to a short name.
NSString* short_version(NSString* version, RovaConnectionKind kind) {
    NSRange on = [version rangeOfString:@" on "];
    if (on.location != NSNotFound) {
        version = [version substringToIndex:on.location];
    }
    if (kind == RovaConnectionKindMysql) {
        version = [@"MySQL " stringByAppendingString:version];
    }
    return version.length > 80 ? [version substringToIndex:80] : version;
}

bool port_from(NSString* s, NSInteger* out) {
    if (s.length == 0) {
        *out = 0;
        return true;
    }
    if (s.length > 5) {
        return false;
    }
    NSInteger value = 0;
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (c < '0' || c > '9') {
            return false;
        }
        value = value * 10 + (c - '0');
    }
    if (value < 1 || value > 65535) {
        return false;
    }
    *out = value;
    return true;
}

void wipe(void* p, size_t n) {
    volatile unsigned char* bytes = static_cast<volatile unsigned char*>(p);
    while (n--) {
        *bytes++ = 0;
    }
}

NSTextView* make_sql_view(NSScrollView** scroll_out, NSString* identifier, id<NSTextViewDelegate> delegate);

}  // namespace

NSArray<UTType*>* RovaSQLiteContentTypes(void) {
    NSMutableArray<UTType*>* types = [NSMutableArray array];
    for (NSString* ext in @[@"sqlite", @"sqlite3", @"db", @"db3", @"s3db", @"sl3"]) {
        UTType* type = [UTType typeWithFilenameExtension:ext];
        if (type) {
            [types addObject:type];
        }
    }
    return types;
}

namespace {

NSTextView* make_sql_view(NSScrollView** scroll_out, NSString* identifier, id<NSTextViewDelegate> delegate) {
    NSScrollView* scroll = [[NSScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.hasVerticalScroller = YES;
    scroll.borderType = NSBezelBorder;
    NSTextView* view = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)];
    view.minSize = NSMakeSize(0, 0);
    view.maxSize = NSMakeSize(FLT_MAX, FLT_MAX);
    view.verticallyResizable = YES;
    view.horizontallyResizable = NO;
    view.autoresizingMask = NSViewWidthSizable;
    view.textContainer.widthTracksTextView = YES;
    view.font = [NSFont monospacedSystemFontOfSize:12 weight:NSFontWeightRegular];
    view.richText = NO;
    view.importsGraphics = NO;
    view.allowsUndo = YES;
    view.automaticQuoteSubstitutionEnabled = NO;
    view.automaticDashSubstitutionEnabled = NO;
    view.automaticTextReplacementEnabled = NO;
    view.automaticSpellingCorrectionEnabled = NO;
    view.continuousSpellCheckingEnabled = NO;
    view.grammarCheckingEnabled = NO;
    view.smartInsertDeleteEnabled = NO;
    view.automaticLinkDetectionEnabled = NO;
    view.automaticDataDetectionEnabled = NO;
    view.textContainerInset = NSMakeSize(4, 4);
    view.identifier = identifier;
    view.delegate = delegate;
    scroll.documentView = view;
    *scroll_out = scroll;
    return view;
}

}  // namespace

// Return in the multi-line query belongs to the text, whichever of the two AppKit offers it to first.
@interface RovaDefaultButton : NSButton
@end

@implementation RovaDefaultButton
- (BOOL)performKeyEquivalent:(NSEvent*)event {
    id responder = self.window.firstResponder;
    if ([responder isKindOfClass:[NSTextView class]] && ![(NSTextView*)responder isFieldEditor]) {
        return NO;
    }
    return [super performKeyEquivalent:event];
}
@end

#pragma mark - Connection list

@class RovaConnectionList;

@protocol RovaConnectionListDelegate <NSObject>
- (void)connectionList:(RovaConnectionList*)list didSelect:(NSInteger)index;
- (void)connectionListDidActivate:(RovaConnectionList*)list;
- (void)connectionListDidRequestDelete:(RovaConnectionList*)list;
@end

// A plain drawn list: law 2 keeps AppKit table views out of Rova.
@interface RovaConnectionList : NSView
@property(nonatomic, weak) id<RovaConnectionListDelegate> delegate;
@property(nonatomic, copy) NSArray<RovaConnection*>* items;
@property(nonatomic) NSInteger selectedIndex;
- (void)relayout;
@end

@implementation RovaConnectionList {
    NSArray<NSAccessibilityElement*>* _rowElements;
}

- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }

- (BOOL)becomeFirstResponder {
    self.needsDisplay = YES;
    return YES;
}

- (BOOL)resignFirstResponder {
    self.needsDisplay = YES;
    return YES;
}

- (void)setItems:(NSArray<RovaConnection*>*)items {
    _items = [items copy];
    [self relayout];
}

- (void)setSelectedIndex:(NSInteger)index {
    _selectedIndex = index;
    self.needsDisplay = YES;
    if (index >= 0) {
        [self scrollRectToVisible:[self rectForRow:index]];
    }
}

- (NSRect)rectForRow:(NSInteger)row {
    return NSMakeRect(0, row * kListRowHeight, NSWidth(self.bounds), kListRowHeight);
}

- (void)relayout {
    NSScrollView* scroll = self.enclosingScrollView;
    NSSize visible = scroll ? scroll.contentSize : self.frame.size;
    CGFloat height = MAX(visible.height, static_cast<CGFloat>(_items.count) * kListRowHeight);
    [self setFrameSize:NSMakeSize(visible.width, height)];

    NSMutableArray<NSAccessibilityElement*>* elements = [NSMutableArray arrayWithCapacity:_items.count];
    for (NSUInteger i = 0; i < _items.count; i++) {
        RovaConnection* c = _items[i];
        NSString* label = [NSString stringWithFormat:@"%@, %@, %@", c.name.length ? c.name : @"Untitled",
                                                     [RovaConnection titleForKind:c.kind], c.summary];
        NSAccessibilityElement* element = [NSAccessibilityElement accessibilityElementWithRole:NSAccessibilityButtonRole
                                                                                        frame:NSZeroRect
                                                                                        label:label
                                                                                       parent:self];
        element.accessibilityFrameInParentSpace = [self rectForRow:static_cast<NSInteger>(i)];
        [elements addObject:element];
    }
    _rowElements = elements;
    self.needsDisplay = YES;
}

- (BOOL)isAccessibilityElement { return YES; }
- (NSAccessibilityRole)accessibilityRole { return NSAccessibilityListRole; }
- (NSString*)accessibilityLabel { return @"Saved connections"; }
- (NSArray*)accessibilityChildren { return _rowElements; }

- (void)drawRect:(NSRect)dirty {
    BOOL focused = self.window.isKeyWindow && self.window.firstResponder == self;
    if (_items.count == 0) {
        NSDictionary* attrs = @{
            NSFontAttributeName: [NSFont systemFontOfSize:12],
            NSForegroundColorAttributeName: NSColor.tertiaryLabelColor,
        };
        NSString* empty = @"No saved connections";
        NSSize size = [empty sizeWithAttributes:attrs];
        [empty drawAtPoint:NSMakePoint((NSWidth(self.bounds) - size.width) / 2, 20) withAttributes:attrs];
        return;
    }
    NSMutableParagraphStyle* truncate = [[NSMutableParagraphStyle alloc] init];
    truncate.lineBreakMode = NSLineBreakByTruncatingTail;
    for (NSUInteger i = 0; i < _items.count; i++) {
        NSRect row = NSInsetRect([self rectForRow:static_cast<NSInteger>(i)], 6, 2);
        if (!NSIntersectsRect(row, dirty)) {
            continue;
        }
        RovaConnection* c = _items[i];
        BOOL selected = static_cast<NSInteger>(i) == _selectedIndex;
        BOOL emphasized = selected && focused;
        if (selected) {
            [(focused ? NSColor.selectedContentBackgroundColor : NSColor.unemphasizedSelectedContentBackgroundColor) setFill];
            [[NSBezierPath bezierPathWithRoundedRect:row xRadius:6 yRadius:6] fill];
        }
        NSColor* primary = emphasized ? NSColor.alternateSelectedControlTextColor : NSColor.labelColor;
        NSColor* secondary =
            emphasized ? [NSColor.alternateSelectedControlTextColor colorWithAlphaComponent:0.75] : NSColor.secondaryLabelColor;

        NSString* symbol = c.kind == RovaConnectionKindSqlite ? @"doc" : @"cylinder.split.1x2";
        NSImage* icon = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil];
        NSImageSymbolConfiguration* config = [NSImageSymbolConfiguration configurationWithPointSize:14
                                                                                             weight:NSFontWeightRegular];
        config = [config configurationByApplyingConfiguration:[NSImageSymbolConfiguration
                                                                  configurationWithHierarchicalColor:emphasized ? primary
                                                                                                                : kind_color(c.kind)]];
        icon = [icon imageWithSymbolConfiguration:config];
        NSSize icon_size = icon.size;
        NSRect icon_rect = NSMakeRect(NSMinX(row) + 8 + (18 - icon_size.width) / 2, NSMidY(row) - icon_size.height / 2,
                                      icon_size.width, icon_size.height);
        [icon drawInRect:icon_rect fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1
              respectFlipped:YES
                       hints:nil];

        CGFloat x = NSMinX(row) + 34;
        CGFloat width = NSMaxX(row) - x - 6;
        NSDictionary* name_attrs = @{
            NSFontAttributeName: [NSFont systemFontOfSize:13 weight:NSFontWeightMedium],
            NSForegroundColorAttributeName: primary,
            NSParagraphStyleAttributeName: truncate,
        };
        NSDictionary* detail_attrs = @{
            NSFontAttributeName: [NSFont systemFontOfSize:11],
            NSForegroundColorAttributeName: secondary,
            NSParagraphStyleAttributeName: truncate,
        };
        NSString* name = c.name.length ? c.name : @"Untitled";
        [name drawInRect:NSMakeRect(x, NSMinY(row) + 3, width, 17) withAttributes:name_attrs];
        [c.summary drawInRect:NSMakeRect(x, NSMinY(row) + 19, width, 15) withAttributes:detail_attrs];
    }
}

- (void)mouseDown:(NSEvent*)event {
    [self.window makeFirstResponder:self];
    NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
    NSInteger row = static_cast<NSInteger>(std::floor(point.y / kListRowHeight));
    if (row < 0 || row >= static_cast<NSInteger>(_items.count)) {
        return;
    }
    if (row != _selectedIndex) {
        [self.delegate connectionList:self didSelect:row];
    }
    if (event.clickCount == 2) {
        [self.delegate connectionListDidActivate:self];
    }
}

- (void)keyDown:(NSEvent*)event {
    [self interpretKeyEvents:@[event]];
}

- (void)insertText:(id)string {}

- (void)moveUp:(id)sender {
    if (_selectedIndex > 0) {
        [self.delegate connectionList:self didSelect:_selectedIndex - 1];
    }
}

- (void)moveDown:(id)sender {
    if (_selectedIndex + 1 < static_cast<NSInteger>(_items.count)) {
        [self.delegate connectionList:self didSelect:_selectedIndex + 1];
    }
}

- (void)deleteBackward:(id)sender {
    [self.delegate connectionListDidRequestDelete:self];
}

- (void)deleteForward:(id)sender {
    [self.delegate connectionListDidRequestDelete:self];
}

@end

#pragma mark - Connections sheet

@interface RovaConnectionsSheet () <RovaConnectionListDelegate, NSTextFieldDelegate, NSTextViewDelegate>
@end

@implementation RovaConnectionsSheet {
    __weak id<RovaSheetDelegate> _delegate;
    NSWindow* _window;
    __weak NSWindow* _parent;
    RovaConnectionList* _list;
    NSMutableArray<RovaConnection*>* _items;
    NSInteger _selected;
    NSString* _freshId;
    NSString* _lastId;
    bool _loadingForm;
    bool _portValid;

    NSGridView* _grid;
    NSTextField* _name;
    NSPopUpButton* _kind;
    NSTextField* _host;
    NSTextField* _port;
    NSTextField* _user;
    NSSecureTextField* _password;
    NSButton* _forget;
    NSTextField* _database;
    NSPopUpButton* _ssl;
    NSTextField* _socket;
    NSTextField* _path;
    NSButton* _choose;
    NSTextView* _sql;
    NSButton* _add;
    NSButton* _remove;
    NSButton* _test;
    NSButton* _close;
    NSButton* _connect;
    NSTextField* _status;
    NSProgressIndicator* _spinner;

    TableStore _probeStore;
    PgSource _probePg;
    MysqlSource _probeMy;
    RovaConnectionKind _probeKind;
    NSTimer* _probeTimer;
    NSTimer* _connectTimer;
}

- (instancetype)initWithDelegate:(id<RovaSheetDelegate>)delegate {
    self = [super init];
    if (self) {
        _delegate = delegate;
        _selected = -1;
        _portValid = true;
        [self build];
    }
    return self;
}

- (void)dealloc {
    [_probeTimer invalidate];
    [_connectTimer invalidate];
}

#pragma mark Layout

- (void)build {
    _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, kSheetWidth, kSheetHeight)
                                          styleMask:NSWindowStyleMaskTitled
                                            backing:NSBackingStoreBuffered
                                              defer:YES];
    _window.releasedWhenClosed = NO;
    _window.title = @"Connections";
    _window.identifier = @"connections.sheet";
    NSView* content = _window.contentView;

    NSScrollView* scroll = [[NSScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;
    scroll.drawsBackground = NO;
    scroll.borderType = NSNoBorder;
    _list = [[RovaConnectionList alloc] initWithFrame:NSMakeRect(0, 0, kListWidth, 100)];
    _list.identifier = @"connections.list";
    _list.delegate = self;
    _list.selectedIndex = -1;
    scroll.documentView = _list;
    [content addSubview:scroll];

    _add = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"plus" accessibilityDescription:@"New Connection"]
                              target:self
                              action:@selector(addConnection:)];
    _remove = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"minus"
                                                  accessibilityDescription:@"Delete Connection"]
                                 target:self
                                 action:@selector(removeConnection:)];
    for (NSButton* b in @[_add, _remove]) {
        b.bezelStyle = NSBezelStyleSmallSquare;
        b.bordered = NO;
        b.translatesAutoresizingMaskIntoConstraints = NO;
        [content addSubview:b];
    }
    _add.identifier = @"connections.add";
    _add.toolTip = @"New Connection";
    _remove.identifier = @"connections.remove";
    _remove.toolTip = @"Delete Connection";

    NSBox* divider = [[NSBox alloc] init];
    divider.boxType = NSBoxSeparator;
    divider.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:divider];

    _name = make_field([NSTextField textFieldWithString:@""], @"connections.name", self);
    _kind = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [_kind addItemsWithTitles:@[@"PostgreSQL", @"MySQL", @"SQLite"]];
    _kind.target = self;
    _kind.action = @selector(kindChanged:);
    _kind.identifier = @"connections.kind";
    _host = make_field([NSTextField textFieldWithString:@""], @"connections.host", self);
    _host.placeholderString = @"localhost";
    _port = make_field([NSTextField textFieldWithString:@""], @"connections.port", self);
    [_port.widthAnchor constraintEqualToConstant:72].active = YES;
    _user = make_field([NSTextField textFieldWithString:@""], @"connections.user", self);
    _password = (NSSecureTextField*)make_field([NSSecureTextField textFieldWithString:@""], @"connections.password", self);
    _forget = [NSButton buttonWithTitle:@"Forget" target:self action:@selector(forgetPassword:)];
    _forget.identifier = @"connections.forget";
    _forget.toolTip = @"Remove the saved password from the Keychain";
    _database = make_field([NSTextField textFieldWithString:@""], @"connections.database", self);
    _ssl = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    _ssl.target = self;
    _ssl.action = @selector(sslChanged:);
    _ssl.identifier = @"connections.ssl";
    _socket = make_field([NSTextField textFieldWithString:@""], @"connections.socket", self);
    _socket.placeholderString = @"Optional, for example /tmp/mysql.sock";
    _path = make_field([NSTextField textFieldWithString:@""], @"connections.path", self);
    _path.placeholderString = @"/path/to/database.sqlite";
    _choose = [NSButton buttonWithTitle:@"Choose…" target:self action:@selector(chooseFile:)];
    _choose.identifier = @"connections.choose";
    NSScrollView* sql_scroll = nil;
    _sql = make_sql_view(&sql_scroll, @"connections.sql", self);
    [sql_scroll.heightAnchor constraintEqualToConstant:132].active = YES;

    NSArray<NSTextField*>* labels = @[
        make_label(@"Name"), make_label(@"Type"), make_label(@"Host"), make_label(@"User"), make_label(@"Password"),
        make_label(@"Database"), make_label(@"SSL"), make_label(@"Socket"), make_label(@"File"), make_label(@"Query")
    ];
    NSArray<NSView*>* controls = @[
        _name, _kind, make_row(@[_host, make_label(@"Port"), _port]), _user, make_row(@[_password, _forget]), _database,
        _ssl, _socket, make_row(@[_path, _choose]), sql_scroll
    ];
    NSArray<NSView*>* titled = @[_name, _kind, _host, _user, _password, _database, _ssl, _socket, _path, _sql];
    NSMutableArray* rows = [NSMutableArray array];
    for (NSUInteger i = 0; i < labels.count; i++) {
        [rows addObject:@[labels[i], controls[i]]];
        titled[i].accessibilityTitleUIElement = labels[i];
    }
    _port.accessibilityLabel = @"Port";
    _grid = [NSGridView gridViewWithViews:rows];
    _grid.translatesAutoresizingMaskIntoConstraints = NO;
    _grid.rowSpacing = 10;
    _grid.columnSpacing = 10;
    _grid.rowAlignment = NSGridRowAlignmentFirstBaseline;
    [_grid columnAtIndex:0].xPlacement = NSGridCellPlacementTrailing;
    [_grid columnAtIndex:0].width = kLabelColumnWidth;
    [_grid columnAtIndex:1].xPlacement = NSGridCellPlacementFill;
    [_grid columnAtIndex:1].width = kFieldColumnWidth;
    [_grid rowAtIndex:kRowSql].rowAlignment = NSGridRowAlignmentNone;
    [_grid rowAtIndex:kRowSql].yPlacement = NSGridCellPlacementTop;
    [_grid rowAtIndex:kRowKind].yPlacement = NSGridCellPlacementCenter;
    [_grid rowAtIndex:kRowSsl].yPlacement = NSGridCellPlacementCenter;
    [_grid cellForView:_kind].xPlacement = NSGridCellPlacementLeading;
    [_grid cellForView:_ssl].xPlacement = NSGridCellPlacementLeading;
    [content addSubview:_grid];

    _spinner = [[NSProgressIndicator alloc] init];
    _spinner.style = NSProgressIndicatorStyleSpinning;
    _spinner.controlSize = NSControlSizeSmall;
    _spinner.displayedWhenStopped = NO;
    _spinner.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:_spinner];

    _status = [NSTextField wrappingLabelWithString:@""];
    _status.identifier = @"connections.status";
    _status.font = [NSFont systemFontOfSize:12];
    _status.maximumNumberOfLines = 3;
    _status.selectable = YES;
    _status.translatesAutoresizingMaskIntoConstraints = NO;
    [_status setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                      forOrientation:NSLayoutConstraintOrientationHorizontal];
    [content addSubview:_status];

    _test = [NSButton buttonWithTitle:@"Test" target:self action:@selector(test:)];
    _test.identifier = @"connections.test";
    _close = [NSButton buttonWithTitle:@"Close" target:self action:@selector(close:)];
    _close.identifier = @"connections.close";
    _close.keyEquivalent = @"\e";
    _connect = [RovaDefaultButton buttonWithTitle:@"Connect" target:self action:@selector(connect:)];
    _connect.identifier = @"connections.connect";
    _connect.keyEquivalent = @"\r";
    for (NSButton* b in @[_test, _close, _connect]) {
        b.translatesAutoresizingMaskIntoConstraints = NO;
        [content addSubview:b];
    }

    [NSLayoutConstraint activateConstraints:@[
        [scroll.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [scroll.topAnchor constraintEqualToAnchor:content.topAnchor constant:8],
        [scroll.widthAnchor constraintEqualToConstant:kListWidth],
        [scroll.bottomAnchor constraintEqualToAnchor:_add.topAnchor constant:-6],
        [_add.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:10],
        [_add.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-10],
        [_add.widthAnchor constraintEqualToConstant:24],
        [_add.heightAnchor constraintEqualToConstant:22],
        [_remove.leadingAnchor constraintEqualToAnchor:_add.trailingAnchor constant:2],
        [_remove.centerYAnchor constraintEqualToAnchor:_add.centerYAnchor],
        [_remove.widthAnchor constraintEqualToConstant:24],
        [_remove.heightAnchor constraintEqualToConstant:22],
        [divider.leadingAnchor constraintEqualToAnchor:scroll.trailingAnchor],
        [divider.topAnchor constraintEqualToAnchor:content.topAnchor],
        [divider.bottomAnchor constraintEqualToAnchor:content.bottomAnchor],
        [divider.widthAnchor constraintEqualToConstant:1],
        [_grid.leadingAnchor constraintEqualToAnchor:divider.trailingAnchor constant:20],
        [_grid.topAnchor constraintEqualToAnchor:content.topAnchor constant:20],
        [_grid.trailingAnchor constraintLessThanOrEqualToAnchor:content.trailingAnchor constant:-20],
        [_grid.bottomAnchor constraintLessThanOrEqualToAnchor:_status.topAnchor constant:-12],
        [_spinner.leadingAnchor constraintEqualToAnchor:_grid.leadingAnchor],
        [_spinner.topAnchor constraintEqualToAnchor:_status.topAnchor constant:1],
        [_status.leadingAnchor constraintEqualToAnchor:_spinner.trailingAnchor constant:6],
        [_status.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20],
        [_status.bottomAnchor constraintEqualToAnchor:_connect.topAnchor constant:-12],
        [_test.leadingAnchor constraintEqualToAnchor:_grid.leadingAnchor],
        [_test.centerYAnchor constraintEqualToAnchor:_connect.centerYAnchor],
        [_connect.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20],
        [_connect.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-16],
        [_close.trailingAnchor constraintEqualToAnchor:_connect.leadingAnchor constant:-10],
        [_close.centerYAnchor constraintEqualToAnchor:_connect.centerYAnchor],
    ]];
}

#pragma mark Showing

- (void)beginForWindow:(NSWindow*)parent newConnection:(BOOL)create {
    if (_window.sheetParent || !parent) {
        return;
    }
    _parent = parent;
    _items = [[[RovaConnectionStore shared] connections] mutableCopy];
    _freshId = nil;
    _selected = -1;
    if (_lastId) {
        _selected = [self indexOf:_lastId];
    }
    if (_selected < 0 && _items.count) {
        _selected = 0;
    }
    [self showStatus:@"" color:nil busy:NO];
    if (create || _items.count == 0) {
        [self appendFresh:RovaConnectionKindPostgres];
    } else {
        [self reloadList];
        [self loadForm];
    }
    [_window layoutIfNeeded];
    [_list relayout];
    [parent beginSheet:_window completionHandler:nil];
    if (_freshId) {
        [_window makeFirstResponder:_name];
        [_name selectText:nil];
    } else {
        [_window makeFirstResponder:_list];
    }
}

- (void)endSheet {
    [self stopProbe];
    [_connectTimer invalidate];
    _connectTimer = nil;
    [self commit];
    [self pruneFresh];
    RovaConnection* c = [self current];
    _lastId = c.identifier;
    NSWindow* parent = _parent;
    if (parent && _window.sheetParent) {
        [parent endSheet:_window];
    }
}

#pragma mark Model

- (NSInteger)indexOf:(NSString*)identifier {
    for (NSUInteger i = 0; i < _items.count; i++) {
        if ([_items[i].identifier isEqualToString:identifier]) {
            return static_cast<NSInteger>(i);
        }
    }
    return -1;
}

- (RovaConnection*)current {
    return _selected >= 0 && _selected < static_cast<NSInteger>(_items.count) ? _items[_selected] : nil;
}

- (void)reloadList {
    _list.items = _items;
    _list.selectedIndex = _selected;
}

- (void)appendFresh:(RovaConnectionKind)kind {
    RovaConnection* c = [RovaConnection connectionOfKind:kind];
    [_items addObject:c];
    _freshId = c.identifier;
    _selected = static_cast<NSInteger>(_items.count) - 1;
    [self reloadList];
    [self loadForm];
}

// A new connection nobody filled in disappears again instead of cluttering the list.
- (void)pruneFresh {
    if (!_freshId) {
        return;
    }
    NSInteger i = [self indexOf:_freshId];
    _freshId = nil;
    if (i < 0 || !_items[i].isBlank) {
        return;
    }
    [[RovaConnectionStore shared] removeConnection:_items[i] error:nil];
    [_items removeObjectAtIndex:i];
    if (_selected > i || _selected >= static_cast<NSInteger>(_items.count)) {
        _selected--;
    }
    [self reloadList];
}

- (void)loadForm {
    RovaConnection* c = [self current];
    _loadingForm = true;
    _portValid = true;
    for (NSControl* control in @[_name, _kind, _host, _port, _user, _password, _forget, _database, _ssl, _socket, _path,
                                 _choose, _test, _connect, _remove]) {
        control.enabled = c != nil;
    }
    _sql.editable = c != nil;
    _name.stringValue = c.name ?: @"";
    [_kind selectItemAtIndex:c ? c.kind : RovaConnectionKindPostgres];
    _host.stringValue = c.host ?: @"";
    _port.stringValue = c.port ? [NSString stringWithFormat:@"%ld", static_cast<long>(c.port)] : @"";
    _user.stringValue = c.user ?: @"";
    _password.stringValue = @"";
    _database.stringValue = c.database ?: @"";
    _socket.stringValue = c.socket ?: @"";
    _path.stringValue = c.path ?: @"";
    _sql.string = c.sql ?: @"";
    [_sql.undoManager removeAllActions];
    [self applyKind:c ? c.kind : RovaConnectionKindPostgres sslMode:c.sslMode];
    [self refreshPassword];
    _loadingForm = false;
}

- (void)applyKind:(RovaConnectionKind)kind sslMode:(NSString*)mode {
    BOOL server = kind != RovaConnectionKindSqlite;
    for (NSInteger row : {kRowHost, kRowUser, kRowPassword, kRowDatabase, kRowSsl, kRowSql}) {
        [_grid rowAtIndex:row].hidden = !server;
    }
    [_grid rowAtIndex:kRowSocket].hidden = kind != RovaConnectionKindMysql;
    [_grid rowAtIndex:kRowFile].hidden = server;
    NSInteger port = [RovaConnection defaultPortForKind:kind];
    _port.placeholderString = port ? [NSString stringWithFormat:@"%ld", static_cast<long>(port)] : @"";
    _database.placeholderString = kind == RovaConnectionKindPostgres ? @"Defaults to the user name" : @"Optional";

    [_ssl removeAllItems];
    [_ssl addItemWithTitle:@"Default"];
    NSArray<NSString*>* modes = [RovaConnection sslModesForKind:kind];
    [_ssl addItemsWithTitles:modes];
    NSUInteger found = mode.length ? [modes indexOfObject:mode] : NSNotFound;
    [_ssl selectItemAtIndex:found == NSNotFound ? 0 : static_cast<NSInteger>(found) + 1];
}

- (void)refreshPassword {
    RovaConnection* c = [self current];
    _password.placeholderString = c.savedPassword ? @"Saved in Keychain" : @"Optional, kept in the Keychain";
    _forget.hidden = !c.savedPassword;
}

// Copies the form into the selected connection without writing anything.
- (void)readForm {
    RovaConnection* c = [self current];
    if (!c || _loadingForm) {
        return;
    }
    c.name = trimmed(_name.stringValue);
    c.host = trimmed(_host.stringValue);
    c.user = trimmed(_user.stringValue);
    c.database = trimmed(_database.stringValue);
    c.socket = trimmed(_socket.stringValue).stringByExpandingTildeInPath;
    c.path = trimmed(_path.stringValue).stringByExpandingTildeInPath;
    c.sql = _sql.string ?: @"";
    NSArray<NSString*>* modes = [RovaConnection sslModesForKind:c.kind];
    NSInteger ssl = _ssl.indexOfSelectedItem;
    c.sslMode = ssl > 0 && ssl - 1 < static_cast<NSInteger>(modes.count) ? modes[ssl - 1] : @"";
    NSInteger port = 0;
    _portValid = port_from(trimmed(_port.stringValue), &port);
    if (_portValid) {
        c.port = port;
    }
    _list.needsDisplay = YES;
}

// Saves the form; a typed password goes to the Keychain. A bad port keeps its last valid value and returns NO.
- (BOOL)commit {
    RovaConnection* c = [self current];
    if (!c || _loadingForm) {
        return YES;
    }
    [self readForm];
    RovaConnectionStore* store = [RovaConnectionStore shared];
    NSString* error = nil;
    if (_password.stringValue.length) {
        if ([store setPassword:_password.stringValue forConnection:c error:&error]) {
            _password.stringValue = @"";
            [self refreshPassword];
        } else {
            [self showError:error];
        }
    } else if (!([c.identifier isEqualToString:_freshId] && c.isBlank) && ![store saveConnection:c error:&error]) {
        [self showError:error];
    }
    if (!_portValid) {
        [self showError:@"Port must be a number from 1 to 65535"];
        return NO;
    }
    return YES;
}

#pragma mark Status

- (void)showStatus:(NSString*)message color:(NSColor*)color busy:(BOOL)busy {
    _status.stringValue = message ?: @"";
    _status.textColor = color ?: NSColor.secondaryLabelColor;
    if (busy) {
        [_spinner startAnimation:nil];
    } else {
        [_spinner stopAnimation:nil];
    }
}

- (void)showError:(NSString*)message {
    [self showStatus:message color:NSColor.systemRedColor busy:NO];
}

#pragma mark List delegate

- (void)connectionList:(RovaConnectionList*)list didSelect:(NSInteger)index {
    if (index == _selected) {
        return;
    }
    NSString* target = _items[index].identifier;
    [self stopProbe];
    [self commit];
    [self pruneFresh];
    _selected = [self indexOf:target];
    [self showStatus:@"" color:nil busy:NO];
    [self reloadList];
    [self loadForm];
}

- (void)connectionListDidActivate:(RovaConnectionList*)list {
    [self connect:list];
}

- (void)connectionListDidRequestDelete:(RovaConnectionList*)list {
    [self removeConnection:list];
}

#pragma mark Field delegates

- (void)controlTextDidChange:(NSNotification*)note {
    if (note.object != _password) {
        [self readForm];
    }
    if (note.object != _name) {
        [self clearTestResult];
    }
}

- (void)controlTextDidEndEditing:(NSNotification*)note {
    [self commit];
}

// Return in a field presses Connect directly instead of relying on AppKit's default button routing.
- (BOOL)control:(NSControl*)control textView:(NSTextView*)textView doCommandBySelector:(SEL)selector {
    if (selector != @selector(insertNewline:)) {
        return NO;
    }
    if (_connect.enabled) {
        [self connect:control];
    }
    return YES;
}

- (void)textDidChange:(NSNotification*)note {
    [self readForm];
}

- (void)textDidEndEditing:(NSNotification*)note {
    [self commit];
}

#pragma mark Actions

- (void)addConnection:(id)sender {
    [self stopProbe];
    [self commit];
    [self pruneFresh];
    RovaConnection* c = [self current];
    [self showStatus:@"" color:nil busy:NO];
    [self appendFresh:c ? c.kind : RovaConnectionKindPostgres];
    [_window makeFirstResponder:_name];
    [_name selectText:nil];
}

- (void)removeConnection:(id)sender {
    RovaConnection* c = [self current];
    if (!c) {
        return;
    }
    [self stopProbe];
    if ([c.identifier isEqualToString:_freshId] && c.isBlank) {
        [self pruneFresh];
        [self loadForm];
        return;
    }
    NSAlert* alert = [[NSAlert alloc] init];
    alert.messageText = [NSString stringWithFormat:@"Delete “%@”?", c.name.length ? c.name : @"Untitled"];
    alert.informativeText = c.savedPassword ? @"Its saved password is removed from the Keychain too." : @"";
    NSButton* remove = [alert addButtonWithTitle:@"Delete"];
    remove.hasDestructiveAction = YES;
    [alert addButtonWithTitle:@"Cancel"];
    [alert beginSheetModalForWindow:_window
                  completionHandler:^(NSModalResponse response) {
                      if (response != NSAlertFirstButtonReturn) {
                          return;
                      }
                      NSString* error = nil;
                      RovaConnectionStore* store = [RovaConnectionStore shared];
                      if (![store removeConnection:c error:&error]) {
                          [self showError:error];
                      }
                      if (![store connectionWithIdentifier:c.identifier]) {
                          [self dropConnection:c];
                      }
                  }];
}

- (void)dropConnection:(RovaConnection*)c {
    NSInteger i = [self indexOf:c.identifier];
    if (i < 0) {
        return;
    }
    [_items removeObjectAtIndex:i];
    if (_selected >= static_cast<NSInteger>(_items.count)) {
        _selected = static_cast<NSInteger>(_items.count) - 1;
    }
    if ([_freshId isEqualToString:c.identifier]) {
        _freshId = nil;
    }
    [self reloadList];
    [self loadForm];
}

- (void)kindChanged:(id)sender {
    RovaConnection* c = [self current];
    RovaConnectionKind kind = static_cast<RovaConnectionKind>(_kind.indexOfSelectedItem);
    if (!c || c.kind == kind) {
        return;
    }
    [self clearTestResult];
    [self readForm];
    if (!c.sql.length || [c.sql isEqualToString:[RovaConnection defaultSQLForKind:c.kind]]) {
        c.sql = [RovaConnection defaultSQLForKind:kind];
        _sql.string = c.sql;
    }
    c.kind = kind;
    c.sslMode = @"";
    [self applyKind:kind sslMode:c.sslMode];
    [self commit];
    _list.needsDisplay = YES;
}

- (void)sslChanged:(id)sender {
    [self clearTestResult];
    [self commit];
}

- (void)forgetPassword:(id)sender {
    RovaConnection* c = [self current];
    if (!c) {
        return;
    }
    NSString* error = nil;
    _password.stringValue = @"";
    if (![[RovaConnectionStore shared] setPassword:@"" forConnection:c error:&error]) {
        [self showError:error];
    }
    [self refreshPassword];
}

- (void)chooseFile:(id)sender {
    NSOpenPanel* panel = [NSOpenPanel openPanel];
    NSArray<UTType*>* types = RovaSQLiteContentTypes();
    if (types.count) {
        panel.allowedContentTypes = types;
    }
    panel.allowsOtherFileTypes = YES;
    panel.canChooseDirectories = NO;
    panel.allowsMultipleSelection = NO;
    [panel beginSheetModalForWindow:_window
                  completionHandler:^(NSModalResponse response) {
                      if (response != NSModalResponseOK || !panel.URL.isFileURL) {
                          return;
                      }
                      [self clearTestResult];
                      self->_path.stringValue = panel.URL.path;
                      RovaConnection* c = [self current];
                      if (c && (!c.name.length || [c.name isEqualToString:@"New Connection"])) {
                          self->_name.stringValue = panel.URL.lastPathComponent.stringByDeletingPathExtension;
                      }
                      [self commit];
                  }];
}

#pragma mark Test

- (void)test:(id)sender {
    if (_probeTimer || _connectTimer) {
        return;
    }
    if (![self commit]) {
        return;
    }
    RovaConnection* c = [self current];
    if (!c) {
        return;
    }
    if (c.kind == RovaConnectionKindSqlite) {
        if (!c.path.length) {
            [self showError:@"Choose a SQLite database file"];
            return;
        }
        SqliteSource probe;
        if (!probe.open(c.path.fileSystemRepresentation)) {
            [self showError:text(probe.error())];
            return;
        }
        uint32_t tables = probe.table_count();
        if (tables == 0) {
            [self showError:@"The database contains no tables"];
            return;
        }
        [self showStatus:[NSString stringWithFormat:@"Opened %@ · %u %@", c.path.lastPathComponent, tables,
                                                    tables == 1 ? @"table" : @"tables"]
                   color:NSColor.systemGreenColor
                    busy:NO];
        return;
    }
    char url[Session::kServerUrlCap];
    NSString* error = nil;
    if (!RovaBuildConnectionURL(c, _password.stringValue, url, sizeof(url), &error)) {
        [self showError:error];
        return;
    }
    static const char kPgVersion[] = "SELECT version()";
    static const char kMyVersion[] = "SELECT VERSION()";
    bool started = false;
    if (c.kind == RovaConnectionKindPostgres) {
        started = _probePg.query_async(url, StrView{kPgVersion, sizeof(kPgVersion) - 1}, &_probeStore);
        if (!started) {
            error = text(_probePg.error());
        }
    } else {
        started = _probeMy.query_async(url, StrView{kMyVersion, sizeof(kMyVersion) - 1}, &_probeStore);
        if (!started) {
            error = text(_probeMy.error());
        }
    }
    wipe(url, sizeof(url));
    if (!started) {
        [self showError:error];
        return;
    }
    _probeKind = c.kind;
    _test.enabled = NO;
    [self showStatus:@"Testing the connection…" color:nil busy:YES];
    _probeTimer = [NSTimer timerWithTimeInterval:kPollSeconds target:self selector:@selector(pollProbe:) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:_probeTimer forMode:NSRunLoopCommonModes];
}

- (void)pollProbe:(NSTimer*)timer {
    if (_probePg.loading() || _probeMy.loading()) {
        return;
    }
    [_probeTimer invalidate];
    _probeTimer = nil;
    _probePg.cancel_and_wait();
    _probeMy.cancel_and_wait();
    _test.enabled = [self current] != nil;
    LoadState state = _probeStore.load_state();
    if ((state == LoadState::Done || state == LoadState::Truncated) && _probeStore.row_count() > 0 &&
        _probeStore.column_count() > 0) {
        NSString* version = short_version(text(_probeStore.cell(0, 0).text), _probeKind);
        [self showStatus:[@"Connected · " stringByAppendingString:version] color:NSColor.systemGreenColor busy:NO];
    } else if (state == LoadState::Failed) {
        NSString* message = text(_probeStore.status_message());
        [self showError:message.length ? message : @"The connection failed"];
    } else {
        [self showError:@"The server sent no answer"];
    }
    _probeStore.release();
}

// A test result only holds for the details it ran with.
- (void)clearTestResult {
    if (_connectTimer) {
        return;
    }
    if (_probeTimer) {
        [self stopProbe];
    } else {
        [self showStatus:@"" color:nil busy:NO];
    }
}

- (void)stopProbe {
    if (!_probeTimer) {
        return;
    }
    [_probeTimer invalidate];
    _probeTimer = nil;
    _probePg.cancel_and_wait();
    _probeMy.cancel_and_wait();
    _probeStore.release();
    _test.enabled = [self current] != nil;
    [self showStatus:@"" color:nil busy:NO];
}

#pragma mark Connect

- (void)connect:(id)sender {
    if (_connectTimer) {
        return;
    }
    if (![self commit]) {
        return;
    }
    RovaConnection* c = [self current];
    if (!c) {
        return;
    }
    [self stopProbe];
    NSString* error = nil;
    if (!RovaOpenConnection(c, _password.stringValue, nil, nullptr, &error)) {
        [self showError:error];
        return;
    }
    [_delegate sheetDidOpenDatabase];
    if (c.kind == RovaConnectionKindSqlite) {
        [self endSheet];
        return;
    }
    _connect.enabled = NO;
    [self showStatus:[NSString stringWithFormat:@"Connecting to %@…", c.name.length ? c.name : c.summary] color:nil busy:YES];
    _connectTimer = [NSTimer timerWithTimeInterval:kPollSeconds target:self selector:@selector(pollConnect:) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:_connectTimer forMode:NSRunLoopCommonModes];
}

// Stays open until the server answers, so a wrong password is fixed right here.
- (void)pollConnect:(NSTimer*)timer {
    Session& session = app().session;
    TableStore& store = session.tab(kDatabaseTab).store;
    // Loaders finish the store before they clear busy, so a state read after busy() is final.
    bool busy = session.busy();
    bool failed = store.load_state() == LoadState::Failed;
    if (!failed && !store.schema_ready() && busy) {
        return;
    }
    [_connectTimer invalidate];
    _connectTimer = nil;
    _connect.enabled = [self current] != nil;
    if (failed) {
        NSString* message = text(store.status_message());
        [self showError:message.length ? message : @"The connection failed"];
        return;
    }
    [self showStatus:@"" color:nil busy:NO];
    [self endSheet];
}

- (void)close:(id)sender {
    [self endSheet];
}

@end

#pragma mark - SQL sheet

@implementation RovaSqlSheet {
    __weak id<RovaSheetDelegate> _delegate;
    NSWindow* _window;
    __weak NSWindow* _parent;
    NSTextField* _title;
    NSTextView* _sql;
    NSTextField* _status;
}

- (instancetype)initWithDelegate:(id<RovaSheetDelegate>)delegate {
    self = [super init];
    if (self) {
        _delegate = delegate;
        [self build];
    }
    return self;
}

- (void)build {
    _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 640, 380)
                                          styleMask:NSWindowStyleMaskTitled
                                            backing:NSBackingStoreBuffered
                                              defer:YES];
    _window.releasedWhenClosed = NO;
    _window.title = @"Run SQL";
    _window.identifier = @"sql.sheet";
    NSView* content = _window.contentView;

    _title = [NSTextField labelWithString:@"Run SQL"];
    _title.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
    _title.lineBreakMode = NSLineBreakByTruncatingTail;
    _title.translatesAutoresizingMaskIntoConstraints = NO;
    [_title setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                     forOrientation:NSLayoutConstraintOrientationHorizontal];
    [content addSubview:_title];

    NSScrollView* scroll = nil;
    _sql = make_sql_view(&scroll, @"sql.text", nil);
    [content addSubview:scroll];

    _status = [NSTextField wrappingLabelWithString:@""];
    _status.identifier = @"sql.status";
    _status.textColor = NSColor.systemRedColor;
    _status.maximumNumberOfLines = 2;
    _status.selectable = YES;
    _status.translatesAutoresizingMaskIntoConstraints = NO;
    [_status setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                      forOrientation:NSLayoutConstraintOrientationHorizontal];
    [content addSubview:_status];

    NSButton* cancel = [NSButton buttonWithTitle:@"Cancel" target:self action:@selector(cancel:)];
    cancel.identifier = @"sql.cancel";
    cancel.keyEquivalent = @"\e";
    NSButton* run = [NSButton buttonWithTitle:@"Run" target:self action:@selector(run:)];
    run.identifier = @"sql.run";
    run.keyEquivalent = @"\r";
    run.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    run.toolTip = @"Run (⌘↩)";
    for (NSButton* b in @[cancel, run]) {
        b.translatesAutoresizingMaskIntoConstraints = NO;
        [content addSubview:b];
    }

    [NSLayoutConstraint activateConstraints:@[
        [_title.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20],
        [_title.trailingAnchor constraintLessThanOrEqualToAnchor:content.trailingAnchor constant:-20],
        [_title.topAnchor constraintEqualToAnchor:content.topAnchor constant:16],
        [scroll.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20],
        [scroll.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20],
        [scroll.topAnchor constraintEqualToAnchor:_title.bottomAnchor constant:10],
        [scroll.bottomAnchor constraintEqualToAnchor:_status.topAnchor constant:-10],
        [_status.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20],
        [_status.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20],
        [_status.bottomAnchor constraintEqualToAnchor:run.topAnchor constant:-12],
        [run.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20],
        [run.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-16],
        [cancel.trailingAnchor constraintEqualToAnchor:run.leadingAnchor constant:-10],
        [cancel.centerYAnchor constraintEqualToAnchor:run.centerYAnchor],
    ]];
}

- (void)beginForWindow:(NSWindow*)parent {
    if (_window.sheetParent || !parent) {
        return;
    }
    Session& session = app().session;
    _parent = parent;
    NSString* label = text(session.server_label());
    if (!label.length) {
        label = session.db_kind() == DbKind::Mysql ? @"MySQL" : @"PostgreSQL";
    }
    _title.stringValue = [NSString stringWithFormat:@"Run SQL on %@", label];
    _status.stringValue = @"";
    _sql.string = text(session.server_sql());
    [_sql.undoManager removeAllActions];
    [parent beginSheet:_window completionHandler:nil];
    [_window makeFirstResponder:_sql];
    [_sql selectAll:nil];
}

- (void)run:(id)sender {
    NSString* sql = trimmed(_sql.string ?: @"");
    const char* utf8 = sql.UTF8String;
    Session& session = app().session;
    if (!utf8 || !session.run_sql(utf8)) {
        _status.stringValue = utf8 ? text(StrView{session.error(), static_cast<uint32_t>(strlen(session.error()))})
                                   : @"The query is not valid text";
        return;
    }
    [_delegate sheetDidOpenDatabase];
    [self cancel:sender];
}

- (void)cancel:(id)sender {
    NSWindow* parent = _parent;
    if (parent && _window.sheetParent) {
        [parent endSheet:_window];
    }
}

@end
