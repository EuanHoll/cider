// The look of a browser window on macOS 26: one bar for the title bar and the toolbar, with the window's buttons in it and the
// controls on rounded plates. Darling draws the older look, below a title bar of the window manager.
#import <objc/message.h>
#import "sow.h"

#define REPLACE(cls, sel, imp) do { Method m = class_getInstanceMethod(objc_getClass(cls), sel_registerName(sel)); if (m) *(IMP *)&old_##imp = method_setImplementation(m, (IMP)imp); } while (0)
enum { BarHeight = 52, PlateHeight = 36, ButtonsWidth = 92, Edge = 8, Gap = 8 };

@interface NSObject (Bar)
- (void)_titlebarVisibilityChanged; - (void)_updateStandardWindowButtons; - (NSToolbar *)toolbar; - (NSView *)_view; - (NSView *)_enclosingView; - (NSView *)_contentView;
- (void)_setItemViewFrame:(NSRect)r; - (CGFloat)_expandWidth:(CGFloat)w; - (NSSize)constrainedSize; - (void)layoutViews;
@end
static BOOL unified(NSWindow *w) { static Class c; if (!c) c = objc_getClass("BrowserWindow"); return c && [w isKindOfClass:c] && w.toolbar.visible; }
static BOOL inBar(NSView *v) { for (NSView *s = v; s; s = s.superview) if (!strcmp(object_getClassName(s), "NSToolbarView")) return unified(v.window); return NO; }

static BOOL dark(NSView *v) { return [[v.effectiveAppearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]] isEqual:NSAppearanceNameDarkAqua]; }
static NSColor *barColor(NSView *v) { return [NSColor colorWithCalibratedWhite:dark(v) ? 0.16 : 0.96 alpha:1]; }

// The title bar
static BOOL (*old_noTitlebar)(NSWindow *, SEL, NSUInteger);
static BOOL noTitlebar(NSWindow *self, SEL s, NSUInteger mask) { return ((mask & NSWindowStyleMaskTitled) && unified(self)) || old_noTitlebar(self, s, mask); }
static void tileWindow(NSWindow *);
static void (*old_setToolbar)(NSWindow *, SEL, NSToolbar *);
static void setToolbar(NSWindow *self, SEL s, NSToolbar *t) { BOOL was = unified(self); old_setToolbar(self, s, t); if (was != unified(self)) { [self _titlebarVisibilityChanged]; tileWindow(self); } }
static void (*old_windowButtons)(NSView *, SEL);
static void windowButtons(NSView *self, SEL s) {
    old_windowButtons(self, s); if (!unified(self.window)) return;
    for (int i = 0; i < 3; i++) {
        NSButton *b = [self.window standardWindowButton:i]; if (b.superview != self) continue;
        [b setFrameOrigin:NSMakePoint(19 + 23 * i, NSMaxY(self.bounds) - BarHeight / 2 - NSHeight(b.frame) / 2)];
    }
}
// The green button, and a double click on the bar: out of full screen, else Windows' maximise and back. The Mac's own zoom makes a window as large as the
// page needs, which nobody on Windows expects, and Windows did not know of it: the window stayed as large when it was pulled away.
@interface NSObject (WindowSystem) - (BOOL)zoomByWindowSystem; - (BOOL)isZoomedByWindowSystem; @end
@interface NSWindow (Platform) - (id)platformWindow; @end
static void (*old_zoom)(NSWindow *, SEL, id);
static void zoom(NSWindow *self, SEL s, id sender) {
    if (self.styleMask & NSWindowStyleMaskFullScreen) { [self toggleFullScreen:sender]; return; }
    id p = [self platformWindow]; if (![p respondsToSelector:@selector(zoomByWindowSystem)] || ![p zoomByWindowSystem]) old_zoom(self, s, sender);
}
static BOOL (*old_isZoomed)(NSWindow *, SEL);
static BOOL isZoomed(NSWindow *self, SEL s) { id p = [self platformWindow]; return [p respondsToSelector:@selector(isZoomedByWindowSystem)] ? [p isZoomedByWindowSystem] : old_isZoomed(self, s); }
static BOOL (*old_movesWindow)(NSView *, SEL, NSEvent *);
static BOOL movesWindow(NSView *self, SEL s, NSEvent *e) {
    if (!unified(self.window)) return old_movesWindow(self, s, e);
    NSView *hit = [self hitTest:e.locationInWindow]; const char *c = hit ? object_getClassName(hit) : "";
    return self.window.movable && (hit == self || !strcmp(c, "NSToolbarView") || !strcmp(c, "NSToolbarItemView")) && [self convertPoint:e.locationInWindow fromView:nil].y >= NSMaxY(self.bounds) - BarHeight;
}

// The content goes on below the bar, and what Safari adds to the title bar (its tab bar) comes under the toolbar.
static char hostKey, layoutKey, splitKey;
static NSHashTable *splitItems;                         // those of the split view that have something at their top: Safari's find bar
@interface NSObject (SplitAccessory) - (BOOL)isHidden; @end
static NSArray *accessories(NSWindow *w) {
    NSMutableArray *r = [NSMutableArray array]; if (!unified(w)) return r;
    for (NSTitlebarAccessoryViewController *c in w.titlebarAccessoryViewControllers) if (!c.hidden && c.layoutAttribute != NSLayoutAttributeLeft && c.layoutAttribute != NSLayoutAttributeRight) [r addObject:c];
    for (NSSplitViewItem *i in splitItems) if (i.viewController.isViewLoaded && i.viewController.view.window == w) for (NSViewController *c in objc_getAssociatedObject(i, &splitKey)) if (c.isViewLoaded && ![(id)c isHidden]) [r addObject:c];
    return r;
}
static NSSplitViewItem *splitOf(NSViewController *c) { for (NSSplitViewItem *i in splitItems) if ([objc_getAssociatedObject(i, &splitKey) containsObject:c]) return i; return nil; }
static BOOL inSidebar(NSViewController *c) { NSSplitViewItem *i = splitOf(c); return i && i.behavior == NSSplitViewItemBehaviorSidebar; }        // covers only the sidebar, not the page
static CGFloat accessoryHeight(NSViewController *c) {
    NSNumber *n = objc_getAssociatedObject(c, &hostKey); if (!n) { n = @(NSHeight(c.view.frame) ?: c.view.fittingSize.height); objc_setAssociatedObject(c, &hostKey, n, OBJC_ASSOCIATION_RETAIN); }
    for (NSLayoutConstraint *l in c.view.constraints) if (l.firstItem == c.view && !l.secondItem && l.firstAttribute == NSLayoutAttributeHeight && l.relation == NSLayoutRelationEqual && l.active) return l.constant;
    CGFloat own = c.view.intrinsicContentSize.height; return own >= 0 ? own : n.doubleValue;        // the find bar and other banners grow from nothing
}
@interface NSView (Layers) - (void)_createLayersInTreeIfNeeded; @end    // views put into one that has a layer, but was in no window then, stay without: the sidebar's title did not show when it was opened again
@interface AccessoryHost : NSView @end
@implementation AccessoryHost
- (void)drawRect:(NSRect)r { [barColor(self) set]; NSRectFill(r); }
@end
// The part gets its width later, without the window being tiled again: the sidebar opened by its shortcut had no title.
static void follow(NSSplitViewItem *i) {
    static char key; NSView *part = i.viewController.view; if (objc_getAssociatedObject(part, &key)) return;
    part.postsFrameChangedNotifications = YES; __unsafe_unretained NSSplitViewItem *item = i;        // the hash table says whether it is still there
    id o = [NSNotificationCenter.defaultCenter addObserverForName:NSViewFrameDidChangeNotification object:part queue:nil usingBlock:^(NSNotification *n) {
        NSView *v = n.object, *top = v.window.contentView; if (!top || ![splitItems.allObjects containsObject:item]) return; while (top.superview) top = top.superview;
        NSRect p = [top convertRect:v.bounds fromView:v]; if (NSWidth(p) < 40) return;
        for (NSViewController *c in objc_getAssociatedObject(item, &splitKey)) if (c.isViewLoaded && [c.view.superview isKindOfClass:objc_getClass("AccessoryHost")]) {
            NSView *host = c.view.superview; NSRect f = host.frame; if (NSMinX(f) == NSMinX(p) && NSWidth(f) == NSWidth(p)) continue;
            f.origin.x = NSMinX(p); f.size.width = NSWidth(p); host.frame = f; if (c.view.translatesAutoresizingMaskIntoConstraints) c.view.frame = host.bounds;
        }
    }];
    objc_setAssociatedObject(part, &key, o, OBJC_ASSOCIATION_RETAIN);
}
NSArray *SOWTitles(NSSplitViewItem *i) {                // what stands at the top of a part, to move with it (splitview.m)
    NSMutableArray *r = [NSMutableArray array]; for (NSViewController *c in objc_getAssociatedObject(i, &splitKey)) if (c.isViewLoaded && [c.view.superview isKindOfClass:[AccessoryHost class]]) [r addObject:c.view.superview]; return r;
}
static void (*old_tile)(NSView *, SEL, NSSize);
static void tile(NSView *self, SEL s, NSSize was) {
    old_tile(self, s, was); NSWindow *w = self.window; if (!unified(w)) return;
    NSView *content = w.contentView, *bar = [w.toolbar _view]; while (content.superview && content.superview != self) content = content.superview;
    if (content.superview == self && (w.styleMask & NSWindowStyleMaskFullSizeContentView)) content.frame = self.bounds;
    CGFloat top = NSMaxY(self.bounds) - BarHeight, sidebar = -1; NSArray *shown = accessories(w); extern void SOWExtraTop(NSView *, CGFloat); BOOL grew = NO;
    for (NSSplitViewItem *i in splitItems) if (i.behavior == NSSplitViewItemBehaviorSidebar && i.viewController.isViewLoaded && i.viewController.view.window == w) {
        CGFloat all = 0; for (NSViewController *c in shown) if (splitOf(c) == i) all += accessoryHeight(c); static char extra; NSNumber *n = objc_getAssociatedObject(i, &extra);
        if (n.doubleValue != all) { objc_setAssociatedObject(i, &extra, @(all), OBJC_ASSOCIATION_RETAIN); SOWExtraTop(i.viewController.view, all); grew = YES; }
    }
    for (NSView *v in [[self.subviews copy] autorelease]) if ([v isKindOfClass:[AccessoryHost class]]) {
        BOOL used = NO; for (NSViewController *c in shown) used |= c.view.superview == v;
        if (!used) [v removeFromSuperview];
    }
    for (NSViewController *c in shown) {
        CGFloat h = accessoryHeight(c); BOOL side = inSidebar(c); if (side && sidebar < 0) sidebar = top; NSRect f = NSMakeRect(0, side ? (sidebar -= h) : (top -= h), NSWidth(self.bounds), h); NSView *v = c.view;
        NSSplitViewItem *i = splitOf(c); if (i) { NSView *part = i.viewController.view; NSRect p = [self convertRect:part.bounds fromView:part]; f.origin.x = NSMinX(p); f.size.width = NSWidth(p); if (NSWidth(p) < 40) { f.origin.x = -240; f.size.width = 240; } follow(i); }   // not laid out yet: with no room its contents would make the whole layout fail
        if (![v.superview isKindOfClass:[AccessoryHost class]]) {
            AccessoryHost *host = [[[AccessoryHost alloc] initWithFrame:f] autorelease]; host.wantsLayer = YES;
            [v removeFromSuperview]; [host addSubview:v]; [v _createLayersInTreeIfNeeded]; if (v.translatesAutoresizingMaskIntoConstraints) v.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
            else [NSLayoutConstraint activateConstraints:@[[v.leadingAnchor constraintEqualToAnchor:host.leadingAnchor], [v.widthAnchor constraintEqualToAnchor:host.widthAnchor], [v.topAnchor constraintEqualToAnchor:host.topAnchor], [v.heightAnchor constraintEqualToAnchor:host.heightAnchor]]];
        }
        v.superview.frame = f; if (v.translatesAutoresizingMaskIntoConstraints) v.frame = v.superview.bounds;
        if (v.superview.superview != self) [self addSubview:v.superview positioned:NSWindowAbove relativeTo:content];
    }
    if (bar.superview == self && [self.subviews indexOfObjectIdenticalTo:bar] < [self.subviews indexOfObjectIdenticalTo:content]) [self addSubview:bar positioned:NSWindowAbove relativeTo:nil];
    NSNumber *height = @(NSMaxY(w.contentLayoutRect)); if ([height isEqual:objc_getAssociatedObject(self, &layoutKey)] && !grew) return;
    [w willChangeValueForKey:@"contentLayoutRect"]; objc_setAssociatedObject(self, &layoutKey, height, OBJC_ASSOCIATION_RETAIN); [w didChangeValueForKey:@"contentLayoutRect"];
    extern void SOWSafeAreaChanged(NSWindow *); SOWSafeAreaChanged(w);
}
static NSRect (*old_layoutRect)(NSWindow *, SEL);
static NSRect layoutRect(NSWindow *self, SEL s) {
    if (!unified(self) || !(self.styleMask & NSWindowStyleMaskFullSizeContentView)) return old_layoutRect(self, s);
    CGFloat h = NSHeight(self.frame) - BarHeight; for (NSViewController *c in accessories(self)) if (c.view.intrinsicContentSize.height < 0 && !inSidebar(c)) h -= accessoryHeight(c); /* Safari itself counts its banners */ return NSMakeRect(0, 0, NSWidth(self.frame), h);
}
static void tileWindow(NSWindow *w) { if (!unified(w)) return; NSView *v = w.contentView; while (v.superview) v = v.superview; tile(v, @selector(resizeSubviewsWithOldSize:), v.frame.size); }
static void (*old_resized)(NSView *, SEL);
static void resized(NSView *self, SEL s) { old_resized(self, s); if ([self.superview isKindOfClass:[AccessoryHost class]] && NSHeight(self.superview.frame) != self.intrinsicContentSize.height && self.intrinsicContentSize.height >= 0) tileWindow(self.window); }
static void (*old_addAccessory)(NSWindow *, SEL, id), (*old_insertAccessory)(NSWindow *, SEL, id, NSInteger), (*old_removeAccessory)(NSWindow *, SEL, NSInteger), (*old_hideAccessory)(NSViewController *, SEL, BOOL);
static void addAccessory(NSWindow *self, SEL s, id c) { old_addAccessory(self, s, c); [c view]; tileWindow(self); }
static void insertAccessory(NSWindow *self, SEL s, id c, NSInteger i) { old_insertAccessory(self, s, c, i); [c view]; tileWindow(self); }
static void removeAccessory(NSWindow *self, SEL s, NSInteger i) { old_removeAccessory(self, s, i); tileWindow(self); }
static void hideAccessory(NSViewController *self, SEL s, BOOL v) {
    old_hideAccessory(self, s, v); for (NSWindow *w in [NSApp windows]) if ([w.titlebarAccessoryViewControllers indexOfObjectIdenticalTo:self] != NSNotFound) tileWindow(w);
}
// On the Mac an accessory has a parent as long as it is in a window. That is how Safari knows that its favourites bar shows, and how it takes it away.
static NSWindow *windowOf(NSViewController *c) { for (NSWindow *w in [NSApp windows]) if ([w.titlebarAccessoryViewControllers indexOfObjectIdenticalTo:(id)c] != NSNotFound) return w; return nil; }
static id accessoryParent(NSViewController *self, SEL s) {
    NSWindow *w = windowOf(self); if (!w) return nil; static char key; id p = objc_getAssociatedObject(w, &key);
    if (!p) { p = [[NSViewController new] autorelease]; objc_setAssociatedObject(w, &key, p, OBJC_ASSOCIATION_RETAIN); } return p;
}
static void leaveWindow(NSViewController *self, SEL s) { NSWindow *w = windowOf(self); if (w) [w removeTitlebarAccessoryViewControllerAtIndex:[w.titlebarAccessoryViewControllers indexOfObjectIdenticalTo:(id)self]]; }
// Darling has macOS 26's accessories of a split view's parts, but nothing that shows them.
static NSMutableArray *accessoriesOf(NSSplitViewItem *i) {
    NSMutableArray *a = objc_getAssociatedObject(i, &splitKey); if (a) return a;
    if (!splitItems) splitItems = [[NSHashTable weakObjectsHashTable] retain]; [splitItems addObject:i];
    a = [NSMutableArray array]; objc_setAssociatedObject(i, &splitKey, a, OBJC_ASSOCIATION_RETAIN); return a;
}
static void insertSplit(NSSplitViewItem *self, SEL s, NSViewController *c, NSInteger n) { NSMutableArray *a = accessoriesOf(self); [a insertObject:c atIndex:MIN(n, a.count)]; tileWindow(self.viewController.view.window); }
static void addSplit(NSSplitViewItem *self, SEL s, NSViewController *c) { insertSplit(self, s, c, NSIntegerMax); }
static NSArray *splitAccessories(NSSplitViewItem *self, SEL s) { return [[accessoriesOf(self) copy] autorelease]; }
static void removeSplit(NSSplitViewItem *self, SEL s, NSInteger n) { [accessoriesOf(self) removeObjectAtIndex:n]; tileWindow(self.viewController.view.window); }
static void leaveSplit(NSViewController *self, SEL s) {
    for (NSSplitViewItem *i in splitItems.allObjects) if ([accessoriesOf(i) containsObject:self]) { [accessoriesOf(i) removeObject:self]; tileWindow(i.viewController.view.window); }
}
static void (*old_hideSplit)(NSViewController *, SEL, BOOL), (*old_setSplitView)(NSViewController *, SEL, NSView *);
static void retile(NSViewController *c) { for (NSSplitViewItem *i in splitItems) if ([accessoriesOf(i) containsObject:c]) tileWindow(i.viewController.view.window); }
static void setSplitView(NSViewController *self, SEL s, NSView *v) { [self.isViewLoaded ? self.view : nil removeFromSuperview]; old_setSplitView(self, s, v); objc_setAssociatedObject(self, &hostKey, nil, OBJC_ASSOCIATION_RETAIN); retile(self); }     // Safari adds the accessory first
static void hideSplit(NSViewController *self, SEL s, BOOL v) { old_hideSplit(self, s, v); retile(self); }

// The toolbar: items next to each other share a plate, the address field has one of its own in the middle of the window.
static char platesKey, tintsKey;
// The colour of an item's plate: Safari makes the address field's dark in a private window, and writes in white there.
@implementation NSToolbarItem (SOWTint)
- (NSColor *)tintColor { return objc_getAssociatedObject(self, @selector(tintColor)); }
- (void)setTintColor:(NSColor *)c {
    if (getenv("SOW_LOG")) NSLog(@"[tint] %@ %@", self.itemIdentifier, c);
    objc_setAssociatedObject(self, @selector(tintColor), c, OBJC_ASSOCIATION_RETAIN); [[[[self _enclosingView] superview] retain] autorelease].needsDisplay = YES;
}
@end
NSColor *SOWPlateColor(NSView *v) {                      // what is behind a view on a plate with such a colour, nil: there is none
    for (NSToolbarItem *i in v.window.toolbar.items) if (i.tintColor && [v isDescendantOf:[i _enclosingView]]) return [[NSColor colorWithCalibratedWhite:dark(v) ? 0.24 : 1 alpha:1] blendedColorWithFraction:i.tintColor.alphaComponent ofColor:[[i.tintColor colorUsingColorSpaceName:NSCalibratedRGBColorSpace] colorWithAlphaComponent:1]];
    return nil;
}
static NSSize (*old_overflowSize)(NSView *, SEL);
static NSSize overflowSize(NSView *self, SEL s) { NSSize z = old_overflowSize(self, s); if (unified(self.window)) z.height = BarHeight; return z; }
static void (*old_layoutBar)(NSView *, SEL, CGFloat, BOOL);
static void layoutBar(NSView *self, SEL s, CGFloat width, BOOL setFrame) {
    old_layoutBar(self, s, width, setFrame); objc_setAssociatedObject(self, &platesKey, nil, OBJC_ASSOCIATION_RETAIN);
    if (!unified(self.window)) return;
    NSArray *items = [[self toolbar] items]; int count = items.count, middle = -1; if (!count) return;
    CGFloat w[count]; BOOL space[count], joined[count]; BOOL after = NO;
    for (int i = 0; i < count; i++) {
        NSToolbarItem *item = items[i]; NSView *v = [item _contentView]; w[i] = 0; joined[i] = NO; space[i] = [item isHidden] || !v || v.hidden;
        if (space[i]) { if (![item isHidden]) after = NO; continue; }
        if ([[self toolbar].centeredItemIdentifier isEqual:item.itemIdentifier]) { middle = i; after = NO; continue; }
        if ([v isKindOfClass:[NSSegmentedControl class]]) w[i] = 38 * [(id)v segmentCount];
        else w[i] = MAX([item constrainedSize].width + ([v isKindOfClass:[NSButton class]] ? 16 : 6), PlateHeight);
        joined[i] = after; after = YES;
    }
    BOOL tabs = NO;                                     // the compact layout: tabs and address in one item, which takes all the room there is
    if (middle < 0) for (int i = 0; i < count; i++) if (!space[i] && [[items[i] _contentView] isKindOfClass:objc_getClass("UnifiedTabBar")]) { middle = i; tabs = YES; joined[i] = NO; if (i + 1 < count) joined[i + 1] = NO; }
    if (middle < 0) return;
    // A Mac hides the three buttons in full screen and brings them back with the menu bar; here they stay, as the way out.
    CGFloat left = ButtonsWidth, right = width - Edge, x[count]; NSMutableArray *plates = [NSMutableArray array], *tints = [NSMutableArray array];
    for (int i = 0; i < middle; i++) if (!space[i]) { if (joined[i]) left -= Gap; x[i] = left; left += w[i] + Gap; }
    for (int i = count - 1; i > middle; i--) if (!space[i]) { right -= w[i]; x[i] = right; if (!joined[i]) right -= Gap; }
    CGFloat room = right - left - (tabs ? 0 : Gap), want = tabs ? room : [items[middle] _expandWidth:floor(width * 0.42)]; if (room < 80) return;
    w[middle] = MIN(want, room); x[middle] = MAX(left, MIN(floor((width - w[middle]) / 2), right - w[middle]));
    for (int i = 0; i < count; i++) {
        if (space[i]) continue;
        NSRect f = NSMakeRect(x[i], (BarHeight - PlateHeight) / 2, w[i], PlateHeight); [items[i] _setItemViewFrame:f];
        NSView *e = [items[i] _enclosingView]; if (e.superview != self) [self addSubview:e];
        if (tabs && i == middle) continue;              // the tabs have plates of their own
        if (joined[i]) f = NSUnionRect(f, [plates.lastObject rectValue]), [plates removeLastObject], [tints removeLastObject];
        [plates addObject:[NSValue valueWithRect:f]]; [tints addObject:items[i]];
    }
    objc_setAssociatedObject(self, &platesKey, plates, OBJC_ASSOCIATION_RETAIN); objc_setAssociatedObject(self, &tintsKey, tints, OBJC_ASSOCIATION_RETAIN); [self setNeedsDisplay:YES];
}
static void (*old_drawBar)(NSView *, SEL, NSRect);
static void drawBar(NSView *self, SEL s, NSRect r) {
    NSArray *plates = objc_getAssociatedObject(self, &platesKey); if (!plates) return old_drawBar(self, s, r);
    BOOL night = dark(self); [barColor(self) set]; NSRectFill(r); NSArray *tints = objc_getAssociatedObject(self, &tintsKey); int n = 0;
    for (NSValue *v in plates) {
        NSRect f = v.rectValue; NSColor *tint = [(NSToolbarItem *)tints[n++] tintColor]; CGFloat round = PlateHeight / 2;
        for (int i = 3; i > 0; i--) { [[NSColor colorWithCalibratedWhite:0 alpha:0.018] set]; [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(f, -i, -i) xRadius:round + i yRadius:round + i] fill]; }
        [[NSColor colorWithCalibratedWhite:night ? 0.24 : 1 alpha:1] set]; [[NSBezierPath bezierPathWithRoundedRect:f xRadius:round yRadius:round] fill];
        if (tint) { [tint set]; [[NSBezierPath bezierPathWithRoundedRect:f xRadius:round yRadius:round] fill]; }
        [[NSColor colorWithCalibratedWhite:night ? 1 : 0 alpha:0.07] set]; [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(f, 0.5, 0.5) xRadius:round - 0.5 yRadius:round - 0.5] stroke];
    }
}
static NSRect (*old_itemRect)(NSView *, SEL, NSView *);
static NSRect itemRect(NSView *self, SEL s, NSView *v) { return ([v isKindOfClass:[NSControl class]] || [v isKindOfClass:objc_getClass("UnifiedTabBar")]) && inBar(self) ? self.bounds : old_itemRect(self, s, v); }  // all of the plate can be clicked

// Buttons on a plate have no edge of their own, only a shade while they are pressed.
static void shade(NSRect r, NSView *v) {
    r = NSInsetRect(r, 3, 3); CGFloat round = MIN(NSWidth(r), NSHeight(r)) / 2;
    [[NSColor colorWithCalibratedWhite:dark(v) ? 1 : 0 alpha:0.1] set]; [[NSBezierPath bezierPathWithRoundedRect:r xRadius:round yRadius:round] fill];
}
static void (*old_drawBezel)(NSButtonCell *, SEL, NSRect, NSView *);
static void drawBezel(NSButtonCell *self, SEL s, NSRect f, NSView *v) { if (!inBar(v)) old_drawBezel(self, s, f, v); else if (self.highlighted) shade(f, v); }
static void (*old_drawSegments)(NSSegmentedCell *, SEL, NSRect, NSView *);
static void drawSegments(NSSegmentedCell *self, SEL s, NSRect f, NSView *v) {
    if (!inBar(v)) return old_drawSegments(self, s, f, v);
    CGFloat w = NSWidth(f) / self.segmentCount;
    for (int i = 0; i < self.segmentCount; i++) {
        NSRect r = NSMakeRect(NSMinX(f) + w * i, NSMinY(f), w, NSHeight(f)); NSImage *image = [self imageForSegment:i]; NSSize z = image.size;
        if ([self isSelectedForSegment:i]) shade(r, v);
        NSImage *tinted = [image _imageByApplyingTintColor:[NSColor labelColor]] ?: image;
        [tinted drawInRect:NSMakeRect(NSMidX(r) - z.width / 2, NSMidY(r) - z.height / 2, z.width, z.height) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:[self isEnabledForSegment:i] ? 1 : 0.3 respectFlipped:YES hints:nil];
    }
    [self _wasDrawnWithFrame:f inView:v];
}

// A segment with a menu shows it when the button is held down; a click is a click (Back and Forward).
static BOOL noMenu;
static id (*old_segmentMenu)(id, SEL); static id segmentMenu(id self, SEL s) { return noMenu ? nil : old_segmentMenu(self, s); }
static NSInteger (*old_segmentAt)(NSSegmentedCell *, SEL, NSPoint);
static NSInteger segmentAt(NSSegmentedCell *self, SEL s, NSPoint p) {  // as drawSegments places them
    NSView *v = self.controlView; if (!v || !inBar(v)) return old_segmentAt(self, s, p);
    return NSPointInRect(p, v.bounds) && self.segmentCount ? (NSInteger)((p.x - NSMinX(v.bounds)) / (NSWidth(v.bounds) / self.segmentCount)) : NSNotFound;
}
static BOOL (*old_track)(NSSegmentedCell *, SEL, NSEvent *, NSRect, NSView *, BOOL);
static BOOL track(NSSegmentedCell *self, SEL s, NSEvent *e, NSRect f, NSView *v, BOOL up) {
    NSEvent *end = self.action ? [NSApp nextEventMatchingMask:NSEventMaskLeftMouseUp untilDate:[NSDate dateWithTimeIntervalSinceNow:0.4] inMode:NSEventTrackingRunLoopMode dequeue:YES] : nil;
    if (end) [NSApp postEvent:end atStart:YES]; noMenu = end != nil;
    @try { return old_track(self, s, e, f, v, up); } @finally { noMenu = NO; }
}

// Leading and trailing (macOS 10.12) are left and right here. A button that has an image and no title shows the image,
// also when it was made for a title.
static NSCellImagePosition (*old_imagePosition)(NSButtonCell *, SEL);
static NSCellImagePosition imagePosition(NSButtonCell *self, SEL s) {
    NSCellImagePosition p = old_imagePosition(self, s);
    if (p == 7 || p == 8) p = p == 7 ? NSImageLeft : NSImageRight; else if (p != NSNoImage) return p;
    return ![self isKindOfClass:[NSPopUpButtonCell class]] && self.image && !self.title.length && !self.attributedTitle.length ? NSImageOnly : p;
}

@interface NSGlassEffectView (Private) @property NSInteger _variant, _subvariant, _interactionState; @end
// Glass: a plate like the toolbar's. There is no blur; what is behind it is one colour in most places.
static void drawGlass(NSView *self, SEL s, NSRect dirty) {
    NSGlassEffectView *g = (id)self; NSRect r = self.bounds; CGFloat round = MIN(g.cornerRadius, MIN(NSWidth(r), NSHeight(r)) / 2); BOOL night = dark(self);
    if (g._variant == 13) { [[NSColor colorWithCalibratedWhite:night ? 1 : 0 alpha:0.05] set]; [[NSBezierPath bezierPathWithRoundedRect:r xRadius:round yRadius:round] fill]; return; }  // a tab that is not the active one
    [g.tintColor ?: [NSColor colorWithCalibratedWhite:night ? 0.3 : 1 alpha:0.9] set]; [[NSBezierPath bezierPathWithRoundedRect:r xRadius:round yRadius:round] fill];
    [[NSColor colorWithCalibratedWhite:night ? 1 : 0 alpha:0.08] set]; [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(r, 0.5, 0.5) xRadius:MAX(round - 0.5, 0) yRadius:MAX(round - 0.5, 0)] stroke];
}
@implementation NSGlassEffectView (Private)
SOW_VALUE(NSInteger, _subvariant, set_subvariant, 0)
SOW_VALUE(NSInteger, _interactionState, set_interactionState, 0)
- (NSInteger)_variant { return [objc_getAssociatedObject(self, @selector(_variant)) integerValue]; }
- (void)set_variant:(NSInteger)v {
    objc_setAssociatedObject(self, @selector(_variant), @(v), OBJC_ASSOCIATION_RETAIN_NONATOMIC); [self setNeedsDisplay:YES];
    if (getenv("SOW_LOG")) fprintf(stderr, "[glass] variant %ld in %s\n", (long)v, object_getClassName(self.superview.superview));
}
@end
// What is on the glass is as large as the glass.
static void (*old_glassContent)(NSView *, SEL, NSView *);
static void glassContent(NSView *self, SEL s, NSView *v) {
    old_glassContent(self, s, v); if (v.superview != self) return;
    if (v.translatesAutoresizingMaskIntoConstraints) { v.frame = self.bounds; v.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable; return; }
    [NSLayoutConstraint activateConstraints:@[[v.leadingAnchor constraintEqualToAnchor:self.leadingAnchor], [v.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [v.topAnchor constraintEqualToAnchor:self.topAnchor], [v.bottomAnchor constraintEqualToAnchor:self.bottomAnchor]]];
}
static void (*old_glassRadius)(NSView *, SEL, CGFloat); static void glassRadius(NSView *self, SEL s, CGFloat r) { old_glassRadius(self, s, r); [self setNeedsDisplay:YES]; }
static void (*old_glassTint)(NSView *, SEL, id); static void glassTint(NSView *self, SEL s, id c) { old_glassTint(self, s, c); [self setNeedsDisplay:YES]; }

// A stack view leaves out what is hidden, unless told otherwise (macOS since 10.11).
static id (*old_initStack)(NSStackView *, SEL, NSRect);
static id initStack(NSStackView *self, SEL s, NSRect f) { self = old_initStack(self, s, f); self.detachesHiddenViews = YES; return self; }

// Constraints place a stack view made from its views, and what is in a stack view.
static id (*old_stackWith)(id, SEL, NSArray *);
static id stackWith(id self, SEL s, NSArray *views) { NSStackView *v = old_stackWith(self, s, views); v.translatesAutoresizingMaskIntoConstraints = NO; for (NSView *a in views) a.translatesAutoresizingMaskIntoConstraints = NO; return v; }
static void (*old_arrange)(NSStackView *, SEL, NSView *, NSInteger);
static void arrange(NSStackView *self, SEL s, NSView *v, NSInteger i) { v.translatesAutoresizingMaskIntoConstraints = NO; old_arrange(self, s, v, i); }
static void (*old_arrangeLast)(NSStackView *, SEL, NSView *);
static void arrangeLast(NSStackView *self, SEL s, NSView *v) { v.translatesAutoresizingMaskIntoConstraints = NO; old_arrangeLast(self, s, v); }

// The favourites bar's buttons with an icon need room for it beside the title; without it "Apple" was "Ap…".
@interface NSView (SOWFavorite) - (BOOL)_isShowingIcon; @end
static NSSize (*old_favorite)(NSButtonCell *, SEL);
static NSSize favorite(NSButtonCell *self, SEL s) {
    NSSize r = old_favorite(self, s); NSView *v = self.controlView; if ([v respondsToSelector:@selector(_isShowingIcon)] && [v _isShowingIcon] && self.title.length) r.width = MAX(r.width, ceil(self.attributedTitle.size.width) + 34); return r;
}
__attribute__((constructor)) static void SOWInstallLook(void) {
    REPLACE("NSWindow", "zoom:", zoom); REPLACE("NSWindow", "isZoomed", isZoomed);
    REPLACE("NSWindow", "_hasInvisibleTitlebarForStyleMask:", noTitlebar);
    REPLACE("NSWindow", "setToolbar:", setToolbar);
    REPLACE("NSThemeFrame", "_updateStandardWindowButtons", windowButtons);
    REPLACE("NSThemeFrame", "_mouseDownMovesWindow:", movesWindow);
    REPLACE("NSThemeFrame", "resizeSubviewsWithOldSize:", tile);
    REPLACE("NSWindow", "contentLayoutRect", layoutRect);
    REPLACE("NSWindow", "addTitlebarAccessoryViewController:", addAccessory);
    REPLACE("NSWindow", "insertTitlebarAccessoryViewController:atIndex:", insertAccessory);
    REPLACE("NSWindow", "removeTitlebarAccessoryViewControllerAtIndex:", removeAccessory);
    REPLACE("NSTitlebarAccessoryViewController", "setHidden:", hideAccessory);
    REPLACE("NSSplitViewItemAccessoryViewController", "setHidden:", hideSplit);
    class_addMethod(objc_getClass("NSSplitViewItemAccessoryViewController"), @selector(setView:), class_getMethodImplementation([NSViewController class], @selector(setView:)), "v@:@"); REPLACE("NSSplitViewItemAccessoryViewController", "setView:", setSplitView);
    Class item = [NSSplitViewItem class];
    class_addMethod(item, sel_registerName("addTopAlignedAccessoryViewController:"), (IMP)addSplit, "v@:@"); class_addMethod(item, sel_registerName("insertTopAlignedAccessoryViewController:atIndex:"), (IMP)insertSplit, "v@:@q");
    class_addMethod(item, sel_registerName("topAlignedAccessoryViewControllers"), (IMP)splitAccessories, "@@:"); class_addMethod(item, sel_registerName("removeTopAlignedAccessoryViewControllerAtIndex:"), (IMP)removeSplit, "v@:q");
    class_addMethod(objc_getClass("NSTitlebarAccessoryViewController"), @selector(parentViewController), (IMP)accessoryParent, "@@:"); class_addMethod(objc_getClass("NSTitlebarAccessoryViewController"), @selector(removeFromParentViewController), (IMP)leaveWindow, "v@:");
    class_addMethod(objc_getClass("NSSplitViewItemAccessoryViewController"), @selector(removeFromParentViewController), (IMP)leaveSplit, "v@:");
    REPLACE("NSToolbarView", "overflowImageSizeWithMargins", overflowSize);
    REPLACE("NSToolbarView", "layoutViewsWithWidth:setFrame:", layoutBar);
    REPLACE("NSToolbarView", "drawRect:", drawBar);
    REPLACE("NSToolbarItemView", "_targetRectForSubview:", itemRect);
    REPLACE("NSView", "invalidateIntrinsicContentSize", resized);
    REPLACE("NSButtonCell", "drawBezelWithFrame:inView:", drawBezel); REPLACE("FavoriteButtonCell", "cellSize", favorite);
    REPLACE("NSSegmentedCell", "drawWithFrame:inView:", drawSegments);
    REPLACE("NSButtonCell", "imagePosition", imagePosition);
    REPLACE("NSSegmentItem", "menu", segmentMenu);
    REPLACE("NSSegmentedCell", "_segmentForPoint:", segmentAt);
    REPLACE("NSSegmentedCell", "trackMouse:inRect:ofView:untilMouseUp:", track);
    class_addMethod(objc_getClass("NSGlassEffectView"), @selector(drawRect:), (IMP)drawGlass, "v48@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16");
    REPLACE("NSGlassEffectView", "setContentView:", glassContent);
    REPLACE("NSGlassEffectView", "setCornerRadius:", glassRadius);
    REPLACE("NSGlassEffectView", "setTintColor:", glassTint);
    Method made = class_getClassMethod([NSStackView class], @selector(stackViewWithViews:)); if (made) old_stackWith = (void *)method_setImplementation(made, (IMP)stackWith);
    REPLACE("NSStackView", "insertArrangedSubview:atIndex:", arrange);
    REPLACE("NSStackView", "addArrangedSubview:", arrangeLast);
    REPLACE("NSStackView", "initWithFrame:", initStack);
}

// WebKit waits for the end of the next layer transaction with a handler. On a Mac one always follows; here nothing may change for a second or
// two, and the handler waited as long. So adding one starts a transaction, which ends with this turn of the run loop.
static void (*old_addHandler)(id, SEL, id, unsigned);
static void addHandler(id self, SEL s, id handler, unsigned phase) { old_addHandler(self, s, handler, phase); [(Class)self setValue:@YES forKey:@"SOWCommit"]; }
// Darling has no +currentPhase, and the 0 it then gives means "about to lay out": the tab bar waited for that to pass and never showed new tabs
// and titles. ~0 means that no commit is running.
static unsigned currentPhase(id self, SEL s) { return ~0u; }
__attribute__((constructor)) static void installCommit(void) {
    Class c = objc_getClass("CATransaction"); if (!c) return;
    Method m = class_getClassMethod(c, sel_registerName("addCommitHandler:forPhase:")); if (m) old_addHandler = (void *)method_setImplementation(m, (IMP)addHandler);
    class_addMethod(object_getClass(c), sel_registerName("currentPhase"), (IMP)currentPhase, "I16@0:8");
}

// Safari asks views for private parts of the Mac's AppKit by name (the sidebar: "_topPocket" of a scroll view). A name that Darling does not have
// ended the program, and with the sidebar or vertical tabs switched on every start after it. Private names now give nothing, with a line in the log.
static id noPart(id self, SEL s, NSString *key) {
    if (![key hasPrefix:@"_"]) { struct objc_super up = { self, [NSObject class] }; return ((id (*)(struct objc_super *, SEL, id))objc_msgSendSuper)(&up, s, key); }
    static NSMutableSet *told; @synchronized([NSResponder class]) { if (!told) told = [NSMutableSet new]; NSString *n = [NSString stringWithFormat:@"%s.%@", object_getClassName(self), key]; if (![told containsObject:n]) { [told addObject:n]; fprintf(stderr, "[gap] no part %s\n", n.UTF8String); } }
    return nil;
}
static void noPlace(id self, SEL s, id value, NSString *key) {
    if (![key hasPrefix:@"_"]) { struct objc_super up = { self, [NSObject class] }; ((void (*)(struct objc_super *, SEL, id, id))objc_msgSendSuper)(&up, s, value, key); return; }
    noPart(self, s, key);
}
__attribute__((constructor)) static void installParts(void) {
    Class all[] = { objc_getClass("NSResponder"), objc_getClass("NSCell"), objc_getClass("NSMenu"), objc_getClass("NSMenuItem") };
    for (int i = 0; i < 4; i++) if (all[i]) { class_addMethod(all[i], sel_registerName("valueForUndefinedKey:"), (IMP)noPart, "@24@0:8@16"); class_addMethod(all[i], sel_registerName("setValue:forUndefinedKey:"), (IMP)noPlace, "v32@0:8@16@24"); }
}

// Darling never asks a controller for its view's constraints. The history and the bookmarks lay themselves out there, below the window's bars.
static void (*old_updateTree)(NSView *, SEL);
static void updateTree(NSView *self, SEL s) {
    if (self.needsUpdateConstraints) {
        id c = self.nextResponder; static IMP none; if (!none) none = class_getMethodImplementation([NSViewController class], @selector(updateViewConstraints));
        if ([c isKindOfClass:[NSViewController class]] && class_getMethodImplementation(object_getClass(c), @selector(updateViewConstraints)) != none && [c isViewLoaded] && [c view] == self) [c updateViewConstraints];
    }
    old_updateTree(self, s);
}
__attribute__((constructor)) static void installTree(void) { REPLACE("NSView", "updateConstraintsForSubtreeIfNeeded", updateTree); }

// The reading list: when a page has been fetched Safari first says so and then notes the result. What watches it hears of it at once here, finds no
// result yet and fetches the page again, for ever, and the bookmarks file, which waits for the changes to end, was never written.
static BOOL (*old_needsInfo)(id, SEL);
static BOOL needsInfo(id self, SEL s) {
    if (!old_needsInfo(self, s)) return NO; NSDate *last = ((id (*)(id, SEL))objc_msgSend)(self, sel_registerName("dateLastFetched"));
    if (![last isKindOfClass:[NSDate class]]) return YES; NSTimeInterval ago = -last.timeIntervalSinceNow; return ago < 0 || ago > 60;
}
__attribute__((constructor)) static void installReading(void) { REPLACE("ReadingListItem", "needsInfoUpdated", needsInfo); }
