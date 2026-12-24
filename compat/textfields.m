// Text fields as on macOS: where the text stands, the hint in an empty field, the frame, clicks, Return, searching.
#import "fixes.h"

@interface NSTextField (Selecting)
- (void)_selectTextWithRange:(NSRange)r;
@end

// A click in a text field edits it; it is not a press of a button that sends the action.
static void (*old_controlMouseDown)(NSControl *, SEL, NSEvent *);

static void controlMouseDown(NSControl *self, SEL s, NSEvent *e) {
    if (![self isKindOfClass:[NSTextField class]] ||
        !([(NSTextField *)self isEditable] || [(NSTextField *)self isSelectable]))
        return old_controlMouseDown(self, s, e);
    if (self.currentEditor) return [self.currentEditor mouseDown:e];
    // A subclass can leave opening the editor to the click (the address field does): then all of the text is
    // selected.
    if (self.window.firstResponder == self) [(id)self _selectTextWithRange:NSMakeRange(0, self.stringValue.length)];
}

// A text field's text is at the top, also in a view whose coordinates start at the bottom. And a cell that moves its
// drawing rectangle moves the text.
static BOOL framed(NSTextFieldCell *c) {
    return c.editable && (c.bezeled ? c.bezelStyle == NSTextFieldSquareBezel : c.bordered) &&
           ![c isKindOfClass:[NSComboBoxCell class]];
}

static void (*old_drawInterior)(NSTextFieldCell *, SEL, NSRect, NSView *);
static void hint(NSTextFieldCell *c, NSRect f);

static void drawInterior(NSTextFieldCell *self, SEL s, NSRect f, NSView *v) {
    if (!self.stringValue.length && self.placeholderString.length) {
        if (![v respondsToSelector:@selector(currentEditor)] || ![(NSTextField *)v currentEditor]) {
            CGFloat line = ceil([self.placeholderString sizeWithAttributes:@{NSFontAttributeName : self.font}].height);
            f = [self titleRectForBounds:f];
            if (v && !v.isFlipped && line < NSHeight(f)) {
                f.origin.y = NSMaxY(f) - line;
                f.size.height = line;
            }
            hint(self, f);
        }
        return;
    }
    // An empty one may show its hint
    CGFloat height = v && !v.isFlipped && self.stringValue.length ? [self cellSizeForBounds:f].height : 0;
    if (height > 0 && height < NSHeight(f)) {
        f.origin.y = NSMaxY(f) - height;
        f.size.height = height;
    }
    old_drawInterior(self, s, f, v);
}

// A text field nobody gave a font has the system font; without one its text is drawn in Helvetica.
static NSFont *(*old_cellFont)(NSCell *, SEL);

static NSFont *cellFont(NSCell *self, SEL s) {
    return old_cellFont(self, s) ?: ([self isKindOfClass:[NSTextFieldCell class]] ? [NSFont systemFontOfSize:13] : nil);
}

// Attributed text takes the field's font where it has none of its own.
static NSAttributedString *(*old_text)(NSTextFieldCell *, SEL);

static NSAttributedString *text(NSTextFieldCell *self, SEL s) {
    NSAttributedString *a = old_text(self, s);
    __block BOOL bare = NO;
    if (!a.length) return a;
    [a enumerateAttribute:NSFontAttributeName
                  inRange:NSMakeRange(0, a.length)
                  options:0
               usingBlock:^(id f, NSRange r, BOOL *stop) {
                   if (!f) bare = *stop = YES;
               }];
    if (!bare) return a;
    NSMutableAttributedString *m = [[a mutableCopy] autorelease];
    NSFont *own = self.font;
    [a enumerateAttribute:NSFontAttributeName
                  inRange:NSMakeRange(0, a.length)
                  options:0
               usingBlock:^(id f, NSRange r, BOOL *stop) {
                   if (!f) [m addAttribute:NSFontAttributeName value:own range:r];
               }];
    return m;
}

static NSRect (*old_titleRect)(NSTextFieldCell *, SEL, NSRect);

static NSRect titleRect(NSTextFieldCell *self, SEL s, NSRect f) {
    if (framed(self) && !self.bezeled) f = NSInsetRect(f, 3, MAX(0, floor((NSHeight(f) - 20) / 2)));
    static IMP plain;
    if (!plain) plain = class_getMethodImplementation([NSTextFieldCell class], @selector(drawingRectForBounds:));
    static BOOL busy;
    if (busy || class_getMethodImplementation(object_getClass(self), @selector(drawingRectForBounds:)) == plain)
        return old_titleRect(self, s, f);
    busy = YES;
    NSRect r = [self drawingRectForBounds:f];
    busy = NO;
    return r;
}

// A field that is a little too low keeps its text whole: the line gets the room of the frame above and below.
static NSRect wholeTitle(NSTextFieldCell *self, SEL s, NSRect f) {
    NSRect r = titleRect(self, s, f);
    NSFont *t = self.font;
    CGFloat line = t ? ceil(t.ascender - t.descender) + 1 : 16;
    // A label of one line, exactly as wide as its text: a hair less and the last word went to a second line nobody
    // sees
    if (!self.bezeled || !framed(self)) {
        if (!self.editable && !self.bezeled && self.wraps && NSHeight(f) < line * 1.7) {
            NSTextAlignment a = self.alignment;
            if (a == NSCenterTextAlignment)
                r.origin.x -= 2;
            else if (a == NSRightTextAlignment)
                r.origin.x -= 3;
            r.size.width += a == NSCenterTextAlignment ? 4 : 3;
        }
        return r;
    }
    r = NSInsetRect(r, MIN(2, NSWidth(r) / 4), 0); // macOS leaves 5 points before the text
    if (NSHeight(r) < line && NSHeight(r) > 0) {
        CGFloat h = MIN(line, NSHeight(f) - 2);
        r.origin.y = NSMinY(f) + floor((NSHeight(f) - h) / 2);
        r.size.height = h;
    }
    return r;
}

// Fields to type into have a thin grey line with round corners, blue while they are typed into; Darling draws them as
// macOS 10.14 did, some with a black line. Darling draws it without a font, which is nothing at all
static void hint(NSTextFieldCell *c, NSRect f) {
    if (!c.placeholderString.length) return;
    NSMutableParagraphStyle *p = [[NSMutableParagraphStyle new] autorelease];
    p.alignment = c.alignment;
    p.lineBreakMode = NSLineBreakByTruncatingTail;
    [c.placeholderString drawInRect:f
                     withAttributes:@{
                         NSFontAttributeName : c.font ?: [NSFont systemFontOfSize:13],
                         NSForegroundColorAttributeName : [NSColor colorWithCalibratedWhite:0.5 alpha:0.7],
                         NSParagraphStyleAttributeName : p
                     }];
}

static void (*old_drawText)(NSTextView *, SEL, NSRect);

static void drawText(NSTextView *self, SEL s, NSRect r) {
    old_drawText(self, s, r);
    NSTextField *f = (id)self.delegate;
    if (self.isFieldEditor && !self.string.length && [f isKindOfClass:[NSTextField class]] &&
        (framed(f.cell) || [f isKindOfClass:objc_getClass("UnifiedField")])) {
        hint(f.cell,
             NSInsetRect(self.bounds, self.textContainer.lineFragmentPadding + self.textContainerInset.width, 0));
    }
}

static void (*old_drawField)(NSTextFieldCell *, SEL, NSRect, NSView *);

static void drawField(NSTextFieldCell *self, SEL s, NSRect f, NSView *v) {
    if (!framed(self) || !self.drawsBackground) return old_drawField(self, s, f, v);
    BOOL typed = [v respondsToSelector:@selector(currentEditor)] && [(NSTextField *)v currentEditor];
    CGFloat w = typed ? 2 : 1;
    NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(f, w / 2, w / 2) xRadius:5 yRadius:5];
    [(self.backgroundColor ?: [NSColor textBackgroundColor]) set];
    [p fill];
    p.lineWidth = w;
    [typed ? [NSColor colorWithCalibratedRed:0 green:0.48 blue:1 alpha:0.6]
           : [NSColor colorWithCalibratedWhite:0.5 alpha:self.enabled ? 0.5 : 0.25] set];
    [p stroke];
    if (self.stringValue.length)
        [self drawInteriorWithFrame:f inView:v];
    else if (!typed)
        hint(self, [self titleRectForBounds:f]);
}

// The blue line above is the ring; Darling's is square
static NSRect (*old_ring)(NSTextField *, SEL);

static NSRect ring(NSTextField *self, SEL s) {
    return framed(self.cell) && self.drawsBackground ? NSZeroRect : old_ring(self, s);
}

static NSSize (*old_fieldSize)(NSTextField *, SEL);

static NSSize fieldSize(NSTextField *self, SEL s) {
    NSSize r = old_fieldSize(self, s);
    if (r.height > 0 && r.height < (self.bezeled ? 22 : 24) &&
        (!self.bezeled || self.controlSize == NSRegularControlSize) &&
        [self.cell isKindOfClass:[NSTextFieldCell class]] && framed(self.cell))
        r.height = 24;
    return r;
}

// The text the address field shows while it is not edited is only a label: a click goes to the field around it.
static id (*old_initInterior)(NSTextField *, SEL, NSRect, id);

// On macOS a text field can fill its layer without drawing
static BOOL (*old_never)(id, SEL);

static BOOL never(id self, SEL s) { return NO; }

static id initInterior(NSTextField *self, SEL s, NSRect f, id field) {
    self = old_initInterior(self, s, f, field);
    self.selectable = NO;
    return self;
}

// Where some characters of a text field are. Safari's own version asks AppKit for the cell's text layout, which
// Darling doesn't share.
static NSRect (*old_characterRect)(NSTextField *, SEL, NSRange);

static NSRect characterRect(NSTextField *self, SEL s, NSRange r) {
    NSAttributedString *t = self.attributedStringValue;
    NSRect b = [self.cell titleRectForBounds:self.bounds];
    if (NSMaxRange(r) > t.length) return NSZeroRect;
    NSSize size = [t attributedSubstringFromRange:r].size;
    b.origin.x += [t attributedSubstringFromRange:NSMakeRange(0, r.location)].size.width;
    b.size = size;
    return b;
}

// Return in a text field that has nothing to do itself presses the default button, as in a page's prompt() or a
// login.
static void (*old_endEditing)(NSTextField *, SEL, NSNotification *);

static void endEditing(NSTextField *self, SEL s, NSNotification *n) {
    NSWindow *w = [[self.window retain] autorelease];
    NSEvent *e = [NSApp currentEvent];
    BOOL press = [n.userInfo[@"NSTextMovement"] intValue] == NSReturnTextMovement && !self.action &&
                 w.defaultButtonCell && e.type == NSKeyDown;
    // Once the field has finished
    old_endEditing(self, s, n);
    if (press) dispatch_async(dispatch_get_main_queue(), ^{ [w performKeyEquivalent:e]; });
}

// A search field sends its action shortly after each letter; Darling's waits for Return. Find on page, bookmarks and
// history search as one types.
@interface NSSearchField (SOWSearch)
- (void)_sowSearch;
@end

@implementation NSSearchField (SOWSearch)

- (void)_sowSearch {
    if (self.action) [self sendAction:self.action to:self.target];
}

@end
static void (*old_searchChange)(NSSearchField *, SEL, NSNotification *);

static void searchChange(NSSearchField *self, SEL s, NSNotification *n) {
    old_searchChange(self, s, n);
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(_sowSearch) object:nil];
    if (self.sendsWholeSearchString) return;
    [self performSelector:@selector(_sowSearch)
               withObject:nil
               afterDelay:self.sendsSearchStringImmediately ? 0
                          : self.stringValue.length < 3     ? 0.4
                                                            : 0.2];
}

// Safari's sidebar asks for rows whose title it does not have yet; an exception there stops the rest of the sidebar
// from being drawn.
static void (*old_setString)(id, SEL, NSString *);

static void setString(id self, SEL s, NSString *t) { old_setString(self, s, t ?: @""); }

void SOWInstallTextFields(void) {
    REPLACE("NSControl", "mouseDown:", controlMouseDown);
    REPLACE("NSTextField", "safari_boundingRectForCharacterRange:", characterRect);
    REPLACE("NSTextFieldCell", "drawInteriorWithFrame:inView:", drawInterior);
    REPLACE("NSTextFieldCell", "titleRectForBounds:", titleRect);
    {
        Method m = class_getInstanceMethod([NSTextFieldCell class], @selector(titleRectForBounds:));
        if (m) method_setImplementation(m, (IMP)wholeTitle);
    }
    REPLACE("NSTextFieldCell", "drawWithFrame:inView:", drawField);
    REPLACE("NSTextField", "focusRingMaskBounds", ring);
    REPLACE("NSTextView", "drawRect:", drawText);
    REPLACE("NSSearchField", "textDidChange:", searchChange);
    REPLACE("NSTextField", "intrinsicContentSize", fieldSize);
    REPLACE("NSCell", "font", cellFont);
    REPLACE("NSTextFieldCell", "attributedStringValue", text);
    REPLACE("NSTextField", "setStringValue:", setString);
    REPLACE("NSTextField", "textDidEndEditing:", endEditing);
    REPLACE("InteriorUnifiedField", "wantsUpdateLayer", never);
    REPLACE("InteriorUnifiedField", "initWithFrame:unifiedField:", initInterior);
}
