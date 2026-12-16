#import "grid_host_view.hpp"

#import <QuartzCore/QuartzCore.h>

#import "sql_editor.hpp"

#include "app_state.hpp"
#include "db/row_format.hpp"
#include "frame.hpp"
#include "render/hud.hpp"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>

using namespace rova;

namespace {

constexpr uint32_t kMaxSamples = 1u << 15;
constexpr uint64_t kIdleTrimNs = 1'000'000'000ull;
constexpr CGFloat kHudMarginPt = 8;
constexpr double kStartupWindowS = 0.5;
constexpr double kLateGapRefreshes = 1.25;
constexpr uint64_t kStalledTickNs = 250'000'000ull;

// -1 while the presented handler is pending, 0 when Metal reports the frame as not presented.
std::atomic<double> g_presented[kMaxSamples];
float g_cpu_ms[kMaxSamples];
float g_link_ms[kMaxSamples];
uint32_t g_frames = 0;
uint32_t g_link_samples = 0;

struct WindowStats {
    uint32_t late_gaps = 0;
    uint32_t missed = 0;
    uint32_t not_presented = 0;
    double longest_ms = 0;
};

// Boundaries sit at k + 0.75 refreshes, clear of the half-refresh steps ProMotion presents on.
uint32_t missed_refreshes(double gap_ms, double refresh_ms) {
    if (gap_ms <= refresh_ms * kLateGapRefreshes) {
        return 0;
    }
    double missed = std::floor(gap_ms / refresh_ms - 0.75);
    return missed < 1 ? 1 : static_cast<uint32_t>(missed);
}

const char* thermal_name(NSProcessInfoThermalState state) {
    switch (state) {
        case NSProcessInfoThermalStateNominal:
            return "nominal";
        case NSProcessInfoThermalStateFair:
            return "fair";
        case NSProcessInfoThermalStateSerious:
            return "serious";
        case NSProcessInfoThermalStateCritical:
            return "critical";
    }
    return "unknown";
}

int compare_double(const void* a, const void* b) {
    double x = *static_cast<const double*>(a);
    double y = *static_cast<const double*>(b);
    return (x > y) - (x < y);
}

int compare_float(const void* a, const void* b) {
    float x = *static_cast<const float*>(a);
    float y = *static_cast<const float*>(b);
    return (x > y) - (x < y);
}

double percentile(const double* sorted, uint32_t n, double p) {
    if (n == 0) {
        return 0;
    }
    uint32_t i = static_cast<uint32_t>(p * (n - 1) + 0.5);
    return sorted[i];
}

CGColorSpaceRef srgb() {
    static CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    return space;
}

void configure_layer(CAMetalLayer* layer, NSUInteger drawables) {
    layer.device = app().metal.device;
    layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    layer.framebufferOnly = YES;
    layer.colorspace = srgb();
    layer.maximumDrawableCount = drawables;
    layer.displaySyncEnabled = YES;
    layer.opaque = YES;
}

enum class CopyWhat : uint8_t { Cell, Row, Insert };

}  // namespace

@interface RovaGridView () <NSTextFieldDelegate>
@end

@implementation RovaGridView {
    CAMetalLayer* _hud;
    CADisplayLink* _link;
    NSTimer* _hudTimer;
    FrameStats _stats;
    char _hudText[160];
    uint32_t _hudLen;
    uint64_t _lastFrameNs;
    bool _trimmed;
    bool _autoStarted;
    bool _autoDone;
    uint64_t _autoStartNs;
    uint64_t _autoLastTickNs;
    uint64_t _autoMaxTickGapNs;
    uint32_t _autoOccludedTicks;
    NSProcessInfoThermalState _autoThermal;
    bool _windowIdPrinted;
    CGSize _lastDrawableSize;
    RovaSqlEditor* _editor;
    uint32_t _shownTab;
    uint32_t _shownQuery;
    bool _draggingSplitter;
    CGFloat _splitterGrab;
    bool _draggingSidebar;
    CGFloat _sidebarGrab;
    // One filter field for every table tab, like the editor; _filterTab is the tab whose filter it shows.
    NSTextField* _filterField;
    uint32_t _filterTab;
    // The table name field and the statement preview of the active designer tab, keyed by its query number.
    NSTextField* _nameField;
    uint32_t _nameNumber;
    NSScrollView* _previewScroll;
    NSTextView* _previewText;
    uint32_t _previewNumber;
    uint64_t _previewRevision;
    bool _designShown;
    // The field over the cell being edited; the tab is identified by its query number, which outlives a slot.
    NSTextField* _cellField;
    uint32_t _cellTab;
    uint32_t _cellNumber;
    uint64_t _cellRow;
    uint32_t _cellCol;
    NSString* _cellStart;
    bool _cellEnding;
    Arena _copyBuffer;
    // A drag in a diagram moves it under the pointer.
    bool _panning;
    NSPoint _panStart;
    double _panScrollX;
    double _panScrollY;
}

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.wantsLayer = YES;
        self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawNever;
        _shownTab = UINT32_MAX;
        _filterTab = UINT32_MAX;
    }
    return self;
}

- (CALayer*)makeBackingLayer {
    return [CAMetalLayer layer];
}

- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)wantsUpdateLayer { return YES; }
- (void)updateLayer {}
- (BOOL)acceptsFirstMouse:(NSEvent*)event { return YES; }

- (CAMetalLayer*)mainLayer { return (CAMetalLayer*)self.layer; }

#pragma mark Lifecycle

- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    NSNotificationCenter* center = [NSNotificationCenter defaultCenter];
    [center removeObserver:self];
    if (!self.window) {
        [_link invalidate];
        _link = nil;
        [_hudTimer invalidate];
        _hudTimer = nil;
        return;
    }

    Options& options = app().options;
    configure_layer([self mainLayer], options.drawables);
    if (!_hud) {
        _hud = [CAMetalLayer layer];
        configure_layer(_hud, 2);
        _hud.anchorPoint = CGPointZero;
        [[self mainLayer] addSublayer:_hud];
    }
    if (!_editor) {
        _editor = [[RovaSqlEditor alloc] initWithHost:self target:self runAction:@selector(runActiveQuery:)];
    }
    if (!_filterField) {
        _filterField = [NSTextField textFieldWithString:@""];
        _filterField.identifier = @"table.filter";
        _filterField.font = [NSFont monospacedSystemFontOfSize:12 weight:NSFontWeightRegular];
        _filterField.placeholderString = @"WHERE condition, such as id > 10  \u00B7  \u23CE applies, esc clears";
        _filterField.bezelStyle = NSTextFieldRoundedBezel;
        _filterField.usesSingleLineMode = YES;
        _filterField.cell.scrollable = YES;
        _filterField.cell.wraps = NO;
        _filterField.delegate = self;
        _filterField.hidden = YES;
        [self addSubview:_filterField];
    }
    if (!_nameField) {
        _nameField = [NSTextField textFieldWithString:@""];
        _nameField.identifier = @"design.name";
        _nameField.font = [NSFont monospacedSystemFontOfSize:12 weight:NSFontWeightRegular];
        _nameField.placeholderString = @"Table name";
        _nameField.bezelStyle = NSTextFieldRoundedBezel;
        _nameField.usesSingleLineMode = YES;
        _nameField.cell.scrollable = YES;
        _nameField.cell.wraps = NO;
        _nameField.delegate = self;
        _nameField.hidden = YES;
        [self addSubview:_nameField];
    }
    if (!_previewScroll) {
        NSColor* background = [NSColor colorWithSRGBRed:0x1E / 255.0 green:0x1F / 255.0 blue:0x23 / 255.0 alpha:1];
        _previewScroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 400, 200)];
        _previewScroll.hasVerticalScroller = YES;
        _previewScroll.autohidesScrollers = YES;
        _previewScroll.borderType = NSNoBorder;
        _previewScroll.drawsBackground = YES;
        _previewScroll.backgroundColor = background;
        _previewText = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 400, 200)];
        _previewText.identifier = @"design.preview";
        _previewText.editable = NO;
        _previewText.selectable = YES;
        _previewText.richText = NO;
        _previewText.drawsBackground = YES;
        _previewText.backgroundColor = background;
        _previewText.textContainerInset = NSMakeSize(6, 6);
        _previewText.minSize = NSMakeSize(0, 0);
        _previewText.maxSize = NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX);
        _previewText.verticallyResizable = YES;
        _previewText.horizontallyResizable = NO;
        _previewText.autoresizingMask = NSViewWidthSizable;
        _previewText.textContainer.widthTracksTextView = YES;
        _previewScroll.documentView = _previewText;
        _previewScroll.hidden = YES;
        [self addSubview:_previewScroll];
    }
    [self reloadGeometry];

    for (NSNotificationName name in @[NSWindowDidEnterFullScreenNotification, NSWindowDidExitFullScreenNotification]) {
        [center addObserver:self selector:@selector(windowGeometryChanged:) name:name object:self.window];
    }

    if (!_link) {
        _link = [self displayLinkWithTarget:self selector:@selector(tick:)];
        _link.preferredFrameRateRange = CAFrameRateRangeMake(80, 120, 120);
        [_link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    }
    if (!_hudTimer) {
        _hudTimer = [NSTimer timerWithTimeInterval:0.5 target:self selector:@selector(hudTimer:) userInfo:nil repeats:YES];
        _hudTimer.tolerance = 0.05;
        [[NSRunLoop mainRunLoop] addTimer:_hudTimer forMode:NSRunLoopCommonModes];
    }
}

- (void)windowGeometryChanged:(NSNotification*)note {
    [self reloadGeometry];
}

- (void)setFrameSize:(NSSize)size {
    [super setFrameSize:size];
    if (self.window && _hud) {
        [self reloadGeometry];
    }
}

- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    if (self.window && _hud) {
        [self reloadGeometry];
    }
}

- (void)reloadGeometry {
    NSWindow* window = self.window;
    if (!window || !_hud) {
        return;
    }
    App& a = app();
    CGFloat scale = window.backingScaleFactor;
    if (std::fabs(a.renderer.atlas().scale() - scale) > 0.01) {
        a.renderer.set_scale(static_cast<float>(scale));
        a.session.set_char_width_all(a.renderer.atlas().advance_pt());
    }

    NSSize bounds = self.bounds.size;
    CAMetalLayer* layer = [self mainLayer];
    CGSize drawable = CGSizeMake(std::round(bounds.width * scale), std::round(bounds.height * scale));
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    layer.contentsScale = scale;
    if (drawable.width != _lastDrawableSize.width || drawable.height != _lastDrawableSize.height) {
        layer.drawableSize = drawable;
        _lastDrawableSize = drawable;
    }

    _hud.contentsScale = scale;
    bool hud_resized = false;
    CGSize hud_pixels = CGSizeMake(std::round(kHudWidthPt * scale), std::round(kHudHeightPt * scale));
    if (_hud.drawableSize.width != hud_pixels.width || _hud.drawableSize.height != hud_pixels.height) {
        _hud.drawableSize = hud_pixels;
        hud_resized = true;
    }

    CGFloat top = MAX(kDefaultTopInsetPt, NSHeight(window.frame) - NSHeight(window.contentLayoutRect));
    CGFloat left = 12;
    NSButton* zoom = [window standardWindowButton:NSWindowZoomButton];
    if (zoom && !zoom.hidden && !(window.styleMask & NSWindowStyleMaskFullScreen)) {
        left = NSMaxX([zoom convertRect:zoom.bounds toView:nil]) + 12;
    }

    CGFloat y_top = (top - kHudHeightPt) / 2;
    CGFloat y = layer.geometryFlipped ? y_top : bounds.height - y_top - kHudHeightPt;
    _hud.frame = CGRectMake(bounds.width - kHudMarginPt - kHudWidthPt, y, kHudWidthPt, kHudHeightPt);
    [CATransaction commit];

    GridViewport viewport = {static_cast<float>(bounds.width), static_cast<float>(bounds.height),
                             static_cast<float>(scale),        static_cast<float>(top),
                             static_cast<float>(left),         kHudWidthPt + 16};
    a.session.set_window(viewport);
    [self syncWorkspace];
    if (hud_resized) {
        [self drawHud:YES];
    }
}

- (void)wake {
    if (_link.paused) {
        _link.paused = NO;
    }
}

- (void)syncWorkspace {
    Session& session = app().session;
    uint32_t active = session.active();
    WorkspaceLayout layout = session.layout();
    if (session.has_editor(active) && _editor) {
        uint32_t number = session.query_number(active);
        NSRect frame = NSMakeRect(layout.editor.x, layout.editor.y, layout.editor.w, layout.editor.h);
        [_editor showQuery:number dialect:session.query_dialect(active) frame:frame];
        if (number != _shownQuery) {
            [self.window makeFirstResponder:_editor.textView];
        }
        _shownQuery = number;
    } else if (_editor.isShowing) {
        NSResponder* focus = self.window.firstResponder;
        bool editing = [focus isKindOfClass:[NSView class]] && [(NSView*)focus isDescendantOf:_editor.scrollView];
        [_editor hide];
        if (editing) {
            [self.window makeFirstResponder:self];
        }
        _shownQuery = 0;
    }
    if (session.is_table_tab(active)) {
        if (active != _shownTab) {
            // Ends any editing first, so text typed for one tab never becomes the filter of another.
            [self.window makeFirstResponder:self];
        }
        _filterField.frame = NSMakeRect(layout.results.x + 6, layout.results.y + 4, layout.results.w - 12,
                                        kTableBarHeightPt - 8);
        if (_filterTab != active || _filterField.hidden) {
            StrView filter = session.table_filter(active);
            _filterField.stringValue = filter.len ? [[NSString alloc] initWithBytes:filter.ptr
                                                                             length:filter.len
                                                                           encoding:NSUTF8StringEncoding] ?: @""
                                                  : @"";
            _filterTab = active;
        }
        _filterField.hidden = NO;
    } else if (!_filterField.hidden) {
        bool editing = _filterField.currentEditor != nil;
        _filterField.hidden = YES;
        _filterTab = UINT32_MAX;
        if (editing) {
            [self.window makeFirstResponder:self];
        }
    }
    const bool designer = session.is_designer_tab(active);
    if (designer) {
        if (active != _shownTab) {
            [self.window makeFirstResponder:self];
        }
        _nameField.frame = NSMakeRect(layout.results.x + 6, layout.results.y + 4, layout.results.w - 12,
                                      kTableBarHeightPt - 8);
        const uint32_t number = session.query_number(active);
        const StrView name = session.design_name(active);
        NSString* shown = name.len ? [[NSString alloc] initWithBytes:name.ptr length:name.len encoding:NSUTF8StringEncoding] ?: @""
                                   : @"";
        // Discard Changes clears the name under the field.
        if (_nameNumber != number || _nameField.hidden || ![_nameField.stringValue isEqualToString:shown]) {
            _nameField.stringValue = shown;
            _nameNumber = number;
        }
        _nameField.hidden = NO;
        const NSRect preview = NSMakeRect(layout.editor.x, layout.editor.y, layout.editor.w, layout.editor.h);
        if (!NSEqualRects(_previewScroll.frame, preview)) {
            _previewScroll.frame = preview;
        }
        _previewScroll.hidden = NO;
        [self syncDesignPreview];
    } else if (_designShown) {
        NSResponder* focus = self.window.firstResponder;
        const bool editing = _nameField.currentEditor != nil ||
                             ([focus isKindOfClass:[NSView class]] && [(NSView*)focus isDescendantOf:_previewScroll]);
        _nameField.hidden = YES;
        _nameNumber = 0;
        _previewScroll.hidden = YES;
        _previewNumber = 0;
        if (editing) {
            [self.window makeFirstResponder:self];
        }
    }
    _designShown = designer;
    if ([self editingCell]) {
        if (active != _cellTab || session.query_number(active) != _cellNumber) {
            [self endCellEdit:YES];
        } else {
            [self positionCellField];
        }
    }
    _shownTab = active;
    [self.window invalidateCursorRectsForView:self];
    session.active_grid().mark_dirty();
    [self wake];
}

- (void)runActiveQuery:(id)sender {
    Session& session = app().session;
    uint32_t active = session.active();
    if (session.is_diagram_tab(active)) {
        session.reload_diagram(active);
        [self wake];
        return;
    }
    if (session.is_designer_tab(active)) {
        return;
    }
    if (session.is_table_tab(active)) {
        [self endCellEdit:YES];
        [self afterDiscardingEditsOf:active verb:@"Reload" then:^{
            app().session.reload_table(active);
            app().session.tab(active).grid.mark_dirty();
            [self wake];
        }];
        return;
    }
    if (!session.is_query_tab(active)) {
        return;
    }
    NSString* reason = nil;
    NSString* sql = [_editor sqlToRun:&reason];
    const char* utf8 = sql.UTF8String;
    if (!utf8) {
        session.set_query_note(active, reason.UTF8String ?: "Enter a query");
    } else {
        session.run_query(active, StrView{utf8, static_cast<uint32_t>(strlen(utf8))});
    }
    session.active_grid().mark_dirty();
    [self wake];
}

- (void)closeQueryAtIndex:(uint32_t)index {
    Session& session = app().session;
    uint32_t number = session.query_number(index);
    if (!session.close_tab(index)) {
        return;
    }
    [self forgetClosedQuery:number];
    [self syncWorkspace];
}

- (void)forgetClosedQuery:(uint32_t)number {
    [_editor forgetQuery:number];
    if (number == _shownQuery) {
        _shownQuery = 0;
    }
}

- (void)requestCloseQueryAtIndex:(uint32_t)index {
    Session& session = app().session;
    if (session.applying_edits(index)) {
        session.set_query_note(index, session.is_designer_tab(index) ? "The table is being created, \u2318. stops it"
                                                                     : "The changes are being applied, \u2318. stops them");
        [self wake];
        return;
    }
    if (session.pending_edits(index) > 0) {
        [self endCellEdit:YES];
        [self afterDiscardingEditsOf:index verb:@"Close" then:^{
            [self requestCloseQueryAtIndex:index];
        }];
        return;
    }
    if (!session.has_open_transaction(index)) {
        [self closeQueryAtIndex:index];
        return;
    }
    if (self.window.attachedSheet) {
        return;
    }
    // Commit needs the tab idle; a running or failed transaction can only roll back.
    bool can_commit = !session.transaction_failed(index) && !session.query_running(index);
    uint32_t number = session.query_number(index);
    NSAlert* alert = [[NSAlert alloc] init];
    StrView schema{};
    StrView object{};
    NSString* name = session.table_of(index, &schema, &object)
                         ? [[NSString alloc] initWithBytes:object.ptr length:object.len encoding:NSUTF8StringEncoding]
                         : nil;
    alert.messageText = name ? [NSString stringWithFormat:@"The %@ tab has an open transaction", name]
                             : [NSString stringWithFormat:@"Query %u has an open transaction", number];
    alert.informativeText = can_commit ? @"Commit it before the tab closes, or roll it back."
                                       : @"Closing the tab rolls it back.";
    if (can_commit) {
        [alert addButtonWithTitle:@"Commit and Close"].identifier = @"query.close.commit";
    }
    [alert addButtonWithTitle:@"Roll Back and Close"].identifier = @"query.close.rollback";
    [alert addButtonWithTitle:@"Cancel"].identifier = @"query.close.cancel";
    alert.window.identifier = @"query.close.alert";
    [alert beginSheetModalForWindow:self.window
                  completionHandler:^(NSModalResponse response) {
                      Session& s = app().session;
                      uint32_t at = index;
                      if (s.query_number(at) != number) {
                          return;
                      }
                      NSModalResponse rollback = can_commit ? NSAlertSecondButtonReturn : NSAlertFirstButtonReturn;
                      if (can_commit && response == NSAlertFirstButtonReturn) {
                          if (!s.commit_and_close(at)) {
                              s.set_query_note(at, "Could not commit, the tab stays open");
                          }
                          [self wake];
                      } else if (response == rollback) {
                          [self closeQueryAtIndex:at];
                      }
                  }];
}

// Runs the block at once, or once the user agreed to drop the pending edits of a table tab.
- (void)afterDiscardingEditsOf:(uint32_t)index verb:(NSString*)verb then:(void (^)(void))block {
    Session& session = app().session;
    const uint32_t pending = session.pending_edits(index);
    if (pending == 0) {
        block();
        return;
    }
    if (session.applying_edits(index)) {
        session.set_query_note(index, session.is_designer_tab(index) ? "The table is being created, \u2318. stops it"
                                                                     : "The changes are being applied, \u2318. stops them");
        [self wake];
        return;
    }
    if (self.window.attachedSheet) {
        return;
    }
    const uint32_t number = session.query_number(index);
    NSAlert* alert = [[NSAlert alloc] init];
    if (session.is_designer_tab(index)) {
        const StrView design = session.design_name(index);
        NSString* name = design.len ? [[NSString alloc] initWithBytes:design.ptr
                                                               length:design.len
                                                             encoding:NSUTF8StringEncoding]
                                    : nil;
        alert.messageText = name ? [NSString stringWithFormat:@"Discard the design of %@?", name]
                                 : @"Discard the new table design?";
        alert.informativeText = @"The table has not been created. Apply Changes (\u2318S) creates it.";
    } else {
        StrView schema{};
        StrView object{};
        session.table_of(index, &schema, &object);
        NSString* name = [[NSString alloc] initWithBytes:object.ptr length:object.len encoding:NSUTF8StringEncoding];
        alert.messageText = [NSString stringWithFormat:@"Discard %u %@ to %@?", pending,
                                                       pending == 1 ? @"change" : @"changes", name ?: @"the table"];
        alert.informativeText = @"They have not been applied. Apply Changes (\u2318S) writes them to the database.";
    }
    [alert addButtonWithTitle:[NSString stringWithFormat:@"Discard and %@", verb]].identifier = @"edits.discard";
    [alert addButtonWithTitle:@"Cancel"].identifier = @"edits.cancel";
    alert.window.identifier = @"edits.alert";
    [alert beginSheetModalForWindow:self.window
                  completionHandler:^(NSModalResponse response) {
                      Session& s = app().session;
                      if (s.query_number(index) != number || response != NSAlertFirstButtonReturn ||
                          !s.discard_edits(index)) {
                          // The filter field shows the filter in force again.
                          if ([verb isEqualToString:@"Filter"]) {
                              self->_filterTab = UINT32_MAX;
                          }
                          [self syncWorkspace];
                          return;
                      }
                      block();
                  }];
}

#pragma mark Table designer

// One string per change of the design, never per frame.
- (void)syncDesignPreview {
    Session& session = app().session;
    const uint32_t active = session.active();
    if (!session.is_designer_tab(active)) {
        return;
    }
    uint64_t revision = 0;
    const StrView text = session.design_preview(active, &revision);
    const uint32_t number = session.query_number(active);
    if (number == _previewNumber && revision == _previewRevision) {
        return;
    }
    _previewNumber = number;
    _previewRevision = revision;
    NSString* string = text.len ? [[NSString alloc] initWithBytes:text.ptr length:text.len encoding:NSUTF8StringEncoding]
                                : nil;
    _previewText.string = string ?: @"";
    _previewText.font = [NSFont monospacedSystemFontOfSize:12 weight:NSFontWeightRegular];
    _previewText.textColor = [NSColor colorWithSRGBRed:0xD7 / 255.0 green:0xDA / 255.0 blue:0xE0 / 255.0 alpha:1];
}

- (void)focusDesignName {
    if (app().session.is_designer_tab(app().session.active()) && !_nameField.hidden) {
        [self.window makeFirstResponder:_nameField];
    }
}

- (void)controlTextDidChange:(NSNotification*)note {
    if (note.object != _nameField) {
        return;
    }
    Session& session = app().session;
    const uint32_t active = session.active();
    if (!session.is_designer_tab(active) || session.query_number(active) != _nameNumber) {
        return;
    }
    NSString* value = _nameField.stringValue ?: @"";
    const char* utf8 = value.UTF8String ?: "";
    const NSUInteger len = [value lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    if (!session.set_design_name(active, StrView{utf8, static_cast<uint32_t>(len)})) {
        const StrView name = session.design_name(active);
        _nameField.stringValue = name.len ? [[NSString alloc] initWithBytes:name.ptr
                                                                      length:name.len
                                                                    encoding:NSUTF8StringEncoding] ?: @""
                                          : @"";
    }
    [self syncDesignPreview];
    [self wake];
}

- (void)afterDesignChange {
    [self syncDesignPreview];
    app().session.active_grid().mark_dirty();
    [self wake];
}

- (void)insertDesignColumnAt:(uint64_t)at {
    [self endCellEdit:YES];
    Session& session = app().session;
    const uint32_t active = session.active();
    const int64_t row = session.insert_design_column(active, at);
    if (row >= 0) {
        session.active_grid().set_cursor(static_cast<uint64_t>(row), kDesignName);
        [self.window makeFirstResponder:self];
        [self beginCellEdit];
    }
    [self afterDesignChange];
}

- (void)addDesignColumn:(id)sender {
    [self insertDesignColumnAt:app().session.active_tab().store.row_count()];
}

- (void)insertDesignColumn:(id)sender {
    [self insertDesignColumnAt:app().session.active_grid().cursor_row()];
}

- (void)deleteDesignColumn:(id)sender {
    [self endCellEdit:NO];
    Session& session = app().session;
    session.remove_design_column(session.active(), session.active_grid().cursor_row());
    [self afterDesignChange];
}

- (void)moveDesignColumn:(int)direction {
    [self endCellEdit:YES];
    Session& session = app().session;
    session.move_design_column(session.active(), session.active_grid().cursor_row(), direction);
    [self afterDesignChange];
}

- (void)moveDesignColumnUp:(id)sender {
    [self moveDesignColumn:-1];
}

- (void)moveDesignColumnDown:(id)sender {
    [self moveDesignColumn:1];
}

- (void)toggleDesignColumn:(NSMenuItem*)sender {
    [self endCellEdit:YES];
    Session& session = app().session;
    session.toggle_design_cell(session.active(), session.active_grid().cursor_row(), static_cast<uint32_t>(sender.tag));
    [self afterDesignChange];
}

- (NSMenu*)designMenuAt:(uint64_t)row col:(uint32_t)col {
    Session& session = app().session;
    const uint32_t active = session.active();
    NSMenu* menu = [[NSMenu alloc] initWithTitle:@""];
    if (session.can_edit_cell(active, row, col)) {
        [menu addItemWithTitle:@"Edit Cell" action:@selector(editCell:) keyEquivalent:@""].target = self;
    }
    struct Switch {
        NSString* title;
        uint32_t col;
    };
    const Switch switches[] = {{@"Not Null", kDesignNotNull}, {@"Key", kDesignKey}, {@"Auto Increment", kDesignAutoIncrement}};
    for (const Switch& sw : switches) {
        NSMenuItem* item = [menu addItemWithTitle:sw.title action:@selector(toggleDesignColumn:) keyEquivalent:@""];
        item.target = self;
        item.tag = sw.col;
        const Cell cell = session.tab(active).store.cell(row, sw.col);
        item.state = cell.text.len > 0 ? NSControlStateValueOn : NSControlStateValueOff;
    }
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItemWithTitle:@"Add Column" action:@selector(addDesignColumn:) keyEquivalent:@""].target = self;
    [menu addItemWithTitle:@"Insert Column" action:@selector(insertDesignColumn:) keyEquivalent:@""].target = self;
    [menu addItemWithTitle:@"Delete Column" action:@selector(deleteDesignColumn:) keyEquivalent:@""].target = self;
    [menu addItemWithTitle:@"Move Column Up" action:@selector(moveDesignColumnUp:) keyEquivalent:@""].target = self;
    [menu addItemWithTitle:@"Move Column Down" action:@selector(moveDesignColumnDown:) keyEquivalent:@""].target = self;
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@""].target = self;
    return menu;
}

#pragma mark Cell editing

- (BOOL)beginCellEdit {
    return [self beginCellEditTyping:nil];
}

// With a key, the field starts empty and its editor takes the key, so an input method composes it as usual.
- (BOOL)beginCellEditTyping:(NSEvent*)key {
    Session& session = app().session;
    const uint32_t active = session.active();
    GridView& grid = session.active_grid();
    const uint64_t row = grid.cursor_row();
    const uint32_t col = grid.cursor_col();
    StrView text{};
    bool null = false;
    if (!key && session.design_toggles(active, col)) {
        session.toggle_design_cell(active, row, col);
        [self syncDesignPreview];
        [self wake];
        return YES;
    }
    if (const char* why = session.edit_refusal(active, row, col)) {
        session.set_query_note(active, why);
        [self wake];
        return NO;
    }
    if (!session.cell_text(active, row, col, &text, &null)) {
        return NO;
    }
    grid.set_cursor(row, col);
    if (!_cellField) {
        _cellField = [NSTextField textFieldWithString:@""];
        _cellField.identifier = @"table.cell";
        _cellField.font = [NSFont monospacedSystemFontOfSize:12 weight:NSFontWeightRegular];
        _cellField.bezeled = NO;
        _cellField.bordered = YES;
        _cellField.focusRingType = NSFocusRingTypeNone;
        _cellField.cell.scrollable = YES;
        _cellField.cell.wraps = NO;
        _cellField.delegate = self;
        [self addSubview:_cellField];
    }
    _cellField.stringValue = null ? @""
                                  : [[NSString alloc] initWithBytes:text.ptr
                                                              length:text.len
                                                            encoding:NSUTF8StringEncoding] ?: @"";
    _cellField.placeholderString = null ? @"NULL" : nil;
    _cellStart = null ? nil : _cellField.stringValue;
    if (key) {
        _cellField.stringValue = @"";
    }
    _cellTab = active;
    _cellNumber = session.query_number(active);
    _cellRow = row;
    _cellCol = col;
    [self positionCellField];
    _cellField.hidden = NO;
    [self.window makeFirstResponder:_cellField];
    if (key) {
        [_cellField.currentEditor keyDown:key];
    } else {
        [_cellField.currentEditor selectAll:nil];
    }
    [self wake];
    return YES;
}

// A key that types text on a cell of a table tab starts an edit with it, as in a spreadsheet.
- (BOOL)typeStartsCellEdit:(NSEvent*)event {
    Session& session = app().session;
    const uint32_t active = session.active();
    if (session.prompt_active() || session.sidebar_focused() ||
        !(session.is_table_tab(active) || session.is_designer_tab(active)) ||
        (event.modifierFlags & NSEventModifierFlagControl) || event.characters.length == 0) {
        return NO;
    }
    const unichar first = [event.characters characterAtIndex:0];
    if (session.design_toggles(active, session.active_grid().cursor_col())) {
        return first == ' ' && [self beginCellEdit];
    }
    // Control characters (Return, Tab, Esc, Backspace) and the function key range (arrows, Home, F1) navigate.
    if (first < 0x20 || first == 0x7F || (first >= 0xF700 && first <= 0xF8FF)) {
        return NO;
    }
    // Elsewhere a digit still opens Go to Row.
    GridView& grid = session.active_grid();
    if (!session.can_edit_cell(session.active(), grid.cursor_row(), grid.cursor_col())) {
        return NO;
    }
    return [self beginCellEditTyping:event];
}

- (void)positionCellField {
    Session& session = app().session;
    RectPt r{};
    if (!session.tab(_cellTab).grid.cell_rect(_cellRow, _cellCol, &r)) {
        return;
    }
    const WorkspaceLayout layout = session.layout();
    _cellField.frame = NSMakeRect(layout.results.x + r.x, layout.results.y + r.y, r.w, r.h);
}

- (BOOL)editingCell {
    return _cellField && !_cellField.hidden;
}

// Ends the edit; commit records the typed text unless it is what the cell showed, so an untouched NULL stays NULL.
- (void)endCellEdit:(BOOL)commit {
    if (![self editingCell] || _cellEnding) {
        return;
    }
    _cellEnding = true;
    Session& session = app().session;
    NSString* value = _cellField.stringValue ?: @"";
    const bool unchanged = _cellStart ? [value isEqualToString:_cellStart] : value.length == 0;
    if (commit && !unchanged && session.query_number(_cellTab) == _cellNumber) {
        const char* utf8 = value.UTF8String ?: "";
        const NSUInteger len = [value lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
        session.edit_cell(_cellTab, _cellRow, _cellCol, StrView{utf8, static_cast<uint32_t>(len)}, false);
        [self syncDesignPreview];
    }
    const bool focused = _cellField.currentEditor != nil;
    _cellField.hidden = YES;
    if (focused) {
        [self.window makeFirstResponder:self];
    }
    _cellEnding = false;
    session.active_grid().mark_dirty();
    [self wake];
}

- (void)controlTextDidEndEditing:(NSNotification*)note {
    if (note.object == _cellField) {
        [self endCellEdit:YES];
    }
}

- (void)setCellNull:(id)sender {
    Session& session = app().session;
    GridView& grid = session.active_grid();
    session.edit_cell(session.active(), grid.cursor_row(), grid.cursor_col(), StrView{nullptr, 0}, true);
    [self wake];
}

- (void)setCellEmpty:(id)sender {
    Session& session = app().session;
    GridView& grid = session.active_grid();
    session.edit_cell(session.active(), grid.cursor_row(), grid.cursor_col(), StrView{"", 0}, false);
    [self wake];
}

- (void)revertCell:(id)sender {
    Session& session = app().session;
    GridView& grid = session.active_grid();
    session.revert_cell(session.active(), grid.cursor_row(), grid.cursor_col());
    [self wake];
}

- (void)editCell:(id)sender {
    [self beginCellEdit];
}

#pragma mark Frame loop

- (void)tick:(CADisplayLink*)link {
    @autoreleasepool {
        App& a = app();
        Options& options = a.options;
        Session& session = a.session;
        uint64_t now = monotonic_ns();

        if (options.print_window_id && !_windowIdPrinted && self.window.isVisible) {
            _windowIdPrinted = true;
            printf("window-id %ld\n", static_cast<long>(self.window.windowNumber));
            fflush(stdout);
        }

        // Sampled before refresh() so a load that ends in between still gets its final frame drawn.
        bool busy = session.busy();
        if (session.active() != _shownTab) {
            [self syncWorkspace];
        }
        bool changed = session.refresh();
        // A created table turns its designer tab into a table tab.
        if (session.is_designer_tab(session.active()) != _designShown) {
            [self syncWorkspace];
        } else if (_designShown) {
            [self syncDesignPreview];
        }
        uint32_t closed = 0;
        bool any_closed = false;
        while (session.take_closed_query(&closed)) {
            [self forgetClosedQuery:closed];
            any_closed = true;
        }
        if (any_closed) {
            [self syncWorkspace];
        }
        GridView& grid = session.active_grid();
        if (changed) {
            grid.mark_dirty();
        }

        bool autoscrolling = options.autoscroll_seconds > 0 && !_autoDone;
        if (autoscrolling) {
            autoscrolling = [self stepAutoscroll:now link:link];
        }

        if (grid.dirty()) {
            [self renderMain:now];
        } else if (!autoscrolling) {
            if (_lastFrameNs && now - _lastFrameNs > kIdleTrimNs) {
                [self trimDrawables];
                if (!busy) {
                    link.paused = YES;
                }
            }
        }
    }
}

- (void)renderMain:(uint64_t)now {
    App& a = app();
    id<CAMetalDrawable> drawable = [[self mainLayer] nextDrawable];
    if (!drawable) {
        return;
    }
    GridFrameInfo info;
    uint32_t width = static_cast<uint32_t>(drawable.texture.width);
    uint32_t height = static_cast<uint32_t>(drawable.texture.height);
    if (!render_grid_frame(a.renderer, a.session, nil, drawable, width, height, false, &info)) {
        return;
    }
    _stats.add_frame(info.cpu_ms);
    _lastFrameNs = monotonic_ns();
    _trimmed = false;

    if (_autoStarted && !_autoDone && g_frames < kMaxSamples) {
        uint32_t index = g_frames++;
        g_presented[index].store(-1.0, std::memory_order_relaxed);
        g_cpu_ms[index] = static_cast<float>(info.cpu_ms);
        [drawable addPresentedHandler:^(id<MTLDrawable> presented) {
            g_presented[index].store(presented.presentedTime, std::memory_order_release);
        }];
    }
}

- (void)trimDrawables {
    if (_trimmed || app().options.no_trim) {
        return;
    }
    _trimmed = true;
    CAMetalLayer* layer = [self mainLayer];
    CGSize size = layer.drawableSize;
    if (size.height < 2) {
        return;
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    layer.drawableSize = CGSizeMake(size.width, size.height - 1);
    layer.drawableSize = size;
    [CATransaction commit];
}

#pragma mark HUD

- (void)hudTimer:(NSTimer*)timer {
    [self drawHud:NO];
}

- (void)drawHud:(BOOL)force {
    if (!_hud || !self.window) {
        return;
    }
    @autoreleasepool {
        App& a = app();
        uint64_t now = monotonic_ns();
        _stats.sample_footprint(now, 400'000'000ull);
        uint64_t rows = a.session.active_tab().store.row_count();
        char text[sizeof(_hudText)];
        uint32_t len = format_hud(text, sizeof(text), rows, _stats.footprint_mb, _stats.frame_ms_ema);
        if (!force && len == _hudLen && memcmp(text, _hudText, len) == 0) {
            return;
        }
        id<CAMetalDrawable> drawable = [_hud nextDrawable];
        if (!drawable) {
            return;
        }
        const float viewport[4] = {0, 0, static_cast<float>(drawable.texture.width),
                                   static_cast<float>(drawable.texture.height)};
        if (render_hud_frame(a.renderer, StrView{text, len}, nil, drawable, viewport, true, false)) {
            memcpy(_hudText, text, len);
            _hudLen = len;
        }
    }
}

#pragma mark Autoscroll

- (BOOL)stepAutoscroll:(uint64_t)now link:(CADisplayLink*)link {
    App& a = app();
    Session& session = a.session;
    NSWindow* window = self.window;
    bool visible = window.isVisible && (window.occlusionState & NSWindowOcclusionStateVisible);
    if (!_autoStarted) {
        if (!visible || !window.screen || session.busy() || session.active_tab().store.row_count() == 0) {
            return YES;
        }
        _autoStarted = true;
        _autoStartNs = now;
        _autoThermal = [NSProcessInfo processInfo].thermalState;
    } else {
        _autoMaxTickGapNs = std::max(_autoMaxTickGapNs, now - _autoLastTickNs);
        if (!visible) {
            _autoOccludedTicks++;
        }
    }
    _autoLastTickNs = now;
    if (g_link_samples < kMaxSamples) {
        g_link_ms[g_link_samples++] = static_cast<float>((link.targetTimestamp - link.timestamp) * 1000.0);
    }
    GridView& grid = session.active_grid();
    double t = static_cast<double>(now - _autoStartNs) / 1e9 / a.options.autoscroll_seconds;
    bool last = t >= 1.0;
    double eased = last ? 1.0 : 0.5 - 0.5 * std::cos(M_PI * t);
    grid.scroll_by(0, eased * grid.max_scroll_y() - grid.scroll_y());
    if (last) {
        _autoDone = true;
        [self performSelector:@selector(finishAutoscroll) withObject:nil afterDelay:0.4];
    }
    return YES;
}

// Exit code 0 pass, 1 frames missed or not presented, 2 run invalid.
- (void)finishAutoscroll {
    App& a = app();
    double scrolling_footprint = process_footprint_mb();
    NSWindow* window = self.window;
    NSProcessInfo* process = [NSProcessInfo processInfo];
    _autoThermal = std::max(_autoThermal, process.thermalState);

    qsort(g_link_ms, g_link_samples, sizeof(float), compare_float);
    double link_ms = g_link_samples ? g_link_ms[g_link_samples / 2] : 0;
    double screen_fps = window.screen ? static_cast<double>(window.screen.maximumFramesPerSecond) : 0;
    double refresh = screen_fps > 0 ? 1000.0 / screen_fps : link_ms > 0 ? link_ms : 1000.0 / 60;

    double intervals[kMaxSamples];
    uint32_t interval_count = 0;
    uint32_t presented = 0;
    uint32_t pending = 0;
    uint32_t span_not_presented = 0;
    WindowStats startup;
    WindowStats steady;
    double first = 0;
    double previous = 0;
    for (uint32_t i = 0; i < g_frames; i++) {
        double t = g_presented[i].load(std::memory_order_acquire);
        if (t < 0) {
            pending++;
            continue;
        }
        if (t == 0) {
            span_not_presented++;
            continue;
        }
        presented++;
        if (first == 0) {
            first = t;
            startup.not_presented += span_not_presented;
        } else {
            double gap = (t - previous) * 1000.0;
            intervals[interval_count++] = gap;
            WindowStats& w = t - first < kStartupWindowS ? startup : steady;
            uint32_t missed = missed_refreshes(gap, refresh);
            w.late_gaps += missed > 0;
            w.missed += missed;
            w.not_presented += span_not_presented;
            w.longest_ms = std::max(w.longest_ms, gap);
        }
        span_not_presented = 0;
        previous = t;
    }
    steady.not_presented += span_not_presented;
    double steady_s = previous - first > kStartupWindowS ? previous - first - kStartupWindowS : 0;
    qsort(intervals, interval_count, sizeof(double), compare_double);

    double cpu[kMaxSamples];
    for (uint32_t i = 0; i < g_frames; i++) {
        cpu[i] = g_cpu_ms[i];
    }
    qsort(cpu, g_frames, sizeof(double), compare_double);

    char invalid[160] = "";
    if (_autoOccludedTicks > 0) {
        snprintf(invalid, sizeof(invalid), "window occluded for %u ticks", _autoOccludedTicks);
    } else if (_autoMaxTickGapNs > kStalledTickNs) {
        snprintf(invalid, sizeof(invalid), "display link stalled %.0f ms", static_cast<double>(_autoMaxTickGapNs) / 1e6);
    } else if (pending > 0) {
        snprintf(invalid, sizeof(invalid), "%u presented handlers still pending", pending);
    } else if (presented < 2) {
        snprintf(invalid, sizeof(invalid), "fewer than 2 frames presented");
    }
    bool valid = invalid[0] == 0;
    bool pass = startup.missed + steady.missed + startup.not_presented + steady.not_presented == 0;

    CGSize drawable = [self mainLayer].drawableSize;
    printf("autoscroll %.1f s, %llu rows, drawable %.0fx%.0f px @%.0fx, %lu drawables, screen %.0f Hz, thermal %s, low power %s\n",
           a.options.autoscroll_seconds, static_cast<unsigned long long>(a.session.active_tab().store.row_count()),
           drawable.width, drawable.height, window.backingScaleFactor,
           static_cast<unsigned long>([self mainLayer].maximumDrawableCount), screen_fps, thermal_name(_autoThermal),
           process.lowPowerModeEnabled ? "on" : "off");
    printf("refresh-ms %.3f from the screen, display link median %.3f\n", refresh, link_ms);
    printf("frames rendered %u, presented %u, reported not presented by Metal %u\n", g_frames, presented,
           startup.not_presented + steady.not_presented);
    printf("presented-interval-ms p50 %.2f p99 %.2f max %.2f\n", percentile(intervals, interval_count, 0.5),
           percentile(intervals, interval_count, 0.99), interval_count ? intervals[interval_count - 1] : 0.0);
    printf("startup first %.1f s: %u late gaps, %u missed refreshes, %u not presented, longest gap %.1f ms\n",
           kStartupWindowS, startup.late_gaps, startup.missed, startup.not_presented, startup.longest_ms);
    printf("steady %.1f s: %u late gaps, %u missed refreshes, %u not presented, longest gap %.1f ms\n", steady_s,
           steady.late_gaps, steady.missed, steady.not_presented, steady.longest_ms);
    printf("cpu-frame-ms p50 %.3f p99 %.3f max %.3f\n", percentile(cpu, g_frames, 0.5), percentile(cpu, g_frames, 0.99),
           g_frames ? cpu[g_frames - 1] : 0.0);
    printf("footprint-scrolling-mb %.1f\n", scrolling_footprint);
    printf("run-valid %s%s\n", valid ? "yes" : "no, ", invalid);
    printf("result %s\n", !valid ? "invalid" : pass ? "pass" : "fail");
    printf("autoscroll-summary valid=%d pass=%d refresh_ms=%.3f link_ms=%.3f frames=%u presented=%u "
           "startup_late=%u startup_missed=%u startup_not_presented=%u steady_late=%u steady_missed=%u "
           "steady_not_presented=%u steady_s=%.2f longest_gap_ms=%.1f cpu_p50_ms=%.3f cpu_p99_ms=%.3f "
           "footprint_scrolling_mb=%.1f\n",
           valid, pass, refresh, link_ms, g_frames, presented, startup.late_gaps, startup.missed,
           startup.not_presented, steady.late_gaps, steady.missed, steady.not_presented, steady_s,
           std::max(startup.longest_ms, steady.longest_ms), percentile(cpu, g_frames, 0.5),
           percentile(cpu, g_frames, 0.99), scrolling_footprint);
    fflush(stdout);

    int code = !valid ? 2 : pass ? 0 : 1;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        printf("footprint-idle-mb %.1f\n", process_footprint_mb());
        fflush(stdout);
        exit(code);
    });
}

#pragma mark Input

- (BOOL)inSidebar:(NSPoint)point {
    Session& session = app().session;
    WorkspaceLayout layout = session.layout();
    return session.sidebar_shown() && NSPointInRect(point, NSMakeRect(layout.sidebar.x, layout.sidebar.y,
                                                                         layout.sidebar.w, layout.sidebar.h));
}

- (void)scrollWheel:(NSEvent*)event {
    double dx = event.scrollingDeltaX;
    double dy = event.scrollingDeltaY;
    if (!event.hasPreciseScrollingDeltas) {
        dx *= kRowHeightPt * 3;
        dy *= kRowHeightPt * 3;
    }
    Session& session = app().session;
    [self endCellEdit:YES];
    if ([self inSidebar:[self convertPoint:event.locationInWindow fromView:nil]]) {
        session.sidebar_view().scroll_by(-dy);
        session.active_grid().mark_dirty();
    } else if (session.shows_diagram()) {
        session.diagram_view(session.active()).scroll_by(-dx, -dy);
        session.active_grid().mark_dirty();
    } else {
        session.active_grid().scroll_by(-dx, -dy);
    }
    [self wake];
}

// A point of the results area in its own coordinates; NO outside it.
- (BOOL)resultsPoint:(NSPoint)point x:(float*)x y:(float*)y {
    WorkspaceLayout layout = app().session.layout();
    *x = static_cast<float>(point.x - layout.results.x);
    *y = static_cast<float>(point.y - layout.results.y);
    return *x >= 0 && *y >= 0 && *x < layout.results.w && *y < layout.results.h;
}

// A click selects the box under it and starts a drag; a double click opens its table.
- (void)diagramMouseDown:(NSEvent*)event at:(NSPoint)point {
    Session& session = app().session;
    const uint32_t active = session.active();
    float x = 0;
    float y = 0;
    if (![self resultsPoint:point x:&x y:&y]) {
        return;
    }
    ErView& view = session.diagram_view(active);
    const uint32_t box = view.box_at(x, y);
    session.select_diagram_box(active, box);
    [self wake];
    if (box != kNoBox && event.clickCount == 2) {
        [self openDiagramBox:box];
        return;
    }
    _panning = true;
    _panStart = point;
    _panScrollX = view.scroll_x();
    _panScrollY = view.scroll_y();
}

- (void)openDiagramBox:(uint32_t)box {
    Session& session = app().session;
    if (!session.open_diagram_box(session.active(), box)) {
        NSBeep();
    }
    [self syncWorkspace];
}

- (void)openDiagramTable:(id)sender {
    Session& session = app().session;
    [self openDiagramBox:session.diagram_selection(session.active())];
}

// A click in the sidebar selects, opens or toggles; returns NO outside it.
- (BOOL)sidebarMouseDown:(NSEvent*)event at:(NSPoint)point {
    if (![self inSidebar:point]) {
        return NO;
    }
    Session& session = app().session;
    WorkspaceLayout layout = session.layout();
    [self.window makeFirstResponder:self];
    const float x = static_cast<float>(point.x - layout.sidebar.x);
    const float y = static_cast<float>(point.y - layout.sidebar.y);
    uint32_t row = 0;
    bool on_disclosure = false;
    const uint32_t active = session.active();
    if (session.sidebar_view().hit_test(x, y, &row, &on_disclosure)) {
        session.sidebar_click(row, on_disclosure, static_cast<uint32_t>(event.clickCount));
    } else {
        session.set_sidebar_focused(true);
    }
    if (session.active() != active) {
        [self syncWorkspace];
    }
    session.active_grid().mark_dirty();
    [self wake];
    return YES;
}

- (void)mouseDown:(NSEvent*)event {
    NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
    float x = static_cast<float>(point.x);
    float y = static_cast<float>(point.y);
    Session& session = app().session;
    WorkspaceLayout layout = session.layout();
    ChromeHit hit = session.chrome_view().hit_test(x, y);
    switch (hit.kind) {
        case ChromeHitKind::Tab:
            session.select_tab(session.tab_at(hit.tab));
            [self syncWorkspace];
            return;
        case ChromeHitKind::CloseTab:
            [self requestCloseQueryAtIndex:session.tab_at(hit.tab)];
            return;
        case ChromeHitKind::AddTab:
            [NSApp sendAction:@selector(newQuery:) to:nil from:self];
            return;
        case ChromeHitKind::Splitter:
            _draggingSplitter = true;
            _splitterGrab = point.y - layout.splitter.y;
            return;
        case ChromeHitKind::SidebarSplitter:
            _draggingSidebar = true;
            _sidebarGrab = point.x - (layout.sidebar.x + layout.sidebar.w);
            return;
        case ChromeHitKind::None:
            break;
    }
    if (y < layout.tab_bar.h) {
        if (event.clickCount == 2) {
            NSString* action = [[NSUserDefaults standardUserDefaults] stringForKey:@"AppleActionOnDoubleClick"];
            if ([action isEqualToString:@"Minimize"]) {
                [self.window performMiniaturize:nil];
            } else if (![action isEqualToString:@"None"]) {
                [self.window performZoom:nil];
            }
        } else {
            [self.window performWindowDragWithEvent:event];
        }
        return;
    }
    if ([self sidebarMouseDown:event at:point]) {
        return;
    }
    [self.window makeFirstResponder:self];
    session.set_sidebar_focused(false);
    if (session.shows_diagram()) {
        [self diagramMouseDown:event at:point];
        return;
    }
    GridView& grid = session.active_grid();
    uint64_t row;
    uint32_t col;
    const float gx = x - layout.results.x;
    const float gy = y - layout.results.y;
    const float header_top = grid.viewport().top_inset_pt;
    // The header row has no hit test of its own, so the column comes from the first body row under it.
    if (session.is_table_tab(session.active()) && gy >= header_top && gy < header_top + kHeaderHeightPt &&
        grid.hit_test_cell(gx, header_top + kHeaderHeightPt + 0.5f, &row, &col)) {
        const uint32_t active = session.active();
        [self afterDiscardingEditsOf:active verb:@"Sort" then:^{
            app().session.sort_table(active, col);
            [self wake];
        }];
        return;
    }
    if (session.shows_grid() && grid.hit_test_cell(gx, gy, &row, &col)) {
        grid.set_cursor(row, col);
        if (event.clickCount == 2 && (session.is_table_tab(session.active()) || session.is_designer_tab(session.active()))) {
            [self beginCellEdit];
            return;
        }
    }
    [self wake];
}

- (void)mouseDragged:(NSEvent*)event {
    NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
    Session& session = app().session;
    if (_draggingSidebar) {
        session.set_sidebar_width(static_cast<float>(point.x - _sidebarGrab));
        [self syncWorkspace];
        return;
    }
    if (_panning) {
        if (session.shows_diagram()) {
            session.diagram_view(session.active())
                .scroll_to(_panScrollX - (point.x - _panStart.x), _panScrollY - (point.y - _panStart.y));
            session.active_grid().mark_dirty();
            [self wake];
        }
        return;
    }
    if (!_draggingSplitter) {
        return;
    }
    session.set_editor_height(static_cast<float>(point.y - _splitterGrab) - session.layout().editor.y);
    [self syncWorkspace];
}

- (void)mouseUp:(NSEvent*)event {
    _draggingSplitter = false;
    _draggingSidebar = false;
    _panning = false;
}

- (NSMenu*)diagramMenuAt:(NSPoint)point {
    Session& session = app().session;
    const uint32_t active = session.active();
    float x = 0;
    float y = 0;
    if (![self resultsPoint:point x:&x y:&y]) {
        return nil;
    }
    [self.window makeFirstResponder:self];
    session.set_sidebar_focused(false);
    const uint32_t box = session.diagram_view(active).box_at(x, y);
    session.select_diagram_box(active, box);
    [self wake];
    NSMenu* menu = [[NSMenu alloc] initWithTitle:@""];
    if (box != kNoBox) {
        [menu addItemWithTitle:@"Open Table" action:@selector(openDiagramTable:) keyEquivalent:@""].target = self;
        [menu addItemWithTitle:@"Copy Name" action:@selector(copy:) keyEquivalent:@""].target = self;
        [menu addItem:[NSMenuItem separatorItem]];
    }
    [menu addItemWithTitle:@"Reload Diagram" action:@selector(runActiveQuery:) keyEquivalent:@""].target = self;
    uint64_t generation = 0;
    if (session.drawn_diagram(active, &generation) != nullptr) {
        [menu addItemWithTitle:@"Export Diagram…" action:@selector(exportDiagram:) keyEquivalent:@""];
    }
    return menu;
}

- (NSMenu*)gridMenuAt:(NSPoint)point {
    Session& session = app().session;
    WorkspaceLayout layout = session.layout();
    GridView& grid = session.active_grid();
    uint64_t row = 0;
    uint32_t col = 0;
    if (!session.shows_grid() ||
        !grid.hit_test_cell(static_cast<float>(point.x - layout.results.x),
                            static_cast<float>(point.y - layout.results.y), &row, &col)) {
        return nil;
    }
    [self.window makeFirstResponder:self];
    session.set_sidebar_focused(false);
    grid.set_cursor(row, col);
    [self wake];
    if (session.is_designer_tab(session.active())) {
        return [self designMenuAt:row col:col];
    }
    NSMenu* menu = [[NSMenu alloc] initWithTitle:@""];
    [menu addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@""].target = self;
    [menu addItemWithTitle:@"Copy Row" action:@selector(copyRow:) keyEquivalent:@""].target = self;
    if (session.is_table_tab(session.active())) {
        [menu addItemWithTitle:@"Copy Row as INSERT" action:@selector(copyRowAsInsert:) keyEquivalent:@""].target =
            self;
    }
    if (session.can_edit_cell(session.active(), row, col)) {
        [menu addItem:[NSMenuItem separatorItem]];
        [menu addItemWithTitle:@"Edit Cell" action:@selector(editCell:) keyEquivalent:@""].target = self;
        [menu addItemWithTitle:@"Set to Empty String" action:@selector(setCellEmpty:) keyEquivalent:@""].target =
            self;
        [menu addItemWithTitle:@"Set to NULL" action:@selector(setCellNull:) keyEquivalent:@""].target = self;
        if (session.cell_edited(session.active(), row, col)) {
            [menu addItemWithTitle:@"Revert Change" action:@selector(revertCell:) keyEquivalent:@""].target = self;
        }
    }
    return menu;
}

- (NSMenu*)menuForEvent:(NSEvent*)event {
    NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
    if (![self inSidebar:point]) {
        return app().session.shows_diagram() ? [self diagramMenuAt:point] : [self gridMenuAt:point];
    }
    Session& session = app().session;
    WorkspaceLayout layout = session.layout();
    uint32_t row = 0;
    bool on_disclosure = false;
    if (session.sidebar_view().hit_test(static_cast<float>(point.x - layout.sidebar.x),
                                        static_cast<float>(point.y - layout.sidebar.y), &row, &on_disclosure)) {
        session.sidebar_click(row, false, 1);
    }
    [self wake];
    NSMenu* menu = [[NSMenu alloc] initWithTitle:@""];
    const uint32_t node = session.sidebar_selection();
    const SchemaModel& schema = session.schema();
    if (node != kNoNode && schema.object_of(node) == node) {
        [menu addItemWithTitle:@"Open" action:@selector(openSidebarObject:) keyEquivalent:@""].target = self;
    }
    if (node != kNoNode) {
        [menu addItemWithTitle:@"Copy Name" action:@selector(copy:) keyEquivalent:@""].target = self;
    }
    [menu addItemWithTitle:@"New Table\u2026" action:@selector(newTable:) keyEquivalent:@""];
    [menu addItemWithTitle:@"Show ER Diagram" action:@selector(showDiagram:) keyEquivalent:@""];
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItemWithTitle:@"Refresh Objects" action:@selector(refreshObjects:) keyEquivalent:@""];
    return menu;
}

- (void)openSidebarObject:(id)sender {
    Session& session = app().session;
    if (!session.open_object(session.schema().object_of(session.sidebar_selection()))) {
        NSBeep();
    }
    [self syncWorkspace];
}

// The cursor cell, its row as TSV or as INSERT; nil when there is nothing to copy or it is not UTF-8.
- (NSString*)gridCopyText:(CopyWhat)what {
    Session& session = app().session;
    const uint32_t active = session.active();
    GridView& grid = session.active_grid();
    TableStore* store = grid.store();
    if (!session.shows_grid() || store == nullptr || grid.cursor_row() >= store->row_count()) {
        return nil;
    }
    StrView text{};
    bool ok = false;
    const EditSet* edits = session.edits_of(active);
    if (what == CopyWhat::Cell) {
        ok = copy_cell_text(*store, grid.cursor_row(), grid.cursor_col(), _copyBuffer, &text, edits);
    } else if (what == CopyWhat::Row) {
        ok = copy_row_tsv(*store, grid.cursor_row(), _copyBuffer, &text, edits);
    } else {
        StrView schema{};
        StrView object{};
        const SqlDialect dialect = session.query_dialect(active);
        ok = session.table_of(active, &schema, &object) &&
             copy_row_insert(dialect, *store, grid.cursor_row(),
                             dialect == SqlDialect::Sqlite ? StrView{nullptr, 0} : schema, object, _copyBuffer, &text,
                             edits);
    }
    NSString* string = ok ? [[NSString alloc] initWithBytes:text.ptr length:text.len encoding:NSUTF8StringEncoding]
                          : nil;
    _copyBuffer.release();
    return string;
}

- (void)copyFromGrid:(CopyWhat)what {
    NSString* string = [self gridCopyText:what];
    if (!string) {
        NSBeep();
        return;
    }
    [[NSPasteboard generalPasteboard] clearContents];
    [[NSPasteboard generalPasteboard] setString:string forType:NSPasteboardTypeString];
}

- (void)copyRow:(id)sender {
    [self copyFromGrid:CopyWhat::Row];
}

- (void)copyRowAsInsert:(id)sender {
    [self copyFromGrid:CopyWhat::Insert];
}

- (void)copy:(id)sender {
    Session& session = app().session;
    const uint32_t node = session.sidebar_selection();
    const uint32_t active = session.active();
    const bool diagram = !session.sidebar_focused() && session.shows_diagram();
    if (!session.sidebar_focused() && !diagram) {
        [self copyFromGrid:CopyWhat::Cell];
        return;
    }
    const StrView label = diagram ? session.diagram_box_name(active, session.diagram_selection(active))
                          : node != kNoNode ? session.schema().node(node).label
                                            : StrView{nullptr, 0};
    if (label.ptr == nullptr) {
        NSBeep();
        return;
    }
    NSString* text = [[NSString alloc] initWithBytes:label.ptr length:label.len encoding:NSUTF8StringEncoding];
    if (text) {
        [[NSPasteboard generalPasteboard] clearContents];
        [[NSPasteboard generalPasteboard] setString:text forType:NSPasteboardTypeString];
    }
}

- (BOOL)validateMenuItem:(NSMenuItem*)item {
    Session& session = app().session;
    const bool grid_rows = session.shows_grid() && session.active_tab().store.row_count() > 0;
    if (item.action == @selector(copy:)) {
        if (session.sidebar_focused()) {
            return session.sidebar_selection() != kNoNode;
        }
        return session.shows_diagram() ? session.diagram_selection(session.active()) != kNoBox : grid_rows;
    }
    if (item.action == @selector(copyRow:)) {
        return grid_rows;
    }
    if (item.action == @selector(copyRowAsInsert:)) {
        return grid_rows && session.is_table_tab(session.active());
    }
    if (item.action == @selector(setCellNull:) || item.action == @selector(setCellEmpty:) ||
        item.action == @selector(editCell:)) {
        return session.can_edit_cell(session.active(), session.active_grid().cursor_row(),
                                     session.active_grid().cursor_col());
    }
    if (item.action == @selector(revertCell:)) {
        return session.cell_edited(session.active(), session.active_grid().cursor_row(),
                                   session.active_grid().cursor_col());
    }
    if (item.action == @selector(performTextFinderAction:)) {
        return (session.is_table_tab(session.active()) || session.is_designer_tab(session.active())) &&
               item.tag == NSTextFinderActionShowFindInterface;
    }
    if (item.action == @selector(addDesignColumn:) || item.action == @selector(insertDesignColumn:) ||
        item.action == @selector(deleteDesignColumn:) || item.action == @selector(toggleDesignColumn:) ||
        item.action == @selector(moveDesignColumnUp:) || item.action == @selector(moveDesignColumnDown:)) {
        return [self validateDesignAction:item.action];
    }
    return YES;
}

- (BOOL)validateDesignAction:(SEL)action {
    Session& session = app().session;
    const uint32_t active = session.active();
    if (!session.is_designer_tab(active) || session.applying_edits(active)) {
        return NO;
    }
    const uint64_t rows = session.active_tab().store.row_count();
    const uint64_t row = session.active_grid().cursor_row();
    if (action == @selector(addDesignColumn:) || action == @selector(insertDesignColumn:)) {
        return YES;
    }
    if (action == @selector(moveDesignColumnUp:)) {
        return row > 0 && row < rows;
    }
    if (action == @selector(moveDesignColumnDown:)) {
        return row + 1 < rows;
    }
    return row < rows;
}

// Edit > Find gives the filter field of a table tab the keyboard; the editor handles it in a query tab.
- (void)performTextFinderAction:(id)sender {
    if (app().session.is_designer_tab(app().session.active()) && !_nameField.hidden) {
        [self.window makeFirstResponder:_nameField];
        return;
    }
    if (!app().session.is_table_tab(app().session.active()) || _filterField.hidden) {
        NSBeep();
        return;
    }
    [self.window makeFirstResponder:_filterField];
}

#pragma mark Table filter

- (void)applyFilter:(NSString*)text {
    const uint32_t active = app().session.active();
    NSString* condition = [text copy];
    [self afterDiscardingEditsOf:active verb:@"Filter" then:^{
        Session& session = app().session;
        const char* utf8 = condition.UTF8String ?: "";
        session.set_table_filter(active, StrView{utf8, static_cast<uint32_t>(strlen(utf8))});
        session.tab(active).grid.mark_dirty();
        [self wake];
    }];
}

- (BOOL)control:(NSControl*)control textView:(NSTextView*)textView doCommandBySelector:(SEL)selector {
    if (control == _cellField) {
        if (selector == @selector(insertNewline:)) {
            [self endCellEdit:YES];
            return YES;
        }
        if (selector == @selector(cancelOperation:)) {
            [self endCellEdit:NO];
            return YES;
        }
        if (selector == @selector(insertTab:) || selector == @selector(insertBacktab:)) {
            [self endCellEdit:YES];
            Session& session = app().session;
            GridView& grid = session.active_grid();
            const int direction = selector == @selector(insertTab:) ? 1 : -1;
            grid.move_cursor(0, direction);
            // The switches of a designer take no text, so Tab passes over them.
            while (session.design_toggles(session.active(), grid.cursor_col())) {
                const uint32_t before = grid.cursor_col();
                grid.move_cursor(0, direction);
                if (grid.cursor_col() == before) {
                    break;
                }
            }
            if (!session.design_toggles(session.active(), grid.cursor_col())) {
                [self beginCellEdit];
            }
            [self wake];
            return YES;
        }
        return NO;
    }
    if (control == _nameField) {
        if (selector == @selector(insertNewline:) || selector == @selector(cancelOperation:) ||
            selector == @selector(insertTab:) || selector == @selector(insertBacktab:)) {
            [self.window makeFirstResponder:self];
            [self wake];
            return YES;
        }
        return NO;
    }
    if (control != _filterField) {
        return NO;
    }
    Session& session = app().session;
    if (selector == @selector(insertNewline:)) {
        [self applyFilter:_filterField.stringValue];
        return YES;
    }
    if (selector == @selector(cancelOperation:)) {
        const bool typed = _filterField.stringValue.length > 0;
        _filterField.stringValue = @"";
        if (session.table_filter(session.active()).len > 0) {
            [self applyFilter:@""];
        } else if (!typed) {
            [self.window makeFirstResponder:self];
        }
        return YES;
    }
    if (selector == @selector(insertTab:) || selector == @selector(insertBacktab:)) {
        [self.window makeFirstResponder:self];
        return YES;
    }
    return NO;
}

- (BOOL)resignFirstResponder {
    app().session.set_sidebar_focused(false);
    [self wake];
    return YES;
}

// A middle click closes a query tab, as in a browser.
- (void)otherMouseUp:(NSEvent*)event {
    if (event.buttonNumber != 2) {
        return;
    }
    NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
    Session& session = app().session;
    ChromeHit hit = session.chrome_view().hit_test(static_cast<float>(point.x), static_cast<float>(point.y));
    if (hit.kind == ChromeHitKind::Tab || hit.kind == ChromeHitKind::CloseTab) {
        [self requestCloseQueryAtIndex:session.tab_at(hit.tab)];
    }
}

- (void)resetCursorRects {
    WorkspaceLayout layout = app().session.layout();
    if (layout.splitter.h > 0) {
        NSRect grab = NSMakeRect(layout.splitter.x, layout.splitter.y - 3, layout.splitter.w, layout.splitter.h + 6);
        [self addCursorRect:grab cursor:[NSCursor resizeUpDownCursor]];
    }
    if (layout.sidebar_splitter.w > 0) {
        NSRect grab = NSMakeRect(layout.sidebar_splitter.x - 3, layout.sidebar_splitter.y, layout.sidebar_splitter.w + 6,
                                 layout.sidebar_splitter.h);
        [self addCursorRect:grab cursor:[NSCursor resizeLeftRightCursor]];
    }
}

- (BOOL)stepTabForEvent:(NSEvent*)event {
    NSEventModifierFlags flags = event.modifierFlags;
    if (event.keyCode != 48 || !(flags & NSEventModifierFlagControl)) {
        return NO;
    }
    [NSApp sendAction:(flags & NSEventModifierFlagShift) ? @selector(previousTab:) : @selector(nextTab:) to:nil from:self];
    return YES;
}

// NSWindow sendEvent: never passed ⌃⇧⇥ to keyDown: here, so take it as a key equivalent.
- (BOOL)performKeyEquivalent:(NSEvent*)event {
    if (self.window.firstResponder == self && [self stepTabForEvent:event]) {
        return YES;
    }
    return [super performKeyEquivalent:event];
}

- (void)keyDown:(NSEvent*)event {
    if ([self stepTabForEvent:event]) {
        return;
    }
    if (event.modifierFlags & NSEventModifierFlagCommand) {
        [super keyDown:event];
        return;
    }
    if ([self typeStartsCellEdit:event]) {
        return;
    }
    [[self inputContext] handleEvent:event];
}

- (void)beginGoToRow {
    app().session.prompt_open();
    [self wake];
}

// Keys for the focused sidebar; returns NO for keys it leaves to the grid.
- (BOOL)sidebarCommand:(SEL)selector {
    Session& session = app().session;
    if (!session.sidebar_focused() || session.prompt_active()) {
        return NO;
    }
    const uint32_t active = session.active();
    const int64_t page = session.sidebar_view().page_rows();
    if (selector == @selector(moveUp:)) {
        session.sidebar_move(-1);
    } else if (selector == @selector(moveDown:)) {
        session.sidebar_move(1);
    } else if (selector == @selector(moveLeft:)) {
        session.sidebar_left();
    } else if (selector == @selector(moveRight:)) {
        session.sidebar_right();
    } else if (selector == @selector(pageUp:) || selector == @selector(scrollPageUp:)) {
        session.sidebar_move(-page);
    } else if (selector == @selector(pageDown:) || selector == @selector(scrollPageDown:)) {
        session.sidebar_move(page);
    } else if (selector == @selector(moveToBeginningOfDocument:) || selector == @selector(scrollToBeginningOfDocument:)) {
        session.sidebar_move_to_end(false);
    } else if (selector == @selector(moveToEndOfDocument:) || selector == @selector(scrollToEndOfDocument:)) {
        session.sidebar_move_to_end(true);
    } else if (selector == @selector(insertNewline:)) {
        if (!session.sidebar_activate()) {
            NSBeep();
        }
    } else if (selector == @selector(deleteBackward:)) {
        session.sidebar_filter_backspace();
    } else if (selector == @selector(cancelOperation:)) {
        if (!session.sidebar_filter_clear()) {
            session.set_sidebar_focused(false);
        }
    } else if (selector == @selector(insertTab:)) {
        session.set_sidebar_focused(false);
    } else {
        return NO;
    }
    if (session.active() != active) {
        [self syncWorkspace];
    }
    session.active_grid().mark_dirty();
    [self wake];
    return YES;
}

// Keys of a shown diagram: arrows and pages scroll, Tab steps through the tables, Return opens one.
- (BOOL)diagramCommand:(SEL)selector {
    Session& session = app().session;
    if (!session.shows_diagram()) {
        return NO;
    }
    const uint32_t active = session.active();
    ErView& view = session.diagram_view(active);
    const double step = kRowHeightPt * 2;
    const double page = std::max(static_cast<double>(view.viewport().height_pt) - step, step);
    const uint32_t boxes = view.diagram()->box_count();
    const uint32_t selected = session.diagram_selection(active);
    if (selector == @selector(moveUp:)) {
        view.scroll_by(0, -step);
    } else if (selector == @selector(moveDown:)) {
        view.scroll_by(0, step);
    } else if (selector == @selector(moveLeft:)) {
        view.scroll_by(-step, 0);
    } else if (selector == @selector(moveRight:)) {
        view.scroll_by(step, 0);
    } else if (selector == @selector(pageUp:) || selector == @selector(scrollPageUp:)) {
        view.scroll_by(0, -page);
    } else if (selector == @selector(pageDown:) || selector == @selector(scrollPageDown:)) {
        view.scroll_by(0, page);
    } else if (selector == @selector(moveToBeginningOfDocument:) || selector == @selector(scrollToBeginningOfDocument:)) {
        view.scroll_to(0, 0);
    } else if (selector == @selector(moveToEndOfDocument:) || selector == @selector(scrollToEndOfDocument:)) {
        view.scroll_to(view.scroll_x(), view.max_scroll_y());
    } else if (selector == @selector(insertTab:) || selector == @selector(insertBacktab:)) {
        if (boxes == 0) {
            return YES;
        }
        const bool forward = selector == @selector(insertTab:);
        const uint32_t next = selected == kNoBox ? (forward ? 0 : boxes - 1)
                                                 : (selected + (forward ? 1 : boxes - 1)) % boxes;
        session.select_diagram_box(active, next);
        view.scroll_to_box(next);
    } else if (selector == @selector(insertNewline:)) {
        if (selected == kNoBox) {
            NSBeep();
            return YES;
        }
        [self openDiagramBox:selected];
        return YES;
    } else if (selector == @selector(cancelOperation:)) {
        session.select_diagram_box(active, kNoBox);
    } else {
        return NO;
    }
    session.active_grid().mark_dirty();
    [self wake];
    return YES;
}

- (void)doCommandBySelector:(SEL)selector {
    if ([self sidebarCommand:selector] || [self diagramCommand:selector]) {
        return;
    }
    Session& session = app().session;
    GridView& grid = session.active_grid();
    if (selector == @selector(moveUp:)) {
        grid.move_cursor(-1, 0);
    } else if (selector == @selector(moveDown:)) {
        grid.move_cursor(1, 0);
    } else if (selector == @selector(moveLeft:)) {
        grid.move_cursor(0, -1);
    } else if (selector == @selector(moveRight:)) {
        grid.move_cursor(0, 1);
    } else if (selector == @selector(pageUp:) || selector == @selector(scrollPageUp:)) {
        grid.page(-1);
    } else if (selector == @selector(pageDown:) || selector == @selector(scrollPageDown:)) {
        grid.page(1);
    } else if (selector == @selector(moveToBeginningOfDocument:) || selector == @selector(scrollToBeginningOfDocument:)) {
        grid.cursor_to_first_row();
    } else if (selector == @selector(moveToEndOfDocument:) || selector == @selector(scrollToEndOfDocument:)) {
        grid.cursor_to_last_row();
    } else if (selector == @selector(moveToLeftEndOfLine:)) {
        grid.cursor_to_first_col();
    } else if (selector == @selector(moveToRightEndOfLine:)) {
        grid.cursor_to_last_col();
    } else if (selector == @selector(insertTab:)) {
        grid.move_cursor(0, 1);
    } else if (selector == @selector(insertBacktab:)) {
        grid.move_cursor(0, -1);
    } else if (selector == @selector(insertNewline:)) {
        if (!session.prompt_active() && (session.is_table_tab(session.active()) || session.is_designer_tab(session.active()))) {
            [self beginCellEdit];
            return;
        }
        session.prompt_commit();
    } else if (selector == @selector(cancelOperation:)) {
        session.prompt_cancel();
    } else if (selector == @selector(deleteBackward:)) {
        session.prompt_backspace();
    } else {
        return;
    }
    grid.mark_dirty();
    [self wake];
}

#pragma mark NSTextInputClient

- (void)insertText:(id)string replacementRange:(NSRange)range {
    NSString* text = [string isKindOfClass:[NSAttributedString class]] ? [string string] : string;
    const char* utf8 = text.UTF8String;
    if (!utf8) {
        return;
    }
    Session& session = app().session;
    if (session.sidebar_focused() && !session.prompt_active()) {
        session.sidebar_filter_input(StrView{utf8, static_cast<uint32_t>(strlen(utf8))});
        [self wake];
        return;
    }
    if (session.is_diagram_tab(session.active())) {
        return;
    }
    for (const char* p = utf8; *p; p++) {
        if (*p >= '0' && *p <= '9') {
            session.prompt_digit(*p);
        }
    }
    [self wake];
}

- (void)setMarkedText:(id)string selectedRange:(NSRange)selectedRange replacementRange:(NSRange)replacementRange {}
- (void)unmarkText {}
- (NSRange)selectedRange { return NSMakeRange(NSNotFound, 0); }
- (NSRange)markedRange { return NSMakeRange(NSNotFound, 0); }
- (BOOL)hasMarkedText { return NO; }

- (NSAttributedString*)attributedSubstringForProposedRange:(NSRange)range actualRange:(NSRangePointer)actualRange {
    return nil;
}

- (NSArray<NSAttributedStringKey>*)validAttributesForMarkedText {
    static NSArray<NSAttributedStringKey>* none = @[];
    return none;
}

- (NSRect)firstRectForCharacterRange:(NSRange)range actualRange:(NSRangePointer)actualRange {
    return NSMakeRect(0, 0, 0, 0);
}

- (NSUInteger)characterIndexForPoint:(NSPoint)point { return NSNotFound; }

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [_link invalidate];
    [_hudTimer invalidate];
}

@end
