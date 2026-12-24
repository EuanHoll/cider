// The look of a browser window on macOS 26: one bar for the title bar and the toolbar, with the window's buttons in
// it and the controls on rounded plates. Darling draws the older look, below a title bar of the window manager.
#import "look.h"

// The toolbar: items next to each other share a plate, the address field has one of its own in the middle of the
// window.
static char platesKey, tintsKey;

// The colour of an item's plate: Safari makes the address field's dark in a private window, and writes in white
// there.
@implementation NSToolbarItem (SOWTint)

- (NSColor *)tintColor {
    return objc_getAssociatedObject(self, @selector(tintColor));
}

- (void)setTintColor:(NSColor *)c {
    if (getenv("SOW_LOG")) NSLog(@"[tint] %@ %@", self.itemIdentifier, c);
    objc_setAssociatedObject(self, @selector(tintColor), c, OBJC_ASSOCIATION_RETAIN);
    [[[[self _enclosingView] superview] retain] autorelease].needsDisplay = YES;
}

@end

// What is behind a view on a plate with such a colour, nil: there is none
NSColor *SOWPlateColor(NSView *v) {
    for (NSToolbarItem *i in v.window.toolbar.items) {
        if (i.tintColor && [v isDescendantOf:[i _enclosingView]]) {
            return [[NSColor colorWithCalibratedWhite:dark(v) ? 0.24 : 1 alpha:1]
                blendedColorWithFraction:i.tintColor.alphaComponent
                                 ofColor:[[i.tintColor colorUsingColorSpaceName:NSCalibratedRGBColorSpace]
                                             colorWithAlphaComponent:1]];
        }
    }
    return nil;
}

static NSSize (*old_overflowSize)(NSView *, SEL);

static NSSize overflowSize(NSView *self, SEL s) {
    NSSize z = old_overflowSize(self, s);
    if (unified(self.window)) z.height = BarHeight;
    return z;
}

static void (*old_layoutBar)(NSView *, SEL, CGFloat, BOOL);

static void layoutBar(NSView *self, SEL s, CGFloat width, BOOL setFrame) {
    old_layoutBar(self, s, width, setFrame);
    objc_setAssociatedObject(self, &platesKey, nil, OBJC_ASSOCIATION_RETAIN);
    if (!unified(self.window)) return;
    NSArray *items = [[self toolbar] items];
    int count = items.count, middle = -1;
    if (!count) return;
    CGFloat w[count];
    BOOL space[count], joined[count];
    BOOL after = NO;
    for (int i = 0; i < count; i++) {
        NSToolbarItem *item = items[i];
        NSView *v = [item _contentView];
        w[i] = 0;
        joined[i] = NO;
        space[i] = [item isHidden] || !v || v.hidden;
        if (space[i]) {
            if (![item isHidden]) after = NO;
            continue;
        }
        if ([[self toolbar].centeredItemIdentifier isEqual:item.itemIdentifier]) {
            middle = i;
            after = NO;
            continue;
        }
        if ([v isKindOfClass:[NSSegmentedControl class]])
            w[i] = 38 * [(id)v segmentCount];
        else
            w[i] = MAX([item constrainedSize].width + ([v isKindOfClass:[NSButton class]] ? 16 : 6), PlateHeight);
        joined[i] = after;
        after = YES;
    }
    BOOL tabs = NO; // the compact layout: tabs and address in one item, which takes all the room there is
    if (middle < 0) {
        for (int i = 0; i < count; i++) {
            if (!space[i] && [[items[i] _contentView] isKindOfClass:objc_getClass("UnifiedTabBar")]) {
                middle = i;
                tabs = YES;
                joined[i] = NO;
                if (i + 1 < count) joined[i + 1] = NO;
            }
        }
    }
    if (middle < 0) return;
    // A Mac hides the three buttons in full screen and brings them back with the menu bar; here they stay, as the way
    // out.
    CGFloat left = ButtonsWidth, right = width - Edge, x[count];
    NSMutableArray *plates = [NSMutableArray array], *tints = [NSMutableArray array];
    for (int i = 0; i < middle; i++) {
        if (!space[i]) {
            if (joined[i]) left -= Gap;
            x[i] = left;
            left += w[i] + Gap;
        }
    }
    for (int i = count - 1; i > middle; i--) {
        if (!space[i]) {
            right -= w[i];
            x[i] = right;
            if (!joined[i]) right -= Gap;
        }
    }
    CGFloat room = right - left - (tabs ? 0 : Gap),
            want = tabs ? room : [items[middle] _expandWidth:floor(width * 0.42)];
    if (room < 80) return;
    w[middle] = MIN(want, room);
    x[middle] = MAX(left, MIN(floor((width - w[middle]) / 2), right - w[middle]));
    for (int i = 0; i < count; i++) {
        if (space[i]) continue;
        NSRect f = NSMakeRect(x[i], (BarHeight - PlateHeight) / 2, w[i], PlateHeight);
        [items[i] _setItemViewFrame:f];
        NSView *e = [items[i] _enclosingView];
        if (e.superview != self) [self addSubview:e];
        if (tabs && i == middle) continue; // the tabs have plates of their own
        if (joined[i]) {
            f = NSUnionRect(f, [plates.lastObject rectValue]);
            [plates removeLastObject];
            [tints removeLastObject];
        }
        [plates addObject:[NSValue valueWithRect:f]];
        [tints addObject:items[i]];
    }
    objc_setAssociatedObject(self, &platesKey, plates, OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject(self, &tintsKey, tints, OBJC_ASSOCIATION_RETAIN);
    [self setNeedsDisplay:YES];
}

static void (*old_drawBar)(NSView *, SEL, NSRect);

static void drawBar(NSView *self, SEL s, NSRect r) {
    NSArray *plates = objc_getAssociatedObject(self, &platesKey);
    if (!plates) return old_drawBar(self, s, r);
    BOOL night = dark(self);
    [barColor(self) set];
    NSRectFill(r);
    NSArray *tints = objc_getAssociatedObject(self, &tintsKey);
    int n = 0;
    for (NSValue *v in plates) {
        NSRect f = v.rectValue;
        NSColor *tint = [(NSToolbarItem *)tints[n++] tintColor];
        CGFloat round = PlateHeight / 2;
        for (int i = 3; i > 0; i--) {
            [[NSColor colorWithCalibratedWhite:0 alpha:0.018] set];
            [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(f, -i, -i) xRadius:round + i yRadius:round + i] fill];
        }
        [[NSColor colorWithCalibratedWhite:night ? 0.24 : 1 alpha:1] set];
        [[NSBezierPath bezierPathWithRoundedRect:f xRadius:round yRadius:round] fill];
        if (tint) {
            [tint set];
            [[NSBezierPath bezierPathWithRoundedRect:f xRadius:round yRadius:round] fill];
        }
        [[NSColor colorWithCalibratedWhite:night ? 1 : 0 alpha:0.07] set];
        [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(f, 0.5, 0.5) xRadius:round - 0.5
                                         yRadius:round - 0.5] stroke];
    }
}

static NSRect (*old_itemRect)(NSView *, SEL, NSView *);

// All of the plate can be clicked
static NSRect itemRect(NSView *self, SEL s, NSView *v) {
    return ([v isKindOfClass:[NSControl class]] || [v isKindOfClass:objc_getClass("UnifiedTabBar")]) && inBar(self)
               ? self.bounds
               : old_itemRect(self, s, v);
}

// Buttons on a plate have no edge of their own, only a shade while they are pressed.
static void shade(NSRect r, NSView *v) {
    r = NSInsetRect(r, 3, 3);
    CGFloat round = MIN(NSWidth(r), NSHeight(r)) / 2;
    [[NSColor colorWithCalibratedWhite:dark(v) ? 1 : 0 alpha:0.1] set];
    [[NSBezierPath bezierPathWithRoundedRect:r xRadius:round yRadius:round] fill];
}

static void (*old_drawBezel)(NSButtonCell *, SEL, NSRect, NSView *);

static void drawBezel(NSButtonCell *self, SEL s, NSRect f, NSView *v) {
    if (!inBar(v))
        old_drawBezel(self, s, f, v);
    else if (self.highlighted)
        shade(f, v);
}

static void (*old_drawSegments)(NSSegmentedCell *, SEL, NSRect, NSView *);

static void drawSegments(NSSegmentedCell *self, SEL s, NSRect f, NSView *v) {
    if (!inBar(v)) return old_drawSegments(self, s, f, v);
    CGFloat w = NSWidth(f) / self.segmentCount;
    for (int i = 0; i < self.segmentCount; i++) {
        NSRect r = NSMakeRect(NSMinX(f) + w * i, NSMinY(f), w, NSHeight(f));
        NSImage *image = [self imageForSegment:i];
        NSSize z = image.size;
        if ([self isSelectedForSegment:i]) shade(r, v);
        NSImage *tinted = [image _imageByApplyingTintColor:[NSColor labelColor]] ?: image;
        [tinted drawInRect:NSMakeRect(NSMidX(r) - z.width / 2, NSMidY(r) - z.height / 2, z.width, z.height)
                  fromRect:NSZeroRect
                 operation:NSCompositingOperationSourceOver
                  fraction:[self isEnabledForSegment:i] ? 1 : 0.3
            respectFlipped:YES
                     hints:nil];
    }
    [self _wasDrawnWithFrame:f inView:v];
}

// A segment with a menu shows it when the button is held down; a click is a click (Back and Forward).
static BOOL noMenu;
static id (*old_segmentMenu)(id, SEL);

static id segmentMenu(id self, SEL s) { return noMenu ? nil : old_segmentMenu(self, s); }

static NSInteger (*old_segmentAt)(NSSegmentedCell *, SEL, NSPoint);

// The segment at p; drawSegments places them the same way
static NSInteger segmentAt(NSSegmentedCell *self, SEL s, NSPoint p) {
    NSView *v = self.controlView;
    if (!v || !inBar(v)) return old_segmentAt(self, s, p);
    return NSPointInRect(p, v.bounds) && self.segmentCount
               ? (NSInteger)((p.x - NSMinX(v.bounds)) / (NSWidth(v.bounds) / self.segmentCount))
               : NSNotFound;
}

static BOOL (*old_track)(NSSegmentedCell *, SEL, NSEvent *, NSRect, NSView *, BOOL);

static BOOL track(NSSegmentedCell *self, SEL s, NSEvent *e, NSRect f, NSView *v, BOOL up) {
    NSEvent *end = self.action ? [NSApp nextEventMatchingMask:NSEventMaskLeftMouseUp
                                                    untilDate:[NSDate dateWithTimeIntervalSinceNow:0.4]
                                                       inMode:NSEventTrackingRunLoopMode
                                                      dequeue:YES]
                               : nil;
    if (end) [NSApp postEvent:end atStart:YES];
    noMenu = end != nil;
    @try {
        return old_track(self, s, e, f, v, up);
    } @finally {
        noMenu = NO;
    }
}

// Leading and trailing (macOS 10.12) are left and right here. A button that has an image and no title shows the
// image, also when it was made for a title.
static NSCellImagePosition (*old_imagePosition)(NSButtonCell *, SEL);

static NSCellImagePosition imagePosition(NSButtonCell *self, SEL s) {
    NSCellImagePosition p = old_imagePosition(self, s);
    if (p == 7 || p == 8)
        p = p == 7 ? NSImageLeft : NSImageRight;
    else if (p != NSNoImage)
        return p;
    return ![self isKindOfClass:[NSPopUpButtonCell class]] && self.image && !self.title.length &&
                   !self.attributedTitle.length
               ? NSImageOnly
               : p;
}

// The favourites bar's buttons with an icon need room for it beside the title; without it "Apple" was "Ap…".
@interface NSView (SOWFavorite)
- (BOOL)_isShowingIcon;
@end
static NSSize (*old_favorite)(NSButtonCell *, SEL);

static NSSize favorite(NSButtonCell *self, SEL s) {
    NSSize r = old_favorite(self, s);
    NSView *v = self.controlView;
    if ([v respondsToSelector:@selector(_isShowingIcon)] && [v _isShowingIcon] && self.title.length)
        r.width = MAX(r.width, ceil(self.attributedTitle.size.width) + 34);
    return r;
}

__attribute__((constructor)) static void SOWInstallLook(void) {
    SOWInstallTitleBar();
    SOWInstallGlass();
    REPLACE("NSToolbarView", "overflowImageSizeWithMargins", overflowSize);
    REPLACE("NSToolbarView", "layoutViewsWithWidth:setFrame:", layoutBar);
    REPLACE("NSToolbarView", "drawRect:", drawBar);
    REPLACE("NSToolbarItemView", "_targetRectForSubview:", itemRect);
    REPLACE("NSButtonCell", "drawBezelWithFrame:inView:", drawBezel);
    REPLACE("FavoriteButtonCell", "cellSize", favorite);
    REPLACE("NSSegmentedCell", "drawWithFrame:inView:", drawSegments);
    REPLACE("NSButtonCell", "imagePosition", imagePosition);
    REPLACE("NSSegmentItem", "menu", segmentMenu);
    REPLACE("NSSegmentedCell", "_segmentForPoint:", segmentAt);
    REPLACE("NSSegmentedCell", "trackMouse:inRect:ofView:untilMouseUp:", track);
}
