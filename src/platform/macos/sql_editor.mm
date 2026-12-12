#import "sql_editor.hpp"

#include <algorithm>

using rova::SqlDialect;
using rova::SqlRange;
using rova::SqlToken;
using rova::SqlTokenKind;

namespace {

constexpr unsigned short kKeyReturn = 36;
constexpr unsigned short kKeyEnter = 76;
constexpr unsigned short kKeyTab = 48;
// Highlighting lexes from the start of the text, so very large scripts stay plain.
constexpr NSUInteger kHighlightLimit = 4u << 20;

NSColor* srgb(uint32_t rgb, CGFloat alpha = 1) {
    return [NSColor colorWithSRGBRed:((rgb >> 16) & 0xFF) / 255.0 green:((rgb >> 8) & 0xFF) / 255.0
                                blue:(rgb & 0xFF) / 255.0 alpha:alpha];
}

NSColor* token_color(SqlTokenKind kind) {
    static NSColor* keyword = srgb(0x569CD6);
    static NSColor* string = srgb(0xCE9178);
    static NSColor* number = srgb(0xB5CEA8);
    static NSColor* comment = srgb(0x6A9955);
    static NSColor* identifier = srgb(0x9CDCFE);
    switch (kind) {
        case SqlTokenKind::Keyword:
            return keyword;
        case SqlTokenKind::String:
            return string;
        case SqlTokenKind::Number:
            return number;
        case SqlTokenKind::Comment:
            return comment;
        case SqlTokenKind::Identifier:
            return identifier;
        default:
            return nil;
    }
}

}  // namespace

@implementation RovaSqlTextView

- (void)keyDown:(NSEvent*)event {
    NSEventModifierFlags flags = event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
    unsigned short code = event.keyCode;
    if ((code == kKeyReturn || code == kKeyEnter) && (flags & NSEventModifierFlagCommand)) {
        [NSApp sendAction:self.runAction to:self.runTarget from:self];
        return;
    }
    if (code == kKeyTab && (flags & NSEventModifierFlagControl)) {
        [NSApp sendAction:(flags & NSEventModifierFlagShift) ? @selector(previousTab:) : @selector(nextTab:) to:nil
                     from:self];
        return;
    }
    [super keyDown:event];
}

// A new line starts with the indentation of the line before it.
- (void)insertNewline:(id)sender {
    NSString* text = self.string;
    NSRange selection = self.selectedRange;
    NSRange line = [text lineRangeForRange:NSMakeRange(selection.location, 0)];
    NSUInteger end = line.location;
    while (end < selection.location) {
        unichar c = [text characterAtIndex:end];
        if (c != ' ' && c != '\t') {
            break;
        }
        end++;
    }
    NSString* indent = [text substringWithRange:NSMakeRange(line.location, end - line.location)];
    [super insertNewline:sender];
    if (indent.length) {
        [self insertText:indent replacementRange:self.selectedRange];
    }
}

- (void)toggleComment:(id)sender {
    NSString* text = self.string;
    NSRange lines = [text lineRangeForRange:self.selectedRange];
    NSString* block = [text substringWithRange:lines];
    BOOL trailing_newline = [block hasSuffix:@"\n"];
    NSMutableArray<NSString*>* parts = [[block componentsSeparatedByString:@"\n"] mutableCopy];
    if (trailing_newline) {
        [parts removeLastObject];
    }
    NSCharacterSet* blank = [NSCharacterSet whitespaceCharacterSet];
    BOOL commented = YES;
    BOOL any = NO;
    for (NSString* part in parts) {
        NSString* trimmed = [part stringByTrimmingCharactersInSet:blank];
        if (trimmed.length) {
            any = YES;
            commented = commented && [trimmed hasPrefix:@"--"];
        }
    }
    if (!any) {
        return;
    }
    for (NSUInteger i = 0; i < parts.count; i++) {
        NSString* part = parts[i];
        if (commented) {
            NSRange dashes = [part rangeOfString:@"--"];
            if (dashes.location != NSNotFound) {
                NSUInteger cut = dashes.length + (NSMaxRange(dashes) < part.length &&
                                                  [part characterAtIndex:NSMaxRange(dashes)] == ' ');
                parts[i] = [part stringByReplacingCharactersInRange:NSMakeRange(dashes.location, cut) withString:@""];
            }
        } else if ([part stringByTrimmingCharactersInSet:blank].length) {
            parts[i] = [@"-- " stringByAppendingString:part];
        }
    }
    NSString* replacement = [parts componentsJoinedByString:@"\n"];
    if (trailing_newline) {
        replacement = [replacement stringByAppendingString:@"\n"];
    }
    if ([self shouldChangeTextInRange:lines replacementString:replacement]) {
        [self.textStorage replaceCharactersInRange:lines withString:replacement];
        [self didChangeText];
        self.selectedRange = NSMakeRange(lines.location, replacement.length - (trailing_newline ? 1 : 0));
    }
}

- (BOOL)validateMenuItem:(NSMenuItem*)item {
    if (item.action == @selector(toggleComment:)) {
        return self.isEditable;
    }
    return [super validateMenuItem:item];
}

@end

@interface RovaQueryText : NSObject
@property(nonatomic, strong) NSTextStorage* storage;
@property(nonatomic, strong) NSUndoManager* undo;
@property(nonatomic) NSRange selection;
@property(nonatomic) NSPoint scroll;
@end

@implementation RovaQueryText
@end

@implementation RovaSqlEditor {
    NSScrollView* _scroll;
    RovaSqlTextView* _text;
    NSLayoutManager* _layout;
    NSTextStorage* _blank;
    NSDictionary<NSAttributedStringKey, id>* _base;
    NSMutableDictionary<NSNumber*, RovaQueryText*>* _queries;
    RovaQueryText* _current;
    NSMutableData* _units;
    SqlDialect _dialect;
    BOOL _highlightQueued;
}

- (instancetype)initWithHost:(NSView*)host target:(id)target runAction:(SEL)action {
    self = [super init];
    if (!self) {
        return nil;
    }
    _queries = [NSMutableDictionary dictionary];
    _units = [NSMutableData data];
    NSFont* font = [NSFont monospacedSystemFontOfSize:12 weight:NSFontWeightRegular];
    NSMutableParagraphStyle* paragraph = [[NSMutableParagraphStyle alloc] init];
    paragraph.tabStops = @[];
    paragraph.defaultTabInterval = [@"    " sizeWithAttributes:@{NSFontAttributeName : font}].width;
    _base = @{
        NSFontAttributeName : font,
        NSForegroundColorAttributeName : srgb(0xD7DAE0),
        NSParagraphStyleAttributeName : paragraph,
    };
    NSColor* background = srgb(0x1E1F23);

    // An explicit TextKit 1 stack: storages swap per tab and highlighting uses temporary attributes.
    _blank = [[NSTextStorage alloc] init];
    _layout = [[NSLayoutManager alloc] init];
    [_blank addLayoutManager:_layout];
    NSTextContainer* container = [[NSTextContainer alloc] initWithSize:NSMakeSize(0, CGFLOAT_MAX)];
    container.widthTracksTextView = YES;
    [_layout addTextContainer:container];

    _scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 400, 200)];
    _scroll.hasVerticalScroller = YES;
    _scroll.hasHorizontalScroller = NO;
    _scroll.autohidesScrollers = YES;
    _scroll.borderType = NSNoBorder;
    _scroll.drawsBackground = YES;
    _scroll.backgroundColor = background;

    _text = [[RovaSqlTextView alloc] initWithFrame:NSMakeRect(0, 0, 400, 200) textContainer:container];
    _text.identifier = @"query.editor";
    _text.minSize = NSMakeSize(0, 0);
    _text.maxSize = NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX);
    _text.verticallyResizable = YES;
    _text.horizontallyResizable = NO;
    _text.autoresizingMask = NSViewWidthSizable;
    _text.richText = NO;
    _text.importsGraphics = NO;
    _text.allowsUndo = YES;
    _text.usesFindBar = YES;
    _text.incrementalSearchingEnabled = YES;
    _text.automaticQuoteSubstitutionEnabled = NO;
    _text.automaticDashSubstitutionEnabled = NO;
    _text.automaticTextReplacementEnabled = NO;
    _text.automaticSpellingCorrectionEnabled = NO;
    _text.automaticLinkDetectionEnabled = NO;
    _text.automaticDataDetectionEnabled = NO;
    _text.continuousSpellCheckingEnabled = NO;
    _text.grammarCheckingEnabled = NO;
    _text.smartInsertDeleteEnabled = NO;
    _text.drawsBackground = YES;
    _text.backgroundColor = background;
    _text.insertionPointColor = srgb(0xE8E8E8);
    _text.textContainerInset = NSMakeSize(6, 6);
    _text.font = font;
    _text.typingAttributes = _base;
    _text.delegate = self;
    _text.runTarget = target;
    _text.runAction = action;

    _scroll.documentView = _text;
    _scroll.hidden = YES;
    _scroll.contentView.postsBoundsChangedNotifications = YES;
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(scrolled:)
                                                 name:NSViewBoundsDidChangeNotification
                                               object:_scroll.contentView];
    [host addSubview:_scroll];
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (NSScrollView*)scrollView {
    return _scroll;
}

- (RovaSqlTextView*)textView {
    return _text;
}

- (BOOL)isShowing {
    return !_scroll.hidden;
}

- (void)saveCurrent {
    if (_current && !_scroll.hidden) {
        _current.selection = _text.selectedRange;
        _current.scroll = _scroll.contentView.bounds.origin;
    }
}

- (void)showQuery:(uint32_t)number dialect:(SqlDialect)dialect frame:(NSRect)frame {
    RovaQueryText* query = _queries[@(number)];
    if (!query) {
        query = [[RovaQueryText alloc] init];
        query.storage = [[NSTextStorage alloc] init];
        query.undo = [[NSUndoManager alloc] init];
        _queries[@(number)] = query;
    }
    BOOL switched = query != _current;
    if (switched) {
        [self saveCurrent];
        [_text breakUndoCoalescing];
        _current.storage.delegate = nil;
        [_layout replaceTextStorage:query.storage];
        query.storage.delegate = self;
        _current = query;
        _text.typingAttributes = _base;
    }
    _dialect = dialect;
    if (!NSEqualRects(_scroll.frame, frame)) {
        _scroll.frame = frame;
    }
    if (switched || _scroll.hidden) {
        _scroll.hidden = NO;
        NSUInteger length = query.storage.length;
        NSRange selection = query.selection;
        selection.location = std::min(selection.location, length);
        selection.length = std::min(selection.length, length - selection.location);
        _text.selectedRange = selection;
        [_text scrollPoint:query.scroll];
    }
    [self queueHighlight];
}

- (void)hide {
    [self saveCurrent];
    _scroll.hidden = YES;
}

- (void)forgetQuery:(uint32_t)number {
    RovaQueryText* query = _queries[@(number)];
    if (!query) {
        return;
    }
    if (query == _current) {
        query.storage.delegate = nil;
        [_layout replaceTextStorage:_blank];
        _current = nil;
    }
    [query.undo removeAllActions];
    [_queries removeObjectForKey:@(number)];
}

- (NSUndoManager*)undoManagerForTextView:(NSTextView*)view {
    return _current.undo;
}

#pragma mark Highlighting

- (const unichar*)units:(NSString*)text length:(NSUInteger)length {
    _units.length = std::max<NSUInteger>(length, 1) * sizeof(unichar);
    unichar* units = static_cast<unichar*>(_units.mutableBytes);
    [text getCharacters:units range:NSMakeRange(0, length)];
    return units;
}

- (void)textStorage:(NSTextStorage*)storage
    didProcessEditing:(NSTextStorageEditActions)actions
                range:(NSRange)range
       changeInLength:(NSInteger)delta {
    if (actions & NSTextStorageEditedCharacters) {
        [self queueHighlight];
    }
}

- (void)scrolled:(NSNotification*)note {
    [self queueHighlight];
}

- (void)queueHighlight {
    if (_highlightQueued) {
        return;
    }
    _highlightQueued = YES;
    __weak RovaSqlEditor* weak = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        RovaSqlEditor* editor = weak;
        if (editor) {
            editor->_highlightQueued = NO;
            [editor highlight];
        }
    });
}

// Colours only the visible characters, with temporary attributes that never touch the text or its undo history.
- (void)highlight {
    if (!_current || _scroll.hidden) {
        return;
    }
    NSRange glyphs = [_layout glyphRangeForBoundingRect:_scroll.contentView.documentVisibleRect
                                        inTextContainer:_text.textContainer];
    NSRange visible = [_layout characterRangeForGlyphRange:glyphs actualGlyphRange:nullptr];
    NSUInteger end = NSMaxRange(visible);
    if (visible.length == 0 || end > kHighlightLimit) {
        return;
    }
    const unichar* units = [self units:_current.storage.string length:end];
    [_layout removeTemporaryAttribute:NSForegroundColorAttributeName forCharacterRange:visible];
    rova::SqlLexer<unichar> lexer(units, static_cast<uint32_t>(end), _dialect);
    SqlToken token;
    while (lexer.next(&token)) {
        if (token.end <= visible.location) {
            continue;
        }
        NSColor* color = token_color(token.kind);
        if (!color) {
            continue;
        }
        NSUInteger begin = std::max<NSUInteger>(token.begin, visible.location);
        [_layout addTemporaryAttribute:NSForegroundColorAttributeName value:color
                     forCharacterRange:NSMakeRange(begin, token.end - begin)];
    }
}

#pragma mark Running

- (NSString*)sqlToRun:(NSString**)reason {
    NSString* text = _current.storage.string;
    NSUInteger length = text.length;
    if (!_current || length == 0) {
        *reason = @"Enter a query";
        return nil;
    }
    if (length > UINT32_MAX) {
        *reason = @"The text is too long";
        return nil;
    }
    const unichar* units = [self units:text length:length];
    NSRange selection = _text.selectedRange;
    NSRange run;
    if (selection.length > 0) {
        rova::SqlStatements<unichar> statements(units + selection.location, static_cast<uint32_t>(selection.length),
                                                _dialect);
        SqlRange range;
        SqlRange first = {0, 0};
        uint32_t end = 0;
        uint32_t count = 0;
        while (statements.next(&range, &end)) {
            first = count == 0 ? range : first;
            count++;
        }
        if (count == 0) {
            *reason = @"The selection holds no statement";
            return nil;
        }
        if (count > 1) {
            *reason = [NSString stringWithFormat:@"The selection holds %u statements, run one at a time", count];
            return nil;
        }
        run = NSMakeRange(selection.location + first.begin, first.end - first.begin);
    } else {
        SqlRange range = rova::sql_statement_at<unichar>(units, static_cast<uint32_t>(length),
                                                         static_cast<uint32_t>(selection.location), _dialect);
        if (range.end <= range.begin) {
            *reason = @"Enter a query";
            return nil;
        }
        run = NSMakeRange(range.begin, range.end - range.begin);
    }
    [self flash:run];
    return [text substringWithRange:run];
}

// Briefly marks the statement that runs.
- (void)flash:(NSRange)range {
    NSLayoutManager* layout = _layout;
    RovaQueryText* query = _current;
    [layout addTemporaryAttribute:NSBackgroundColorAttributeName value:srgb(0x264F78, 0.6) forCharacterRange:range];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 400 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (layout.textStorage == query.storage) {
            NSRange all = NSMakeRange(0, query.storage.length);
            [layout removeTemporaryAttribute:NSBackgroundColorAttributeName forCharacterRange:all];
        }
    });
}

@end
