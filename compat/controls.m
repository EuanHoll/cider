// Controls and toolbars that Darling draws or measures differently from macOS.
#import "sow.h"
#define REPLACE(cls, sel, imp) do { Method m = class_getInstanceMethod(objc_getClass(cls), sel_registerName(sel)); if (m) *(IMP *)&old_##imp = method_setImplementation(m, (IMP)imp); } while (0)
@interface NSObject (Private)
- (NSDictionary *)_labelAttributes; - (NSSize)constrainedSize; - (NSView *)_contentView; - (NSToolbarItem *)toolbarItem;
- (CGFloat)_displayWidthOfColumns; - (void)_autoresizeColumnsToFitClipView; - (CGFloat)_effectiveRowHeight; - (BOOL)_delegateSuppliesRowHeights;
@end

// The typesetter puts the baseline at the ascent rounded up; with only the nearest whole number as line height, tails of letters are cut off.
static CGFloat (*old_lineHeight)(NSFont *, SEL);
static CGFloat lineHeight(NSFont *self, SEL s) { return MAX(old_lineHeight(self, s), ceil(self.ascender) + round(-self.descender) + round(self.leading)); }

// The picture of a pop-up button's item is always left of its title.
static NSCellImagePosition (*old_popUpImage)(NSPopUpButtonCell *, SEL);
static NSCellImagePosition popUpImage(NSPopUpButtonCell *self, SEL s) { NSCellImagePosition p = old_popUpImage(self, s); return p == NSImageOnly || !self.image ? p : NSImageLeft; }

// A toolbar item with a picture and a label: the selected one is blue on a rounded grey field.
static void (*old_itemDraw)(NSToolbarItem *, SEL, NSRect, BOOL);
static void itemDraw(NSToolbarItem *self, SEL s, NSRect r, BOOL pressed) {
    NSToolbar *bar = self.toolbar; NSImage *image = self.image;
    if (bar.displayMode == NSToolbarDisplayModeIconOnly || bar.displayMode == NSToolbarDisplayModeLabelOnly || [self _contentView] || !image) return old_itemDraw(self, s, r, pressed);
    BOOL selected = [self.itemIdentifier isEqual:bar.selectedItemIdentifier];
    if (selected) { [[NSColor colorWithCalibratedWhite:0 alpha:0.08] set]; [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(r, 1, 0) xRadius:6 yRadius:6] fill]; }
    NSColor *color = selected ? [NSColor controlAccentColor] : [NSColor colorWithCalibratedWhite:0 alpha:self.enabled ? 0.65 : 0.3];
    if (pressed) color = [color blendedColorWithFraction:0.4 ofColor:[NSColor blackColor]] ?: color;
    NSMutableDictionary *look = [[[bar _labelAttributes] mutableCopy] autorelease]; look[NSForegroundColorAttributeName] = color;
    NSSize text = [self.label sizeWithAttributes:look], size = { 24, 24 };
    [self.label drawInRect:NSMakeRect(NSMinX(r) + floor((NSWidth(r) - ceil(text.width)) / 2), NSMinY(r) + 3, ceil(text.width) + 1, text.height) withAttributes:look];
    CGFloat below = NSMinY(r) + 3 + text.height;
    NSRect box = { { NSMinX(r) + floor((NSWidth(r) - size.width) / 2), below + floor((NSMaxY(r) - below - size.height) / 2) }, size };
    if (![image isTemplate]) { [image drawInRect:box fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:self.enabled ? 1 : 0.5]; return; }
    CGContextRef c = [NSGraphicsContext currentContext].graphicsPort;
    CGContextSaveGState(c); CGContextBeginTransparencyLayer(c, NULL);
    [image drawInRect:box fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1];
    [color set]; NSRectFillUsingOperation(box, NSCompositingOperationSourceIn);
    CGContextEndTransparencyLayer(c); CGContextRestoreGState(c);
}
// Its view drew a gradient behind the selected item.
static void (*old_itemView)(NSView *, SEL, NSRect);
static void itemView(NSView *self, SEL s, NSRect r) {
    NSToolbarItem *item = [self respondsToSelector:@selector(toolbarItem)] ? [(id)self toolbarItem] : [self valueForKey:@"_toolbarItem"];
    if ([item _contentView] || !item.image) return old_itemView(self, s, r);
    BOOL pressed = [[self valueForKey:@"_isHighlighted"] boolValue]; itemDraw(item, NULL, self.bounds, pressed);
}

// The panes of a settings window are in the middle of its toolbar.
static void (*old_barLayout)(NSView *, SEL, CGFloat, BOOL);
static void barLayout(NSView *self, SEL s, CGFloat width, BOOL setFrame) {
    old_barLayout(self, s, width, setFrame);
    if (![[(id)self toolbar].identifier isEqual:@"NSPreferences"]) return;
    CGFloat left = INFINITY, right = 0;
    for (NSView *v in self.subviews) { left = MIN(left, NSMinX(v.frame)); right = MAX(right, NSMaxX(v.frame)); }
    CGFloat move = floor((width - right - left) / 2); if (move <= 0 || right <= left) return;
    for (NSView *v in self.subviews) [v setFrameOrigin:NSMakePoint(NSMinX(v.frame) + move, NSMinY(v.frame))];
}

@implementation NSToolbar (Compat)
- (NSSize)_minimumWindowSizeEnsuringVisibilityOfItem:(id)wanted {
    CGFloat width = 12;  // margins
    for (NSToolbarItem *item in self.items) width += [item constrainedSize].width;
    return NSMakeSize(ceil(width), 0);
}
@end

// Showing an arranged view also undoes "not visible" as its priority, which nibs store for views that start out hidden.
static void (*old_stackObserve)(NSStackView *, SEL, NSString *, id, id, void *);
static void stackObserve(NSStackView *self, SEL s, NSString *key, id view, id change, void *context) {
    if ([key isEqual:@"hidden"] && self.detachesHiddenViews && [self.views containsObject:view] && ![view isHidden] && [self visibilityPriorityForView:view] == 0)
        [self setVisibilityPriority:1000 forView:view];
    old_stackObserve(self, s, key, view, change, context);
}

// Darling fills a box's frame with the border colour as if it were opaque, and with square corners.
static void (*old_boxDraw)(NSBox *, SEL, NSRect);
static void boxDraw(NSBox *self, SEL s, NSRect r) {
    if (self.boxType == NSBoxPrimary && self.borderType == NSNoBorder && self.titlePosition == NSNoTitle) return;
    if (self.boxType != NSBoxCustom || self.isTransparent) return old_boxDraw(self, s, r);
    CGFloat round = self.cornerRadius, w = self.borderType == NSNoBorder ? 0 : self.borderWidth;
    [self.fillColor set]; [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:round yRadius:round] fill]; if (w <= 0) return;
    NSBezierPath *line = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, w / 2, w / 2) xRadius:MAX(round - w / 2, 0) yRadius:MAX(round - w / 2, 0)];
    line.lineWidth = w; [self.borderColor set]; [line stroke];
}
// A box with constraints keeps its content view inside the border. Darling leaves it the size it had in the nib, which cuts off what is in it.
static void (*old_boxSize)(NSBox *, SEL, NSSize);
static void boxSize(NSBox *self, SEL s, NSSize size) {
    old_boxSize(self, s, size); NSView *v = self.contentView; if (!v || self.boxType != NSBoxCustom || self.translatesAutoresizingMaskIntoConstraints) return;
    BOOL free = v.autoresizesSubviews; NSPoint o = v.frame.origin; if (o.x < 0 || o.y < 0) return;
    for (NSView *in in v.subviews) if (!in.translatesAutoresizingMaskIntoConstraints) v.autoresizesSubviews = NO;
    [v setFrameSize:NSMakeSize(MAX(size.width - 2 * o.x, 0), MAX(size.height - 2 * o.y, 0))]; v.autoresizesSubviews = free;
}
@implementation NSColor (Containers)
+ (NSColor *)containerBorderColor { return [NSColor colorWithCalibratedWhite:0 alpha:0.15]; }
@end

// Columns grow with the table also when they left space at its old width (macOS 26).
static void (*old_tableSize)(NSTableView *, SEL, NSSize);
static void tableSize(NSTableView *self, SEL s, NSSize old) {
    old_tableSize(self, s, old); CGFloat width = NSWidth(self.superview.bounds);
    if (width > old.width && [self _displayWidthOfColumns] < width - 0.5) { [self _autoresizeColumnsToFitClipView]; [self tile]; }
}

// Hidden rows take no room.
static char hiddenRows;
static NSIndexSet *hidden(NSTableView *t) { return objc_getAssociatedObject(t, &hiddenRows); }
static BOOL (*old_hasHeights)(NSTableView *, SEL);
static BOOL hasHeights(NSTableView *self, SEL s) { return hidden(self).count || old_hasHeights(self, s); }
static CGFloat (*old_rowHeight)(NSTableView *, SEL, NSInteger);
static CGFloat rowHeight(NSTableView *self, SEL s, NSInteger row) {
    if ([hidden(self) containsIndex:row]) return -self.intercellSpacing.height;
    return old_hasHeights(self, @selector(_delegateSuppliesRowHeights)) ? old_rowHeight(self, s, row) : [self _effectiveRowHeight];
}
static id (*old_rowView)(NSTableView *, SEL, NSInteger, BOOL);
static id rowView(NSTableView *self, SEL s, NSInteger row, BOOL make) { NSView *v = old_rowView(self, s, row, make); if (hidden(self)) v.hidden = [hidden(self) containsIndex:row]; return v; }
static void hide(NSTableView *t, NSIndexSet *rows, BOOL on) {
    NSMutableIndexSet *all = [[[NSMutableIndexSet alloc] init] autorelease]; if (hidden(t)) [all addIndexes:hidden(t)];
    if (on) [all addIndexes:rows]; else [all removeIndexes:rows];
    if (all.count ? [all isEqualToIndexSet:hidden(t)] : !hidden(t).count) return;
    objc_setAssociatedObject(t, &hiddenRows, all, OBJC_ASSOCIATION_RETAIN);
    [t noteHeightOfRowsWithIndexesChanged:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, t.numberOfRows)]]; [t tile];
    [rows enumerateIndexesUsingBlock:^(NSUInteger i, BOOL *stop) { [t rowViewAtRow:i makeIfNecessary:NO].hidden = on; }];
}
@implementation NSTableView (Compat)
SOW_VALUE(NSInteger, groupRowStyle, setGroupRowStyle, 0)
- (NSIndexSet *)hiddenRowIndexes { return hidden(self) ?: [NSIndexSet indexSet]; }
- (void)hideRowsAtIndexes:(NSIndexSet *)rows withAnimation:(NSUInteger)animation { hide(self, rows, YES); }
- (void)unhideRowsAtIndexes:(NSIndexSet *)rows withAnimation:(NSUInteger)animation { hide(self, rows, NO); }
@end

// A combo box: a white field with a small button at its right end.
static void (*old_comboDraw)(NSComboBoxCell *, SEL, NSRect, NSView *);
static void comboDraw(NSComboBoxCell *self, SEL s, NSRect f, NSView *v) {
    BOOL flipped = v.isFlipped; f = NSInsetRect(f, 1, 2); f.size.width -= 2;
    NSBezierPath *edge = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(f, 0.5, 0.5) xRadius:5 yRadius:5];
    [[NSColor textBackgroundColor] set]; [edge fill]; [[NSColor colorWithCalibratedWhite:0 alpha:0.2] set]; [edge stroke];
    CGFloat side = NSHeight(f) - 6; NSRect b = { { NSMaxX(f) - side - 3, NSMinY(f) + 3 }, { side, side } };
    [[NSColor colorWithCalibratedWhite:0 alpha:self.isEnabled ? 0.08 : 0.04] set]; [[NSBezierPath bezierPathWithRoundedRect:b xRadius:4 yRadius:4] fill];
    CGFloat x = NSMidX(b), y = NSMidY(b), d = flipped ? 1.5 : -1.5; NSBezierPath *arrow = [NSBezierPath bezierPath]; arrow.lineWidth = 1.5;
    [arrow moveToPoint:NSMakePoint(x - 3.5, y - d)]; [arrow lineToPoint:NSMakePoint(x, y + d)]; [arrow lineToPoint:NSMakePoint(x + 3.5, y - d)];
    [[NSColor colorWithCalibratedWhite:0 alpha:self.isEnabled ? 0.75 : 0.3] set]; [arrow stroke];
    NSSize text = [self.attributedStringValue size]; if ([(NSControl *)v currentEditor]) return;
    [self.attributedStringValue drawInRect:NSMakeRect(NSMinX(f) + 5, floor(NSMidY(f) - text.height / 2), MAX(NSMinX(b) - NSMinX(f) - 7, 0), text.height)];
}

// A button that updates its layer, instead of drawing, still shows its picture there (AppKit has a view for that).
static char pictureKey;
static void (*old_buttonLayer)(NSButton *, SEL);
static void buttonLayer(NSButton *self, SEL s) {
    old_buttonLayer(self, s); CALayer *l = objc_getAssociatedObject(self, &pictureKey); NSImage *i = self.image;
    if (!i || !self.layer || self.imagePosition == NSNoImage) { [l removeFromSuperlayer]; return; }
    if (!l) { l = [CALayer layer]; l.zPosition = 1; objc_setAssociatedObject(self, &pictureKey, l, OBJC_ASSOCIATION_RETAIN); }
    if (i.isTemplate) i = [i _imageByApplyingTintColor:self.contentTintColor ?: [NSColor labelColor]] ?: i;
    NSRect r = { NSZeroPoint, i.size }; l.contents = (id)[i CGImageForProposedRect:&r context:nil hints:nil]; l.opacity = self.enabled ? 1 : 0.4;
    l.bounds = NSRectToCGRect((NSRect){ NSZeroPoint, i.size }); l.position = CGPointMake(NSMidX(self.bounds), NSMidY(self.bounds)); if (l.superlayer != self.layer) [self.layer addSublayer:l];
}

// The system's spacing between controls is 8 points.
#define SPACING(name, base) - (NSLayoutConstraint *)name:(id)anchor multiplier:(CGFloat)m { return [self base:anchor constant:8 * m]; }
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

__attribute__((constructor)) static void install(void) {
    REPLACE("NSFont", "defaultLineHeightForFont", lineHeight);
    REPLACE("NSPopUpButtonCell", "imagePosition", popUpImage);
    REPLACE("NSToolbarItem", "drawInRect:highlighted:", itemDraw);
    REPLACE("NSStackView", "observeValueForKeyPath:ofObject:change:context:", stackObserve);
    REPLACE("NSBox", "drawRect:", boxDraw);
    class_addMethod(objc_getClass("NSButton"), @selector(updateLayer), class_getMethodImplementation([NSView class], @selector(updateLayer)), "v@:");
    REPLACE("NSButton", "updateLayer", buttonLayer);
    REPLACE("NSTableView", "resizeWithOldSuperviewSize:", tableSize);
    REPLACE("NSTableView", "_delegateSuppliesRowHeights", hasHeights);
    REPLACE("NSTableView", "_delegateHeightOfRow:", rowHeight);
    REPLACE("NSTableView", "_rowViewForRow:make:", rowView);
    REPLACE("NSComboBoxCell", "drawWithFrame:inView:", comboDraw);
    class_addMethod(objc_getClass("NSBox"), @selector(setFrameSize:), class_getMethodImplementation([NSView class], @selector(setFrameSize:)), "v@:{CGSize=dd}");
    REPLACE("NSBox", "setFrameSize:", boxSize);
    REPLACE("NSToolbarView", "layoutViewsWithWidth:setFrame:", barLayout);
    REPLACE("NSToolbarItemView", "drawRect:", itemView);
}
