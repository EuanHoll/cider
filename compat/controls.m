// Controls and toolbars that Darling draws or measures differently from macOS.
#import <objc/message.h>
#import "sow.h"
@interface NSObject (Private)
- (NSDictionary *)_labelAttributes;
- (NSSize)constrainedSize;
- (NSView *)_contentView;
- (NSToolbarItem *)toolbarItem;
- (CGFloat)_displayWidthOfColumns;
- (void)_autoresizeColumnsToFitClipView;
- (CGFloat)_effectiveRowHeight;
- (BOOL)_delegateSuppliesRowHeights;
@end

// The typesetter puts the baseline at the ascent rounded up; with only the nearest whole number as line height, tails
// of letters are cut off.
static CGFloat (*old_lineHeight)(NSFont *, SEL);

static CGFloat lineHeight(NSFont *self, SEL s) {
    return MAX(old_lineHeight(self, s), ceil(self.ascender) + round(-self.descender) + round(self.leading));
}

// The picture of a pop-up button's item is always left of its title.
static NSCellImagePosition (*old_popUpImage)(NSPopUpButtonCell *, SEL);

static NSCellImagePosition popUpImage(NSPopUpButtonCell *self, SEL s) {
    NSCellImagePosition p = old_popUpImage(self, s);
    return p == NSImageOnly ? p : NSImageLeft;
}

BOOL SOWDark(void); // controlslook.m
// A toolbar item with a picture and a label: the selected one is blue on a rounded grey field.
static void (*old_itemDraw)(NSToolbarItem *, SEL, NSRect, BOOL);

static void itemDraw(NSToolbarItem *self, SEL s, NSRect r, BOOL pressed) {
    NSToolbar *bar = self.toolbar;
    NSImage *image = self.image;
    if (bar.displayMode == NSToolbarDisplayModeIconOnly || bar.displayMode == NSToolbarDisplayModeLabelOnly ||
        [self _contentView] || !image)
        return old_itemDraw(self, s, r, pressed);
    BOOL selected = [self.itemIdentifier isEqual:bar.selectedItemIdentifier];
    CGFloat ink = SOWDark();
    if (selected) {
        [[NSColor colorWithCalibratedWhite:ink alpha:0.08] set];
        [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(r, 1, 0) xRadius:6 yRadius:6] fill];
    }
    NSColor *color = selected ? [NSColor controlAccentColor]
                              : [NSColor colorWithCalibratedWhite:ink alpha:self.enabled ? 0.65 : 0.3];
    if (pressed) color = [color blendedColorWithFraction:0.4 ofColor:[NSColor blackColor]] ?: color;
    NSMutableDictionary *look = [[[bar _labelAttributes] mutableCopy] autorelease];
    look[NSForegroundColorAttributeName] = color;
    NSSize text = [self.label sizeWithAttributes:look], size = {24, 24};
    [self.label drawInRect:NSMakeRect(NSMinX(r) + floor((NSWidth(r) - ceil(text.width)) / 2), NSMinY(r) + 3,
                                      ceil(text.width) + 1, text.height)
            withAttributes:look];
    CGFloat below = NSMinY(r) + 3 + text.height;
    NSRect box = {
        {NSMinX(r) + floor((NSWidth(r) - size.width) / 2), below + floor((NSMaxY(r) - below - size.height) / 2)}, size};
    if (![image isTemplate]) {
        [image drawInRect:box
                 fromRect:NSZeroRect
                operation:NSCompositingOperationSourceOver
                 fraction:self.enabled ? 1 : 0.5];
        return;
    }
    CGContextRef c = [NSGraphicsContext currentContext].graphicsPort;
    CGContextSaveGState(c);
    CGContextBeginTransparencyLayer(c, NULL);
    [image drawInRect:box fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1];
    [color set];
    NSRectFillUsingOperation(box, NSCompositingOperationSourceIn);
    CGContextEndTransparencyLayer(c);
    CGContextRestoreGState(c);
}

// Its view drew a gradient behind the selected item.
static void (*old_itemView)(NSView *, SEL, NSRect);

static void itemView(NSView *self, SEL s, NSRect r) {
    NSToolbarItem *item =
        [self respondsToSelector:@selector(toolbarItem)] ? [(id)self toolbarItem] : [self valueForKey:@"_toolbarItem"];
    if ([item _contentView] || !item.image) return old_itemView(self, s, r);
    BOOL pressed = [[self valueForKey:@"_isHighlighted"] boolValue];
    itemDraw(item, NULL, self.bounds, pressed);
}

// The panes of a settings window are in the middle of its toolbar.
static void (*old_barLayout)(NSView *, SEL, CGFloat, BOOL);

static void barLayout(NSView *self, SEL s, CGFloat width, BOOL setFrame) {
    old_barLayout(self, s, width, setFrame);
    if (![[(id)self toolbar].identifier isEqual:@"NSPreferences"]) return;
    CGFloat left = INFINITY, right = 0;
    for (NSView *v in self.subviews) {
        left = MIN(left, NSMinX(v.frame));
        right = MAX(right, NSMaxX(v.frame));
    }
    CGFloat move = floor((width - right - left) / 2);
    if (move <= 0 || right <= left) return;
    for (NSView *v in self.subviews)
        [v setFrameOrigin:NSMakePoint(NSMinX(v.frame) + move, NSMinY(v.frame))];
}

@implementation NSToolbar (Compat)

- (NSSize)_minimumWindowSizeEnsuringVisibilityOfItem:(id)wanted {
    CGFloat width = 12; // margins
    for (NSToolbarItem *item in self.items)
        width += [item constrainedSize].width;
    return NSMakeSize(ceil(width), 0);
}

@end

// Showing an arranged view also undoes "not visible" as its priority, which nibs store for views that start out
// hidden.
static void (*old_stackObserve)(NSStackView *, SEL, NSString *, id, id, void *);

static void stackObserve(NSStackView *self, SEL s, NSString *key, id view, id change, void *context) {
    if ([key isEqual:@"hidden"] && self.detachesHiddenViews && [self.views containsObject:view] && ![view isHidden] &&
        [self visibilityPriorityForView:view] == 0)
        [self setVisibilityPriority:1000 forView:view];
    old_stackObserve(self, s, key, view, change, context);
}

// Darling fills a box's frame with the border colour as if it were opaque, and with square corners.
static void (*old_boxDraw)(NSBox *, SEL, NSRect);

static void boxDraw(NSBox *self, SEL s, NSRect r) {
    if ((self.boxType == NSBoxPrimary || self.boxType == NSBoxOldStyle) && self.borderType == NSNoBorder &&
        self.titlePosition == NSNoTitle)
        return;
    if (self.boxType == NSBoxSeparator && !self.isTransparent) {
        NSRect b = self.bounds;
        [[NSColor separatorColor] setFill];
        NSRectFillUsingOperation(NSWidth(b) >= NSHeight(b) ? NSMakeRect(NSMinX(b), floor(NSMidY(b)), NSWidth(b), 1)
                                                           : NSMakeRect(floor(NSMidX(b)), NSMinY(b), 1, NSHeight(b)),
                                 NSCompositingOperationSourceOver);
        return;
    }
    if (self.boxType != NSBoxCustom || self.isTransparent) return old_boxDraw(self, s, r);
    CGFloat round = self.cornerRadius, w = self.borderType == NSNoBorder ? 0 : self.borderWidth;
    [self.fillColor set];
    [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:round yRadius:round] fill];
    if (w <= 0) return;
    NSBezierPath *line = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, w / 2, w / 2)
                                                         xRadius:MAX(round - w / 2, 0)
                                                         yRadius:MAX(round - w / 2, 0)];
    line.lineWidth = w;
    [self.borderColor set];
    [line stroke];
}

// A box with constraints keeps its content view inside the border. Darling leaves it the size it had in the nib,
// which cuts off what is in it.
static void (*old_boxSize)(NSBox *, SEL, NSSize);

static void boxSize(NSBox *self, SEL s, NSSize size) {
    old_boxSize(self, s, size);
    NSView *v = self.contentView;
    if (!v || self.boxType != NSBoxCustom || self.translatesAutoresizingMaskIntoConstraints) return;
    BOOL free = v.autoresizesSubviews;
    NSPoint o = v.frame.origin;
    if (o.x < 0 || o.y < 0) return;
    for (NSView *in in v.subviews)
        if (!in.translatesAutoresizingMaskIntoConstraints) v.autoresizesSubviews = NO;
    [v setFrameSize:NSMakeSize(MAX(size.width - 2 * o.x, 0), MAX(size.height - 2 * o.y, 0))];
    v.autoresizesSubviews = free;
}

// A line between things is one point thick; without a size of its own it filled the whole of Safari's sign-in dialog.
static NSSize boxNatural(NSBox *self, SEL s) {
    if (self.boxType != NSBoxSeparator) return NSMakeSize(NSViewNoIntrinsicMetric, NSViewNoIntrinsicMetric);
    return NSHeight(self.frame) > NSWidth(self.frame) && NSWidth(self.frame) > 0
               ? NSMakeSize(1, NSViewNoIntrinsicMetric)
               : NSMakeSize(NSViewNoIntrinsicMetric, 1);
}

// A column made without a name could be no wider than nothing, so the suggestions of a page's <datalist> had no text.
static id columnInit(NSTableColumn *self, SEL s) { return [self initWithIdentifier:@""]; }

@implementation NSColor (Containers)

+ (NSColor *)containerBorderColor {
    return [NSColor colorWithCalibratedWhite:0 alpha:0.15];
}

@end

// Columns grow with the table also when they left space at its old width (macOS 26).
static void (*old_tableSize)(NSTableView *, SEL, NSSize);

static void tableSize(NSTableView *self, SEL s, NSSize old) {
    old_tableSize(self, s, old);
    CGFloat width = NSWidth(self.superview.bounds);
    if (width > old.width && [self _displayWidthOfColumns] < width - 0.5) {
        [self _autoresizeColumnsToFitClipView];
        [self tile];
    }
}

// A new header takes the place of the old one in the scroll view.
static void (*old_header)(NSTableView *, SEL, NSTableHeaderView *);

static void header(NSTableView *self, SEL s, NSTableHeaderView *h) {
    NSClipView *c = (id)self.headerView.superview;
    old_header(self, s, h);
    if (h && [c isKindOfClass:[NSClipView class]] && c.documentView != h) {
        c.documentView = h;
        [self tile];
    }
}

// A table that found no rows while its nib was loading, before its owner had them, looks again until it is in a
// window.
static NSInteger (*old_rowCount)(NSTableView *, SEL);

static NSInteger rowCount(NSTableView *self, SEL s) {
    NSInteger n = old_rowCount(self, s);
    static BOOL busy;
    if (n || busy || self.window || ![(id)self.dataSource respondsToSelector:@selector(numberOfRowsInTableView:)])
        return n;
    busy = YES;
    if ([self.dataSource numberOfRowsInTableView:self] > 0) {
        [self noteNumberOfRowsChanged];
        n = old_rowCount(self, s);
    }
    busy = NO;
    return n;
}

// A delegate that is making a row's view may ask the table for that view, to set its picture: it gets the one it just
// took.
static NSTableView *making;
static NSInteger makingRow;
static NSView *made;
static NSView *(*old_delegateView)(NSTableView *, SEL, NSTableColumn *, NSInteger);

static NSView *delegateView(NSTableView *self, SEL s, NSTableColumn *c, NSInteger row) {
    NSTableView *t = making;
    NSInteger r = makingRow;
    NSView *m = made;
    making = self;
    makingRow = row;
    made = nil;
    NSView *v = old_delegateView(self, s, c, row);
    making = t;
    makingRow = r;
    made = m;
    return v;
}

static NSView *(*old_makeView)(NSTableView *, SEL, id, id);

static NSView *makeView(NSTableView *self, SEL s, id name, id owner) {
    NSView *v = old_makeView(self, s, name, owner);
    if (making == self) made = v;
    return v;
}

static NSView *(*old_viewAt)(NSTableView *, SEL, NSInteger, NSInteger, BOOL);

static NSView *viewAt(NSTableView *self, SEL s, NSInteger c, NSInteger row, BOOL make) {
    return making == self && makingRow == row && made ? made : old_viewAt(self, s, c, row, make);
}

// A field that gets the focus before it is laid out has no width yet: what is typed in it would never have room.
static void (*old_containerSize)(NSTextContainer *, SEL, NSSize);

static void containerSize(NSTextContainer *self, SEL s, NSSize size) {
    if (self.textView.fieldEditor) {
        if (size.width <= 0) size.width = 1e7;
        if (size.height <= 0) size.height = 1e7;
    }
    old_containerSize(self, s, size);
}

// Once such a field has a size, its editor gets its place in it; it keeps that place while a layout makes the field
// empty for a moment.
static void fieldSize(NSTextField *self, SEL s, NSSize size) {
    NSTextView *t = (id)self.currentEditor;
    NSClipView *clip = (id)t.superview;
    if (clip.superview != self) clip = nil;
    NSRect old = clip.frame;
    struct objc_super up = {self, [NSTextField superclass]};
    ((void (*)(struct objc_super *, SEL, NSSize))objc_msgSendSuper)(&up, s, size);
    if (!clip) return;
    if (size.width <= 0) {
        clip.frame = old;
        return;
    }
    if (old.size.width > 0) {
        clip.frame = [self.cell titleRectForBounds:self.bounds];
        return;
    }
    NSRange r = t.selectedRange;
    [self.cell selectWithFrame:self.bounds inView:self editor:t delegate:self start:r.location length:r.length];
    // (Darling moves an empty selection to the start)
    t.selectedRange = r;
    [clip scrollToPoint:NSZeroPoint];
}

// Hidden rows take no room.
static char hiddenRows;

static NSIndexSet *hidden(NSTableView *t) { return objc_getAssociatedObject(t, &hiddenRows); }

static BOOL (*old_hasHeights)(NSTableView *, SEL);

static BOOL hasHeights(NSTableView *self, SEL s) {
    return hidden(self).count || self.usesAutomaticRowHeights || old_hasHeights(self, s);
}

// Rows as high as their contents (the reading list). A row that was never made counts with what the delegate or the
// table says.
static CGFloat contentHeight(NSTableView *t, NSInteger row) {
    CGFloat h = 0;
    static BOOL busy;
    if (busy) return 0;
    busy = YES;
    for (NSInteger c = 0; c < t.numberOfColumns; c++) {
        NSView *v = [t viewAtColumn:c row:row makeIfNecessary:NO];
        if (!v || !v.superview) continue;
        CGFloat w = [t.tableColumns[c] width];
        NSLayoutConstraint *k = [v.widthAnchor constraintEqualToConstant:w];
        k.priority = 999;
        k.active = YES;
        h = MAX(h, ceil(v.fittingSize.height));
        k.active = NO;
    }
    busy = NO;
    return h;
}

static char waitingRows, rowSizes;

// After the row is in place, for all new ones together
static void measure(NSTableView *t, NSInteger row) {
    NSMutableIndexSet *all = objc_getAssociatedObject(t, &waitingRows);
    if (all) {
        [all addIndex:row];
        return;
    }
    all = [NSMutableIndexSet indexSetWithIndex:row];
    objc_setAssociatedObject(t, &waitingRows, all, OBJC_ASSOCIATION_RETAIN);
    [t retain];
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
        NSMutableIndexSet *other = [NSMutableIndexSet indexSet];
        objc_setAssociatedObject(t, &waitingRows, nil, OBJC_ASSOCIATION_RETAIN);
        NSMutableDictionary *sizes = objc_getAssociatedObject(t, &rowSizes);
        if (!sizes) {
            sizes = [NSMutableDictionary dictionary];
            objc_setAssociatedObject(t, &rowSizes, sizes, OBJC_ASSOCIATION_RETAIN);
        }
        [all enumerateIndexesUsingBlock:^(NSUInteger i, BOOL *stop) {
            if (i < t.numberOfRows) {
                CGFloat h = contentHeight(t, i);
                if (h > 0) sizes[@(i)] = @(h);
                if (h > 0 && fabs(h - NSHeight([t rectOfRow:i]) + t.intercellSpacing.height) > 0.5) [other addIndex:i];
            }
        }];
        if (other.count) {
            [t noteHeightOfRowsWithIndexesChanged:other];
            [t tile];
            [t setNeedsDisplay:YES];
        }
        [t release];
    });
    CFRunLoopWakeUp(CFRunLoopGetMain());
}

static CGFloat (*old_rowHeight)(NSTableView *, SEL, NSInteger);

static CGFloat rowHeight(NSTableView *self, SEL s, NSInteger row) {
    if ([hidden(self) containsIndex:row]) return -self.intercellSpacing.height;
    if (self.usesAutomaticRowHeights) {
        CGFloat h = 0;
        NSNumber *known = [objc_getAssociatedObject(self, &rowSizes) objectForKey:@(row)];
        measure(self, row); /* other rows may have come before it */
        if (known) h = known.doubleValue;
        if (h > 0) return h;
        id d = self.delegate;
        return [d respondsToSelector:@selector(tableView:heightOfRow:)] ? [d tableView:self heightOfRow:row]
                                                                        : [self _effectiveRowHeight];
    }
    return old_hasHeights(self, @selector(_delegateSuppliesRowHeights)) ? old_rowHeight(self, s, row)
                                                                        : [self _effectiveRowHeight];
}

static id (*old_rowView)(NSTableView *, SEL, NSInteger, BOOL);

static id rowView(NSTableView *self, SEL s, NSInteger row, BOOL make) {
    NSView *v = old_rowView(self, s, row, make);
    if (make && v && self.usesAutomaticRowHeights) measure(self, row);
    if (hidden(self)) v.hidden = [hidden(self) containsIndex:row];
    return v;
}

static void hide(NSTableView *t, NSIndexSet *rows, BOOL on) {
    NSMutableIndexSet *all = [[[NSMutableIndexSet alloc] init] autorelease];
    if (hidden(t)) [all addIndexes:hidden(t)];
    if (on)
        [all addIndexes:rows];
    else
        [all removeIndexes:rows];
    if (all.count ? [all isEqualToIndexSet:hidden(t)] : !hidden(t).count) return;
    objc_setAssociatedObject(t, &hiddenRows, all, OBJC_ASSOCIATION_RETAIN);
    [t noteHeightOfRowsWithIndexesChanged:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, t.numberOfRows)]];
    [t tile];
    [rows
        enumerateIndexesUsingBlock:^(NSUInteger i, BOOL *stop) { [t rowViewAtRow:i makeIfNecessary:NO].hidden = on; }];
}

@implementation NSTableView (Compat)
SOW_VALUE(NSInteger, groupRowStyle, setGroupRowStyle, 0)

- (NSIndexSet *)hiddenRowIndexes {
    return hidden(self) ?: [NSIndexSet indexSet];
}

- (void)hideRowsAtIndexes:(NSIndexSet *)rows withAnimation:(NSUInteger)animation {
    hide(self, rows, YES);
}

- (void)unhideRowsAtIndexes:(NSIndexSet *)rows withAnimation:(NSUInteger)animation {
    hide(self, rows, NO);
}

@end

// A combo box: a white field with a small button at its right end.
static void (*old_comboDraw)(NSComboBoxCell *, SEL, NSRect, NSView *);

static void comboDraw(NSComboBoxCell *self, SEL s, NSRect f, NSView *v) {
    BOOL flipped = v.isFlipped;
    f = NSInsetRect(f, 1, 2);
    f.size.width -= 2;
    NSBezierPath *edge = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(f, 0.5, 0.5) xRadius:5 yRadius:5];
    [[NSColor textBackgroundColor] set];
    [edge fill];
    [[NSColor colorWithCalibratedWhite:0 alpha:0.2] set];
    [edge stroke];
    CGFloat side = NSHeight(f) - 6;
    NSRect b = {{NSMaxX(f) - side - 3, NSMinY(f) + 3}, {side, side}};
    [[NSColor colorWithCalibratedWhite:0 alpha:self.isEnabled ? 0.08 : 0.04] set];
    [[NSBezierPath bezierPathWithRoundedRect:b xRadius:4 yRadius:4] fill];
    CGFloat x = NSMidX(b), y = NSMidY(b), d = flipped ? 1.5 : -1.5;
    NSBezierPath *arrow = [NSBezierPath bezierPath];
    arrow.lineWidth = 1.5;
    [arrow moveToPoint:NSMakePoint(x - 3.5, y - d)];
    [arrow lineToPoint:NSMakePoint(x, y + d)];
    [arrow lineToPoint:NSMakePoint(x + 3.5, y - d)];
    [[NSColor colorWithCalibratedWhite:0 alpha:self.isEnabled ? 0.75 : 0.3] set];
    [arrow stroke];
    NSSize text = [self.attributedStringValue size];
    if ([(NSControl *)v currentEditor]) return;
    [self.attributedStringValue drawInRect:NSMakeRect(NSMinX(f) + 5, floor(NSMidY(f) - text.height / 2),
                                                      MAX(NSMinX(b) - NSMinX(f) - 7, 0), text.height)];
}

// A button that updates its layer, instead of drawing, still shows its picture there (AppKit has a view for that).
static char pictureKey;
static void (*old_buttonLayer)(NSButton *, SEL);

static void buttonLayer(NSButton *self, SEL s) {
    old_buttonLayer(self, s);
    CALayer *l = objc_getAssociatedObject(self, &pictureKey);
    NSImage *i = self.image;
    if (!i || !self.layer || self.imagePosition == NSNoImage) {
        [l removeFromSuperlayer];
        return;
    }
    if (!l) {
        l = [CALayer layer];
        l.zPosition = 1;
        objc_setAssociatedObject(self, &pictureKey, l, OBJC_ASSOCIATION_RETAIN);
    }
    if (i.isTemplate) i = [i _imageByApplyingTintColor:self.contentTintColor ?: [NSColor labelColor]] ?: i;
    NSRect r = {NSZeroPoint, i.size};
    l.contents = (id)[i CGImageForProposedRect:&r context:nil hints:nil];
    l.opacity = self.enabled ? 1 : 0.4;
    l.bounds = NSRectToCGRect((NSRect){NSZeroPoint, i.size});
    l.position = CGPointMake(NSMidX(self.bounds), NSMidY(self.bounds));
    if (l.superlayer != self.layer) [self.layer addSublayer:l];
}

// The system's spacing between controls is 8 points.
#define SPACING(name, base)                                            \
    -(NSLayoutConstraint *)name : (id)anchor multiplier : (CGFloat)m { \
        return [self base:anchor constant:8 * m];                      \
    }

@implementation NSLayoutXAxisAnchor (Compat)
SPACING(constraintEqualToSystemSpacingAfterAnchor, constraintEqualToAnchor)
SPACING(constraintGreaterThanOrEqualToSystemSpacingAfterAnchor, constraintGreaterThanOrEqualToAnchor)
SPACING(constraintLessThanOrEqualToSystemSpacingAfterAnchor, constraintLessThanOrEqualToAnchor)
@end

@implementation NSLayoutYAxisAnchor (Compat)
SPACING(constraintEqualToSystemSpacingBelowAnchor, constraintEqualToAnchor)
SPACING(constraintGreaterThanOrEqualToSystemSpacingBelowAnchor, constraintGreaterThanOrEqualToAnchor)
SPACING(constraintLessThanOrEqualToSystemSpacingBelowAnchor, constraintLessThanOrEqualToAnchor)
@end

// A click asked for by the program sends the action; Darling only does that for buttons. Safari's address field goes
// to its address that way when Return came before the suggestions did.
static void performClick(NSTextField *self, SEL s, id sender) {
    if (self.isEnabled) [self sendAction:self.action to:self.target];
}

__attribute__((constructor)) static void install(void) {
    class_addMethod(objc_getClass("NSTextField"), sel_registerName("performClick:"), (IMP)performClick, "v@:@");
    REPLACE("NSFont", "defaultLineHeightForFont", lineHeight);
    REPLACE("NSPopUpButtonCell", "imagePosition", popUpImage);
    REPLACE("NSToolbarItem", "drawInRect:highlighted:", itemDraw);
    REPLACE("NSStackView", "observeValueForKeyPath:ofObject:change:context:", stackObserve);
    REPLACE("NSBox", "drawRect:", boxDraw);
    class_addMethod(objc_getClass("NSButton"), @selector(updateLayer),
                    class_getMethodImplementation([NSView class], @selector(updateLayer)), "v@:");
    REPLACE("NSButton", "updateLayer", buttonLayer);
    REPLACE("NSTextContainer", "setContainerSize:", containerSize);
    class_addMethod([NSTextField class], @selector(setFrameSize:), (IMP)fieldSize, "v@:{CGSize=dd}");
    REPLACE("NSTableView", "_delegateCellViewForTableColumn:row:", delegateView);
    REPLACE("NSTableView", "makeViewWithIdentifier:owner:", makeView);
    REPLACE("NSTableView", "viewAtColumn:row:makeIfNecessary:", viewAt);
    REPLACE("NSTableView", "resizeWithOldSuperviewSize:", tableSize);
    REPLACE("NSTableView", "setHeaderView:", header);
    REPLACE("NSTableView", "numberOfRows", rowCount);
    REPLACE("NSTableView", "_delegateSuppliesRowHeights", hasHeights);
    REPLACE("NSTableView", "_delegateHeightOfRow:", rowHeight);
    REPLACE("NSTableView", "_rowViewForRow:make:", rowView);
    REPLACE("NSComboBoxCell", "drawWithFrame:inView:", comboDraw);
    class_addMethod(objc_getClass("NSBox"), @selector(setFrameSize:),
                    class_getMethodImplementation([NSView class], @selector(setFrameSize:)), "v@:{CGSize=dd}");
    class_addMethod(objc_getClass("NSTableColumn"), @selector(init), (IMP)columnInit, "@@:");
    REPLACE("NSBox", "setFrameSize:", boxSize);
    class_addMethod(objc_getClass("NSBox"), @selector(intrinsicContentSize), (IMP)boxNatural, "{CGSize=dd}@:");
    REPLACE("NSToolbarView", "layoutViewsWithWidth:setFrame:", barLayout);
    REPLACE("NSToolbarItemView", "drawRect:", itemView);
}
