#import "export_sheet.hpp"

#import <QuartzCore/QuartzCore.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#include "app_state.hpp"
#include "diagram_export.hpp"

#include <algorithm>
#include <cmath>

using namespace rova;

namespace {

// The preview takes what the window leaves around the sheet's controls, within these bounds.
constexpr CGFloat kMinPreviewWidth = 520;
constexpr CGFloat kMaxPreviewWidth = 1100;
constexpr CGFloat kMinPreviewHeight = 260;
constexpr CGFloat kMaxPreviewHeight = 640;
constexpr CGFloat kSheetChromeHeight = 200;
constexpr NSTimeInterval kPollSeconds = 0.25;

const ErExportFormat kFormats[] = {ErExportFormat::Png, ErExportFormat::Jpeg, ErExportFormat::Svg, ErExportFormat::Pdf};
const ErImageSize kSizes[] = {ErImageSize::Double, ErImageSize::Full, ErImageSize::Half, ErImageSize::Quarter,
                              ErImageSize::Largest};

NSString* utf8(const char* s, size_t n) {
    return [[NSString alloc] initWithBytes:s length:n encoding:NSUTF8StringEncoding] ?: @"";
}

bool is_image(ErExportFormat format) { return format == ErExportFormat::Png || format == ErExportFormat::Jpeg; }

UTType* type_of(ErExportFormat format) {
    switch (format) {
        case ErExportFormat::Png:
            return UTTypePNG;
        case ErExportFormat::Jpeg:
            return UTTypeJPEG;
        case ErExportFormat::Svg:
            return UTTypeSVG;
        case ErExportFormat::Pdf:
            return UTTypePDF;
    }
    return UTTypePNG;
}

NSPopUpButton* popup(NSArray<NSString*>* titles, NSString* identifier, id target, SEL action) {
    NSPopUpButton* button = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [button addItemsWithTitles:titles];
    button.identifier = identifier;
    button.target = target;
    button.action = action;
    return button;
}

}  // namespace

@implementation RovaExportSheet {
    NSWindow* _window;
    __weak NSWindow* _parent;
    NSTextField* _title;
    NSView* _preview;
    NSLayoutConstraint* _previewWidth;
    NSLayoutConstraint* _previewHeight;
    CALayer* _image;
    NSPopUpButton* _format;
    NSPopUpButton* _size;
    NSPopUpButton* _theme;
    NSTextField* _plan;
    NSTextField* _status;
    NSButton* _export;
    NSTimer* _poll;
    uint32_t _tab;
    uint32_t _number;
    uint64_t _generation;
    CGFloat _backing;
    BOOL _drawn;
    BOOL _sizeChosen;
    BOOL _previewFailed;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        [self build];
    }
    return self;
}

- (void)build {
    _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, kMinPreviewWidth + 40, kMinPreviewHeight + kSheetChromeHeight)
                                          styleMask:NSWindowStyleMaskTitled
                                            backing:NSBackingStoreBuffered
                                              defer:YES];
    _window.releasedWhenClosed = NO;
    _window.title = @"Export Diagram";
    _window.identifier = @"export.sheet";
    _window.delegate = self;
    NSView* content = _window.contentView;

    _title = [NSTextField labelWithString:@"Export Diagram"];
    _title.identifier = @"export.title";
    _title.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
    _title.lineBreakMode = NSLineBreakByTruncatingTail;
    [_title setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                     forOrientation:NSLayoutConstraintOrientationHorizontal];

    _preview = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, kMinPreviewWidth, kMinPreviewHeight)];
    _preview.identifier = @"export.preview";
    _preview.wantsLayer = YES;
    _preview.layer.backgroundColor = [NSColor colorWithWhite:0 alpha:0.25].CGColor;
    _preview.layer.cornerRadius = 6;
    _image = [CALayer layer];
    _image.contentsGravity = kCAGravityResize;
    _image.borderWidth = 1;
    _image.borderColor = [NSColor colorWithWhite:1 alpha:0.15].CGColor;
    _image.actions = @{@"contents" : [NSNull null], @"bounds" : [NSNull null], @"position" : [NSNull null]};
    [_preview.layer addSublayer:_image];

    _format = popup(@[ @"PNG", @"JPEG", @"SVG", @"PDF" ], @"export.format", self, @selector(formatChanged:));
    _size = popup(@[ @"200%", @"100%", @"50%", @"25%", @"Largest" ], @"export.size", self, @selector(sizeChanged:));
    _size.autoenablesItems = NO;
    _size.toolTip = @"Images: the scale of the diagram, or the largest that stays within 16384 px a side and 64 "
                    @"megapixels";
    _theme = popup(@[ @"Dark", @"Light" ], @"export.theme", self, @selector(themeChanged:));
    _theme.toolTip = @"Dark draws the colours of the tab, Light dark text on white for print";
    NSStackView* options = [NSStackView stackViewWithViews:@[
        [NSTextField labelWithString:@"Format:"], _format, [NSTextField labelWithString:@"Size:"], _size,
        [NSTextField labelWithString:@"Theme:"], _theme
    ]];
    options.spacing = 6;
    [options setCustomSpacing:18 afterView:_format];
    [options setCustomSpacing:18 afterView:_size];

    _plan = [NSTextField labelWithString:@""];
    _plan.identifier = @"export.plan";
    _plan.textColor = NSColor.secondaryLabelColor;
    _plan.lineBreakMode = NSLineBreakByTruncatingTail;
    [_plan setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                    forOrientation:NSLayoutConstraintOrientationHorizontal];

    _status = [NSTextField wrappingLabelWithString:@""];
    _status.identifier = @"export.status";
    _status.maximumNumberOfLines = 2;
    _status.selectable = YES;
    [_status setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                      forOrientation:NSLayoutConstraintOrientationHorizontal];

    NSButton* cancel = [NSButton buttonWithTitle:@"Cancel" target:self action:@selector(cancel:)];
    cancel.identifier = @"export.cancel";
    cancel.keyEquivalent = @"\e";
    _export = [NSButton buttonWithTitle:@"Export…" target:self action:@selector(exportFile:)];
    _export.identifier = @"export.export";
    _export.keyEquivalent = @"\r";

    _previewWidth = [_preview.widthAnchor constraintEqualToConstant:kMinPreviewWidth];
    _previewHeight = [_preview.heightAnchor constraintEqualToConstant:kMinPreviewHeight];
    for (NSView* v in @[ _title, _preview, options, _plan, _status, cancel, _export ]) {
        v.translatesAutoresizingMaskIntoConstraints = NO;
        [content addSubview:v];
    }
    [NSLayoutConstraint activateConstraints:@[
        [_title.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20],
        [_title.trailingAnchor constraintLessThanOrEqualToAnchor:content.trailingAnchor constant:-20],
        [_title.topAnchor constraintEqualToAnchor:content.topAnchor constant:16],
        [_preview.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20],
        [_preview.topAnchor constraintEqualToAnchor:_title.bottomAnchor constant:10],
        _previewWidth,
        _previewHeight,
        [options.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20],
        [options.topAnchor constraintEqualToAnchor:_preview.bottomAnchor constant:14],
        [_plan.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20],
        [_plan.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20],
        [_plan.topAnchor constraintEqualToAnchor:options.bottomAnchor constant:10],
        [_status.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20],
        [_status.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20],
        [_status.topAnchor constraintEqualToAnchor:_plan.bottomAnchor constant:6],
        [_status.bottomAnchor constraintLessThanOrEqualToAnchor:_export.topAnchor constant:-12],
        [_export.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20],
        [_export.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-16],
        [cancel.trailingAnchor constraintEqualToAnchor:_export.leadingAnchor constant:-10],
        [cancel.centerYAnchor constraintEqualToAnchor:_export.centerYAnchor],
    ]];
}

#pragma mark Diagram

// The drawn diagram of the tab the sheet exports, looked up again for every use: a reload frees the one before.
- (const ErDiagram*)diagram:(uint64_t*)generation {
    Session& session = app().session;
    *generation = 0;
    if (!session.is_diagram_tab(_tab) || session.query_number(_tab) != _number) {
        return nullptr;
    }
    return session.drawn_diagram(_tab, generation);
}

- (BOOL)tabAlive {
    Session& session = app().session;
    return session.is_diagram_tab(_tab) && session.query_number(_tab) == _number;
}

- (ErExportFormat)format {
    const NSInteger i = std::clamp<NSInteger>(_format.indexOfSelectedItem, 0, 3);
    return kFormats[i];
}

- (ErImageSize)size {
    const NSInteger i = std::clamp<NSInteger>(_size.indexOfSelectedItem, 0, 4);
    return kSizes[i];
}

- (ErTheme)theme {
    return _theme.indexOfSelectedItem == 1 ? ErTheme::Light : ErTheme::Dark;
}

// Sizes over the image limits cannot be picked; a picked one that no longer fits falls back to the default.
- (void)fitSizes:(const ErDiagram&)diagram {
    for (NSInteger i = 0; i < 4; i++) {
        [_size itemAtIndex:i].enabled = er_export_plan(diagram, ErExportFormat::Png, kSizes[i]).fits;
    }
    [_size itemAtIndex:4].enabled = YES;
    if (!_sizeChosen || ![_size selectedItem].enabled) {
        const ErImageSize preferred = er_default_image_size(diagram);
        for (NSInteger i = 0; i < 5; i++) {
            if (kSizes[i] == preferred) {
                [_size selectItemAtIndex:i];
            }
        }
    }
}

- (void)update {
    uint64_t generation = 0;
    const ErDiagram* diagram = [self diagram:&generation];
    const ErExportFormat format = [self format];
    _size.enabled = is_image(format);
    if (diagram == nullptr) {
        _drawn = NO;
        _generation = generation;
        _export.enabled = NO;
        _plan.stringValue = [self tabAlive] ? @"Reading the diagram…" : @"The diagram tab was closed";
        return;
    }
    if (!_drawn || generation != _generation) {
        [self fitSizes:*diagram];
    }
    _drawn = YES;
    _generation = generation;
    const ErExportPlan plan = er_export_plan(*diagram, format, [self size]);
    char text[160];
    const uint32_t len = er_describe_plan(text, sizeof(text), format, plan);
    _plan.stringValue = utf8(text, len);
    _export.enabled = plan.fits;
    [self drawPreview:*diagram plan:plan format:format];
}

- (void)drawPreview:(const ErDiagram&)diagram plan:(const ErExportPlan&)plan format:(ErExportFormat)format {
    const double box_w = _previewWidth.constant;
    const double box_h = _previewHeight.constant;
    const ErPreview preview = er_preview_plan(diagram, format, plan, box_w, box_h, _backing);
    CGImageRef image = make_diagram_image(diagram, [self theme], preview.scale, preview.width, preview.height);
    _image.frame = CGRectMake(std::round((box_w - preview.shown_width) / 2),
                              std::round((box_h - preview.shown_height) / 2), preview.shown_width,
                              preview.shown_height);
    _image.contents = (__bridge id)image;
    if (image == nullptr) {
        _previewFailed = YES;
        _status.textColor = NSColor.systemRedColor;
        _status.stringValue = @"The preview could not be drawn";
        return;
    }
    CGImageRelease(image);
    if (_previewFailed) {
        _previewFailed = NO;
        _status.stringValue = @"";
    }
}

#pragma mark Sheet

- (void)beginForWindow:(NSWindow*)parent tab:(uint32_t)index {
    if (_window.sheetParent || !parent) {
        return;
    }
    Session& session = app().session;
    _parent = parent;
    _backing = parent.backingScaleFactor > 0 ? parent.backingScaleFactor : 2;
    _tab = index;
    _number = session.query_number(index);
    _drawn = NO;
    _sizeChosen = NO;
    _previewFailed = NO;
    char title[320];
    const uint32_t len = session.diagram_title(index, title, sizeof(title));
    _title.stringValue = [@"Export " stringByAppendingString:utf8(title, len)];
    _status.stringValue = @"";
    const NSSize room = parent.contentView.bounds.size;
    _previewWidth.constant = std::clamp(std::floor(room.width - 120), kMinPreviewWidth, kMaxPreviewWidth);
    _previewHeight.constant =
        std::clamp(std::floor(room.height - kSheetChromeHeight - 80), kMinPreviewHeight, kMaxPreviewHeight);
    [_window setContentSize:NSMakeSize(_previewWidth.constant + 40, _previewHeight.constant + kSheetChromeHeight)];
    [_window.contentView layoutSubtreeIfNeeded];
    [self update];
    [parent beginSheet:_window completionHandler:nil];
    _poll = [NSTimer timerWithTimeInterval:kPollSeconds target:self selector:@selector(poll:) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:_poll forMode:NSRunLoopCommonModes];
}

- (void)poll:(NSTimer*)timer {
    uint64_t generation = 0;
    const ErDiagram* diagram = [self diagram:&generation];
    if ((diagram != nullptr) != _drawn || generation != _generation) {
        [self update];
    }
}

- (void)formatChanged:(id)sender {
    _status.stringValue = @"";
    [self update];
}

- (void)sizeChanged:(id)sender {
    _sizeChosen = YES;
    _status.stringValue = @"";
    [self update];
}

- (void)themeChanged:(id)sender {
    _status.stringValue = @"";
    [self update];
}

- (NSString*)fileName {
    char title[320];
    const uint32_t len = app().session.diagram_title(_tab, title, sizeof(title));
    NSString* name = len > 0 ? utf8(title, len) : @"diagram";
    // A slash would name a folder.
    name = [name stringByReplacingOccurrencesOfString:@"/" withString:@"-"];
    return [name stringByAppendingPathExtension:type_of([self format]).preferredFilenameExtension ?: @"png"];
}

- (void)exportFile:(id)sender {
    NSSavePanel* panel = [NSSavePanel savePanel];
    panel.allowedContentTypes = @[ type_of([self format]) ];
    panel.allowsOtherFileTypes = NO;
    panel.canCreateDirectories = YES;
    panel.nameFieldStringValue = [self fileName];
    __weak RovaExportSheet* weakSelf = self;
    [panel beginSheetModalForWindow:_window
                  completionHandler:^(NSModalResponse response) {
                      if (response == NSModalResponseOK && panel.URL.isFileURL) {
                          [weakSelf exportToPath:panel.URL.path];
                      }
                  }];
}

- (BOOL)exportToPath:(NSString*)path {
    uint64_t generation = 0;
    const ErDiagram* diagram = [self diagram:&generation];
    if (diagram == nullptr || path.length == 0) {
        _status.textColor = NSColor.systemRedColor;
        _status.stringValue = [self tabAlive] ? @"The diagram is being read again; export once it is drawn"
                                              : @"The diagram tab was closed";
        return NO;
    }
    char title[320];
    const uint32_t title_len = app().session.diagram_title(_tab, title, sizeof(title));
    _status.textColor = NSColor.secondaryLabelColor;
    _status.stringValue = @"Exporting…";
    [_window displayIfNeeded];
    char error[256] = {};
    if (!write_diagram_file(path.fileSystemRepresentation, *diagram, [self format], [self size], [self theme],
                            StrView{title, title_len}, error, sizeof(error))) {
        _status.textColor = NSColor.systemRedColor;
        _status.stringValue = utf8(error, strlen(error));
        return NO;
    }
    app().session.set_query_note(_tab, [@"Exported " stringByAppendingString:path.lastPathComponent].UTF8String);
    [self close];
    return YES;
}

- (void)cancel:(id)sender {
    [self close];
}

- (void)close {
    [_poll invalidate];
    _poll = nil;
    _image.contents = nil;
    _drawn = NO;
    NSWindow* parent = _parent;
    if (parent && _window.sheetParent) {
        [parent endSheet:_window];
    }
}

@end
