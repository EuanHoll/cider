// Methods Darling has that behave differently from Apple's: replaced here, each calling the original where it can.
#import "sow.h"

#define REPLACE(cls, sel, imp) do { Method m = class_getInstanceMethod(objc_getClass(cls), sel_registerName(sel)); if (m) *(IMP *)&old_##imp = method_setImplementation(m, (IMP)imp); } while (0)

// No image makes no representation, instead of a crash.
static id (*old_repWithImage)(id, SEL, CGImageRef);
static id repWithImage(id self, SEL s, CGImageRef image) { if (image) return old_repWithImage(self, s, image); [self release]; return nil; }
static id (*old_imageWithImage)(id, SEL, CGImageRef, NSSize);
static id imageWithImage(id self, SEL s, CGImageRef image, NSSize size) { return image ? old_imageWithImage(self, s, image, size) : [self initWithSize:size]; }

// Toolbar items: constraints on a view's own size beat its intrinsic size, and a change of them lays the toolbar out again.
@interface NSObject (Toolbar)
- (NSView *)_contentView; - (void)_selectTextWithRange:(NSRange)r; - (NSSize)constrainedSize; - (NSSize)_viewSize; - (BOOL)_sizeFollowsView; - (id)_view; - (void)_toolbarSizeDidChangeFromOldHeight:(CGFloat)h; - (void)_itemViewIntrinsicSizeDidChange:(id)item; - (void)layoutFrameSizeWithWidth:(CGFloat)w;
@end
static NSSize (*old_viewSize)(id, SEL);
static NSSize measure(id self, SEL s) {
    NSSize size = old_viewSize(self, s); NSView *v = [self _contentView]; BOOL width = NO, height = NO;
    for (NSLayoutConstraint *c in v.constraints) if (c.firstItem == v && !c.secondItem && c.active) { width |= c.firstAttribute == NSLayoutAttributeWidth; height |= c.firstAttribute == NSLayoutAttributeHeight; }
    if (!width && !height) return size;
    NSSize fitting = v.fittingSize;
    if (width && fitting.width > 0) size.width = fitting.width;
    if (height && fitting.height > 0) size.height = fitting.height;
    return size;
}
// One layout of the bar asks for the size of each item several times, and each answer solves the constraints of its views.
static CFMutableDictionaryRef measured; static int measuring;
static NSSize viewSize(id self, SEL s) {
    if (![NSThread isMainThread]) return measure(self, s);
    if (!measured) measured = CFDictionaryCreateMutable(NULL, 0, NULL, &kCFTypeDictionaryValueCallBacks);
    NSValue *known = (id)CFDictionaryGetValue(measured, self); if (known) return known.sizeValue;
    NSSize size = measure(self, s); if (measuring) CFDictionarySetValue(measured, self, [NSValue valueWithSize:size]); return size;
}
static void (*old_layoutItems)(NSView *, SEL, CGFloat, BOOL);
static void layoutItems(NSView *self, SEL s, CGFloat width, BOOL setFrame) {
    measuring++; @try { old_layoutItems(self, s, width, setFrame); } @finally { if (!--measuring && measured) CFDictionaryRemoveAllValues(measured); }
}
static void (*old_itemConstraints)(NSView *, SEL);
static void itemConstraints(NSView *self, SEL s) {
    old_itemConstraints(self, s); static char last; Ivar v = class_getInstanceVariable(object_getClass(self), "_toolbarItem"); id item = v ? object_getIvar(self, v) : nil;
    if (!item || ![item _sizeFollowsView]) return;
    NSValue *was = objc_getAssociatedObject(self, &last), *is = [NSValue valueWithSize:[item _viewSize]]; if ([is isEqual:was]) return;
    objc_setAssociatedObject(self, &last, is, OBJC_ASSOCIATION_RETAIN); if (was) [[item toolbar] _itemViewIntrinsicSizeDidChange:item];
}
// An item that wants a share of the window's width gets that, within its own limits, and may ask to be in the middle.
@implementation NSToolbarItem (Compat)
SOW_DOUBLE(preferredWidthRatio, setPreferredWidthRatio, 0)
- (BOOL)wantsToBeCentered { return [objc_getAssociatedObject(self, @selector(wantsToBeCentered)) boolValue]; }
- (void)setWantsToBeCentered:(BOOL)v { objc_setAssociatedObject(self, @selector(wantsToBeCentered), @(v), OBJC_ASSOCIATION_RETAIN); if (v && self.toolbar) self.toolbar.centeredItemIdentifier = self.itemIdentifier; }
@end
static CGFloat (*old_expandWidth)(NSToolbarItem *, SEL, CGFloat);
static CGFloat expandWidth(NSToolbarItem *self, SEL s, CGFloat width) {
    CGFloat ratio = self.preferredWidthRatio, bar = NSWidth([[(id)self.toolbar _view] bounds]);
    return old_expandWidth(self, s, ratio > 0 && bar > 0 ? MIN(width, MAX(self.minSize.width, floor(ratio * bar))) : width);
}
static void (*old_setItemToolbar)(NSToolbarItem *, SEL, NSToolbar *);
static void setItemToolbar(NSToolbarItem *self, SEL s, NSToolbar *t) { old_setItemToolbar(self, s, t); if (t && self.wantsToBeCentered) t.centeredItemIdentifier = self.itemIdentifier; }
// The bar is as high as its highest item, also when that comes later.
static void (*old_insertItem)(NSView *, SEL, id, NSInteger);
static void insertItem(NSView *self, SEL s, id item, NSInteger i) { 
    old_insertItem(self, s, item, i); CGFloat height = 0;
    for (id each in [[(id)self toolbar] items]) if (![each isHidden]) height = MAX(height, [each constrainedSize].height);
    if (self.window && !(self.window.styleMask & NSWindowStyleMaskFullSizeContentView) && !self.hidden && height > NSHeight(self.frame)) [self.window _toolbarSizeDidChangeFromOldHeight:NSHeight(self.frame)];
}

// A toolbar's items are asked for as items to insert; only the customization palette gets copies to show. And toolbars with the
// same identifier follow each other's changes with items of their own, not when one of them just loads its items.
@interface NSToolbar (Items)
- (NSToolbarItem *)_itemForItemIdentifier:(NSString *)i willBeInsertedIntoToolbar:(BOOL)b; - (void)_insertItem:(id)item atIndex:(NSInteger)i; - (void)_removeItemAtIndex:(NSInteger)i;
@end
static int loadingItems;
static NSArray *itemsWithIdentifiers(NSToolbar *self, SEL s, NSArray *identifiers) {
    NSMutableArray *r = [NSMutableArray array];
    for (NSString *i in identifiers) { id item = [self _itemForItemIdentifier:i willBeInsertedIntoToolbar:YES]; if (item) [r addObject:item]; }
    return r;
}
static NSArray *allowedItems(NSToolbar *self, SEL s) {
    NSMutableArray *r = [NSMutableArray array]; id d = self.delegate;
    for (NSString *i in [d toolbarAllowedItemIdentifiers:self]) {
        id item = [i hasPrefix:@"NSToolbar"] ? [self _itemForItemIdentifier:i willBeInsertedIntoToolbar:NO] : [d toolbar:self itemForItemIdentifier:i willBeInsertedIntoToolbar:NO]; if (item) [r addObject:item];
    }
    return r;
}
static void (*old_loadDefaults)(id, SEL); static void loadDefaults(id self, SEL s) { loadingItems++; old_loadDefaults(self, s); loadingItems--; }
static void otherAdded(NSToolbar *self, SEL s, NSNotification *n) {
    NSToolbar *other = n.object; if (loadingItems || other == self || ![other.identifier isEqualToString:self.identifier]) return;
    NSInteger i = [n.userInfo[@"index"] integerValue]; id item = [self _itemForItemIdentifier:[n.userInfo[@"item"] itemIdentifier] willBeInsertedIntoToolbar:YES];
    if (item && i <= self.items.count && self.items.count <= other.items.count) [self _insertItem:item atIndex:i];
}
static void otherRemoved(NSToolbar *self, SEL s, NSNotification *n) {
    NSToolbar *other = n.object; if (loadingItems || other == self || ![other.identifier isEqualToString:self.identifier]) return;
    NSInteger i = [n.userInfo[@"index"] integerValue]; NSString *name = [n.userInfo[@"item"] itemIdentifier];
    if (i < self.items.count && [[self.items[i] itemIdentifier] isEqualToString:name]) [self _removeItemAtIndex:i];
}

// In a window whose content reaches under the toolbar, a change of toolbars (also in another window) put the bar above the window, and made
// the window taller: a browser window came back 52 points higher than it was left.
static void (*old_barSize)(NSWindow *, SEL, CGFloat);
static void barSize(NSWindow *self, SEL s, CGFloat was) {
    if (!(self.styleMask & NSWindowStyleMaskFullSizeContentView)) return old_barSize(self, s, was);
    if (!self.toolbar) return; [(id)self.toolbar layoutFrameSizeWithWidth:NSWidth(self.contentView.superview.bounds)];
    NSView *bar = [(id)self.toolbar _view]; [bar setFrameOrigin:NSMakePoint(NSMinX(bar.frame), NSMaxY(self.contentView.frame) - NSHeight(bar.frame))];
}

// A scroll bar took its direction from its first frame. One made before its scroll view had a size stood upright for good, with a dot for a knob.
static BOOL (*old_upright)(NSScroller *, SEL);
static BOOL upright(NSScroller *self, SEL s) { NSScrollView *v = (id)self.superview; if ([v isKindOfClass:[NSScrollView class]] && v.horizontalScroller == self) return NO; return old_upright(self, s); }

// A web page's scroll bar is a layer whose top is at 0; its picture was drawn upside down there.
static void (*old_drawScroller)(id, SEL, CALayer *, CGContextRef);
static void drawScroller(id self, SEL s, CALayer *l, CGContextRef c) {
    CGContextSaveGState(c);
    if ([l contentsAreFlipped]) { CGContextTranslateCTM(c, 0, CGRectGetMinY(l.bounds) + CGRectGetMaxY(l.bounds)); CGContextScaleCTM(c, 1, -1); }
    old_drawScroller(self, s, l, c); CGContextRestoreGState(c);
}
// And its knob kept its last place or length when the page scrolled or grew just after the bar had been drawn: a new value asked for no new picture.
static void (*old_knobAt)(id, SEL, double), (*old_knobLong)(id, SEL, double);
static void knobAt(NSScroller *self, SEL s, double v) { BOOL same = self.doubleValue == v; old_knobAt(self, s, v); if (!same) [self setNeedsDisplay:YES]; }
static void knobLong(NSScroller *self, SEL s, double v) { BOOL same = self.knobProportion == v; old_knobLong(self, s, v); if (!same) [self setNeedsDisplay:YES]; }

// Views with a layer that drew only a part of themselves, as no more could be seen; see visible() below.
static NSHashTable *cuts;
static void moreRoom(void) {  // asked for once in a turn, when a frame changed: nothing else asks a view that is not to be drawn what shows of it
    static BOOL asked; if (asked || !cuts.count || ![NSThread isMainThread]) return; asked = YES;
    dispatch_async(dispatch_get_main_queue(), ^{ asked = NO; for (NSView *v in cuts.allObjects) if (v.window) [v visibleRect]; });
}

// One frame that is not a number would stop the layout of the whole window.
static CGFloat number(CGFloat v, CGFloat was) { return isfinite(v) ? v : isfinite(was) ? was : 0; }
static void (*old_setFrameOrigin)(NSView *, SEL, NSPoint), (*old_setFrameSize)(NSView *, SEL, NSSize), (*old_setFrame)(NSView *, SEL, NSRect);
static void complain(NSView *self, NSRect r) { static int n; if (n++ < 5) NSLog(@"frame %@ for %@ %@", NSStringFromRect(r), self, getenv("SOW_THROWS") ? [NSThread callStackSymbols] : @""); }
static void setFrameOrigin(NSView *self, SEL s, NSPoint p) {
    if (!isfinite(p.x) || !isfinite(p.y)) { complain(self, (NSRect){ p, NSZeroSize }); p = NSMakePoint(number(p.x, NSMinX(self.frame)), number(p.y, NSMinY(self.frame))); }
    old_setFrameOrigin(self, s, p); moreRoom();
}
static void setFrameSize(NSView *self, SEL s, NSSize z) {
    if (!isfinite(z.width) || !isfinite(z.height)) { complain(self, (NSRect){ NSZeroPoint, z }); z = NSMakeSize(number(z.width, NSWidth(self.frame)), number(z.height, NSHeight(self.frame))); }
    old_setFrameSize(self, s, z); moreRoom();
}
static void setFrame(NSView *self, SEL s, NSRect r) {
    if (!isfinite(r.origin.x + r.origin.y + r.size.width + r.size.height)) {
        NSRect f = self.frame; complain(self, r); r = NSMakeRect(number(r.origin.x, f.origin.x), number(r.origin.y, f.origin.y), number(r.size.width, f.size.width), number(r.size.height, f.size.height));
    }
    old_setFrame(self, s, r);
}

// The mask of a layer grows with it like a sublayer, if it says so (autoresizingMask). Without that the soft right edge Safari gives a long address
// stayed where it was when the page came, and in a larger window half the field was empty.
static void share(CGFloat *at, CGFloat *size, CGFloat more, BOOL before, BOOL sizable, BOOL after) {  // as for sublayers
    int n = before + after; CGFloat own = sizable ? n ? more / 3 : more : 0; if (before) *at += (more - own) / n; *size += own;
}
static void (*old_resizeSublayers)(CALayer *, SEL, CGSize);
static void resizeSublayers(CALayer *self, SEL s, CGSize was) {
    old_resizeSublayers(self, s, was); CALayer *mask = self.mask; CAAutoresizingMask m = mask.autoresizingMask; if (!m) return;
    CGSize z = self.bounds.size; CGRect f = mask.frame, g = f;
    share(&g.origin.x, &g.size.width, z.width - was.width, !!(m & kCALayerMinXMargin), !!(m & kCALayerWidthSizable), !!(m & kCALayerMaxXMargin));
    share(&g.origin.y, &g.size.height, z.height - was.height, !!(m & kCALayerMinYMargin), !!(m & kCALayerHeightSizable), !!(m & kCALayerMaxYMargin));
    g = CGRectIntegral(CGRectStandardize(g)); if (!CGRectEqualToRect(f, g)) mask.frame = g;
}

// Since macOS 14 a view can show outside its superview, unless that clips. Here for views with a layer; others are drawn through their superview.
// And a view that wasn't visible when it should have been drawn is drawn once it is, instead of never.
// A view with a layer keeps what it drew. If that was only the part to be seen then, it is drawn again when more of it shows: a long address
// stayed as wide as the address field was when the page came. What scrolls is drawn again by its scroll view.
static char undrawn, cut;
static void again(NSView *self) {
    static char asked; if (objc_getAssociatedObject(self, &asked)) return; objc_setAssociatedObject(self, &asked, @YES, OBJC_ASSOCIATION_RETAIN); [self retain];
    dispatch_async(dispatch_get_main_queue(), ^{ objc_setAssociatedObject(self, &asked, nil, OBJC_ASSOCIATION_RETAIN); [self setNeedsDisplay:YES]; [self release]; });
}
static NSRect (*old_visible)(NSView *, SEL);
static NSRect visible(NSView *self, SEL s) {
    NSView *v = self.superview; NSRect r = NSZeroRect;
    if (!self.layer || !v) r = old_visible(self, s);
    else if (!self.isHiddenOrHasHiddenAncestor) {
        while (v.superview && v.layer && !v.clipsToBounds && !v.layer.masksToBounds && ![v isKindOfClass:[NSClipView class]]) v = v.superview;
        r = NSIntersectionRect([self convertRect:v.visibleRect fromView:v], self.bounds);
        NSValue *had = objc_getAssociatedObject(self, &cut);
        if (had && !NSIsEmptyRect(r) && !NSContainsRect(NSInsetRect(had.rectValue, -.5, -.5), r)) again(self);
    }
    if (!NSIsEmptyRect(r) && objc_getAssociatedObject(self, &undrawn)) {
        objc_setAssociatedObject(self, &undrawn, nil, OBJC_ASSOCIATION_RETAIN); again(self);
    }
    return r;
}
// Safari checks its toolbar's buttons after every event, so with every turn of the wheel. Darling's drew themselves again, and
// with them the window, also when that changed nothing.
static void (*old_enableItem)(NSToolbarItem *, SEL, BOOL), (*old_enableControl)(NSControl *, SEL, BOOL), (*old_enableSegment)(NSSegmentedControl *, SEL, BOOL, NSInteger);
static void enableItem(NSToolbarItem *self, SEL s, BOOL on) {
    NSControl *v = (NSControl *)self.view; if (self.isEnabled != on || ([v respondsToSelector:@selector(isEnabled)] && v.isEnabled != on)) old_enableItem(self, s, on);
}
static void enableControl(NSControl *self, SEL s, BOOL on) { if (self.isEnabled != on) old_enableControl(self, s, on); }
static void enableSegment(NSSegmentedControl *self, SEL s, BOOL on, NSInteger i) { if ([self isEnabledForSegment:i] != on) old_enableSegment(self, s, on, i); }
// A view that clips what is in it does so in its layer too; Darling only took a note. The address ran over the buttons and out of its field in a small window.
static void (*old_setClips)(NSView *, SEL, BOOL);
static void setClips(NSView *self, SEL s, BOOL on) { old_setClips(self, s, on); self.layer.masksToBounds = on; }
static CALayer *(*old_backing)(NSView *, SEL);
static CALayer *backing(NSView *self, SEL s) { CALayer *l = old_backing(self, s); if (self.clipsToBounds) l.masksToBounds = YES; return l; }
static void (*old_displayDirty)(NSView *, SEL);
static void displayDirty(NSView *self, SEL s) {
    if (self.needsDisplay && !NSIsEmptyRect(self.bounds) && NSIsEmptyRect(self.visibleRect)) objc_setAssociatedObject(self, &undrawn, @YES, OBJC_ASSOCIATION_RETAIN);
    old_displayDirty(self, s);
}
static void (*old_displayRect)(NSView *, SEL, NSRect);
static void displayRect(NSView *self, SEL s, NSRect r) {
    if (self.layer) {
        NSRect seen = self.visibleRect; NSValue *had = objc_getAssociatedObject(self, &cut); BOOL part = !NSIsEmptyRect(seen) && !NSContainsRect(NSInsetRect(seen, -.5, -.5), self.bounds);
        if (part && (!had || NSContainsRect(r, seen)) && !self.enclosingScrollView) {
            if (!cuts) cuts = [[NSHashTable weakObjectsHashTable] retain]; [cuts addObject:self]; objc_setAssociatedObject(self, &cut, [NSValue valueWithRect:seen], OBJC_ASSOCIATION_RETAIN);
        } else if (had && !part && NSContainsRect(r, self.bounds)) { objc_setAssociatedObject(self, &cut, nil, OBJC_ASSOCIATION_RETAIN); [cuts removeObject:self]; }
    }
    old_displayRect(self, s, r);
}

// A click in a text field edits it; it is not a press of a button that sends the action.
static void (*old_controlMouseDown)(NSControl *, SEL, NSEvent *);
static void controlMouseDown(NSControl *self, SEL s, NSEvent *e) {
    if (![self isKindOfClass:[NSTextField class]] || !([(NSTextField *)self isEditable] || [(NSTextField *)self isSelectable])) return old_controlMouseDown(self, s, e);
    if (self.currentEditor) return [self.currentEditor mouseDown:e];
    // A subclass can leave opening the editor to the click (the address field does): then all of the text is selected.
    if (self.window.firstResponder == self) [(id)self _selectTextWithRange:NSMakeRange(0, self.stringValue.length)];
}

// A text field's text is at the top, also in a view whose coordinates start at the bottom. And a cell that moves its drawing rectangle moves the text.
static BOOL framed(NSTextFieldCell *c) { return c.editable && (c.bezeled ? c.bezelStyle == NSTextFieldSquareBezel : c.bordered) && ![c isKindOfClass:[NSComboBoxCell class]]; }
static void (*old_drawInterior)(NSTextFieldCell *, SEL, NSRect, NSView *);
static void hint(NSTextFieldCell *c, NSRect f);
static void drawInterior(NSTextFieldCell *self, SEL s, NSRect f, NSView *v) {
    if (!self.stringValue.length && self.placeholderString.length) { if (![v respondsToSelector:@selector(currentEditor)] || ![(NSTextField *)v currentEditor]) {
            CGFloat line = ceil([self.placeholderString sizeWithAttributes:@{ NSFontAttributeName: self.font }].height); f = [self titleRectForBounds:f]; if (v && !v.isFlipped && line < NSHeight(f)) { f.origin.y = NSMaxY(f) - line; f.size.height = line; } hint(self, f);
        }
        return; }
    CGFloat height = v && !v.isFlipped && self.stringValue.length ? [self cellSizeForBounds:f].height : 0;      // an empty one may show its hint
    if (height > 0 && height < NSHeight(f)) { f.origin.y = NSMaxY(f) - height; f.size.height = height; }
    old_drawInterior(self, s, f, v);
}
// A text field nobody gave a font has the system font; without one its text is drawn in Helvetica.
static NSFont *(*old_cellFont)(NSCell *, SEL);
static NSFont *cellFont(NSCell *self, SEL s) { return old_cellFont(self, s) ?: ([self isKindOfClass:[NSTextFieldCell class]] ? [NSFont systemFontOfSize:13] : nil); }
// Attributed text takes the field's font where it has none of its own.
static NSAttributedString *(*old_text)(NSTextFieldCell *, SEL);
static NSAttributedString *text(NSTextFieldCell *self, SEL s) {
    NSAttributedString *a = old_text(self, s); __block BOOL bare = NO; if (!a.length) return a;
    [a enumerateAttribute:NSFontAttributeName inRange:NSMakeRange(0, a.length) options:0 usingBlock:^(id f, NSRange r, BOOL *stop) { if (!f) bare = *stop = YES; }];
    if (!bare) return a;
    NSMutableAttributedString *m = [[a mutableCopy] autorelease]; NSFont *own = self.font;
    [a enumerateAttribute:NSFontAttributeName inRange:NSMakeRange(0, a.length) options:0 usingBlock:^(id f, NSRange r, BOOL *stop) { if (!f) [m addAttribute:NSFontAttributeName value:own range:r]; }];
    return m;
}
static NSRect (*old_titleRect)(NSTextFieldCell *, SEL, NSRect);
static NSRect titleRect(NSTextFieldCell *self, SEL s, NSRect f) {
    if (framed(self) && !self.bezeled) f = NSInsetRect(f, 3, MAX(0, floor((NSHeight(f) - 20) / 2)));
    static IMP plain; if (!plain) plain = class_getMethodImplementation([NSTextFieldCell class], @selector(drawingRectForBounds:));
    static BOOL busy; if (busy || class_getMethodImplementation(object_getClass(self), @selector(drawingRectForBounds:)) == plain) return old_titleRect(self, s, f);
    busy = YES; NSRect r = [self drawingRectForBounds:f]; busy = NO; return r;
}
// A field that is a little too low keeps its text whole: the line gets the room of the frame above and below.
static NSRect wholeTitle(NSTextFieldCell *self, SEL s, NSRect f) {
    NSRect r = titleRect(self, s, f); NSFont *t = self.font; CGFloat line = t ? ceil(t.ascender - t.descender) + 1 : 16;
    if (!self.bezeled || !framed(self)) {   // a label of one line, exactly as wide as its text: a hair less and the last word went to a second line nobody sees
        if (!self.editable && !self.bezeled && self.wraps && NSHeight(f) < line * 1.7) { NSTextAlignment a = self.alignment; if (a == NSCenterTextAlignment) r.origin.x -= 2; else if (a == NSRightTextAlignment) r.origin.x -= 3; r.size.width += a == NSCenterTextAlignment ? 4 : 3; }
        return r;
    }
    r = NSInsetRect(r, MIN(2, NSWidth(r) / 4), 0);    // macOS leaves 5 points before the text
    if (NSHeight(r) < line && NSHeight(r) > 0) { CGFloat h = MIN(line, NSHeight(f) - 2); r.origin.y = NSMinY(f) + floor((NSHeight(f) - h) / 2); r.size.height = h; } return r;
}

// Fields to type into have a thin grey line with round corners, blue while they are typed into; Darling draws them as macOS 10.14 did, some with a black line.
static void hint(NSTextFieldCell *c, NSRect f) {  // Darling draws it without a font, which is nothing at all
    if (!c.placeholderString.length) return; NSMutableParagraphStyle *p = [[NSMutableParagraphStyle new] autorelease]; p.alignment = c.alignment; p.lineBreakMode = NSLineBreakByTruncatingTail;
    [c.placeholderString drawInRect:f withAttributes:@{ NSFontAttributeName: c.font ?: [NSFont systemFontOfSize:13], NSForegroundColorAttributeName: [NSColor colorWithCalibratedWhite:0.5 alpha:0.7], NSParagraphStyleAttributeName: p }];
}
static void (*old_drawText)(NSTextView *, SEL, NSRect);
static void drawText(NSTextView *self, SEL s, NSRect r) { old_drawText(self, s, r); NSTextField *f = (id)self.delegate; if (self.isFieldEditor && !self.string.length && [f isKindOfClass:[NSTextField class]] && (framed(f.cell) || [f isKindOfClass:objc_getClass("UnifiedField")])) hint(f.cell, NSInsetRect(self.bounds, self.textContainer.lineFragmentPadding + self.textContainerInset.width, 0)); }
static void (*old_drawField)(NSTextFieldCell *, SEL, NSRect, NSView *);
static void drawField(NSTextFieldCell *self, SEL s, NSRect f, NSView *v) {
    if (!framed(self) || !self.drawsBackground) return old_drawField(self, s, f, v); BOOL typed = [v respondsToSelector:@selector(currentEditor)] && [(NSTextField *)v currentEditor]; CGFloat w = typed ? 2 : 1;
    NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(f, w / 2, w / 2) xRadius:5 yRadius:5]; [(self.backgroundColor ?: [NSColor textBackgroundColor]) set]; [p fill];
    p.lineWidth = w; [typed ? [NSColor colorWithCalibratedRed:0 green:0.48 blue:1 alpha:0.6] : [NSColor colorWithCalibratedWhite:0.5 alpha:self.enabled ? 0.5 : 0.25] set]; [p stroke]; if (self.stringValue.length) [self drawInteriorWithFrame:f inView:v]; else if (!typed) hint(self, [self titleRectForBounds:f]);
}
static NSRect (*old_ring)(NSTextField *, SEL); static NSRect ring(NSTextField *self, SEL s) { return framed(self.cell) && self.drawsBackground ? NSZeroRect : old_ring(self, s); }  // the blue line above is the ring; Darling's is square
static NSSize (*old_fieldSize)(NSTextField *, SEL);
static NSSize fieldSize(NSTextField *self, SEL s) { NSSize r = old_fieldSize(self, s); if (r.height > 0 && r.height < (self.bezeled ? 22 : 24) && (!self.bezeled || self.controlSize == NSRegularControlSize) && [self.cell isKindOfClass:[NSTextFieldCell class]] && framed(self.cell)) r.height = 24; return r; }

// The text the address field shows while it is not edited is only a label: a click goes to the field around it.
static id (*old_initInterior)(NSTextField *, SEL, NSRect, id);
static BOOL (*old_never)(id, SEL); static BOOL never(id self, SEL s) { return NO; }  // on macOS a text field can fill its layer without drawing
static id initInterior(NSTextField *self, SEL s, NSRect f, id field) { self = old_initInterior(self, s, f, field); self.selectable = NO; return self; }

// Where some characters of a text field are. Safari's own version asks AppKit for the cell's text layout, which Darling doesn't share.
static NSRect (*old_characterRect)(NSTextField *, SEL, NSRange);
static NSRect characterRect(NSTextField *self, SEL s, NSRange r) {
    NSAttributedString *t = self.attributedStringValue; NSRect b = [self.cell titleRectForBounds:self.bounds]; if (NSMaxRange(r) > t.length) return NSZeroRect;
    NSSize size = [t attributedSubstringFromRange:r].size; b.origin.x += [t attributedSubstringFromRange:NSMakeRange(0, r.location)].size.width; b.size = size; return b;
}

// While a window changes its first responder, views ask it which one is next and whether a click caused it.
static id next; static BOOL byMouse;
static BOOL (*old_makeFirst)(NSWindow *, SEL, id);
static BOOL makeFirst(NSWindow *self, SEL s, id r) {
    id was = next; BOOL wasMouse = byMouse; next = r ?: self; byMouse = [NSApp currentEvent].type == NSEventTypeLeftMouseDown;
    BOOL done = old_makeFirst(self, s, r); next = was; byMouse = wasMouse; return done;
}
@implementation NSWindow (FirstResponder)
- (id)_newFirstResponderAfterResigning { return next; }
- (BOOL)_makingFirstResponderForMouseDown { return byMouse; }
@end
@implementation NSEvent (Compat)
- (BOOL)_isSynthesizedKeyEvent { return NO; }
@end

// +setCellClass: also counts for the classes that have a +cellClass of their own (NSTextField, NSButton, ...).
static void setCellClass(Class self, SEL s, Class cell) { class_replaceMethod(object_getClass((id)self), @selector(cellClass), imp_implementationWithBlock(^Class(id me) { return cell; }), "#@:"); }

// Shortens a string to a width. Safari's own version puts a CTLine together from runs, which Darling's CoreText cannot do.
static IMP old_shortened;
static NSString *shortened(NSString *self, SEL _cmd, NSFont *font, CGFloat width, NSLineBreakMode mode) {
    NSDictionary *a = font ? @{NSFontAttributeName: font} : @{};
    if (mode < NSLineBreakByTruncatingHead || [self sizeWithAttributes:a].width <= width) return self;
    NSString *best = @"…"; NSUInteger low = 0, high = self.length;
    while (low < high) { // the most characters that still fit
        NSUInteger n = (low + high + 1) / 2, head = mode == NSLineBreakByTruncatingHead ? 0 : mode == NSLineBreakByTruncatingMiddle ? (n + 1) / 2 : n, tail = n - head;
        if (head) head = [self rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, head)].length;
        NSUInteger from = self.length - tail; if (tail) from = [self rangeOfComposedCharacterSequenceAtIndex:from].location;
        NSString *s = [NSString stringWithFormat:@"%@…%@", [self substringToIndex:head], [self substringFromIndex:from]];
        if ([s sizeWithAttributes:a].width <= width) { best = s; low = n; } else high = n - 1;
    }
    return best;
}


// A new collection view item has its view, and so everything its viewDidLoad sets up, before it is handed out to be filled.
static id (*old_makeItem)(id, SEL, id, id);
static id makeItem(id self, SEL s, id identifier, NSIndexPath *path) { NSCollectionViewItem *item = old_makeItem(self, s, identifier, path); [item view]; return item; }

// A view controller that names no nib uses the one named after its class, from the app or from its framework. Without one it gets an empty view instead of an exception.
static void (*old_loadView)(id, SEL);
static void loadView(NSViewController *self, SEL s) {
    if (self.nibName) {
        NSBundle *app = [NSBundle mainBundle];  // Safari's own classes name its framework for nibs that are in the app
        if (![self.nibBundle ?: app pathForResource:self.nibName ofType:@"nib"] && [app pathForResource:self.nibName ofType:@"nib"])
            object_setIvar(self, class_getInstanceVariable([NSViewController class], "_nibBundle"), [app retain]);
        // Darling's spelling panel has no nib. WebKit asks for the panel for each menu shortcut on a page; the exception ended Ctrl+R, Ctrl+M and others.
        if ([self isKindOfClass:objc_getClass("NSSpellingViewController")]) { self.view = [[[NSView alloc] initWithFrame:NSMakeRect(0, 0, 300, 200)] autorelease]; return; }
        return old_loadView(self, s);
    }
    for (Class c = [self class]; c && c != [NSViewController class]; c = [c superclass]) {
        NSString *name = [NSStringFromClass(c) componentsSeparatedByString:@"."].lastObject;
        for (NSBundle *b in @[ self.nibBundle ?: [NSBundle mainBundle], [NSBundle bundleForClass:c] ])
            if ([b pathForResource:name ofType:@"nib"] && [b loadNibNamed:name owner:self topLevelObjects:nil]) return;
    }
    self.view = [[NSView new] autorelease];
}

// A view controller that is itself an object in a nib, with its view connected there, is told that the view has loaded.
static int loadingKey;
static char loadedKey;
static NSView *(*old_controllerView)(id, SEL);
static NSView *controllerView(NSViewController *self, SEL s) {
    if (self.isViewLoaded) return old_controllerView(self, s);
    objc_setAssociatedObject(self, &loadingKey, @YES, OBJC_ASSOCIATION_RETAIN); // now viewDidLoad comes from the old -view
    NSView *v = old_controllerView(self, s); objc_setAssociatedObject(self, &loadingKey, nil, OBJC_ASSOCIATION_RETAIN); if (v) objc_setAssociatedObject(self, &loadedKey, @YES, OBJC_ASSOCIATION_RETAIN); return v;
}
@interface NSViewController (SOWAwake) @end
@implementation NSViewController (SOWAwake)
- (void)awakeFromNib {                                  // comes again with each nib it owns, also those of a table's cells: every row in the sidebar made Safari set up and reload the whole list
    [super awakeFromNib]; if (!self.isViewLoaded || objc_getAssociatedObject(self, &loadingKey) || objc_getAssociatedObject(self, &loadedKey)) return;
    objc_setAssociatedObject(self, &loadedKey, @YES, OBJC_ASSOCIATION_RETAIN); [self viewDidLoad];
}
@end

// Safari's sidebar asks for rows whose title it does not have yet; an exception there stops the rest of the sidebar from being drawn.
// Safari puts a page's dialogs (alert, prompt, logins) somewhere else each time, so that nobody is tricked into a click. It asks for places beyond the
// free part of the page as well. A Mac then leaves that wish out; Darling's layout made the page higher, or never came to an end. So: above the middle.
@interface NSObject (SOWDialogs) - (NSView *)dimmingView; - (NSView *)tabDialogView; @end
static NSArray *(*old_dialogPlace)(id, SEL, long, double, double);
static NSArray *dialogPlace(id self, SEL s, long place, double top, double away) {
    NSWindow *w = [self dimmingView].window; double bar = w ? NSHeight(w.contentView.frame) - NSMaxY(w.contentLayoutRect) : 0;       // the toolbar, which its layout counts twice
    double most = MAX((NSHeight([self dimmingView].bounds) - NSHeight([self tabDialogView].frame)) / 2 - top - bar - 5, 0); return old_dialogPlace(self, s, place, top, -fmod(fabs(away), most + 1));
}
// Return in a text field that has nothing to do itself presses the default button, as in a page's prompt() or a login.
static void (*old_endEditing)(NSTextField *, SEL, NSNotification *);
static void endEditing(NSTextField *self, SEL s, NSNotification *n) {
    NSWindow *w = [[self.window retain] autorelease]; NSEvent *e = [NSApp currentEvent]; BOOL press = [n.userInfo[@"NSTextMovement"] intValue] == NSReturnTextMovement && !self.action && w.defaultButtonCell && e.type == NSKeyDown;
    old_endEditing(self, s, n); if (press) dispatch_async(dispatch_get_main_queue(), ^{ [w performKeyEquivalent:e]; });      // once the field has finished
}
// A search field sends its action shortly after each letter; Darling's waits for Return. Find on page, bookmarks and history search as one types.
@interface NSSearchField (SOWSearch) - (void)_sowSearch; @end
@implementation NSSearchField (SOWSearch) - (void)_sowSearch { if (self.action) [self sendAction:self.action to:self.target]; } @end
static void (*old_searchChange)(NSSearchField *, SEL, NSNotification *);
static void searchChange(NSSearchField *self, SEL s, NSNotification *n) {
    old_searchChange(self, s, n); [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(_sowSearch) object:nil]; if (self.sendsWholeSearchString) return;
    [self performSelector:@selector(_sowSearch) withObject:nil afterDelay:self.sendsSearchStringImmediately ? 0 : self.stringValue.length < 3 ? 0.4 : 0.2];
}
// Escape presses the button that waits for it, also from a text field.
static void escape(NSWindow *self, SEL s, id sender) { NSEvent *e = [NSApp currentEvent]; if (e.type == NSKeyDown && e.keyCode == 53) [self performKeyEquivalent:e]; }
static void (*old_setString)(id, SEL, NSString *);
static void setString(id self, SEL s, NSString *t) { old_setString(self, s, t ?: @""); }

// On macOS the new key window is already NSApp's when it is told. Safari's windows look there, and give the focus back to the one they find,
// which here was the previous one: after Settings had been open no other window got the keyboard again.
@interface NSApplication (KeyWindow) - (void)_setKeyWindow:(NSWindow *)w; @end
static void (*old_becomeKey)(NSWindow *, SEL);
static void becomeKey(NSWindow *self, SEL s) {
    NSWindow *before = [[NSApp.keyWindow retain] autorelease]; if (before == self) before = nil;
    if (before) [NSApp _setKeyWindow:nil];
    old_becomeKey(self, s); [before resignKeyWindow];
}

// Safari's history sends visits and their titles to its service in batches. A title that comes in the same millisecond as its visit, as often here, can get lost
// between two of them ("(no title)" in the History). So it is told once more.
@interface NSObject (SOWVisit) - (NSString *)title; @end
static void (*old_titled)(id, SEL, id);
static void titled(id self, SEL s, id visit) {
    old_titled(self, s, visit); if (![visit title].length) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ old_titled(self, s, visit); });
}

__attribute__((constructor)) static void install(void) {
    REPLACE("NSString", "safari_stringWithFont:forWidth:lineBreakMode:", shortened);
    REPLACE("NSCollectionView", "makeItemWithIdentifier:forIndexPath:", makeItem);
    REPLACE("NSViewController", "loadView", loadView);
    REPLACE("NSViewController", "view", controllerView);
    REPLACE("Window", "becomeKeyWindow", becomeKey);
    REPLACE("NSBitmapImageRep", "initWithCGImage:", repWithImage);
    REPLACE("NSImage", "initWithCGImage:size:", imageWithImage);
    method_setImplementation(class_getClassMethod([NSControl class], @selector(setCellClass:)), (IMP)setCellClass);
    REPLACE("NSWindow", "makeFirstResponder:", makeFirst);
    static IMP old_itemsWithIdentifiers, old_allowedItems, old_otherAdded, old_otherRemoved;
    REPLACE("NSToolbar", "_itemsWithIdentifiers:", itemsWithIdentifiers);
    REPLACE("NSToolbar", "_allowedToolbarItems", allowedItems);
    REPLACE("NSToolbar", "loadDefaultItemsIfNeeded", loadDefaults);
    REPLACE("NSScrollerImp", "drawLayer:inContext:", drawScroller);
    REPLACE("NSScrollerImp", "setDoubleValue:", knobAt); REPLACE("NSScrollerImp", "setKnobProportion:", knobLong);
    REPLACE("NSScroller", "isVertical", upright);
    REPLACE("NSWindow", "_toolbarSizeDidChangeFromOldHeight:", barSize);
    REPLACE("NSToolbar", "toolbarWillAddItem:", otherAdded);
    REPLACE("NSToolbar", "toolbarDidRemoveItem:", otherRemoved);
    REPLACE("NSToolbarItem", "_expandWidth:", expandWidth);
    REPLACE("NSToolbarItem", "_setToolbar:", setItemToolbar);
    REPLACE("NSView", "setFrameOrigin:", setFrameOrigin);
    REPLACE("NSView", "setFrameSize:", setFrameSize);
    REPLACE("NSView", "setFrame:", setFrame);
    REPLACE("NSView", "calculateVisibleRect", visible);
    REPLACE("CALayer", "resizeSublayersWithOldSize:", resizeSublayers); REPLACE("NSView", "setClipsToBounds:", setClips); REPLACE("NSView", "makeBackingLayer", backing);
    REPLACE("NSView", "_displayIfNeededWithoutViewWillDraw", displayDirty); REPLACE("NSView", "displayRectIgnoringOpacity:", displayRect);
    REPLACE("NSToolbarItem", "setEnabled:", enableItem); REPLACE("NSControl", "setEnabled:", enableControl); REPLACE("NSSegmentedControl", "setEnabled:forSegment:", enableSegment);
    REPLACE("NSControl", "mouseDown:", controlMouseDown);
    REPLACE("NSTextField", "safari_boundingRectForCharacterRange:", characterRect);
    REPLACE("NSTextFieldCell", "drawInteriorWithFrame:inView:", drawInterior);
    REPLACE("NSTextFieldCell", "titleRectForBounds:", titleRect); { Method m = class_getInstanceMethod([NSTextFieldCell class], @selector(titleRectForBounds:)); if (m) method_setImplementation(m, (IMP)wholeTitle); } REPLACE("NSTextFieldCell", "drawWithFrame:inView:", drawField); REPLACE("NSTextField", "focusRingMaskBounds", ring); REPLACE("NSTextView", "drawRect:", drawText); REPLACE("NSSearchField", "textDidChange:", searchChange);
    { Method m = class_getInstanceMethod([NSWindow class], @selector(cancelOperation:)); if (m) method_setImplementation(m, (IMP)escape); } REPLACE("NSTextField", "intrinsicContentSize", fieldSize);
    REPLACE("NSCell", "font", cellFont);
    REPLACE("NSTextFieldCell", "attributedStringValue", text);
    REPLACE("TabDialogInstaller", "_dialogPlacementConstraintsForPlacement:verticalOffset:additionalOffsetToAvoidClickJacking:", dialogPlace);
    REPLACE("NSTextField", "setStringValue:", setString); REPLACE("NSTextField", "textDidEndEditing:", endEditing);
    REPLACE("InteriorUnifiedField", "wantsUpdateLayer", never);
    REPLACE("InteriorUnifiedField", "initWithFrame:unifiedField:", initInterior);
    REPLACE("NSToolbarItem", "_viewSize", viewSize); REPLACE("NSToolbarView", "layoutViewsWithWidth:setFrame:", layoutItems);
    REPLACE("NSToolbarItemView", "updateConstraintsForSubtreeIfNeeded", itemConstraints);
    REPLACE("NSToolbarView", "_insertItem:atIndex:", insertItem);
    REPLACE("WBSHistoryServiceStore", "visitTitleWasUpdated:", titled);
}
